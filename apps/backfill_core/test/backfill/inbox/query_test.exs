# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbox.QueryTest do
  use Backfill.DataCase, async: true

  alias Backfill.{Actor, TenantsFixtures}
  alias Backfill.Domains.{Banking, Inbox}
  alias Backfill.Inbox.Query, as: InboxQuery

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    actor = Actor.for_api_client(tenant, scopes: ["finance:read"])

    account =
      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Checking",
          institution_name: "Example Bank",
          account_type: "checking",
          currency: "USD"
        },
        tenant: tenant.id
      )

    %{tenant: tenant, actor: actor, account: account}
  end

  test "status counts keep a pending transaction on every tab", ctx do
    transaction = transaction!(ctx, %{transaction_type: "bill_payment"})

    for status <- ~w(open resolved dismissed all) do
      page = page!(ctx, status: status)
      assert page.status_counts == %{open: 1, resolved: 0, dismissed: 0, all: 1}

      if status in ["open", "all"] do
        assert [%{source: :bank_transaction, id: id, task_type: :needs_account, status: :open}] =
                 page.items

        assert id == transaction.id
        assert page.counts_by_type.transactions == 1
      else
        assert page.items == []
        assert page.counts_by_type.transactions == 0
      end
    end
  end

  test "category counts precede literal search, including ungrouped and snoozed tasks", ctx do
    transaction!(ctx)
    task!(ctx, :uncategorized_transaction)
    task!(ctx, :import_error, title: "missing 25%_fee")
    task!(ctx, :policy_failure, status: :in_progress, description: "missing 25xxfee")
    task!(ctx, :journal_entry_review)
    task!(ctx, :payment_review)
    task!(ctx, :document_review)
    task!(ctx, :csv_review)
    task!(ctx, :ai_question, status: :snoozed)
    task!(ctx, :document_review, status: :resolved)
    task!(ctx, :import_error, status: :dismissed)

    page = page!(ctx, category: "errors", search: "25%_FEE", page: 9)
    assert page.status_counts == %{open: 7, resolved: 1, dismissed: 1, all: 10}

    assert page.counts_by_type == %{
             all: 7,
             transactions: 1,
             document_review: 1,
             drafts: 2,
             errors: 2
           }

    assert %{items: [%{title: "missing 25%_fee"}], total_count: 1, page: 1, total_pages: 1} = page

    assert %{items: [%{status: :in_progress}]} = page!(ctx, search: "25XXfee")
    assert %{total_count: 2} = page!(ctx, category: "drafts")
    assert %{total_count: 10} = page!(ctx, status: "all")

    assert %{items: [%{status: :resolved}]} =
             page!(ctx, status: "resolved", category: "document_review")

    assert %{items: [%{status: :dismissed}]} = page!(ctx, status: "dismissed", category: "errors")
  end

  test "foreign transaction labels remain searchable in the recorded currency", ctx do
    transaction!(ctx, %{currency: "JPY", amount: Decimal.new("1250.000")})
    assert %{items: [item]} = page!(ctx, search: "jpy 1250")
    assert item.description == "JPY 1250 · Needs categorization"
    assert %{items: []} = page!(ctx, search: "$1,250.00")
  end

  test "bank filters use the displayed title, transaction type and formatted USD amount", ctx do
    transaction!(ctx, %{
      merchant_name: "Example Grocer",
      description: "hidden",
      transaction_type: "credit_card_payment"
    })

    transaction!(ctx, %{amount: Decimal.new("0.005"), description: nil})

    assert %{items: [item]} = page!(ctx, category: "transactions", search: "cc payment")
    assert item.title == "Example Grocer"
    assert item.description == "-$1,234.56 · CC Payment · Needs categorization"
    assert item.priority == :normal
    assert %{items: [^item]} = page!(ctx, search: "-$1,234.56")
    assert %{items: []} = page!(ctx, search: "hidden")

    assert %{items: [%{title: "Uncategorized Transaction", priority: :high}]} =
             page!(ctx, search: "$0.00")
  end

  test "equal sort keys across sources use source and id to keep pages stable", ctx do
    first = task!(ctx, :document_review, title: "SAME")
    second = task!(ctx, :import_error, title: "Same")

    transactions =
      for _ <- 1..3, do: transaction!(ctx, %{posted_at: first.inserted_at, description: "same"})

    bank_ids = Enum.sort(Enum.map(transactions, & &1.id))

    for dir <- [:asc, :desc] do
      opts = [sort: {"title", dir}, per_page: 2]
      pages = for n <- 1..3, do: page!(ctx, Keyword.put(opts, :page, n))
      assert Enum.all?(pages, &(&1.total_pages == 3 and &1.total_count == 5))
      assert Enum.flat_map(pages, &ids/1) == bank_ids ++ Enum.sort([first.id, second.id])
      assert page!(ctx, Keyword.put(opts, :page, 99)) == List.last(pages)
    end

    assert ids(page!(ctx, sort: {"date", :asc})) == bank_ids ++ [first.id, second.id]
    assert ids(page!(ctx, sort: {"date", :desc})) == [second.id] ++ bank_ids ++ [first.id]
    assert ids(page!(ctx, sort: {"type", :asc})) == [first.id, second.id] ++ bank_ids

    assert ids(page!(ctx, sort: {"status", :desc})) ==
             bank_ids ++ Enum.sort([first.id, second.id])

    assert ids(page!(ctx, [])) == bank_ids ++ [first.id, second.id]
  end

  test "scope is required for both rows and counts, including nested tenant reads", ctx do
    other = TenantsFixtures.tenant_fixture()
    task!(%{tenant: other}, :csv_review)
    task!(ctx, :document_review)
    transaction!(ctx)

    for actor <- [
          nil,
          Actor.for_api_client(other, scopes: ["finance:read"]),
          Actor.for_api_client(ctx.tenant, scopes: ["banking:read"])
        ] do
      assert {:error, :forbidden} = InboxQuery.page(ctx.tenant.id, actor)
    end

    Repo.with_tenant(other.id, fn ->
      assert %{total_count: 2, status_counts: %{all: 2}} = page!(ctx, [])
      assert Repo.current_tenant_id() == other.id
    end)
  end

  test "only grouped counts and a limited page cross the database boundary", ctx do
    for _ <- 1..12 do
      task!(ctx, :csv_review)
      transaction!(ctx)
    end

    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:backfill, :repo, :query], &__MODULE__.record_rows/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    page = page!(ctx, page: 3, per_page: 5)
    assert page.total_count == 24
    assert length(page.items) == 5
    assert_received {:inbox_read, 2}
    assert_received {:inbox_read, 5}
    refute_received {:inbox_read, _}

    result = page!(ctx, surface: :assistant, category: "transactions", per_page: 5)
    assert %{total_count: 12, total_pages: 3} = result
    assert length(result.items) == 5
    assert_received {:inbox_read, 5}
    refute_received {:inbox_read, _}
  end

  def record_rows(_, _, %{query: "SELECT" <> sql, result: {:ok, %{num_rows: rows}}}, pid)
      when pid == self() do
    if String.contains?(sql, ["inbox_tasks", "finance_bank_transactions"]),
      do: send(pid, {:inbox_read, rows})
  end

  def record_rows(_, _, _, _), do: :ok

  defp ids(page), do: Enum.map(page.items, & &1.id)

  defp page!(ctx, opts) do
    assert {:ok, page} = InboxQuery.page(ctx.tenant.id, ctx.actor, opts)
    page
  end

  defp task!(%{tenant: tenant}, type, attrs \\ []) do
    defaults = %{tenant_id: tenant.id, task_type: type, title: "Review"}
    Inbox.create_task!(Map.merge(defaults, Map.new(attrs)), tenant: tenant.id)
  end

  defp transaction!(ctx, attrs \\ %{}) do
    defaults = %{
      tenant_id: ctx.tenant.id,
      bank_account_id: ctx.account.id,
      source_system: "test",
      source_id: Ecto.UUID.generate(),
      amount: Decimal.new("-1234.56"),
      currency: "USD",
      posted_at: ~U[2025-04-15 00:00:00Z],
      description: "Deposit",
      transaction_type: "other"
    }

    Banking.create_bank_transaction!(Map.merge(defaults, attrs), tenant: ctx.tenant.id)
  end
end

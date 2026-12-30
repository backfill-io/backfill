# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

for file <- ~w(ash_query_in_enum ash_in_memory_pagination) do
  Code.require_file("../../../../../scripts/credo/#{file}.ex", __DIR__)
end

defmodule Backfill.Harness.AshCredoChecksTest do
  use Credo.Test.Case

  alias Backfill.Credo.Warning.{AshInMemoryPagination, AshQueryInEnum}

  setup_all do
    {:ok, _} = Application.ensure_all_started(:credo)
    :ok
  end

  # Bank-account API and overview before 0ce15b3.
  test "reports one query per callback, including a single local helper hop" do
    findings =
      check(
        """
        def index(accounts, tenant, actor) do
          Enum.map(accounts, fn account ->
            pending_count = count_pending_transactions(account.id, tenant, actor)
            {account, pending_count}
          end)
        end
        defp count_pending_transactions(id, tenant, actor) do
          BankTransaction |> filter(bank_account_id == ^id) |> Ash.count!(actor: actor, tenant: tenant)
        end
        def balances(accounts, tenant, actor) do
          Enum.reduce(accounts, %{}, fn account, acc ->
            Map.put(acc, account.id, calculate_total_balance(account.id, tenant, actor))
          end)
        end
        defp calculate_total_balance(id, tenant, actor) do
          Banking.list_bank_transactions_for_account(id, tenant: tenant, actor: actor)
        end
        """,
        AshQueryInEnum
      )

    assert Enum.map(findings, &{&1.line_no, &1.trigger}) == [{4, "map"}, {13, "reduce"}]
  end

  test "accepts the aggregate loaded with the page in 0ce15b3" do
    assert [] ==
             check(
               """
               def index(query, page, opts) do
                 {accounts, _pagination} = H.read_page!(query, page, Keyword.put(opts, :load, [:pending_transaction_count]))
                 Enum.map(accounts, &serialize_bank_account/1)
               end
               defp serialize_bank_account(account), do: %{pending_transactions: account.pending_transaction_count}
               """,
               AshQueryInEnum
             )
  end

  test "distinguishes reads in captures from reads supplying the collection" do
    assert [%{trigger: "map"}] =
             check(
               """
               def load(ids, opts), do: ids |> Enum.map(&Banking.get_bank_account(&1, opts))
               def ids(opts), do: Banking.list_bank_accounts!(opts) |> Enum.map(& &1.id)
               """,
               AshQueryInEnum
             )
  end

  # Rule index before and after 1cdbb0d.
  test "follows the successful case result through the load, sort, and page slice" do
    assert [%{trigger: "take"}] =
             check(
               """
               def load_rules(tenant, page) do
                 all_rules = case Banking.list_bank_transaction_rules(tenant: tenant.id) do
                   {:ok, rules} -> rules |> Ash.load!([:expense_account, :revenue_account], tenant: tenant.id)
                                          |> Enum.sort_by(& &1.priority, :desc)
                   {:error, _} -> []
                 end
                 total = length(all_rules)
                 rules = all_rules |> Enum.drop((page - 1) * @per_page) |> Enum.take(@per_page)
                 {rules, total}
               end
               """,
               AshInMemoryPagination
             )
  end

  test "accepts actor-scoped pagination and relationship loads on the Ash read" do
    assert [] ==
             check(
               """
               def load_rules(socket, offset) do
                 opts = Keyword.merge(ash_opts(socket), query: [sort: [priority: :desc, id: :asc]],
                   page: [offset: offset, limit: @per_page, count: true], load: [:expense_account, :revenue_account])
                 case Banking.list_bank_transaction_rules(opts) do
                   {:ok, %{results: rules, count: count}} -> assign(socket, rules: rules, total_rules: count)
                   {:error, _} -> assign(socket, rules: [], total_rules: 0)
                 end
               end
               """,
               AshInMemoryPagination
             )
  end

  test "tracks with bindings and skips bounded or unrelated collections" do
    assert [%{trigger: "slice"}] =
             check(
               """
               def page(tenant, offset, limit, list, forwarded_opts) do
                 with {:ok, rows} <- Banking.list_bank_accounts(tenant: tenant) do
                   records = rows |> Enum.filter(& &1.active) |> Enum.sort_by(& &1.name)
                   Enum.slice(records, offset, limit)
                 end
                 Enum.slice(list, offset, limit)
                 Enum.slice(Banking.list_bank_accounts!(forwarded_opts), offset, limit)
                 Enum.slice(Banking.list_bank_accounts!(page: [limit: 10]), offset, limit)
                 BankAccount |> Ash.Query.limit(10) |> Ash.read!() |> Enum.slice(offset, limit)
               end
               """,
               AshInMemoryPagination
             )
  end

  test "reports a page slice in either element of a tuple" do
    issues =
      check(
        """
        def load(q, socket) do
          rows = Ash.read!(q)
          {Enum.slice(rows, 0, 3), socket}
          {socket, Enum.slice(rows, 0, 3)}
        end
        """,
        AshInMemoryPagination
      )

    assert Enum.map(issues, & &1.line_no) == [5, 6]
  end

  test "rebound rows lose their Ash origin while pinned rows retain it" do
    for pattern <- ["%{rows: rows}", "{rows, _}"] do
      assert [%{line_no: 6}] =
               check(
                 """
                 def load(q, input) do
                   rows = Ash.read!(q)
                   %{rows: ^rows} = input
                   Enum.slice(rows, 0, 3)
                   #{pattern} = input
                   Enum.slice(rows, 0, 3)
                 end
                 """,
                 AshInMemoryPagination
               )
    end
  end

  defp check(body, check) do
    source = "defmodule Example do\nalias Backfill.Domains.{Banking, Ledger}\n" <> body <> "end"
    source |> to_source_file() |> run_check(check)
  end
end

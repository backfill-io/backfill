# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.BankingPickersTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Finance, Inbox, Ledger}
  alias BackfillWeb.InboxLive.{CategorizationHandlers, DocumentReviewHandlers, TaskActions}
  alias BackfillWeb.OnboardingLive

  setup :register_and_log_in_user

  test "transaction selection loads active categories, transfer GL accounts and both party types",
       %{
         conn: conn,
         tenant: tenant
       } do
    bank = bank_account(tenant, :active)

    txn =
      Banking.create_bank_transaction!(
        %{
          tenant_id: tenant.id,
          bank_account_id: bank.id,
          source_system: "test",
          source_id: "txn",
          amount: -10,
          currency: "USD",
          posted_at: DateTime.utc_now(),
          description: "Inbox transaction"
        },
        tenant: tenant.id
      )

    expense = gl_account(tenant, "Expenses", "expense")
    revenue = gl_account(tenant, "Revenue", "revenue")
    inactive = gl_account(tenant, "Old expense", "expense", %{active: false})
    other_asset = gl_account(tenant, "Equipment", "asset")
    slotted = gl_account(tenant, "Z cash", "asset", %{slot: "bank", active: false})
    card = gl_account(tenant, "A card", "liability", %{sub_type: "credit_card"})

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "customer",
            "name" => "Inbox customer"
          }
        },
        tenant: tenant.id
      )

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "vendor",
          name: "Inbox vendor",
          currency: "USD"
        },
        tenant: tenant.id
      )

    {:ok, view, html} = live(conn, ~p"/inbox?type=transactions&id=#{txn.id}")
    assert html =~ "Inbox transaction"
    render_focus(element(view, "#inbox-account-select-input"))
    assert has_element?(view, "#inbox-account-select [phx-value-id='#{expense.id}']")
    render_focus(element(view, "#inbox-party-select-input"))
    assert has_element?(view, "#inbox-party-select [phx-value-id='customer:#{customer.id}']")
    assert has_element?(view, "#inbox-party-select [phx-value-id='vendor:#{vendor.id}']")

    socket = :sys.get_state(view.pid).socket
    assert socket.assigns.detail.id == txn.id
    assert expense.id in ids(socket.assigns.expense_accounts)
    refute inactive.id in ids(socket.assigns.expense_accounts)
    refute other_asset.id in ids(socket.assigns.expense_accounts)
    assert revenue.id in ids(socket.assigns.revenue_accounts)
    assert ids(socket.assigns.transfer_accounts) == [card.id, slotted.id]
    assert customer.id in ids(socket.assigns.customers)
    assert vendor.id in ids(socket.assigns.vendors)

    restricted =
      Phoenix.Component.assign(
        socket,
        :actor,
        Actor.for_api_client(tenant, scopes: ["banking:read"])
      )

    assert TaskActions.select_task(restricted, txn.id).assigns.detail == nil
    assigns = CategorizationHandlers.load_transaction_choices(restricted).assigns

    for key <- [:expense_accounts, :revenue_accounts, :transfer_accounts, :customers, :vendors] do
      assert assigns[key] == []
    end
  end

  test "statement review lists active banks and onboarding lists every linked bank", %{
    conn: conn,
    tenant: tenant
  } do
    active = bank_account(tenant, :active)
    inactive = bank_account(tenant, :inactive)
    foreign = bank_account(Backfill.TenantsFixtures.tenant_fixture(), :active)

    task =
      Inbox.create_task!(
        %{
          tenant_id: tenant.id,
          task_type: :document_review,
          title: "Bank statement",
          metadata: %{"document_type" => "bank_statement", "transactions" => []}
        },
        tenant: tenant.id
      )

    {:ok, view, _html} = live(conn, ~p"/inbox?id=#{task.id}")
    assert has_element?(view, "#doc-review-form option[value='#{active.id}']")
    refute has_element?(view, "#doc-review-form option[value='#{inactive.id}']")
    refute has_element?(view, "#doc-review-form option[value='#{foreign.id}']")
    socket = :sys.get_state(view.pid).socket
    bank_actor = Actor.for_api_client(tenant, scopes: ["banking:read"])
    socket = Phoenix.Component.assign(socket, :actor, bank_actor)

    assert ids(
             DocumentReviewHandlers.init_document_state(socket, task).assigns.doc_review_bank_accounts
           ) == [active.id]

    assert {:noreply, linked} = OnboardingLive.handle_params(%{"step" => "bank"}, "", socket)
    assert linked.assigns.bank_connected

    assert MapSet.new(linked.assigns.linked_accounts, & &1["id"]) ==
             MapSet.new([active.id, inactive.id])

    restricted =
      Phoenix.Component.assign(
        linked,
        :actor,
        Actor.for_api_client(tenant, scopes: ["finance:read"])
      )

    assert {:noreply, cleared} = OnboardingLive.handle_params(%{"step" => "bank"}, "", restricted)
    refute cleared.assigns.bank_connected
    assert cleared.assigns.linked_accounts == []

    assert DocumentReviewHandlers.init_document_state(restricted, task).assigns.doc_review_bank_accounts ==
             []
  end

  defp bank_account(tenant, status) do
    Banking.create_bank_account!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: to_string(status),
        name: "#{status} account",
        institution_name: "Picker bank",
        account_type: "checking",
        currency: "USD",
        status: status
      },
      tenant: tenant.id
    )
  end

  defp gl_account(tenant, name, type, attrs \\ %{}) do
    Ledger.create_canonical_account!(
      Map.merge(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: name,
          name: name,
          type: type,
          active: true
        },
        attrs
      ),
      tenant: tenant.id
    )
  end

  defp ids(records), do: Enum.map(records, & &1.id)
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.DataTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.TenantsFixtures

  alias BackfillWeb.BankAccountsLive.{BulkOperations, Categorization, Data}

  describe "register transaction reads" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      account =
        Banking.create_bank_account!(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "checking",
            institution_name: "Bank",
            name: "Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      socket =
        Phoenix.Component.assign(
          %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}},
          tenant: tenant,
          selected_account: account,
          actor: Actor.for_api_client(tenant, scopes: ["finance:read"]),
          date_from: nil,
          date_to: nil,
          status_filter: :all,
          sort_field: "merchant",
          sort_direction: :asc,
          expense_accounts: [],
          vendors: [],
          customers: []
        )

      %{socket: socket, tenant: tenant, account: account}
    end

    test "action lookups require a selected account and the caller's read permission", %{
      socket: socket,
      tenant: tenant,
      account: account
    } do
      %{id: id} =
        Banking.create_bank_transaction!(
          %{
            tenant_id: tenant.id,
            bank_account_id: account.id,
            source_system: "test",
            source_id: "register-action",
            amount: "5",
            currency: "USD",
            posted_at: ~U[2026-03-02 00:00:00Z]
          },
          tenant: tenant.id
        )

      assert {:ok, %{id: ^id}} = Data.get_account_transaction(socket, id)

      denied = Phoenix.Component.assign(socket, :actor, Actor.for_api_client(tenant, scopes: []))

      assert [{^id, {:error, %Ash.Error.Forbidden{}}}] =
               Data.account_transaction_results(denied, [id])

      index = Phoenix.Component.assign(socket, :selected_account, nil)
      assert {:error, :not_found} = Data.get_account_transaction(index, id)
    end

    test "opening single and bulk categorization reuses an empty chart", %{
      socket: socket,
      account: account,
      tenant: tenant
    } do
      transaction =
        Banking.create_bank_transaction!(
          %{
            tenant_id: tenant.id,
            bank_account_id: account.id,
            source_system: "test",
            source_id: "open-categorization",
            transaction_type: "expense",
            amount: "-5",
            currency: "USD",
            posted_at: ~U[2026-03-02 00:00:00Z]
          },
          tenant: tenant.id
        )

      loaded = Data.load_filtered_transactions(socket)
      counter = track_choice_reads()

      assert {:noreply, single} =
               Categorization.handle_open_categorize(%{"id" => transaction.id}, loaded)

      assert single.assigns.categorizing_transaction.id == transaction.id
      assert {:noreply, bulk} = BulkOperations.handle_bulk_categorize(%{}, single)
      assert bulk.assigns.bulk_categorizing
      assert counts(counter) == [0, 0, 0]
    end

    test "sorts by the displayed Unicode name, using description then merchant", %{
      socket: socket,
      account: account
    } do
      ids =
        for {description, merchant} <- [
              {"éclair", "aardvark"},
              {nil, "ábaco"},
              {"ßonne", "zebra"},
              {nil, nil}
            ] do
          transaction =
            Banking.create_bank_transaction!(
              %{
                tenant_id: account.tenant_id,
                source_system: "test",
                source_id: Ash.UUID.generate(),
                bank_account_id: account.id,
                description: description,
                merchant_name: merchant,
                amount: "5",
                currency: "USD",
                posted_at: ~U[2026-03-02 00:00:00Z]
              },
              tenant: account.tenant_id
            )

          transaction.id
        end

      [eclair, abaco, sonne, unnamed] = ids

      assert Enum.map(Data.load_filtered_transactions(socket).assigns.transactions, & &1.id) == [
               unnamed,
               sonne,
               abaco,
               eclair
             ]

      descending =
        socket
        |> Phoenix.Component.assign(:sort_direction, :desc)
        |> Data.load_filtered_transactions()

      assert Enum.map(descending.assigns.transactions, & &1.id) == [eclair, abaco, sonne, unnamed]
    end

    test "a denied read clears prior rows and counts and displays an error", %{
      socket: socket,
      tenant: tenant
    } do
      denied =
        Phoenix.Component.assign(socket,
          actor: Actor.for_api_client(tenant, scopes: ["banking:read"]),
          transactions: [%{id: "previous"}],
          expense_accounts: [%{id: "old expense"}],
          vendors: [%{id: "old vendor"}],
          status_counts: %{pending: 1}
        )

      result = Data.load_filtered_transactions(denied)
      assert result.assigns.expense_accounts == []
      assert result.assigns.vendors == []
      assert result.assigns.transactions == []
      assert result.assigns.status_counts == %{pending: 0, posted: 0, excluded: 0, reconciled: 0}
      assert result.assigns.flash["error"] =~ "Could not load bank transactions"
    end

    test "excluded and reconciled tabs leave document links empty", %{
      socket: socket,
      account: account
    } do
      for status <- [:excluded, :reconciled] do
        transaction =
          Banking.ingest_bank_transaction!(
            %{
              tenant_id: account.tenant_id,
              bank_account_id: account.id,
              canonical: %{
                "source_system" => "test",
                "source_id" => Ash.UUID.generate(),
                "status" => status,
                "amount" => "5",
                "currency" => "USD",
                "posted_at" => ~U[2026-03-02 00:00:00Z]
              }
            },
            tenant: account.tenant_id
          )

        result =
          socket
          |> Phoenix.Component.assign(:status_filter, status)
          |> Data.load_filtered_transactions()

        assert [row] = result.assigns.transactions
        assert row.id == transaction.id

        assert %{
                 linked_document: nil,
                 linked_expense: nil,
                 linked_sales_receipt: nil,
                 linked_bank_transfer: nil
               } = row
      end
    end
  end

  describe "categorization choices" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()
      actor = Actor.for_api_client(tenant, scopes: ["finance:read", "ledger:read"])

      socket =
        Phoenix.Component.assign(%Phoenix.LiveView.Socket{},
          tenant: tenant,
          selected_account: nil,
          actor: actor
        )

      %{tenant: tenant, socket: socket}
    end

    test "loads each dropdown once even when all choices are empty and refreshes after creating a party",
         %{socket: socket, tenant: tenant} do
      counter = track_choice_reads()

      loaded = socket |> Data.load_accounts_if_needed() |> Data.load_parties_if_needed()

      for key <- [:expense_accounts, :revenue_accounts, :transfer_accounts, :customers, :vendors],
          do: assert(loaded.assigns[key] == [])

      assert counts(counter) == [3, 1, 1]

      again = loaded |> Data.load_accounts_if_needed() |> Data.load_parties_if_needed()
      assert counts(counter) == [3, 1, 1]

      vendor = vendor(tenant, "New vendor")

      before_refresh = counts(counter)

      assert {:noreply, refreshed} =
               Categorization.handle_party_created(%{party: vendor, party_type: :vendor}, again)

      assert [%{id: vendor_id, name: "New vendor"}] = refreshed.assigns.vendors
      assert vendor_id == vendor.id
      [accounts, customers, vendors] = before_refresh
      assert counts(counter) == [accounts, customers + 1, vendors + 1]
    end

    test "separates purchases from cash movements and excludes the current GL link across account changes",
         %{socket: socket, tenant: tenant} do
      expense = account(tenant, "Old expense", "expense", %{active: false})
      revenue = account(tenant, "Old revenue", "revenue", %{active: false})
      purchase = account(tenant, "Equipment", "asset")
      account(tenant, "Old equipment", "asset", %{active: false})
      bank = account(tenant, "A bank", "asset", %{slot: "bank", sub_type: "bank"})
      slotted = account(tenant, "B slot only", "asset", %{slot: "credit_card", active: false})
      card = account(tenant, "C card", "liability", %{sub_type: "credit_card"})
      account(tenant, "Other liabilities", "liability")

      loaded =
        socket
        |> Phoenix.Component.assign(:selected_account, %{gl_account_id: bank.id})
        |> Data.load_accounts_if_needed()

      assert ids(loaded.assigns.expense_accounts) == [expense.id, purchase.id]
      assert ids(loaded.assigns.revenue_accounts) == [revenue.id]
      assert ids(loaded.assigns.transfer_accounts) == [slotted.id, card.id]

      switched =
        loaded
        |> Phoenix.Component.assign(:selected_account, %{gl_account_id: purchase.id})
        |> Data.load_accounts_if_needed()

      assert ids(switched.assigns.expense_accounts) == [expense.id]
      assert ids(switched.assigns.transfer_accounts) == [bank.id, slotted.id, card.id]
    end

    test "changing tenants or losing permission discards cached choices", %{
      socket: socket,
      tenant: tenant
    } do
      account(tenant, "First expense", "expense")

      vendor = vendor(tenant, "First vendor")

      loaded = socket |> Data.load_accounts_if_needed() |> Data.load_parties_if_needed()
      assert [_] = loaded.assigns.expense_accounts
      assert ids(loaded.assigns.vendors) == [vendor.id]

      other = TenantsFixtures.tenant_fixture()
      other_expense = account(other, "Other expense", "expense")
      other_actor = Actor.for_api_client(other, scopes: ["finance:read", "ledger:read"])

      switched =
        loaded
        |> Phoenix.Component.assign(tenant: other, actor: other_actor)
        |> Data.load_accounts_if_needed()
        |> Data.load_parties_if_needed()

      assert ids(switched.assigns.expense_accounts) == [other_expense.id]
      assert switched.assigns.vendors == []

      denied =
        loaded
        |> Phoenix.Component.assign(:actor, Actor.for_api_client(tenant, scopes: []))
        |> Data.load_accounts_if_needed()
        |> Data.load_parties_if_needed()

      for key <- [:expense_accounts, :revenue_accounts, :transfer_accounts, :customers, :vendors],
          do: assert(denied.assigns[key] == [])
    end
  end

  defp track_choice_reads do
    counter = :counters.new(3, [])
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.count_choice_reads/4,
        {self(), counter}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    counter
  end

  def count_choice_reads(_event, _measurements, %{query: query}, {test_pid, counter}) do
    if self() == test_pid or test_pid in Process.get(:"$callers", []) do
      case Regex.run(
             ~r/^\s*SELECT\b.*?\bFROM "(finance_accounts|finance_customers|finance_vendors)"/is,
             query,
             capture: :all_but_first
           ) do
        ["finance_accounts"] -> :counters.add(counter, 1, 1)
        ["finance_customers"] -> :counters.add(counter, 2, 1)
        ["finance_vendors"] -> :counters.add(counter, 3, 1)
        _ -> :ok
      end
    end
  end

  defp counts(counter), do: Enum.map(1..3, &:counters.get(counter, &1))
  defp ids(rows), do: Enum.map(rows, & &1.id)

  defp vendor(tenant, name) do
    Ledger.create_canonical_vendor!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: name,
        name: name,
        currency: "USD"
      },
      tenant: tenant.id
    )
  end

  defp account(tenant, name, type, attrs \\ %{}) do
    Ledger.create_canonical_account!(
      Map.merge(
        %{tenant_id: tenant.id, source_system: "manual", source_id: name, name: name, type: type},
        attrs
      ),
      tenant: tenant.id
    )
  end

  describe "parse_date/2" do
    test "returns default for nil" do
      default = ~D[2025-01-01]
      assert Data.parse_date(nil, default) == default
    end

    test "returns default for empty string" do
      default = ~D[2025-01-01]
      assert Data.parse_date("", default) == default
    end

    test "parses valid ISO8601 date string" do
      assert Data.parse_date("2025-06-15", nil) == ~D[2025-06-15]
    end

    test "returns default for invalid date string" do
      default = ~D[2025-01-01]
      assert Data.parse_date("not-a-date", default) == default
    end
  end
end

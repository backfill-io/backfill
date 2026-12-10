# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.DataTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.TenantsFixtures

  alias BackfillWeb.BankAccountsLive.Data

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
          status_counts: %{pending: 1}
        )

      result = Data.load_filtered_transactions(denied)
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

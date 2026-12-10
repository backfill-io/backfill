# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.ManualNavTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger}
  alias BackfillWeb.BankAccountsLive.Data
  alias BackfillWeb.BankAccountsLive.Views

  describe "accounts index" do
    test "shows no linked accounts state when only manual GL accounts exist" do
      html =
        render_component(&Views.accounts_index_view/1,
          bank_accounts: [],
          unlinked_gl_accounts: [
            %{
              id: Ash.UUID.generate(),
              name: "Cash",
              code: nil,
              slot: "bank",
              sub_type: "bank"
            }
          ],
          linking: false,
          is_admin: true,
          bank_limit_reached: false
        )

      assert html =~ "No Linked Accounts"
      refute html =~ "No Bank Accounts"
    end
  end

  describe "manual account loading" do
    setup [:register_and_log_in_user]

    test "banking-only access clears cached GL accounts and keeps readable bank accounts", %{
      tenant: tenant
    } do
      actor = Actor.for_api_client(tenant, scopes: ["banking:read"])
      socket = overview_socket(tenant, actor)

      assert %{bank_accounts: [], unlinked_gl_accounts: []} =
               Data.load_bank_accounts(socket).assigns

      %{id: id} =
        Banking.create_bank_account!(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "bank-overview",
            institution_name: "Test Bank",
            name: "Operating",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      assert %{bank_accounts: [%{id: ^id}], unlinked_gl_accounts: []} =
               Data.load_bank_accounts(socket).assigns
    end

    test "a denied bank read clears both cached account lists", %{tenant: tenant} do
      actor = Actor.for_api_client(tenant, scopes: [])
      socket = overview_socket(tenant, actor)

      assert %{bank_accounts: [], unlinked_gl_accounts: []} =
               Data.load_bank_accounts(socket).assigns
    end

    test "includes active GL accounts with bank slots even when sub_type is empty", %{
      tenant: tenant,
      tenant_user: tenant_user,
      user: user
    } do
      actor = Backfill.Actor.new(user, tenant, tenant_user)

      {:ok, account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "slot-bank-#{System.unique_integer([:positive])}",
            name: "Operating Cash",
            type: "asset",
            slot: "bank",
            active: true
          },
          tenant: tenant.id
        )

      accounts =
        Data.load_bank_accounts(overview_socket(tenant, actor)).assigns.unlinked_gl_accounts

      assert Enum.any?(accounts, &(&1.id == account.id))
    end

    test "preserves preloaded manual nav accounts when connected reload finds no linked accounts",
         %{
           tenant: tenant,
           tenant_user: tenant_user,
           user: user
         } do
      manual_account = %{
        id: Ash.UUID.generate(),
        tenant_id: tenant.id,
        name: "Cash",
        slot: "bank",
        sub_type: nil
      }

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          tenant: tenant,
          actor: Backfill.Actor.new(user, tenant, tenant_user),
          unlinked_gl_accounts: [
            manual_account,
            %{manual_account | tenant_id: Ash.UUID.generate()}
          ]
        }
      }

      socket = Data.load_bank_accounts(socket)

      assert socket.assigns.bank_accounts == []
      assert socket.assigns.unlinked_gl_accounts == [manual_account]
    end
  end

  defp overview_socket(tenant, actor) do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        tenant: tenant,
        actor: actor,
        bank_accounts: [%{id: Ash.UUID.generate(), tenant_id: tenant.id}],
        unlinked_gl_accounts: [%{id: Ash.UUID.generate(), tenant_id: tenant.id}]
      }
    }
  end
end

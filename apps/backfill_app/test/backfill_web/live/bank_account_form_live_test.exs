# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountFormLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.BankAccount

  setup [:register_and_log_in_user]

  describe "connection import status" do
    setup %{tenant: tenant} do
      bank_account =
        Banking.create_bank_account!(
          %{
            tenant_id: tenant.id,
            source_system: "stripe_financial_connections",
            source_id: "fca_status_#{System.unique_integer([:positive])}",
            institution_name: "Example Bank",
            name: "Example Test Card",
            mask: "0000",
            account_type: "credit_card",
            currency: "USD"
          },
          tenant: tenant.id,
          authorize?: false
        )

      bank_account =
        Banking.update_bank_account!(
          bank_account,
          %{
            last_import_at: ~U[2026-09-23 06:00:00Z],
            last_transaction_date: ~D[2026-09-22]
          },
          tenant: tenant.id,
          authorize?: false
        )

      %{bank_account: bank_account}
    end

    test "account detail and settings require the caller's banking read permission", %{
      bank_account: account,
      tenant: tenant
    } do
      actor = Backfill.Actor.for_api_client(tenant, scopes: ["finance:read"])

      for {view, action, params} <- [
            {BackfillWeb.BankAccountFormLive, :edit, %{"account_id" => account.id}},
            {BackfillWeb.BankAccountsLive, :show_account, %{"account_id" => account.id}},
            {BackfillWeb.BankAccountsLive, :show_transaction,
             %{"account_id" => account.id, "txn_id" => Ash.UUID.generate()}}
          ] do
        socket =
          Phoenix.Component.assign(
            %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}},
            actor: actor,
            tenant: tenant,
            live_action: action,
            status_filter: :pending
          )

        assert {:noreply, socket} = view.handle_params(params, "", socket)
        assert {:live, :redirect, %{to: "/banking"}} = socket.redirected
        assert Phoenix.Flash.get(socket.assigns.flash, :error) == "Bank account not found"
      end
    end

    test "refreshes import dates without replacing unsaved settings", %{
      conn: conn,
      bank_account: bank_account,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/banking/#{bank_account.id}/edit")

      assert has_element?(view, "#bank-account-last-import", "Sep 23, 2026")
      assert has_element?(view, "#bank-account-last-transaction", "2026-09-22")

      view
      |> form("#bank-account-settings-form", %{
        "bank_account" => %{
          "name" => "Unsaved card name",
          "import_start_date" => "2026-10-01"
        }
      })
      |> render_change()

      Banking.update_bank_account!(
        bank_account,
        %{
          last_import_at: ~U[2026-10-13 18:00:00Z],
          last_transaction_date: ~D[2026-10-04]
        },
        tenant: tenant.id,
        authorize?: false
      )

      Phoenix.PubSub.broadcast(
        Backfill.PubSub,
        "tenant:#{tenant.id}:bank_accounts",
        {:bank_account_updated, bank_account.id}
      )

      assert has_element?(view, "#bank-account-last-import", "Oct 13, 2026")
      assert has_element?(view, "#bank-account-last-transaction", "2026-10-04")

      assert has_element?(
               view,
               ~s(#bank-account-settings-form input[name="bank_account[name]"][value="Unsaved card name"])
             )

      assert has_element?(
               view,
               ~s(#bank-account-settings-form input[name="bank_account[import_start_date]"][value="2026-10-01"])
             )
    end

    test "ignores notifications for other accounts and tenants", %{
      conn: conn,
      bank_account: bank_account,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/banking/#{bank_account.id}/edit")

      Banking.update_bank_account!(
        bank_account,
        %{last_import_at: ~U[2026-10-13 18:00:00Z]},
        tenant: tenant.id,
        authorize?: false
      )

      Phoenix.PubSub.broadcast(
        Backfill.PubSub,
        "tenant:#{tenant.id}:bank_accounts",
        {:bank_account_updated, Ecto.UUID.generate()}
      )

      Phoenix.PubSub.broadcast(
        Backfill.PubSub,
        "tenant:#{Ecto.UUID.generate()}:bank_accounts",
        {:bank_account_updated, bank_account.id}
      )

      assert has_element?(view, "#bank-account-last-import", "Sep 23, 2026")
    end

    test "shows the latest transaction date before an import fully succeeds", %{
      conn: conn,
      bank_account: bank_account,
      tenant: tenant
    } do
      Banking.update_bank_account!(bank_account, %{last_import_at: nil},
        tenant: tenant.id,
        authorize?: false
      )

      {:ok, view, _html} = live(conn, ~p"/banking/#{bank_account.id}/edit")

      refute has_element?(view, "#bank-account-last-import")
      assert has_element?(view, "#bank-account-last-transaction", "2026-09-22")
    end

    test "shows a failed sync notification when the error could not be persisted", %{
      conn: conn,
      bank_account: bank_account
    } do
      {:ok, view, _html} = live(conn, ~p"/banking/#{bank_account.id}/edit")
      error = "Bank sync failed. Please try syncing again."

      send(view.pid, {:bank_account_sync_failed, bank_account.id, error})
      assert has_element?(view, "#bank-account-sync-error", error)
      assert has_element?(view, "#bank-account-last-import", "Sep 23, 2026")

      send(view.pid, {:bank_account_updated, bank_account.id})
      refute has_element?(view, "#bank-account-sync-error")
    end

    test "shows and clears sync errors as account status changes", %{
      conn: conn,
      bank_account: bank_account,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/banking/#{bank_account.id}/edit")
      refute has_element?(view, "#bank-account-sync-error")

      updated =
        Banking.update_bank_account!(
          bank_account,
          %{last_refresh_error: "Some transactions could not be imported"},
          tenant: tenant.id,
          authorize?: false
        )

      Phoenix.PubSub.broadcast(
        Backfill.PubSub,
        "tenant:#{tenant.id}:bank_accounts",
        {:bank_account_updated, bank_account.id}
      )

      assert has_element?(
               view,
               "#bank-account-sync-error[role=alert]",
               "Some transactions could not be imported"
             )

      Banking.update_bank_account!(updated, %{last_refresh_error: nil},
        tenant: tenant.id,
        authorize?: false
      )

      Phoenix.PubSub.broadcast(
        Backfill.PubSub,
        "tenant:#{tenant.id}:bank_accounts",
        {:bank_account_updated, bank_account.id}
      )

      refute has_element?(view, "#bank-account-sync-error")
    end
  end

  describe "delete or unlink a connected bank account" do
    setup %{tenant: tenant} do
      # Create a bank account with FC metadata
      {:ok, bank_account} =
        Ash.create(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "stripe_financial_connections",
            source_id: "fca_test_#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "Test Account",
            mask: "1234",
            account_type: "checking",
            currency: "USD",
            metadata: %{"fc_account_id" => "fca_test_delete"}
          },
          tenant: tenant.id
        )

      %{bank_account: bank_account}
    end

    setup do
      test_pid = self()

      stripe_plug = fn conn ->
        send(test_pid, {:stripe_request, conn.method, conn.request_path})
        Plug.Conn.send_resp(conn, 200, "{}")
      end

      for {key, value} <- [
            stripe_api_key: "sk_test_fake_key",
            stripe_req_options: [plug: stripe_plug, retry: false]
          ] do
        previous = Application.fetch_env(:backfill_core, key)

        on_exit(fn ->
          case previous do
            {:ok, value} -> Application.put_env(:backfill_core, key, value)
            :error -> Application.delete_env(:backfill_core, key)
          end
        end)

        Application.put_env(:backfill_core, key, value)
      end

      :ok
    end

    test "banking read permission cannot remove or disconnect an account", %{
      tenant: tenant,
      bank_account: account
    } do
      actor = Backfill.Actor.for_api_client(tenant, scopes: ["banking:read"])
      opts = [tenant: tenant.id, actor: actor]

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          actor: actor,
          tenant: tenant,
          bank_account: account
        }
      }

      for event <- ["delete", "unlink"] do
        assert {:noreply, result} =
                 BackfillWeb.BankAccountFormLive.handle_event(event, %{}, socket)

        assert Phoenix.Flash.get(result.assigns.flash, :error) =~ "Failed to #{event}"
        assert result.redirected == nil
        persisted = Banking.get_bank_account!(account.id, opts)
        assert persisted.status == :active
        assert persisted.source_id == account.source_id
        assert persisted.metadata == %{"fc_account_id" => "fca_test_delete"}
        refute_received {:stripe_request, _method, _path}
      end
    end

    test "deletes bank account and redirects to banking page", %{
      conn: conn,
      bank_account: bank_account,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/banking/#{bank_account.id}/edit")

      # Click delete button - should delete immediately and redirect
      view
      |> element("button", "Delete")
      |> render_click()

      # Should redirect to banking page
      flash = assert_redirect(view, ~p"/banking")
      assert flash["success"] == "Bank account deleted"

      assert_received {:stripe_request, "POST",
                       "/v1/financial_connections/accounts/fca_test_delete/disconnect"}

      # Verify account is deleted
      {:ok, accounts} = Backfill.Domains.Banking.list_bank_accounts(tenant: tenant.id)
      refute Enum.any?(accounts, &(&1.id == bank_account.id))
    end

    test "shows delete button on edit page", %{conn: conn, bank_account: bank_account} do
      {:ok, _view, html} = live(conn, ~p"/banking/#{bank_account.id}/edit")

      assert html =~ "Delete"
    end
  end

  describe "delete bank account without FC metadata" do
    setup %{tenant: tenant} do
      # Create a bank account without FC metadata (e.g., CSV import)
      {:ok, bank_account} =
        Ash.create(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "csv",
            source_id: "csv_test_#{System.unique_integer([:positive])}",
            institution_name: "CSV Bank",
            name: "CSV Account",
            mask: "5678",
            account_type: "checking",
            currency: "USD",
            metadata: %{}
          },
          tenant: tenant.id
        )

      %{bank_account: bank_account}
    end

    test "deletes account without FC metadata (skips Stripe disconnect)", %{
      conn: conn,
      bank_account: bank_account,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/banking/#{bank_account.id}/edit")

      # Delete should work even without FC account ID
      view
      |> element("button", "Delete")
      |> render_click()

      flash = assert_redirect(view, ~p"/banking")
      assert flash["success"] == "Bank account deleted"

      # Verify account is deleted
      {:ok, accounts} = Backfill.Domains.Banking.list_bank_accounts(tenant: tenant.id)
      refute Enum.any?(accounts, &(&1.id == bank_account.id))
    end
  end

  describe "Stripe FC metadata handling" do
    setup %{tenant: tenant} do
      {:ok, bank_account_with_fc} =
        Ash.create(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "stripe_financial_connections",
            source_id: "fca_meta_#{System.unique_integer([:positive])}",
            institution_name: "FC Bank",
            name: "FC Account",
            mask: "9012",
            account_type: "checking",
            currency: "USD",
            metadata: %{"fc_account_id" => "fca_to_disconnect"}
          },
          tenant: tenant.id
        )

      {:ok, bank_account_no_fc} =
        Ash.create(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "manual_#{System.unique_integer([:positive])}",
            institution_name: "Manual Bank",
            name: "Manual Account",
            account_type: "checking",
            currency: "USD",
            metadata: %{"some_other_key" => "value"}
          },
          tenant: tenant.id
        )

      %{bank_account_with_fc: bank_account_with_fc, bank_account_no_fc: bank_account_no_fc}
    end

    test "extracts FC account ID from metadata", %{bank_account_with_fc: bank_account} do
      fc_account_id = get_in(bank_account.metadata || %{}, ["fc_account_id"])
      assert fc_account_id == "fca_to_disconnect"
    end

    test "handles missing FC account ID gracefully", %{bank_account_no_fc: bank_account} do
      fc_account_id = get_in(bank_account.metadata || %{}, ["fc_account_id"])
      assert fc_account_id == nil
    end

    test "handles nil metadata gracefully", %{tenant: tenant} do
      # Create account with nil metadata (edge case)
      {:ok, account_nil_meta} =
        Ash.create(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "nil_meta_#{System.unique_integer([:positive])}",
            institution_name: "Nil Meta Bank",
            name: "Nil Meta Account",
            account_type: "checking",
            currency: "USD"
            # No metadata field - defaults to %{}
          },
          tenant: tenant.id
        )

      fc_account_id = get_in(account_nil_meta.metadata || %{}, ["fc_account_id"])
      assert fc_account_id == nil
    end
  end
end

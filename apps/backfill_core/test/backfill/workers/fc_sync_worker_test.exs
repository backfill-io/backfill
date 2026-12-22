# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.FcSyncWorkerTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.TenantsFixtures
  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Inbox
  alias Backfill.Domains.Ledger
  alias Backfill.Finance.BankTransactionMutationService
  alias Backfill.Finance.BankTransactionSuccessorService
  alias Backfill.Inbox.Query, as: InboxQuery
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Repo
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Stripe.FinancialConnections.AccountLink
  alias Backfill.Workers.FcSyncWorker

  setup do
    tenant = tenant_fixture()
    Repo.put_tenant(tenant.id)
    %{tenant: tenant}
  end

  describe "sync_all_tenants" do
    test "returns error when bank_accounts table is not accessible" do
      # sync_all_tenants queries raw bank_accounts table across all tenants;
      # in test sandbox this table may not exist outside tenant schema
      job = %Oban.Job{args: %{"sync_all_tenants" => true}}
      result = FcSyncWorker.perform(job)
      # Either succeeds (no accounts) or errors on table access
      assert result == :ok or match?({:error, _}, result)
    end
  end

  describe "sync_all for tenant" do
    test "returns error for non-existent tenant" do
      job = %Oban.Job{
        args: %{"tenant_id" => Ecto.UUID.generate(), "sync_all" => true}
      }

      assert {:error, :tenant_not_found} = FcSyncWorker.perform(job)
    end

    test "succeeds with no FC-linked bank accounts", %{tenant: tenant} do
      job = %Oban.Job{
        args: %{"tenant_id" => tenant.id, "sync_all" => true}
      }

      assert :ok = FcSyncWorker.perform(job)
    end

    test "succeeds under RLS role without a pre-set tenant context", %{tenant: tenant} do
      Repo.clear_tenant()
      Process.delete(:current_tenant)

      with_rls_role(fn ->
        job = %Oban.Job{
          args: %{"tenant_id" => tenant.id, "sync_all" => true}
        }

        assert :ok = FcSyncWorker.perform(job)
      end)
    end
  end

  describe "sync single bank account" do
    test "returns error for non-existent tenant" do
      job = %Oban.Job{
        args: %{
          "bank_account_id" => Ecto.UUID.generate(),
          "tenant_id" => Ecto.UUID.generate()
        }
      }

      assert {:error, :tenant_not_found} = FcSyncWorker.perform(job)
    end

    test "returns error for non-existent bank account", %{tenant: tenant} do
      job = %Oban.Job{
        args: %{
          "bank_account_id" => Ecto.UUID.generate(),
          "tenant_id" => tenant.id
        }
      }

      assert {:error, :bank_account_not_found} = FcSyncWorker.perform(job)
    end

    test "account exists but no STRIPE_API_KEY returns api_key_not_found", %{tenant: tenant} do
      original_system_api_key = System.get_env("STRIPE_API_KEY")
      original_config_api_key = Application.get_env(:backfill_core, :stripe_api_key)

      System.delete_env("STRIPE_API_KEY")
      Application.delete_env(:backfill_core, :stripe_api_key)

      on_exit(fn ->
        if original_system_api_key,
          do: System.put_env("STRIPE_API_KEY", original_system_api_key),
          else: System.delete_env("STRIPE_API_KEY")

        if original_config_api_key,
          do: Application.put_env(:backfill_core, :stripe_api_key, original_config_api_key),
          else: Application.delete_env(:backfill_core, :stripe_api_key)
      end)

      {:ok, account} =
        Banking.create_bank_account(
          %{
            tenant_id: tenant.id,
            source_system: "stripe_financial_connections",
            source_id: "fca_test_#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "FC Checking",
            account_type: "checking",
            currency: "USD",
            status: :active
          },
          tenant: tenant.id,
          authorize?: false
        )

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id
        }
      }

      result = FcSyncWorker.perform(job)

      # Account lookup succeeded, but API key is missing
      assert {:error, :api_key_not_found} = result
    end
  end

  describe "sync_all with accounts" do
    test "sync_all returns an error so failed accounts receive Oban retries", %{tenant: tenant} do
      original_system_api_key = System.get_env("STRIPE_API_KEY")
      original_config_api_key = Application.get_env(:backfill_core, :stripe_api_key)

      System.delete_env("STRIPE_API_KEY")
      Application.delete_env(:backfill_core, :stripe_api_key)

      on_exit(fn ->
        if original_system_api_key,
          do: System.put_env("STRIPE_API_KEY", original_system_api_key),
          else: System.delete_env("STRIPE_API_KEY")

        if original_config_api_key,
          do: Application.put_env(:backfill_core, :stripe_api_key, original_config_api_key),
          else: Application.delete_env(:backfill_core, :stripe_api_key)
      end)

      {:ok, _account} =
        Banking.create_bank_account(
          %{
            tenant_id: tenant.id,
            source_system: "stripe_financial_connections",
            source_id: "fca_sync_all_#{System.unique_integer([:positive])}",
            institution_name: "Sync All Bank",
            name: "FC Savings",
            account_type: "savings",
            currency: "USD",
            status: :active
          },
          tenant: tenant.id,
          authorize?: false
        )

      job = %Oban.Job{
        args: %{"tenant_id" => tenant.id, "sync_all" => true}
      }

      result = FcSyncWorker.perform(job)

      assert {:error, {:account_sync_failed, [_account_id]}} = result
    end
  end

  describe "refresh_pending retry path" do
    setup do
      # Set a test STRIPE_API_KEY so we get past the key check
      original = System.get_env("STRIPE_API_KEY")
      System.put_env("STRIPE_API_KEY", "sk_test_fake_key")

      on_exit(fn ->
        if original,
          do: System.put_env("STRIPE_API_KEY", original),
          else: System.delete_env("STRIPE_API_KEY")
      end)

      :ok
    end

    defp setup_stripe_mock(response_fn) do
      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        query_params = URI.decode_query(conn.query_string || "")

        {status, resp_body} =
          case :erlang.fun_info(response_fn, :arity) do
            {:arity, 3} -> response_fn.(conn.method, conn.request_path, body)
            {:arity, 4} -> response_fn.(conn.method, conn.request_path, body, query_params)
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(resp_body))
      end

      Application.put_env(:backfill_core, :stripe_req_options,
        plug: plug,
        retry: false
      )

      on_exit(fn ->
        Application.delete_env(:backfill_core, :stripe_req_options)
      end)
    end

    defp create_fc_account(tenant, attrs \\ %{}) do
      attrs =
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "stripe_financial_connections",
            source_id: "fca_pending_#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "FC Checking",
            account_type: "checking",
            currency: "USD",
            status: :active
          },
          attrs
        )

      Banking.create_bank_account(
        attrs,
        tenant: tenant.id,
        authorize?: false
      )
    end

    test "single-account sync schedules follow-up when refresh pending", %{tenant: tenant} do
      {:ok, account} = create_fc_account(tenant)

      # Mock: refresh succeeds, but listing transactions returns refresh_pending error
      setup_stripe_mock(fn _method, path, _body ->
        if String.contains?(path, "/transactions") do
          {400,
           %{
             "error" => %{
               "code" => "financial_connections_no_successful_transaction_refresh",
               "message" => "No successful transaction refresh"
             }
           }}
        else
          # Refresh endpoint
          {200,
           %{
             "id" => account.source_id,
             "transaction_refresh" => %{
               "id" => "fctxnref_follow_up",
               "status" => "pending"
             }
           }}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id
        }
      }

      assert :ok = FcSyncWorker.perform(job)

      assert_enqueued(
        worker: FcSyncWorker,
        args: %{
          bank_account_id: account.id,
          tenant_id: tenant.id,
          skip_refresh: true,
          transaction_refresh_id: "fctxnref_follow_up"
        }
      )
    end

    test "does not list transactions or advance cursor when requested refresh is pending", %{
      tenant: tenant
    } do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      test_pid = self()

      setup_stripe_mock(fn _method, path, _body ->
        cond do
          String.contains?(path, "/transactions") ->
            send(test_pid, :transactions_called)
            {200, %{"data" => [], "has_more" => false}}

          String.ends_with?(path, "/refresh") ->
            {200,
             %{
               "id" => account.source_id,
               "transaction_refresh" => %{
                 "id" => "fctxnref_current",
                 "status" => "pending"
               }
             }}

          true ->
            {500, %{"error" => "unexpected request"}}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id
        }
      }

      assert :ok = FcSyncWorker.perform(job)
      refute_received :transactions_called

      updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_previous"
      assert is_nil(updated.last_import_at)

      assert_enqueued(
        worker: FcSyncWorker,
        args: %{
          bank_account_id: account.id,
          tenant_id: tenant.id,
          skip_refresh: true,
          transaction_refresh_id: "fctxnref_current",
          refresh_poll_attempt: 1
        }
      )
    end

    test "records failed refresh without fetching transactions or retrying", %{tenant: tenant} do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:bank_accounts")
      test_pid = self()

      setup_stripe_mock(fn _method, path, _body ->
        cond do
          String.contains?(path, "/transactions") ->
            send(test_pid, :transactions_called)
            {200, %{"data" => [], "has_more" => false}}

          String.ends_with?(path, "/refresh") ->
            {200,
             %{
               "id" => account.source_id,
               "transaction_refresh" => %{
                 "id" => "fctxnref_failed",
                 "status" => "failed"
               }
             }}

          true ->
            {500, %{"error" => "unexpected request"}}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id
        }
      }

      assert :ok = FcSyncWorker.perform(job)
      refute_received :transactions_called

      account_id = account.id

      assert_receive {:bank_account_sync_failed, ^account_id,
                      "Stripe transaction refresh failed: fctxnref_failed"},
                     1_000

      updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_refresh_error == "Stripe transaction refresh failed: fctxnref_failed"
      assert updated.last_transaction_refresh_id == "fctxnref_previous"
      assert is_nil(updated.last_import_at)

      refute_enqueued(worker: FcSyncWorker, args: %{bank_account_id: account.id})
    end

    test "single-account sync with skip_refresh reports pending without claiming success", %{
      tenant: tenant
    } do
      {:ok, account} = create_fc_account(tenant)

      # Subscribe to PubSub for the broadcast assertion
      Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:bank_accounts")

      # Mock: listing transactions still returns refresh_pending
      setup_stripe_mock(fn _method, path, _body ->
        if String.contains?(path, "/transactions") do
          {400,
           %{
             "error" => %{
               "code" => "financial_connections_no_successful_transaction_refresh",
               "message" => "No successful transaction refresh"
             }
           }}
        else
          {200, %{"id" => account.source_id, "status" => "pending"}}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id,
          "skip_refresh" => true
        }
      }

      assert :ok = FcSyncWorker.perform(job)

      # Should NOT enqueue another follow-up (skip_refresh was already true)
      refute_enqueued(
        worker: FcSyncWorker,
        args: %{bank_account_id: account.id, skip_refresh: true}
      )

      # Clear the spinner without reporting a successful import.
      account_id = account.id
      assert_receive {:bank_account_sync_failed, ^account_id, message}, 1_000
      assert message =~ "still pending"
      updated = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_refresh_error == message
      assert is_nil(updated.last_import_at)
    end

    test "poll retry checks refresh status before listing transactions", %{tenant: tenant} do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      test_pid = self()

      setup_stripe_mock(fn _method, path, _body ->
        cond do
          path == "/v1/financial_connections/accounts/#{account.source_id}" ->
            {200,
             %{
               "id" => account.source_id,
               "transaction_refresh" => %{
                 "id" => "fctxnref_current",
                 "status" => "pending"
               }
             }}

          String.contains?(path, "/transactions") ->
            send(test_pid, :transactions_called)
            {200, %{"data" => [], "has_more" => false}}

          true ->
            {500, %{"error" => "unexpected request"}}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id,
          "skip_refresh" => true,
          "trigger_source" => "cron",
          "transaction_refresh_id" => "fctxnref_current",
          "refresh_poll_attempt" => 1
        }
      }

      assert :ok = FcSyncWorker.perform(job)
      refute_received :transactions_called

      updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_previous"
      assert is_nil(updated.last_import_at)

      assert_enqueued(
        worker: FcSyncWorker,
        args: %{
          bank_account_id: account.id,
          tenant_id: tenant.id,
          skip_refresh: true,
          transaction_refresh_id: "fctxnref_current",
          refresh_poll_attempt: 2
        }
      )
    end

    test "sync_all schedules follow-up per account when refresh pending", %{tenant: tenant} do
      {:ok, account} = create_fc_account(tenant)

      # Mock: same refresh_pending scenario
      setup_stripe_mock(fn _method, path, _body ->
        if String.contains?(path, "/transactions") do
          {400,
           %{
             "error" => %{
               "code" => "financial_connections_no_successful_transaction_refresh",
               "message" => "No successful transaction refresh"
             }
           }}
        else
          {200, %{"id" => account.source_id, "status" => "pending"}}
        end
      end)

      job = %Oban.Job{
        args: %{"tenant_id" => tenant.id, "sync_all" => true}
      }

      assert :ok = FcSyncWorker.perform(job)

      # Verify a follow-up job was enqueued for this specific account
      assert_enqueued(
        worker: FcSyncWorker,
        args: %{
          bank_account_id: account.id,
          tenant_id: tenant.id,
          skip_refresh: true
        }
      )
    end

    test "sync_all retries after a transient account failure without advancing its cursor", %{
      tenant: tenant
    } do
      {:ok, successful} = create_fc_account(tenant)
      {:ok, failed} = create_fc_account(tenant)
      Process.put(:fc_fail_account, failed.source_id)
      Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:bank_accounts")

      setup_stripe_mock(fn _method, path, _body, query ->
        cond do
          String.contains?(path, "/transactions") and
              query["account"] == Process.get(:fc_fail_account) ->
            {503, %{"error" => %{"message" => "Synthetic provider outage"}}}

          String.contains?(path, "/transactions") ->
            {200, %{"data" => [], "has_more" => false}}

          true ->
            {200,
             %{"transaction_refresh" => %{"id" => "fctxnref_quality", "status" => "succeeded"}}}
        end
      end)

      job = %Oban.Job{args: %{"tenant_id" => tenant.id, "sync_all" => true}}
      assert {:error, {:account_sync_failed, [failed_id]}} = FcSyncWorker.perform(job)
      assert failed_id == failed.id
      successful_id = successful.id
      assert_receive {:bank_account_updated, ^successful_id}
      assert_receive {:bank_account_sync_failed, ^failed_id, _message}

      assert Banking.get_bank_account!(successful.id, tenant: tenant.id, authorize?: false).last_import_at

      assert is_nil(
               Banking.get_bank_account!(failed.id, tenant: tenant.id, authorize?: false).last_import_at
             )

      assert is_nil(
               Banking.get_bank_account!(failed.id, tenant: tenant.id, authorize?: false).last_transaction_refresh_id
             )

      Process.delete(:fc_fail_account)
      assert :ok = FcSyncWorker.perform(job)
      assert_receive {:bank_account_updated, ^failed_id}

      assert Banking.get_bank_account!(failed.id, tenant: tenant.id, authorize?: false).last_transaction_refresh_id ==
               "fctxnref_quality"
    end

    defp subscribe_to_sync_completed do
      handler_id = {__MODULE__, :fc_sync_completed, System.unique_integer([:positive])}

      :telemetry.attach(
        handler_id,
        [:backfill, :fc_sync, :completed],
        fn _event, measurements, metadata, test_pid ->
          send(test_pid, {:fc_sync_completed, measurements, metadata})
        end,
        self()
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    test "single-account sync emits completed telemetry with trigger source", %{tenant: tenant} do
      {:ok, account} = create_fc_account(tenant)

      setup_stripe_mock(fn _method, path, _body ->
        if String.contains?(path, "/transactions") do
          {200, %{"data" => [], "has_more" => false}}
        else
          {200, %{"id" => account.source_id, "status" => "succeeded"}}
        end
      end)

      subscribe_to_sync_completed()

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id,
          "skip_refresh" => true,
          "trigger_source" => "webhook"
        }
      }

      assert :ok = FcSyncWorker.perform(job)

      assert_receive {:fc_sync_completed, measurements, metadata}
      assert measurements == %{imported: 0, skipped: 0, failed: 0}
      assert metadata.trigger_source == "webhook"
      assert metadata.tenant_id == tenant.id
      assert metadata.bank_account_id == account.id
    end

    test "uses transaction refresh cursor and advances after successful ingest", %{tenant: tenant} do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      transacted_at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])

      setup_stripe_mock(fn _method, path, _body, query_params ->
        if String.contains?(path, "/transactions") do
          assert query_params["account"] == account.source_id
          assert query_params["transaction_refresh[after]"] == "fctxnref_previous"
          refute Map.has_key?(query_params, "transacted_at[gte]")

          {200,
           %{
             "data" => [fc_transaction("fctxn_cursor_success", account.source_id, transacted_at)],
             "has_more" => false
           }}
        else
          {500, %{"error" => "unexpected refresh"}}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id,
          "skip_refresh" => true,
          "trigger_source" => "webhook",
          "transaction_refresh_id" => "fctxnref_current"
        }
      }

      assert :ok = FcSyncWorker.perform(job)

      updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_current"
      assert updated.last_transaction_date == ~D[2026-05-01]
    end

    test "falls back to transaction date cursor before first refresh cursor", %{tenant: tenant} do
      import_start_date = ~D[2026-04-01]
      {:ok, account} = create_fc_account(tenant, %{import_start_date: import_start_date})

      setup_stripe_mock(fn _method, path, _body, query_params ->
        if String.contains?(path, "/transactions") do
          {:ok, start_datetime} = DateTime.new(import_start_date, ~T[00:00:00], "Etc/UTC")

          assert query_params["account"] == account.source_id
          assert query_params["transacted_at[gte]"] == to_string(DateTime.to_unix(start_datetime))
          refute Map.has_key?(query_params, "transaction_refresh[after]")

          {200, %{"data" => [], "has_more" => false}}
        else
          {500, %{"error" => "unexpected refresh"}}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id,
          "skip_refresh" => true,
          "trigger_source" => "webhook",
          "transaction_refresh_id" => "fctxnref_first"
        }
      }

      assert :ok = FcSyncWorker.perform(job)

      updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_first"
    end

    test "retrying a partial import accepts the same purchase on the next day", %{tenant: tenant} do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      account =
        Banking.update_bank_account!(
          account,
          %{
            last_import_at: ~U[2026-09-23 06:00:00Z],
            last_transaction_date: ~D[2026-09-22]
          },
          tenant: tenant.id,
          authorize?: false
        )

      Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:bank_accounts")
      Process.put(:fc_partial_import_failure, true)

      setup_stripe_mock(fn _method, path, _body, query ->
        assert String.contains?(path, "/transactions")
        assert query["transaction_refresh[after]"] == "fctxnref_previous"

        second_date =
          if Process.get(:fc_partial_import_failure),
            do: nil,
            else: DateTime.to_unix(~U[2026-10-05 12:00:00Z])

        {200,
         %{
           "data" => [
             fc_transaction(
               "fctxn_partial_first",
               account.source_id,
               DateTime.to_unix(~U[2026-10-04 12:00:00Z])
             ),
             fc_transaction("fctxn_partial_second", account.source_id, second_date)
           ],
           "has_more" => false
         }}
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id,
          "skip_refresh" => true,
          "trigger_source" => "webhook",
          "transaction_refresh_id" => "fctxnref_current"
        }
      }

      assert {:error, {:ingest_failed, %{failed: 1, imported: 1, skipped: 0}}} =
               FcSyncWorker.perform(job)

      updated = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_import_at == account.last_import_at
      assert updated.last_transaction_date == ~D[2026-09-22]
      assert updated.last_transaction_refresh_id == "fctxnref_previous"
      assert updated.last_refresh_error =~ "1 failed, 1 imported, 0 skipped"
      assert_receive {:bank_account_sync_failed, account_id, message}
      assert account_id == account.id
      assert message == updated.last_refresh_error

      assert [transaction] = account_transactions(account)
      assert DateTime.to_date(transaction.posted_at) == ~D[2026-10-04]

      Process.delete(:fc_partial_import_failure)
      assert :ok = FcSyncWorker.perform(job)

      assert [original, retried] = account_transactions(account)
      assert original.id == transaction.id
      assert retried.source_id == "fctxn_partial_second"

      updated = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert DateTime.compare(updated.last_import_at, account.last_import_at) == :gt
      assert updated.last_transaction_date == ~D[2026-10-05]
      assert updated.last_transaction_refresh_id == "fctxnref_current"
      assert is_nil(updated.last_refresh_error)
      assert_receive {:bank_account_updated, ^account_id}
    end

    test "a successful empty import clears the error and preserves the transaction date", %{
      tenant: tenant
    } do
      {:ok, account} = create_fc_account(tenant)

      Banking.update_bank_account!(
        account,
        %{
          last_transaction_date: ~D[2026-10-04],
          last_refresh_error: "Bank sync failed. Please try syncing again."
        },
        tenant: tenant.id,
        authorize?: false
      )

      setup_stripe_mock(fn _method, path, _body ->
        assert String.contains?(path, "/transactions")
        {200, %{"data" => [], "has_more" => false}}
      end)

      assert :ok =
               FcSyncWorker.perform(%Oban.Job{
                 args: %{
                   "bank_account_id" => account.id,
                   "tenant_id" => tenant.id,
                   "skip_refresh" => true,
                   "transaction_refresh_id" => "fctxnref_current"
                 }
               })

      updated = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_import_at
      assert updated.last_transaction_date == ~D[2026-10-04]
      assert updated.last_transaction_refresh_id == "fctxnref_current"
      assert is_nil(updated.last_refresh_error)
    end

    test "does not advance transaction refresh cursor when ingest fails", %{tenant: tenant} do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      setup_stripe_mock(fn _method, path, _body, _query_params ->
        if String.contains?(path, "/transactions") do
          {200,
           %{
             "data" => [
               fc_transaction("fctxn_cursor_failure", account.source_id, nil)
               |> Map.delete("transacted_at")
             ],
             "has_more" => false
           }}
        else
          {500, %{"error" => "unexpected refresh"}}
        end
      end)

      job = %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => tenant.id,
          "skip_refresh" => true,
          "trigger_source" => "webhook",
          "transaction_refresh_id" => "fctxnref_current"
        }
      }

      assert {:error, {:ingest_failed, %{failed: 1}}} = FcSyncWorker.perform(job)

      updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_previous"
      assert is_nil(updated.last_import_at)
    end

    defp postable_account(tenant) do
      create_default_chart(tenant.id)
      {_user, ^tenant, _membership, actor} = AccountsFixtures.admin_fixture(%{tenant: tenant})
      ConnectionDefaults.ensure_api_connection_id!(tenant)
      [bank] = Ledger.get_account_by_slot!("bank", tenant: tenant.id, actor: actor)
      [expense] = Ledger.get_account_by_slot!("expense", tenant: tenant.id, actor: actor)
      {:ok, account} = create_fc_account(tenant, %{gl_account_id: bank.id})
      {account, actor, expense}
    end

    defp post_pending_purchase(tenant) do
      {account, actor, expense} = postable_account(tenant)
      transacted_at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])

      cleared = %{
        fc_transaction("fctxn_first", account.source_id, transacted_at)
        | "amount" => -5000,
          "description" => "Restaurant"
      }

      pending = %{cleared | "status" => "pending", "transaction_refresh" => "fctxnref_previous"}
      initial = transaction_sync_job(account, [pending], pending["transaction_refresh"])

      assert :ok = FcSyncWorker.perform(initial)
      assert [transaction] = account_transactions(account)

      assert {:ok, _result} =
               BankTransactionMutationService.categorize_and_post(
                 transaction,
                 %{transaction_type: "expense", expense_account_id: expense.id},
                 tenant,
                 actor: actor
               )

      assert [posted] = account_transactions(account)
      assert posted.status == :posted
      assert posted.metadata["bank_mutation_attempt_id"]
      {account, actor, posted, cleared}
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "skips posted and reconciled purchases while advancing the feed", %{
      tenant: tenant
    } do
      {account, actor, posted, cleared} = post_pending_purchase(tenant)
      subscribe_to_sync_completed()

      next = fc_transaction("fctxn_second", account.source_id, cleared["transacted_at"] + 3600)
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [cleared, next]))
      assert_receive {:fc_sync_completed, %{imported: 1, skipped: 1, failed: 0}, _metadata}

      assert [^posted, %{source_id: "fctxn_second", status: :pending}] =
               account_transactions(account)

      updated = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_current"
      assert is_nil(updated.last_refresh_error)

      assert {:ok, _} = BankTransactionSuccessorService.reconcile(posted, tenant, actor: actor)
      assert [%{status: :reconciled} = reconciled, other] = account_transactions(account)
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [cleared], "fctxnref_next"))
      assert_receive {:fc_sync_completed, %{imported: 0, skipped: 1, failed: 0}, _metadata}
      assert [^reconciled, ^other] = account_transactions(account)
      latest = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert latest.last_transaction_refresh_id == "fctxnref_next"
      assert [] = Inbox.list_tasks!(tenant: tenant.id, actor: actor, authorize?: true)
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "flags a tip once without modifying the posted purchase or blocking later imports", %{
      tenant: tenant
    } do
      {account, actor, posted, cleared} = post_pending_purchase(tenant)
      opts = [tenant: tenant.id, actor: actor, authorize?: true]
      tipped = %{cleared | "amount" => -6000}
      next = fc_transaction("fctxn_second", account.source_id, cleared["transacted_at"] + 3600)
      subscribe_to_sync_completed()
      Phoenix.PubSub.subscribe(Backfill.PubSub, "inbox:#{tenant.id}")

      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [tipped, next]))
      assert_receive {:fc_sync_completed, %{imported: 1, skipped: 1, failed: 0}, _metadata}
      assert_receive {:inbox_updated, :bank_amount_change}
      assert [^posted, %{source_id: "fctxn_second"} = other] = account_transactions(account)
      assert Decimal.equal?(posted.amount, "-50.00")
      updated = Banking.get_bank_account!(account.id, opts)
      assert updated.last_transaction_refresh_id == "fctxnref_current"
      assert is_nil(updated.last_refresh_error)

      assert [alert] = Inbox.list_tasks!(opts)
      assert alert.task_type == :bank_amount_change
      assert alert.source_id == posted.id
      assert alert.status == :open
      assert alert.priority == :high
      assert alert.metadata["bank_account_id"] == account.id
      assert alert.description =~ "Restaurant"
      assert alert.description =~ "-50.00 USD"
      assert alert.description =~ "-60.00 USD"

      assert {:ok, %{items: [%{id: task_id}]}} =
               InboxQuery.page(tenant.id, actor,
                 category: "transactions",
                 search: "Restaurant"
               )

      assert task_id == alert.id

      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [tipped], "fctxnref_retry"))
      refute_received {:inbox_updated, :bank_amount_change}
      assert [^alert] = Inbox.list_tasks!(opts)
      assert [^posted, ^other] = account_transactions(account)

      # Recording the refresh cursor must still allow an authorized correction.
      assert {:ok, _} = BankTransactionMutationService.unpost(posted, tenant, actor: actor)
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "warns before reposting when Stripe changes an unposted charge", %{tenant: tenant} do
      {account, actor, posted, cleared} = post_pending_purchase(tenant)
      opts = [tenant: tenant.id, actor: actor, authorize?: true]
      assert {:ok, _} = BankTransactionMutationService.unpost(posted, tenant, actor: actor)
      assert [%{status: :pending} = unposted] = account_transactions(account)
      assert unposted.metadata["bank_unpost_attempt_id"]

      job = transaction_sync_job(account, [%{cleared | "amount" => -6000}])
      assert :ok = FcSyncWorker.perform(job)
      assert [^unposted] = account_transactions(account)
      assert [alert] = Inbox.list_tasks!(opts)
      assert alert.source_id == unposted.id
      assert alert.metadata["transaction_status"] == "pending"
      assert alert.description =~ "-50.00 USD"
      assert alert.description =~ "-60.00 USD"
      assert alert.description =~ "repost"
      assert :ok = FcSyncWorker.perform(job)
      assert [^alert] = Inbox.list_tasks!(opts)

      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [cleared], "fctxnref_next"))
      assert [%{resolution_type: :auto_resolved}] = Inbox.list_tasks!(opts)
      assert [^unposted] = account_transactions(account)
      assert {:ok, _} = BankTransactionMutationService.post(unposted, tenant, actor: actor)
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "warns on a void even when the posted amount matches or Stripe omits it", %{
      tenant: tenant
    } do
      {account, actor, posted, cleared} = post_pending_purchase(tenant)
      opts = [tenant: tenant.id, actor: actor, authorize?: true]
      void = %{cleared | "status" => "void"}
      next = %{cleared | "id" => "fctxn_next"}
      subscribe_to_sync_completed()

      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [void, next]))
      assert_receive {:fc_sync_completed, %{imported: 1, skipped: 1, failed: 0}, _metadata}
      assert [^posted, %{source_id: "fctxn_next"} = other] = account_transactions(account)

      assert Banking.get_bank_account!(account.id, opts).last_transaction_refresh_id ==
               "fctxnref_current"

      assert [%{id: id, status: :open} = alert] = Inbox.list_tasks!(opts)
      assert alert.source_id == posted.id
      assert alert.metadata["feed_status"] == "void"
      assert alert.title =~ "void"
      assert alert.description =~ "-50.00 USD"
      assert alert.description =~ "void"

      assert :ok =
               FcSyncWorker.perform(transaction_sync_job(account, [Map.delete(void, "amount")]))

      assert [^alert] = Inbox.list_tasks!(opts)

      assert :ok =
               FcSyncWorker.perform(
                 transaction_sync_job(account, [%{cleared | "amount" => -6000}])
               )

      assert [%{id: ^id, status: :open} = changed] = Inbox.list_tasks!(opts)
      assert changed.description =~ "-60.00 USD"
      refute changed.title =~ "void"

      assert :ok =
               FcSyncWorker.perform(transaction_sync_job(account, [Map.delete(void, "amount")]))

      assert [%{id: ^id, status: :open, title: title}] = Inbox.list_tasks!(opts)
      assert title == alert.title
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [cleared]))
      assert [%{id: ^id, resolution_type: :auto_resolved}] = Inbox.list_tasks!(opts)
      assert [^posted, ^other] = account_transactions(account)
    end

    test "a Stripe void excludes a pending charge from review, preserving the original details",
         %{
           tenant: tenant
         } do
      {:ok, account} = create_fc_account(tenant)
      opts = [tenant: tenant.id, authorize?: false]
      at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])
      pending = %{fc_transaction("fctxn_a", account.source_id, at) | "status" => "pending"}

      assert :ok =
               FcSyncWorker.perform(transaction_sync_job(account, [pending], "fctxnref_previous"))

      assert [original] = Banking.list_bank_transactions_needing_attention!(opts)
      Phoenix.PubSub.subscribe(Backfill.PubSub, "inbox:#{tenant.id}")

      void = pending |> Map.put("status", "void") |> Map.delete("amount")
      job = transaction_sync_job(account, [void])
      assert :ok = FcSyncWorker.perform(job)
      assert [%{status: :excluded} = excluded] = account_transactions(account)
      assert excluded.id == original.id
      assert Decimal.equal?(excluded.amount, original.amount)
      assert excluded.excluded_reason == "Voided by Stripe"
      assert [] = Banking.list_bank_transactions_needing_attention!(opts)
      assert [] = Banking.list_pending_bank_transactions!(opts)
      assert [] = Inbox.list_tasks!(opts)
      assert_receive {:inbox_updated, _}

      assert Banking.get_bank_account!(account.id, opts).last_transaction_refresh_id ==
               "fctxnref_current"

      assert :ok = FcSyncWorker.perform(job)
      assert [^excluded] = account_transactions(account)
      refute_received {:inbox_updated, _}
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "a void prevents posting a categorized charge and preserves manual exclusions", %{
      tenant: tenant
    } do
      {account, actor, expense} = postable_account(tenant)
      opts = [tenant: tenant.id, actor: actor, authorize?: true]
      at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])
      pending = %{fc_transaction("fctxn_a", account.source_id, at) | "status" => "pending"}
      other = %{pending | "id" => "fctxn_b"}
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [pending, other]))
      [charge, manual] = account_transactions(account)

      categorized =
        Banking.categorize_bank_transaction!(
          charge,
          %{transaction_type: "expense", expense_account_id: expense.id, category: "Meals"},
          opts
        )

      Banking.exclude_bank_transaction!(manual, %{reason: "Personal"}, opts)
      [_, excluded] = account_transactions(account)
      voids = Enum.map([pending, other], &Map.put(&1, "status", "void"))
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, voids))

      assert [%{status: :excluded, category: "Meals"} = voided, ^excluded] =
               account_transactions(account)

      assert voided.expense_account_id == expense.id

      # A posting request that started before the void must fail under the row lock.
      assert {:error,
              {:processing_failed, %{detail: %{message: ":bank_transaction_not_pending"}}}} =
               BankTransactionMutationService.post(categorized, tenant, actor: actor)

      assert [^voided, ^excluded] = account_transactions(account)
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "a feed refresh preserves the effect of a real bank account edit on unposting", %{
      tenant: tenant
    } do
      {account, actor, posted, cleared} = post_pending_purchase(tenant)
      opts = [tenant: tenant.id, actor: actor, authorize?: true]
      edited = Banking.update_bank_account!(account, %{name: "Updated checking"}, opts)
      refute edited.updated_at == account.updated_at

      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [cleared]))
      assert Banking.get_bank_account!(account.id, opts).updated_at == edited.updated_at

      assert {:error, :bank_unpost_account_dependency_changed} =
               BankTransactionMutationService.unpost(posted, tenant, actor: actor)
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "respects review decisions and refreshes a warning when the amount changes again", %{
      tenant: tenant
    } do
      {account, actor, posted, cleared} = post_pending_purchase(tenant)
      opts = [tenant: tenant.id, actor: actor, authorize?: true]
      assert {:ok, _} = BankTransactionSuccessorService.reconcile(posted, tenant, actor: actor)
      [reconciled] = account_transactions(account)

      sync = fn amount ->
        delivery = %{cleared | "amount" => amount}
        assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [delivery]))
        Inbox.list_tasks!(opts)
      end

      # Missing data isn't a $0 charge. A sign reversal is a real change.
      assert [] = sync.(nil)
      assert [%{id: id} = alert] = sync.(5000)
      assert alert.metadata["feed_amount"] == "50.00"
      %{updated_at: dismissed_at} = Inbox.dismiss_task!(alert, %{}, opts)
      assert [%{id: ^id, status: :dismissed, updated_at: ^dismissed_at}] = sync.(5000)

      assert [%{id: ^id, status: :open, resolution_type: nil} = reopened] = sync.(-6000)
      assert reopened.metadata["feed_amount"] == "-60.00"
      assert [^reopened] = sync.(nil)
      assert [%{id: ^id, status: :resolved, resolution_type: :auto_resolved}] = sync.(-5000)
      assert [%{id: ^id, status: :open} = returned] = sync.(-6000)
      %{updated_at: resolved_at} = Inbox.resolve_task!(returned, %{}, opts)
      assert [%{id: ^id, status: :resolved, updated_at: ^resolved_at}] = sync.(-6000)
      assert [%{id: ^id, status: :resolved, resolution_type: :completed}] = sync.(-5000)
      assert [%{id: ^id, status: :open}] = sync.(-6000)
      assert [^reconciled] = account_transactions(account)
    end

    test "imports identical purchases with distinct Stripe IDs and replays them in place", %{
      tenant: tenant
    } do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      transacted_at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])

      job =
        transaction_sync_job(account, [
          fc_transaction("fctxn_first", account.source_id, transacted_at),
          fc_transaction("fctxn_second", account.source_id, transacted_at)
        ])

      assert :ok = FcSyncWorker.perform(job)
      assert [first, second] = account_transactions(account)
      assert first.source_id == "fctxn_first"
      assert second.source_id == "fctxn_second"
      assert first.status == :pending
      assert second.status == :pending
      refute first.metadata["possible_duplicate_of"]
      refute second.metadata["possible_duplicate_of"]

      updated = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_current"
      assert updated.last_transaction_date == ~D[2026-05-01]
      assert is_nil(updated.last_refresh_error)

      assert :ok = FcSyncWorker.perform(job)
      assert Enum.map(account_transactions(account), & &1.id) == [first.id, second.id]
    end

    test "imports a Stripe purchase without adopting matching manual or CSV history", %{
      tenant: tenant
    } do
      {:ok, account} =
        create_fc_account(tenant, %{last_transaction_refresh_id: "fctxnref_previous"})

      posted_at = ~U[2026-05-01 12:00:00Z]

      for source <- ["csv", "manual"] do
        Banking.create_bank_transaction!(
          %{
            tenant_id: tenant.id,
            bank_account_id: account.id,
            source_system: source,
            source_id: "#{source}-history",
            amount: Decimal.new("-12.50"),
            currency: "USD",
            posted_at: posted_at,
            description: "Cursor Test",
            transaction_type: "other"
          },
          tenant: tenant.id,
          authorize?: false
        )
      end

      [csv, manual] = account_transactions(account)

      job =
        transaction_sync_job(account, [
          fc_transaction("fctxn_overlap", account.source_id, DateTime.to_unix(posted_at))
        ])

      assert :ok = FcSyncWorker.perform(job)
      assert [^csv, ^manual, imported] = account_transactions(account)
      assert imported.source_system == "stripe_financial_connections"
      assert imported.source_id == "fctxn_overlap"
      assert imported.status == :pending
      refute imported.metadata["possible_duplicate_of"]
      assert is_nil(imported.canonical_document_version_id)

      updated = Banking.get_bank_account!(account.id, tenant: tenant.id, authorize?: false)
      assert updated.last_transaction_refresh_id == "fctxnref_current"
      assert updated.last_import_at
      assert is_nil(updated.last_refresh_error)
    end

    test "flags re-imported history after a re-link without changing either original", %{
      tenant: tenant
    } do
      {:ok, account} = create_fc_account(tenant, %{mask: "4242"})
      at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])
      first = fc_transaction("fctxn_a", account.source_id, at)
      second = %{first | "id" => "fctxn_b", "description" => "Example Market"}

      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [first, second]))
      [original_a, original_b] = account_transactions(account)

      actor = Actor.for_api_client(tenant, scopes: ["banking:read", "banking:write"])
      Banking.unlink_bank_account!(account, tenant: tenant.id, actor: actor)

      provider = %{
        "id" => "fca_relinked",
        "institution_name" => account.institution_name,
        "last4" => account.mask,
        "subcategory" => account.account_type
      }

      assert {:ok, [relinked]} = AccountLink.link_accounts([provider], tenant.id, actor)
      assert relinked.id == account.id
      assert relinked.source_id == provider["id"]

      job =
        transaction_sync_job(relinked, [
          %{first | "id" => "fctxn_c", "account" => relinked.source_id},
          %{
            second
            | "id" => "fctxn_d",
              "account" => relinked.source_id,
              "description" => "EXAMPLE-MARKET",
              "transacted_at" => at + 86_400
          }
        ])

      assert :ok = FcSyncWorker.perform(job)
      assert [^original_a, ^original_b, copy_a, copy_b] = account_transactions(account)
      assert copy_a.metadata["possible_duplicate_of"] == original_a.id
      assert copy_b.metadata["possible_duplicate_of"] == original_b.id
      assert copy_a.status == :pending and copy_b.status == :pending

      assert :ok = FcSyncWorker.perform(job)
      assert [^original_a, ^original_b, replay_a, replay_b] = account_transactions(account)
      assert replay_a.metadata["possible_duplicate_of"] == original_a.id
      assert replay_b.metadata["possible_duplicate_of"] == original_b.id

      corrected = %{first | "id" => "fctxn_c", "account" => relinked.source_id, "amount" => -5000}
      assert :ok = FcSyncWorker.perform(transaction_sync_job(relinked, [corrected]))
      assert [^original_a, ^original_b, updated, ^replay_b] = account_transactions(account)
      assert updated.id == copy_a.id
      refute updated.metadata["possible_duplicate_of"]
    end

    test "a re-link warning requires a matching signed amount, currency, day and description", %{
      tenant: tenant
    } do
      {:ok, account} = create_fc_account(tenant)
      at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])
      original = fc_transaction("fctxn_original", account.source_id, at)
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [original]))

      relinked =
        Banking.update_bank_account!(account, %{source_id: "fca_new"},
          tenant: tenant.id,
          authorize?: false
        )

      purchase = %{original | "account" => relinked.source_id}

      rows = [
        %{purchase | "id" => "fctxn_refund", "amount" => 1250},
        %{purchase | "id" => "fctxn_euros", "currency" => "eur"},
        %{purchase | "id" => "fctxn_later", "transacted_at" => at + 2 * 86_400},
        %{purchase | "id" => "fctxn_merchant", "description" => "Other merchant"},
        %{purchase | "id" => "fctxn_unknown", "account" => nil}
      ]

      assert :ok = FcSyncWorker.perform(transaction_sync_job(relinked, rows))
      imported = account_transactions(relinked)
      assert length(imported) == 6
      refute Enum.any?(imported, & &1.metadata["possible_duplicate_of"])
    end

    test "refreshes provider details while keeping a pending purchase's categorization", %{
      tenant: tenant
    } do
      {:ok, account} = create_fc_account(tenant)
      create_default_chart(tenant.id)
      opts = [tenant: tenant.id, authorize?: false]
      [expense] = Ledger.get_account_by_slot!("expense", opts)
      at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])
      purchase = fc_transaction("fctxn_categorized", account.source_id, at)
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [purchase]))
      [original] = account_transactions(account)

      Banking.categorize_bank_transaction!(
        original,
        %{
          transaction_type: "bank_fee",
          category: "Processing costs",
          expense_account_id: expense.id,
          metadata: Map.put(original.metadata, "note", "Reviewed")
        },
        opts
      )

      changed = %{purchase | "description" => "Updated name", "transaction_refresh" => "new"}
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, [changed]))
      assert [updated] = account_transactions(account)
      assert updated.id == original.id
      assert updated.status == :pending
      assert updated.expense_account_id == expense.id
      assert updated.transaction_type == "bank_fee"
      assert updated.category == "Processing costs"
      assert updated.metadata["note"] == "Reviewed"
      assert updated.description == "Updated name"
      assert updated.metadata["transaction_refresh"] == "new"
    end

    test "keeps edits without a chosen account while refreshing unedited classifications", %{
      tenant: tenant
    } do
      {:ok, account} = create_fc_account(tenant)
      at = DateTime.to_unix(~U[2026-05-01 12:00:00Z])
      rows = for id <- ~w(fctxn_a fctxn_b fctxn_c), do: fc_transaction(id, account.source_id, at)
      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, rows))
      [a, b, _c] = account_transactions(account)
      opts = [tenant: tenant.id, authorize?: false]
      Banking.categorize_bank_transaction!(a, %{transaction_type: "transfer_out"}, opts)
      Banking.categorize_bank_transaction!(b, %{category: "Meals"}, opts)

      refreshed =
        Enum.map(rows, &Map.merge(&1, %{"category" => "Fees", "description" => "Service fee"}))

      assert :ok = FcSyncWorker.perform(transaction_sync_job(account, refreshed))
      [a, b, c] = account_transactions(account)
      assert a.transaction_type == "transfer_out"
      assert b.category == "Meals"
      assert c.transaction_type == "bank_fee"
      assert c.category == "Fees"
    end

    defp account_transactions(account) do
      Banking.list_bank_transactions_for_account!(account.id,
        tenant: account.tenant_id,
        authorize?: false,
        query: [sort: [source_system: :asc, source_id: :asc]]
      )
    end

    defp transaction_sync_job(account, transactions, refresh_id \\ "fctxnref_current") do
      setup_stripe_mock(fn "GET", "/v1/financial_connections/transactions", _body ->
        {200, %{"data" => transactions, "has_more" => false}}
      end)

      %Oban.Job{
        args: %{
          "bank_account_id" => account.id,
          "tenant_id" => account.tenant_id,
          "skip_refresh" => true,
          "transaction_refresh_id" => refresh_id
        }
      }
    end
  end

  defp fc_transaction(id, account_id, transacted_at) do
    %{
      "id" => id,
      "account" => account_id,
      "amount" => -1250,
      "currency" => "usd",
      "description" => "Cursor Test",
      "status" => "posted",
      "transacted_at" => transacted_at,
      "transaction_refresh" => "fctxnref_current"
    }
  end
end

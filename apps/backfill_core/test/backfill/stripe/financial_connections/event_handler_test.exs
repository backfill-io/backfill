# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.EventHandlerTest do
  use Backfill.DataCase, async: false

  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Repo
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Stripe.FinancialConnections.AccountLink
  alias Backfill.Stripe.FinancialConnections.EventHandler
  alias Backfill.TenantsFixtures
  alias Backfill.Workers.FcAccountLinkWorker

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    original_api_key = System.get_env("STRIPE_API_KEY")
    Repo.delete_all(Oban.Job)
    System.put_env("STRIPE_API_KEY", "sk_test_handler")

    test_pid = self()

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test_pid,
        {:stripe_request, %{method: conn.method, path: conn.request_path, body: body}}
      )

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{"id" => "ok"}))
    end

    Application.put_env(:backfill_core, :stripe_req_options, plug: plug, retry: false)

    on_exit(fn ->
      Application.delete_env(:backfill_core, :stripe_req_options)

      if original_api_key do
        System.put_env("STRIPE_API_KEY", original_api_key)
      else
        System.delete_env("STRIPE_API_KEY")
      end
    end)

    %{tenant: tenant}
  end

  test "account.created provisions bank account with GL account and enqueues initial sync", %{
    tenant: tenant
  } do
    fc_account_id = "fca_#{System.unique_integer([:positive])}"

    assert {:ok,
            %{
              bank_account_created: true,
              bank_account_id: bank_account_id,
              sync_enqueued: true,
              job_id: job_id
            }} =
             EventHandler.handle_event(
               account_created_event(fc_account_id),
               tenant: %{id: tenant.id, name: tenant.name},
               source: :webhook
             )

    account = Ash.get!(BankAccount, bank_account_id, tenant: tenant.id, authorize?: false)
    assert account.source_id == fc_account_id
    assert account.gl_account_id

    assert %{
             args: %{
               "bank_account_id" => ^bank_account_id,
               "tenant_id" => tenant_id,
               "trigger_source" => "webhook"
             }
           } = Repo.get(Oban.Job, job_id)

    assert tenant_id == tenant.id

    subscribe_path = "/v1/financial_connections/accounts/#{fc_account_id}/subscribe"
    assert_receive {:stripe_request, %{method: "POST", path: ^subscribe_path}}
  end

  test "a banking reader cannot schedule deferred linking", %{tenant: tenant} do
    account = account_created_event("fca_read_only")["data"]["object"] |> Map.delete("balance")
    reader = Actor.for_api_client(tenant, scopes: ["banking:read"])
    assert {:error, :forbidden} = AccountLink.link_accounts([account], tenant.id, reader)
    refute Enum.any?(Repo.all(Oban.Job), &(&1.worker == "Backfill.Workers.FcAccountLinkWorker"))
  end

  test "missing balance defers linking and the worker uses fresh Stripe currency", %{
    tenant: tenant
  } do
    event = account_created_event("fca_pending_#{System.unique_integer([:positive])}")
    event = put_in(event, ["data", "object", "balance"], nil)

    event =
      put_in(event, ["data", "object", "account_holder"], %{
        "type" => "customer",
        "customer" => "cus_pending"
      })

    account = event["data"]["object"]

    customer = %{
      "id" => "cus_pending",
      "metadata" => %{"tenant_id" => tenant.id, "purpose" => "platform_financial_connections"}
    }

    assert {:ok, %{status: :pending, job_id: job_id}} =
             EventHandler.handle_event(event, tenant: tenant)

    assert {:ok, %{status: :pending, job_id: ^job_id}} =
             EventHandler.handle_event(event, tenant: tenant)

    job = Repo.get!(Oban.Job, job_id)
    test_pid = self()

    Application.put_env(:backfill_core, :stripe_req_options,
      retry: false,
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:pending_request, conn.method, conn.request_path, body})

        response =
          if conn.request_path == "/v1/customers/cus_pending", do: customer, else: account

        Req.Test.json(conn, response)
      end
    )

    assert {:error, :awaiting_account_currency} = FcAccountLinkWorker.perform(job)
    assert_receive {:pending_request, "POST", _, "features[0]=balance"}

    ready = Map.put(account, "balance", %{"current" => %{"jpy" => 12_345}})

    Application.put_env(:backfill_core, :stripe_req_options,
      retry: false,
      plug: fn conn ->
        response = if conn.request_path == "/v1/customers/cus_pending", do: customer, else: ready
        Req.Test.json(conn, response)
      end
    )

    # A manual account can appear after the initial callback, while the job is waiting for a balance.
    manual =
      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "pending-manual",
          institution_name: ready["institution_name"],
          name: "Operating",
          mask: ready["last4"],
          account_type: "checking",
          currency: "JPY"
        },
        tenant: tenant.id
      )

    assert :ok = FcAccountLinkWorker.perform(job)
    accounts = Banking.list_bank_accounts!(tenant: tenant.id, authorize?: false)
    assert [linked] = Enum.filter(accounts, &(&1.source_id == account["id"]))
    assert linked.id == manual.id
    assert linked.currency == "JPY"
    assert Decimal.equal?(linked.current_balance, "12345")
    assert linked.gl_account_id
  end

  test "deferred linking cancels if the refreshed account belongs to another tenant", %{
    tenant: tenant
  } do
    account_id = "fca_deferred_foreign"
    account = account_created_event(account_id)["data"]["object"]

    account =
      Map.put(account, "account_holder", %{"type" => "customer", "customer" => "cus_foreign"})

    test_pid = self()

    Application.put_env(:backfill_core, :stripe_req_options,
      retry: false,
      plug: fn conn ->
        send(test_pid, {:ownership_request, conn.method})

        response =
          case conn.request_path do
            "/v1/customers/cus_foreign" ->
              %{
                "id" => "cus_foreign",
                "metadata" => %{
                  "tenant_id" => Ecto.UUID.generate(),
                  "purpose" => "platform_financial_connections"
                }
              }

            _ ->
              account
          end

        Req.Test.json(conn, response)
      end
    )

    job = %Oban.Job{args: %{"tenant_id" => tenant.id, "fc_account_id" => account_id}}

    assert {:cancel, :account_ownership_mismatch} = FcAccountLinkWorker.perform(job)
    assert Banking.list_bank_accounts!(tenant: tenant.id, authorize?: false) == []
    refute_receive {:ownership_request, "POST"}
  end

  test "refreshed_transactions enqueues sync for active accounts", %{tenant: tenant} do
    account = bank_account_fixture(tenant)

    assert {:ok, %{sync_enqueued: true, job_id: job_id}} =
             EventHandler.handle_event(
               refreshed_transactions_event(account.source_id, "succeeded"),
               tenant: %{id: tenant.id},
               source: :webhook
             )

    assert %{
             args: %{
               "trigger_source" => "webhook",
               "transaction_refresh_id" => "fctxnref_123"
             }
           } = Repo.get(Oban.Job, job_id)
  end

  test "refreshed_balance reads currency-keyed minor units", %{tenant: tenant} do
    account = bank_account_fixture(tenant, %{currency: "JPY"})

    event =
      account_event("financial_connections.account.refreshed_balance", account.source_id, %{
        "balance" => %{
          "current" => %{"jpy" => 12_345},
          "available" => %{"jpy" => 12_000}
        }
      })

    assert {:ok, %{balance_updated: true}} =
             EventHandler.handle_event(event,
               tenant: %{id: tenant.id},
               source: :webhook
             )

    updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
    assert Decimal.equal?(updated.current_balance, Decimal.new("12345"))
    assert Decimal.equal?(updated.available_balance, Decimal.new("12000"))
  end

  test "refreshed_transactions skips inactive accounts", %{tenant: tenant} do
    account = bank_account_fixture(tenant, %{status: :inactive})

    assert {:ok, %{sync_enqueued: false, status: :inactive}} =
             EventHandler.handle_event(
               refreshed_transactions_event(account.source_id, "succeeded"),
               tenant: %{id: tenant.id},
               source: :webhook
             )
  end

  test "failed transaction refresh records error and does not enqueue", %{tenant: tenant} do
    account = bank_account_fixture(tenant)

    assert {:ok, %{sync_enqueued: false, status: :failed}} =
             EventHandler.handle_event(refreshed_transactions_event(account.source_id, "failed"),
               tenant: %{id: tenant.id},
               source: :webhook
             )

    updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
    assert updated.last_refresh_error =~ "Stripe transaction refresh failed"
  end

  test "deactivated marks account inactive and unsubscribes best effort", %{tenant: tenant} do
    account = bank_account_fixture(tenant)

    assert {:ok, %{status_updated: true}} =
             EventHandler.handle_event(
               account_event("financial_connections.account.deactivated", account.source_id),
               tenant: %{id: tenant.id},
               source: :webhook
             )

    updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
    assert updated.status == :inactive

    unsubscribe_path = "/v1/financial_connections/accounts/#{account.source_id}/unsubscribe"

    assert_receive {:stripe_request, %{method: "POST", path: ^unsubscribe_path}}
  end

  test "disconnect then reactivation marks account active, subscribes, and enqueues sync", %{
    tenant: tenant
  } do
    account = bank_account_fixture(tenant)

    assert {:ok, %{status_updated: true}} =
             EventHandler.handle_event(
               account_event("financial_connections.account.disconnected", account.source_id),
               tenant: %{id: tenant.id, name: tenant.name},
               source: :webhook
             )

    disconnected = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
    assert disconnected.status == :inactive

    unsubscribe_path = "/v1/financial_connections/accounts/#{account.source_id}/unsubscribe"
    assert_receive {:stripe_request, %{method: "POST", path: ^unsubscribe_path}}

    assert {:ok,
            %{
              status_updated: true,
              bank_account_id: bank_account_id,
              sync_enqueued: true,
              job_id: job_id
            }} =
             EventHandler.handle_event(
               account_event("financial_connections.account.reactivated", account.source_id),
               tenant: %{id: tenant.id, name: tenant.name},
               source: :webhook
             )

    assert bank_account_id == account.id
    updated = Ash.get!(BankAccount, account.id, tenant: tenant.id, authorize?: false)
    assert updated.status == :active

    assert %{
             args: %{
               "bank_account_id" => ^bank_account_id,
               "tenant_id" => tenant_id,
               "trigger_source" => "webhook"
             }
           } = Repo.get(Oban.Job, job_id)

    assert tenant_id == tenant.id

    subscribe_path = "/v1/financial_connections/accounts/#{account.source_id}/subscribe"
    assert_receive {:stripe_request, %{method: "POST", path: ^subscribe_path}}
  end

  defp bank_account_fixture(tenant, attrs \\ %{}) do
    source_id = Map.get(attrs, :source_id, "fca_#{System.unique_integer([:positive])}")

    defaults = %{
      tenant_id: tenant.id,
      source_system: "stripe_financial_connections",
      source_id: source_id,
      institution_name: "StripeBank",
      name: "Checking",
      mask: "1234",
      account_type: "checking",
      currency: "USD",
      status: :active,
      metadata: %{"fc_account_id" => source_id}
    }

    Ash.create!(BankAccount, Map.merge(defaults, attrs), tenant: tenant.id, authorize?: false)
  end

  defp refreshed_transactions_event(fc_account_id, status) do
    account_event("financial_connections.account.refreshed_transactions", fc_account_id, %{
      "transaction_refresh" => %{"id" => "fctxnref_123", "status" => status}
    })
  end

  defp account_created_event(fc_account_id) do
    account_event("financial_connections.account.created", fc_account_id, %{
      "account_holder" => %{"type" => "customer", "customer" => "cus_test"},
      "balance" => %{
        "current" => %{"usd" => 12_345},
        "available" => %{"usd" => 12_000}
      },
      "category" => "cash",
      "display_name" => "Operating Checking",
      "institution_name" => "StripeBank",
      "last4" => "4242",
      "permissions" => ["balances", "transactions"],
      "status" => "active",
      "subcategory" => "checking"
    })
  end

  defp account_event(type, fc_account_id, extra \\ %{}) do
    %{
      "id" => "evt_#{System.unique_integer([:positive])}",
      "type" => type,
      "livemode" => false,
      "data" => %{"object" => Map.merge(%{"id" => fc_account_id}, extra)}
    }
  end
end

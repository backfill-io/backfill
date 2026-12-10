# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BankFeedsControllerTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias Backfill.Stripe.FinancialConnections.EventHandler
  alias Backfill.TenantsFixtures

  use Oban.Testing, repo: Backfill.Repo

  describe "platform FC ownership" do
    setup do
      client = api_client_fixture(%{scopes: ["banking:write"]})
      old_key = System.get_env("STRIPE_API_KEY")
      old_options = Application.get_env(:backfill_core, :stripe_req_options)
      System.put_env("STRIPE_API_KEY", "sk_test_ownership")

      on_exit(fn ->
        if old_key,
          do: System.put_env("STRIPE_API_KEY", old_key),
          else: System.delete_env("STRIPE_API_KEY")

        if old_options,
          do: Application.put_env(:backfill_core, :stripe_req_options, old_options),
          else: Application.delete_env(:backfill_core, :stripe_req_options)
      end)

      %{client: client}
    end

    test "ownership-verified webhook retains an adopted user-selected ledger", %{
      conn: conn,
      client: client
    } do
      tenant = client.tenant

      {:ok, gl} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: Ecto.UUID.generate(),
            name: "Corporate card clearing",
            type: "liability",
            sub_type: "credit_card"
          },
          tenant: tenant.id
        )

      existing = manual_account!(tenant, "selected-gl", %{gl_account_id: gl.id})

      provider = fc_account("fca_webhook_review", "cus_owned")
      stub_stripe([provider], [fc_customer("cus_owned", tenant.id)])

      assert %{"accounts_created" => 1} =
               conn |> link_accounts(client, [provider["id"]]) |> json_response(200)

      assert Banking.get_bank_account!(existing.id, tenant: tenant.id).gl_account_id == gl.id

      provider = put_in(provider, ["balance", "current"], %{"usd" => 55_555})

      event = %{
        "type" => "financial_connections.account.created",
        "data" => %{"object" => provider}
      }

      assert {:ok, _} =
               EventHandler.handle_event(event,
                 tenant: tenant
               )

      refreshed = Banking.get_bank_account!(existing.id, tenant: tenant.id)
      assert refreshed.gl_account_id == gl.id
      assert Decimal.equal?(refreshed.current_balance, "555.55")
      assert_audited(client, existing.id, "bank_account")
    end

    test "linking an owned account without balances returns pending", %{
      conn: conn,
      client: client
    } do
      account = fc_account("fca_pending", "cus_owned", nil)
      stub_stripe([account], [fc_customer("cus_owned", client.tenant.id)])

      conn = link_accounts(conn, client, [account["id"]])

      assert %{"success" => true, "accounts_created" => 0, "accounts_pending" => 1} =
               json_response(conn, 200)

      assert_enqueued(
        worker: Backfill.Workers.FcAccountLinkWorker,
        args: %{tenant_id: client.tenant.id, fc_account_id: account["id"]}
      )
    end

    test "creates and subscribes an account owned by the authenticated tenant", %{
      conn: conn,
      client: client
    } do
      account = fc_account("fca_owned", "cus_owned")
      stub_stripe([account], [fc_customer("cus_owned", client.tenant.id)])

      conn = link_accounts(conn, client, [account["id"]])

      assert %{"success" => true, "accounts_created" => 1, "accounts" => [%{"id" => id}]} =
               json_response(conn, 200)

      bank = Banking.get_bank_account!(id, tenant: client.tenant.id, authorize?: false)
      assert_audited(client, id, "bank_account")
      assert_audited(client, bank.gl_account_id, "account")
      assert_receive {:stripe_write, "/v1/financial_connections/accounts/fca_owned/subscribe"}
    end

    test "adopts the matching account and prefers its provider ID on replay", %{
      conn: conn,
      client: client
    } do
      existing = manual_account!(client.tenant, "adopt")
      manual_account!(client.tenant, "other-type", %{account_type: "savings"})
      manual_account!(client.tenant, "other-mask", %{mask: "1234"})
      manual_account!(client.tenant, "other-bank", %{institution_name: "Other Bank"})
      manual_account!(TenantsFixtures.tenant_fixture(), "foreign")
      provider = fc_account("fca_adopt", "cus_owned")
      stub_stripe([provider], [fc_customer("cus_owned", client.tenant.id)])

      assert [%{"id" => id}] =
               conn
               |> link_accounts(client, [provider["id"]])
               |> json_response(200)
               |> Map.fetch!("accounts")

      assert id == existing.id
      assert_audited(client, id, "bank_account")

      manual_account!(client.tenant, "collision")
      manual_account!(client.tenant, "another-collision")

      assert [%{"id" => ^id}] =
               conn
               |> link_accounts(client, [provider["id"]])
               |> json_response(200)
               |> Map.fetch!("accounts")
    end

    test "two provider IDs with identical masks and account details stay distinct", %{
      conn: conn,
      client: client
    } do
      first = fc_account("fca_first", "cus_owned")
      second = fc_account("fca_second", "cus_owned")
      stub_stripe([first, second], [fc_customer("cus_owned", client.tenant.id)])

      assert %{"accounts_created" => 2} =
               conn |> link_accounts(client, [first["id"], second["id"]]) |> json_response(200)

      accounts = Banking.list_bank_accounts!(tenant: client.tenant.id, authorize?: false)
      assert Enum.sort(Enum.map(accounts, & &1.source_id)) == ["fca_first", "fca_second"]
    end

    test "re-link preserves the register and ignores delayed webhooks for every retired provider ID",
         %{
           conn: conn,
           client: client
         } do
      tenant = client.tenant
      original = fc_account("fca_original", "cus_owned")
      replacement = fc_account("fca_replacement", "cus_owned")
      current = fc_account("fca_current", "cus_owned")
      stub_stripe([original, replacement, current], [fc_customer("cus_owned", tenant.id)])
      opts = [tenant: tenant.id]

      id = link_and_subscribe!(conn, client, original["id"])
      bank = Banking.get_bank_account!(id, opts)
      gl_id = bank.gl_account_id
      assert is_binary(gl_id)
      gl_ids = MapSet.new(Ledger.list_canonical_accounts!(opts), & &1.id)

      txn =
        Banking.create_bank_transaction!(
          %{
            tenant_id: tenant.id,
            bank_account_id: id,
            source_system: "test",
            source_id: "historical",
            amount: -25,
            currency: "USD",
            posted_at: ~U[2026-01-01 00:00:00Z]
          },
          opts
        )

      for {previous, next} <- [{original, replacement}, {replacement, current}] do
        bank = Banking.get_bank_account!(id, opts)
        assert bank.source_id == previous["id"]
        Banking.unlink_bank_account!(bank, opts)
        assert {:ok, %{status: :ignored}} = deliver_created(previous, tenant)
        assert [%{id: ^id, status: :inactive}] = Banking.list_bank_accounts!(opts)
        refute_received {:stripe_write, _}
        assert link_and_subscribe!(conn, client, next["id"]) == id
      end

      refreshed = put_in(current, ["balance", "current"], %{"usd" => 55_555})

      assert {:ok, %{bank_account_id: ^id, sync_enqueued: true, job_id: sync_id}} =
               deliver_created(refreshed, tenant)

      assert_receive {:stripe_write, "/v1/financial_connections/accounts/fca_current/subscribe"}

      # Retired IDs still identify a replay when Stripe sends different details or no balance.
      for delayed <- [Map.put(original, "last4", "8901"), Map.delete(replacement, "balance")] do
        assert {:ok, %{status: :ignored}} = deliver_created(delayed, tenant)
      end

      refute_received {:stripe_write, _}
      assert all_enqueued(worker: Backfill.Workers.FcAccountLinkWorker) == []
      assert [%{id: ^sync_id}] = all_enqueued(worker: Backfill.Workers.FcSyncWorker)

      assert [%{id: ^id, gl_account_id: ^gl_id, status: :active, source_id: "fca_current"} = bank] =
               Banking.list_bank_accounts!(opts)

      assert Decimal.equal?(bank.current_balance, "555.55")
      assert Banking.get_bank_transaction!(txn.id, opts).bank_account_id == id
      assert MapSet.new(Ledger.list_canonical_accounts!(opts), & &1.id) == gl_ids
    end

    test "a retired provider ID can be reclaimed explicitly only after the register is unlinked",
         %{
           conn: conn,
           client: client
         } do
      tenant = client.tenant
      opts = [tenant: tenant.id]
      original = fc_account("fca_original", "cus_owned")
      replacement = fc_account("fca_replacement", "cus_owned")
      customer = fc_customer("cus_owned", tenant.id)
      stub_stripe([original, replacement], [customer])

      id = link_and_subscribe!(conn, client, original["id"])
      bank = Banking.get_bank_account!(id, opts)
      gl_id = bank.gl_account_id
      Banking.unlink_bank_account!(bank, opts)
      assert link_and_subscribe!(conn, client, replacement["id"]) == id

      original = Map.put(original, "last4", "8901")
      stub_stripe([original, replacement], [customer])

      assert %{"error" => _} =
               conn |> link_accounts(client, [original["id"]]) |> json_response(409)

      refute_received {:stripe_write, _}

      assert [
               %{id: ^id, gl_account_id: ^gl_id, source_id: "fca_replacement", status: :active} =
                 active
             ] =
               Banking.list_bank_accounts!(opts)

      Banking.unlink_bank_account!(active, opts)
      assert link_and_subscribe!(conn, client, original["id"]) == id
      refreshed = put_in(original, ["balance", "current"], %{"usd" => 67_890})
      assert {:ok, %{bank_account_id: ^id}} = deliver_created(refreshed, tenant)

      assert [
               %{id: ^id, gl_account_id: ^gl_id, source_id: "fca_original", status: :active} =
                 bank
             ] =
               Banking.list_bank_accounts!(opts)

      assert Decimal.equal?(bank.current_balance, "678.90")
    end

    test "retired provider IDs are scoped to the unlinking tenant", %{conn: conn, client: client} do
      other = api_client_fixture(%{scopes: ["banking:write"]})
      provider_id = "fca_shared_fixture"
      provider = fc_account(provider_id, "cus_other")
      stub_stripe([provider], [fc_customer("cus_other", other.tenant.id)])

      other_id = link_and_subscribe!(conn, other, provider_id)
      other_bank = Banking.get_bank_account!(other_id, tenant: other.tenant.id)
      Banking.unlink_bank_account!(other_bank, tenant: other.tenant.id)

      provider = fc_account(provider_id, "cus_owned")
      stub_stripe([provider], [fc_customer("cus_owned", client.tenant.id)])
      id = link_and_subscribe!(conn, client, provider_id)
      refute id == other_id
      assert {:ok, %{bank_account_id: ^id}} = deliver_created(provider, client.tenant)
      assert Banking.get_bank_account!(other_id, tenant: other.tenant.id).status == :inactive
    end

    test "ambiguous adoption rolls back the batch without subscribing or scheduling a retry", %{
      conn: conn,
      client: client
    } do
      manual_account!(client.tenant, "one")
      manual_account!(client.tenant, "two")
      unambiguous = Map.put(fc_account("fca_new", "cus_owned"), "last4", "8901")
      ambiguous = fc_account("fca_ambiguous", "cus_owned")
      stub_stripe([unambiguous, ambiguous], [fc_customer("cus_owned", client.tenant.id)])

      assert %{"error" => "Multiple bank accounts match this Financial Connections account"} =
               conn
               |> link_accounts(client, [unambiguous["id"], ambiguous["id"]])
               |> json_response(409)

      unchanged = Banking.list_bank_accounts!(tenant: client.tenant.id, authorize?: false)
      assert length(unchanged) == 2 and Enum.all?(unchanged, &(&1.source_system == "manual"))
      assert all_enqueued(worker: Backfill.Workers.FcAccountLinkWorker) == []
      refute_received {:stripe_write, _}
    end

    test "a failed candidate read neither creates an account nor defers it", %{
      conn: conn,
      client: client
    } do
      provider =
        fc_account("fca_unreadable", "cus_owned", nil) |> Map.put("last4", %{"invalid" => true})

      stub_stripe([provider], [fc_customer("cus_owned", client.tenant.id)])

      assert %{"error" => "Bank account linking is unavailable"} =
               conn |> link_accounts(client, [provider["id"]]) |> json_response(503)

      assert Banking.list_bank_accounts!(tenant: client.tenant.id, authorize?: false) == []
      assert all_enqueued(worker: Backfill.Workers.FcAccountLinkWorker) == []
      refute_received {:stripe_write, _}
    end

    test "rejects another tenant's customer despite caller-selected tenant metadata on the account",
         %{conn: conn, client: client} do
      other_tenant = TenantsFixtures.tenant_fixture()
      account = fc_account("fca_foreign", "cus_foreign")
      account = Map.put(account, "metadata", %{"tenant_id" => client.tenant.id})
      stub_stripe([account], [fc_customer("cus_foreign", other_tenant.id)])

      conn = link_accounts(conn, client, [account["id"]])

      assert %{"error" => "Bank account ownership could not be verified"} =
               json_response(conn, 403)

      assert Banking.list_bank_accounts!(tenant: client.tenant.id, authorize?: false) == []
      assert all_enqueued(worker: Backfill.Workers.FcAccountLinkWorker) == []
      refute_receive {:stripe_write, _}
    end

    test "validates the complete batch before adoption, creation, subscription or deferred linking",
         %{conn: conn, client: client} do
      existing =
        Banking.create_bank_account!(
          %{
            tenant_id: client.tenant.id,
            source_system: "manual",
            source_id: "manual_ownership_test",
            institution_name: "U.S. Bank",
            name: "Existing account",
            mask: "6441",
            account_type: "credit_card",
            currency: "USD"
          },
          tenant: client.tenant.id,
          authorize?: false
        )

      owned = fc_account("fca_owned", "cus_owned")
      pending = fc_account("fca_pending", "cus_owned", nil)
      foreign = fc_account("fca_foreign", "cus_foreign")

      stub_stripe([owned, pending, foreign], [
        fc_customer("cus_owned", client.tenant.id),
        fc_customer("cus_foreign", Ecto.UUID.generate())
      ])

      conn = link_accounts(conn, client, [owned["id"], pending["id"], foreign["id"]])

      assert json_response(conn, 403)

      assert [unchanged] =
               Banking.list_bank_accounts!(tenant: client.tenant.id, authorize?: false)

      assert unchanged.id == existing.id
      assert unchanged.source_id == existing.source_id
      assert unchanged.source_system == "manual"
      assert all_enqueued(worker: Backfill.Workers.FcAccountLinkWorker) == []
      refute_receive {:stripe_write, _}
    end

    test "fails closed when the account holder is missing", %{conn: conn, client: client} do
      account = fc_account("fca_unknown", "cus_owned") |> Map.delete("account_holder")
      stub_stripe([account], [])

      conn = link_accounts(conn, client, [account["id"]])

      assert json_response(conn, 403)
      assert Banking.list_bank_accounts!(tenant: client.tenant.id, authorize?: false) == []
      refute_receive {:stripe_write, _}
    end

    test "fails closed when the customer was not created for platform financial connections", %{
      conn: conn,
      client: client
    } do
      account = fc_account("fca_unverified", "cus_unverified")
      customer = fc_customer("cus_unverified", client.tenant.id)
      customer = put_in(customer, ["metadata", "purpose"], "unrelated")
      stub_stripe([account], [customer])

      conn = link_accounts(conn, client, [account["id"]])

      assert json_response(conn, 403)
      assert Banking.list_bank_accounts!(tenant: client.tenant.id, authorize?: false) == []
      refute_receive {:stripe_write, _}
    end
  end

  describe "bank feed authorization" do
    test "rejects tenant_id mismatches instead of trusting the request body", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["banking:write"]})
      other_tenant = TenantsFixtures.tenant_fixture()

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{client.token}")
        |> post("/bank_feeds/fc_session", %{"tenant_id" => other_tenant.id})

      assert %{"error" => "Tenant mismatch"} = json_response(conn, 403)
    end

    test "requires banking write access for API clients", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["banking:read"]})

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{client.token}")
        |> post("/bank_feeds/fc_session", %{"tenant_id" => client.tenant.id})

      assert %{"error" => "This endpoint requires banking write access"} =
               json_response(conn, 403)
    end
  end

  defp manual_account!(tenant, source, attrs \\ %{}) do
    Banking.create_bank_account!(
      Map.merge(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: source,
          institution_name: "U.S. Bank",
          account_type: "credit_card",
          mask: "6441",
          name: source,
          currency: "USD"
        },
        attrs
      ),
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp assert_audited(client, resource_id, resource_type) do
    assert Enum.any?(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
             job.args["actor_type"] == "api_client" and job.args["actor_id"] == client.id and
               job.args["resource_id"] == resource_id and
               job.args["resource_type"] == resource_type
           end)
  end

  defp link_accounts(conn, client, account_ids) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> post("/bank_feeds/fc_accounts_linked", %{
      "tenant_id" => client.tenant.id,
      "accounts" => account_ids
    })
  end

  defp link_and_subscribe!(conn, client, provider_id) do
    assert %{"accounts" => [%{"id" => id}]} =
             conn |> link_accounts(client, [provider_id]) |> json_response(200)

    path = "/v1/financial_connections/accounts/#{provider_id}/subscribe"
    assert_receive {:stripe_write, ^path}
    id
  end

  defp deliver_created(account, tenant) do
    event = %{"type" => "financial_connections.account.created", "data" => %{"object" => account}}
    EventHandler.handle_event(event, tenant: tenant)
  end

  defp fc_account(id, customer_id, balance \\ %{"current" => %{"usd" => 1200}}) do
    %{
      "id" => id,
      "account_holder" => %{"type" => "customer", "customer" => customer_id},
      "institution_name" => "U.S. Bank",
      "last4" => "6441",
      "subcategory" => "credit_card",
      "status" => "active",
      "balance" => balance
    }
  end

  defp fc_customer(id, tenant_id) do
    %{
      "id" => id,
      "metadata" => %{"tenant_id" => tenant_id, "purpose" => "platform_financial_connections"}
    }
  end

  defp stub_stripe(accounts, customers) do
    test_pid = self()
    responses = Map.new(accounts ++ customers, &{&1["id"], &1})

    Application.put_env(:backfill_core, :stripe_req_options,
      retry: false,
      plug: fn conn ->
        if conn.method == "POST" do
          send(test_pid, {:stripe_write, conn.request_path})
          Req.Test.json(conn, %{"id" => "subscribed"})
        else
          Req.Test.json(conn, Map.fetch!(responses, List.last(conn.path_info)))
        end
      end
    )
  end
end

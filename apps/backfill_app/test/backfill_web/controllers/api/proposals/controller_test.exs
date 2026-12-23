# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Proposals.ControllerTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.ApiClientsFixtures

  alias Backfill.{AccountsFixtures, ApiClients, FinancialProposals, TenantsFixtures}
  alias Backfill.Domains.{Finance, Inbox, Ledger}

  @moduletag :tmp_dir
  @scope ["proposals:write"]
  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="

  setup %{tmp_dir: root} do
    for {key, value} <- [storage_backend: :local, local_storage_path: root] do
      previous = Application.fetch_env(:backfill_core, key)
      Application.put_env(:backfill_core, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:backfill_core, key, old)
          :error -> Application.delete_env(:backfill_core, key)
        end
      end)
    end

    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {_, _, _, reviewer} = AccountsFixtures.member_fixture(%{tenant: tenant})
    client = api_client_fixture(%{tenant: tenant, scopes: @scope})
    opts = [tenant: tenant.id, actor: reviewer]
    %{client: client, opts: opts, reviewer: reviewer, invoice: invoice_request(opts)}
  end

  test "stages an issued invoice and a linked bank screenshot without posting either", ctx do
    invoice = ctx.client |> submit(ctx.invoice) |> json_response(201)
    assert_receipt(invoice, "import_invoice")
    assert lookup(ctx.client, invoice["id"]) |> json_response(200) == invoice

    payment_body = payment_request(invoice["id"], ctx.opts)
    payment = ctx.client |> submit(payment_body) |> json_response(201)
    assert_receipt(payment, "record_payment")
    assert lookup(ctx.client, payment["id"]) |> json_response(200) == payment

    assert [import_task] = Inbox.list_tasks_by_type!(:invoice_import_review, ctx.opts)
    assert [payment_task] = Inbox.list_tasks_by_type!(:payment_review, ctx.opts)
    assert import_task.id == invoice["data"]["inbox_task_id"]
    assert payment_task.id == payment["data"]["inbox_task_id"]
    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert Finance.list_canonical_payments!(ctx.opts) == []

    assert {:ok, _} = FinancialProposals.dismiss(ctx.reviewer, payment["id"])

    assert %{"data" => %{"status" => "dismissed", "document_id" => nil}} =
             json_response(lookup(ctx.client, payment["id"]), 200)
  end

  test "private and submission-only receipts omit source labels, task and resulting document IDs",
       ctx do
    for {profile, grants} <- [
          {"private_agent", ["reports:summary" | @scope]},
          {"submission", @scope}
        ] do
      client =
        api_client_fixture(%{tenant: ctx.reviewer.tenant, profile: profile, scopes: grants})

      input =
        ctx.invoice
        |> Map.put("batch_id", "Sensitive label")
        |> put_in(["payload", "document_number"], "INV-" <> profile)
        |> update_in(["evidence", Access.at(0), "base64_content"], fn encoded ->
          Base.encode64(Base.decode64!(encoded) <> profile)
        end)

      created = json_response(submit(client, input), 201)
      assert created["data"]["status"] == "pending_review"
      assert %{"batch_id" => nil, "document_id" => nil, "inbox_task_id" => nil} = created["data"]
      proposal = Finance.get_proposal!(created["id"], ctx.opts)

      assert {:ok, applied} =
               FinancialProposals.approve(ctx.reviewer, proposal.id, proposal.digest)

      assert is_binary(applied.result["document_id"])

      assert json_response(lookup(client, created["id"]), 200) ==
               put_in(created, ["data", "status"], "applied")
    end
  end

  test "identical retries replay one receipt and changed evidence conflicts", ctx do
    first = submit(ctx.client, ctx.invoice, "import-42")
    replay = submit(ctx.client, ctx.invoice, "import-42")
    assert json_response(first, 201) == json_response(replay, 201)
    assert get_resp_header(replay, "idempotency-replayed") == ["true"]

    changed =
      put_in(ctx.invoice, ["evidence", Access.at(0), "base64_content"], Base.encode64("changed"))

    result = submit(ctx.client, changed, "import-42")
    assert json_response(result, 409)["code"] == "idempotency_key_conflict"
    assert [_] = Finance.list_proposals!(ctx.opts)
    assert [_] = Inbox.list_tasks_by_type!(:invoice_import_review, ctx.opts)

    for scopes <- [["finance:write", "ledger:write"], ["*"], ["proposals:*"]] do
      assert {:ok, _} = ApiClients.update_api_client(ctx.client, %{scopes: scopes})

      assert json_response(submit(ctx.client, ctx.invoice, "import-42"), 403)["code"] ==
               "forbidden"

      assert json_response(lookup(ctx.client, json_response(first, 201)["id"]), 403)["code"] ==
               "forbidden"
    end
  end

  test "other credentials cannot see or target this client's invoice proposal", ctx do
    %{"id" => id} = ctx.client |> submit(ctx.invoice) |> json_response(201)
    other = api_client_fixture(%{tenant: ctx.client.tenant, scopes: @scope})
    foreign = api_client_fixture(%{scopes: @scope})
    payment = payment_request(id, ctx.opts)

    for client <- [other, foreign] do
      assert json_response(lookup(client, id), 404)["code"] == "not_found"
      assert json_response(submit(client, payment), 422)["status"] == "error"
    end

    assert json_response(lookup(ctx.client, "bad-id"), 404)["code"] == "not_found"
    assert [] == Inbox.list_tasks_by_type!(:payment_review, ctx.opts)
  end

  test "a proposal key cannot directly create, approve or post financial records", ctx do
    for path <- [
          "/v1/invoices",
          "/v1/invoices/#{Ecto.UUID.generate()}/approve",
          "/v1/payments",
          "/v1/journal_entries"
        ] do
      response = ctx.client |> authenticate() |> post(path, "{}")
      assert json_response(response, 403)["code"] == "forbidden"
    end

    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert Finance.list_canonical_payments!(ctx.opts) == []
  end

  test "rejects absent keys, invalid uploads and attempts to supply internal fields", ctx do
    without_key =
      ctx.client |> authenticate() |> post("/v1/proposals", Jason.encode!(ctx.invoice))

    assert json_response(without_key, 400)["code"] == "invalid_idempotency_key"

    assert json_response(submit(ctx.client, ctx.invoice, "bad key"), 400)["code"] ==
             "invalid_idempotency_key"

    for invalid <- [
          Map.put(ctx.invoice, "status", "applied"),
          Map.put(ctx.invoice, "api_client_id", Ecto.UUID.generate()),
          put_in(ctx.invoice, ["payload", "approval_status"], "approved"),
          put_in(ctx.invoice, ["evidence", Access.at(0), "content_type"], "image/png"),
          put_in(ctx.invoice, ["evidence", Access.at(0), "base64_content"], "private evidence!")
        ] do
      response = submit(ctx.client, invalid)
      assert json_response(response, 422)["status"] == "error"
      refute response.resp_body =~ "private evidence!"
      refute response.resp_body =~ "issued.pdf"
    end

    logged = inspect(Phoenix.Logger.filter_values(ctx.invoice))
    [%{"base64_content" => encoded}] = ctx.invoice["evidence"]
    refute logged =~ "issued.pdf"
    refute logged =~ encoded
    assert [] == Finance.list_proposals!(ctx.opts)
    assert [] == Inbox.list_tasks_by_type!(:invoice_import_review, ctx.opts)
  end

  defp assert_receipt(receipt, action) do
    assert {:ok, _} = Ecto.UUID.cast(receipt["id"])
    assert {:ok, _} = Ecto.UUID.cast(receipt["data"]["inbox_task_id"])

    assert receipt == %{
             "id" => receipt["id"],
             "object" => "proposal",
             "data" => %{
               "action" => action,
               "batch_id" => "june",
               "status" => "pending_review",
               "document_id" => nil,
               "inbox_task_id" => receipt["data"]["inbox_task_id"]
             }
           }
  end

  defp authenticate(client) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end

  defp submit(client, body, key \\ Ecto.UUID.generate()) do
    client
    |> authenticate()
    |> put_req_header("idempotency-key", key)
    |> post("/v1/proposals", Jason.encode!(body))
  end

  defp lookup(client, id), do: get(authenticate(client), "/v1/proposals/#{id}")

  defp invoice_request(opts) do
    [revenue] = Ledger.get_account_by_slot!("revenue", opts)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: opts[:tenant],
          canonical: %{
            "source_system" => "manual",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Private client"
          }
        },
        opts
      )

    # Exercise the published example with real IDs from this tenant.
    Backfill.OpenAPI.spec()["components"]["schemas"]["ProposalInput"]["example"]
    |> put_in(["payload", "customer_id"], customer.id)
    |> put_in(["payload", "lines", Access.at(0), "account_id"], revenue.id)
  end

  defp payment_request(id, opts) do
    [cash] = Ledger.get_account_by_slot!("cash", opts)

    %{
      "action" => "record_payment",
      "batch_id" => "june",
      "payload" => %{
        "invoice_proposal_id" => id,
        "deposit_account_id" => cash.id,
        "payment_date" => "2026-06-10",
        "amount" => "75.00",
        "currency" => "USD"
      },
      "evidence" => [
        %{
          "filename" => "deposit.png",
          "content_type" => "image/png",
          "base64_content" => @png
        }
      ]
    }
  end
end

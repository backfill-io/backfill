# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Invoices.ControllerTest do
  use BackfillWeb.ConnCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.{Document, Finance}
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, DocumentLine}
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Tenants
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.AuditLogWorker

  test "settlement and draft posting reject malformed invoice IDs" do
    client = api_client_fixture()

    for id <- ["bad-id", "sixteenbyteinput"] do
      path = "/v1/invoices/" <> id

      assert %{"code" => "not_found"} =
               build_conn()
               |> bearer_auth(client)
               |> get(path <> "/settlement")
               |> json_response(404)

      assert %{"code" => "not_found"} =
               build_conn()
               |> bearer_auth(client)
               |> put_req_header("idempotency-key", Ecto.UUID.generate())
               |> post(path <> "/post", %{"expected_updated_at" => "2026-07-23T12:00:00Z"})
               |> json_response(404)
    end
  end

  describe "reviewed invoice approval" do
    setup do
      tenant =
        Backfill.TenantsFixtures.tenant_fixture(%{
          with_default_chart: true,
          approval_settings: %{"invoice" => true}
        })

      writer = api_client_fixture(%{tenant: tenant})

      approver =
        api_client_fixture(%{
          tenant: tenant,
          profile: "operator",
          scopes: ~w(finance:read receivables:approve)
        })

      id = create_api_invoice!(writer)
      %{writer: writer, approver: approver, path: "/v1/invoices/" <> id, id: id, tenant: tenant}
    end

    test "binds a single pending invoice, checks current grants before replay", %{
      writer: writer,
      approver: approver,
      path: path
    } do
      draft = review(approver, path)
      approve(approver, path, draft) |> json_response(409)
      submit(writer, path)
      approve(approver, path, draft) |> json_response(409)
      body = review(approver, path)
      assert body == review(writer, path)
      key = Ecto.UUID.generate()
      approved = approve(approver, path, body, key)
      first = json_response(approved, 200)
      assert first["data"]["status"] == "approved"
      assert first == approve(approver, path, body, key) |> json_response(200)
      approve(approver, path, draft, key) |> json_response(409)
      approve(approver, path, body) |> json_response(409)

      assert {:ok, _} =
               Backfill.ApiClients.update_api_client(approver, %{scopes: ["finance:read"]})

      approve(approver, path, body, key) |> json_response(403)

      [correlation] = get_resp_header(approved, "x-request-id")

      events =
        for job <- all_enqueued(worker: AuditLogWorker, args: %{tenant_id: approver.tenant.id}),
            job.args["action"] == "invoice.direct_approval",
            do: job.args

      assert Enum.sort(Enum.map(events, & &1["metadata"]["outcome"])) ==
               ~w(approved conflict conflict conflict conflict denied replayed)

      assert Enum.any?(
               events,
               &(&1["metadata"] == %{"outcome" => "approved", "correlation_id" => correlation})
             )

      for event <- events do
        assert event["actor_id"] == approver.id
        assert event["tenant_id"] == approver.tenant.id
        assert event["actor_type"] == "api_client"
        assert event["summary"] == "Direct invoice approval"

        assert Enum.sort(Map.keys(event)) ==
                 ~w(action actor_id actor_type metadata summary tenant_id)

        assert Enum.sort(Map.keys(event["metadata"])) == ~w(correlation_id outcome)
      end
    end

    test "requires operator purpose, the exact grants, revision and idempotency key", %{
      writer: writer,
      approver: approver,
      path: path,
      tenant: tenant
    } do
      submit(writer, path)
      body = review(approver, path)
      legacy = api_client_fixture(%{tenant: tenant, scopes: approver.scopes})
      other = api_client_fixture(%{profile: "operator", scopes: approver.scopes})

      clerk =
        api_client_fixture(%{
          tenant: tenant,
          profile: "operator",
          scopes: ~w(finance:read receivables:write)
        })

      approve(legacy, path, body) |> json_response(403)
      approve(clerk, path, body) |> json_response(403)
      approve(other, path, body) |> json_response(404)
      approve(approver, path, %{}) |> json_response(422)
      approve(approver, path, %{"expected_revision" => "bad"}) |> json_response(422)
      approve(approver, path, Map.put(body, "period_unlock", "override")) |> json_response(403)

      build_conn()
      |> bearer_auth(approver)
      |> post(path <> "/approve", body)
      |> json_response(400)

      build_conn() |> bearer_auth(approver) |> delete(path) |> json_response(403)
      build_conn() |> bearer_auth(approver) |> put(path, %{}) |> json_response(403)
      build_conn() |> bearer_auth(approver) |> post("/v1/invoices", %{}) |> json_response(403)

      for action <- ~w(submit post void reject mark_paid) do
        build_conn() |> bearer_auth(approver) |> post(path <> "/" <> action) |> json_response(403)
      end

      assert review(approver, path) == body
    end

    test "a new attachment invalidates the review for all writers and broad writers remain compatible",
         %{writer: writer, approver: approver, path: path, tenant: tenant, id: id} do
      submit(writer, path)
      body = review(approver, path)

      actor =
        Backfill.Actor.for_api_client(tenant, scopes: writer.scopes, api_client_id: writer.id)

      Document.create_attachment!(
        %{
          tenant_id: tenant.id,
          record_type: "invoice",
          record_id: id,
          filename: "review.pdf",
          content_type: "application/pdf",
          byte_size: 1024,
          storage_path:
            "attachments/#{tenant.id}/invoice/#{id}/#{Ecto.UUID.generate()}/review.pdf"
        },
        actor: actor,
        tenant: tenant.id
      )

      refute body == review(approver, path)
      approve(approver, path, body) |> json_response(409)
      approve(writer, path, body) |> json_response(409)
      build_conn() |> bearer_auth(writer) |> post(path <> "/approve") |> json_response(200)
    end

    test "changing only a reviewed line requires a fresh review",
         %{writer: writer, approver: approver, path: path, tenant: tenant, id: id} do
      import Ecto.Query, only: [from: 2]

      submit(writer, path)
      body = review(approver, path)

      query =
        from(l in DocumentLine,
          where: l.tenant_id == ^tenant.id and l.document_id == ^id
        )

      {count, _} =
        Repo.with_tenant(tenant.id, fn ->
          Repo.update_all(query, set: [description: "Revised service"])
        end)

      assert count > 0
      refute body == review(approver, path)
      approve(approver, path, body) |> json_response(409)
      approve(writer, path, review(writer, path)) |> json_response(200)
    end

    test "company policy changes invalidate review and a current revision cannot override period locks",
         %{writer: writer, approver: approver, path: path, tenant: tenant} do
      submit(writer, path)
      body = review(approver, path)

      assert {:ok, tenant} =
               Tenants.update_tenant(tenant, %{approval_settings: %{"invoice" => false}})

      refute body == review(approver, path)
      approve(approver, path, body) |> json_response(409)

      assert {:ok, _} =
               Tenants.set_closing_date(tenant, %{
                 books_closed_through: ~D[2026-07-31],
                 closing_date_enforcement: :password
               })

      approve(approver, path, review(approver, path)) |> json_response(409)

      assert %{"data" => %{"status" => "pending_approval"}} =
               build_conn() |> bearer_auth(approver) |> get(path) |> json_response(200)
    end
  end

  defp review(client, path) do
    response = build_conn() |> bearer_auth(client) |> get(path) |> json_response(200)
    revision = response["data"]["approval_revision"]
    assert revision =~ ~r/\A[0-9a-f]{64}\z/
    %{"expected_revision" => revision}
  end

  defp submit(client, path) do
    build_conn() |> bearer_auth(client) |> post(path <> "/submit") |> json_response(200)
  end

  defp approve(client, path, body, key \\ Ecto.UUID.generate()) do
    build_conn()
    |> bearer_auth(client)
    |> put_req_header("idempotency-key", key)
    |> post(path <> "/approve", body)
  end

  describe "invoice review API" do
    test "shows settlement separately and refuses access to another company" do
      client = api_client_fixture()
      id = create_api_invoice!(client)
      path = "/v1/invoices/#{id}/settlement"
      result = build_conn() |> bearer_auth(client) |> get(path) |> json_response(200)
      assert %{"id" => ^id, "object" => "invoice_settlement", "data" => data} = result
      assert data["approval_status"] == "draft"
      assert data["payment_status"] == "unpaid"
      assert Decimal.equal?(data["amount_paid"], "0")
      assert Decimal.equal?(data["balance_due"], "100")
      build_conn() |> bearer_auth(api_client_fixture()) |> get(path) |> json_response(404)
      reader = api_client_fixture(%{tenant: client.tenant, scopes: ["finance:read"]})

      build_conn()
      |> bearer_auth(reader)
      |> post("/v1/invoices/#{id}/post", %{"expected_updated_at" => data["updated_at"]})
      |> json_response(403)
    end

    test "marking a draft paid clears the collectible balance without increasing the amount paid" do
      client = api_client_fixture()

      partial = %{
        "payment_status" => "partially_paid",
        "amount_paid" => "40",
        "balance_due" => "60"
      }

      for {attrs, paid, due} <- [{%{}, "0", "100"}, {partial, "40", "60"}] do
        path = "/v1/invoices/" <> create_api_invoice!(client, "draft", attrs)

        settlement = fn ->
          build_conn() |> bearer_auth(client) |> get(path <> "/settlement") |> json_response(200)
        end

        assert %{"data" => before} = settlement.()
        assert Decimal.equal?(before["balance_due"], due)
        assert Decimal.equal?(before["amount_paid"], paid)

        build_conn() |> bearer_auth(client) |> post(path <> "/mark_paid") |> json_response(200)

        assert %{"data" => %{"payment_status" => "paid"} = after_mark} = settlement.()
        assert Decimal.equal?(after_mark["balance_due"], "0")
        assert Decimal.equal?(after_mark["amount_paid"], paid)
      end
    end

    test "refuses to combine submission and approval when company policy separates them" do
      tenant = Backfill.TenantsFixtures.tenant_fixture(%{approval_settings: %{"invoice" => true}})
      client = api_client_fixture(%{tenant: tenant})
      path = "/v1/invoices/" <> create_api_invoice!(client)

      %{"data" => %{"updated_at" => ts}} =
        build_conn() |> bearer_auth(client) |> get(path) |> json_response(200)

      build_conn()
      |> bearer_auth(client)
      |> post(path <> "/post", %{"expected_updated_at" => ts})
      |> json_response(409)

      assert %{"data" => %{"status" => "draft"}} =
               build_conn() |> bearer_auth(client) |> get(path) |> json_response(200)
    end

    test "does not post a draft dated in a closed period" do
      tenant = Backfill.TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      client = api_client_fixture(%{tenant: tenant})
      path = "/v1/invoices/" <> create_api_invoice!(client)
      read = fn -> build_conn() |> bearer_auth(client) |> get(path) |> json_response(200) end
      %{"data" => %{"updated_at" => ts} = draft} = read.()

      submit = fn ->
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", Ecto.UUID.generate())
        |> post(path <> "/post", %{"expected_updated_at" => ts})
      end

      close = fn date ->
        %{num_rows: 1} =
          Repo.with_tenant(tenant.id, fn ->
            Repo.query!("UPDATE tenants SET books_closed_through = $1 WHERE id = $2", [
              date,
              Ecto.UUID.dump!(tenant.id)
            ])
          end)
      end

      close.(~D[2026-07-23])
      assert %{"code" => "period_closed"} = json_response(submit.(), 422)
      # The approval revision covers the closing date, so only that may differ.
      assert Map.delete(read.()["data"], "approval_revision") ==
               Map.delete(draft, "approval_revision")

      close.(~D[2026-07-22])
      assert %{"data" => %{"status" => "approved"}} = json_response(submit.(), 200)
    end

    test "does not approve a pending invoice dated in a closed period" do
      tenant = Backfill.TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      client = api_client_fixture(%{tenant: tenant})
      path = "/v1/invoices/" <> create_api_invoice!(client)

      send_action = fn action, key ->
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post(path <> action, %{})
      end

      close = fn date ->
        %{num_rows: 1} =
          Repo.with_tenant(tenant.id, fn ->
            Repo.query!("UPDATE tenants SET books_closed_through = $1 WHERE id = $2", [
              date,
              Ecto.UUID.dump!(tenant.id)
            ])
          end)
      end

      status = fn ->
        json = build_conn() |> bearer_auth(client) |> get(path) |> json_response(200)
        json["data"]["status"]
      end

      assert json_response(send_action.("/submit", "submit"), 200)
      close.(~D[2026-07-23])
      assert %{"code" => "period_closed"} = json_response(send_action.("/approve", "one"), 422)
      assert status.() == "pending_approval"

      close.(~D[2026-07-22])
      assert json_response(send_action.("/approve", "two"), 200)
      assert status.() == "approved"

      # Closing the period later does not turn a completed command into a failure.
      close.(~D[2026-07-23])
      assert json_response(send_action.("/approve", "two"), 200)
    end

    test "posts only the reviewed draft and replays the command" do
      tenant = Backfill.TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      client = api_client_fixture(%{tenant: tenant})
      id = create_api_invoice!(client)
      path = "/v1/invoices/#{id}"

      %{"data" => %{"updated_at" => ts}} =
        build_conn() |> bearer_auth(client) |> get(path) |> json_response(200)

      build_conn()
      |> bearer_auth(client)
      |> post(path <> "/post", %{"expected_updated_at" => "old"})
      |> json_response(409)

      key = Ecto.UUID.generate()

      for _ <- 1..2 do
        result =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header("idempotency-key", key)
          |> post(path <> "/post", %{"expected_updated_at" => ts})
          |> json_response(200)

        assert result["data"]["status"] == "approved"
      end

      # The key covers the reviewed timestamp, not only the invoice.
      assert %{"code" => "idempotency_key_conflict"} =
               build_conn()
               |> bearer_auth(client)
               |> put_req_header("idempotency-key", key)
               |> post(path <> "/post", %{"expected_updated_at" => "old"})
               |> json_response(409)

      build_conn()
      |> bearer_auth(client)
      |> post(path <> "/post", %{"expected_updated_at" => ts})
      |> json_response(409)
    end
  end

  describe "GET /v1/invoices" do
    test "returns empty list when no invoices", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns invoices list", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)

      _invoice =
        invoice_fixture(client.tenant, %{
          customer_id: customer.id,
          total_amount: Decimal.new("100.00"),
          document_date: ~D[2026-04-01],
          effective_date: ~D[2026-04-15]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices")

      assert %{
               "object" => "list",
               "data" => [invoice],
               "pagination" => _
             } = json_response(conn, 200)

      assert invoice["object"] == "invoice"
      assert String.starts_with?(invoice["data"]["document_number"], "INV-")
      assert invoice["data"]["currency"] == "USD"
      assert invoice["data"]["status"] == "draft"
      assert invoice["data"]["document_date"] == "2026-04-01"
      assert invoice["data"]["effective_date"] == "2026-04-15"
      assert invoice["data"]["lines"] == []
      assert invoice["data"]["total_amount"] == "100.00"
      assert invoice["data"]["subtotal"] == "100.00"
      assert invoice["data"]["tax_amount"] == "0"
      assert invoice["data"]["discount_amount"] == "0"
      refute Map.has_key?(invoice["data"], "totals")
      assert invoice["data"]["customer"]["name"] == customer.name
      assert invoice["data"]["customer"]["id"] == customer.source_id
    end

    test "returns payload-backed rollups from the latest version", %{conn: conn} do
      client = api_client_fixture()

      invoice =
        invoice_fixture(client.tenant, %{
          total_amount: Decimal.new("117.00")
        })

      {:ok, _version} =
        create_version_from_payload(client.tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => Decimal.new("117.00"),
          "status" => "draft",
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "subtotal" => "100.00",
                "tax" => "20.00",
                "discount" => "3.00",
                "total" => "117.00",
                "currency" => "USD"
              }
            }
          }
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices")

      assert %{"data" => [result]} = json_response(conn, 200)
      assert result["data"]["subtotal"] == "100.00"
      assert result["data"]["tax_amount"] == "20.00"
      assert result["data"]["discount_amount"] == "3.00"
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()

      _draft =
        invoice_fixture(client.tenant, %{approval_status: "draft", document_number: "INV-DRAFT"})

      _paid =
        invoice_fixture(client.tenant, %{
          approval_status: "approved",
          payment_status: "paid",
          document_number: "INV-PAID"
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices?status=draft")

      assert %{"data" => invoices} = json_response(conn, 200)
      assert length(invoices) == 1
      assert hd(invoices)["data"]["status"] == "draft"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for i <- 1..3 do
        invoice_fixture(client.tenant, %{document_number: "INV-#{i}"})
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices?limit=2&page=1")

      assert %{
               "data" => invoices,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(invoices) == 2
    end

    test "sorts by the projected due date before paginating" do
      client = api_client_fixture()
      tenant = client.tenant
      legacy = invoice_fixture(tenant, %{due_date: ~D[2026-05-18]})
      revised = invoice_fixture(tenant, %{due_date: ~D[2026-05-16]})

      stored =
        invoice_fixture(tenant, %{document_date: ~D[2026-04-02], due_date: ~D[2026-05-18]})

      effective = invoice_fixture(tenant, %{effective_date: ~D[2026-05-17]})
      payload = %{"currency" => "USD", "total_amount" => "100.00", "status" => "draft"}

      {:ok, _} =
        create_version_from_payload(
          tenant.id,
          revised.id,
          "finance.invoice",
          Map.put(payload, "due_at", "2026-05-20T12:30:00Z")
        )

      {:ok, _} = create_version_from_payload(tenant.id, stored.id, "finance.invoice", payload)

      first = invoice_page(client, %{sort: "due_date,-document_date", limit: 2})
      second = invoice_page(client, %{sort: "due_date,-document_date", limit: 2, page: 2})

      assert first["pagination"]["total_count"] == 4
      assert first["pagination"]["has_more"]
      refute second["pagination"]["has_more"]

      assert Enum.map(first["data"] ++ second["data"], &{&1["id"], &1["data"]["due_at"]}) == [
               {effective.id, "2026-05-17"},
               {stored.id, "2026-05-18"},
               {legacy.id, "2026-05-18"},
               {revised.id, "2026-05-20T12:30:00Z"}
             ]

      descending = invoice_page(client, %{sort: "-due_date,document_date"})

      assert Enum.map(descending["data"], & &1["id"]) == [
               revised.id,
               legacy.id,
               stored.id,
               effective.id
             ]

      default = invoice_page(client, %{})

      assert Enum.map(default["data"], & &1["id"]) == [
               effective.id,
               stored.id,
               revised.id,
               legacy.id
             ]
    end

    test "rejects invalid filters", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices?start_date=not-a-date")

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{"start_date" => _}
             } = json_response(conn, 422)
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/invoices")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/invoices/:id" do
    test "returns a single invoice", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)

      invoice =
        invoice_fixture(client.tenant, %{
          customer_id: customer.id,
          total_amount: Decimal.new("100.00"),
          document_date: ~D[2026-04-01],
          effective_date: ~D[2026-04-15]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices/#{invoice.id}")

      response = json_response(conn, 200)
      assert response["object"] == "invoice"
      assert response["id"] == invoice.id
      assert String.starts_with?(response["data"]["document_number"], "INV-")
      assert response["data"]["currency"] == "USD"
      assert response["data"]["status"] == "draft"
      assert response["data"]["document_date"] == "2026-04-01"
      assert response["data"]["effective_date"] == "2026-04-15"
      assert response["data"]["customer"]["name"] == customer.name
      assert response["data"]["total_amount"] == "100.00"
      assert response["data"]["subtotal"] == "100.00"
      assert response["data"]["tax_amount"] == "0"
      assert response["data"]["discount_amount"] == "0"
      refute Map.has_key?(response["data"], "totals")
      assert response["data"]["lines"] == []
    end

    test "returns payload-backed rollups from the latest version", %{conn: conn} do
      client = api_client_fixture()

      invoice =
        invoice_fixture(client.tenant, %{
          total_amount: Decimal.new("117.00")
        })

      {:ok, _version} =
        create_version_from_payload(client.tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => Decimal.new("117.00"),
          "status" => "draft",
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "subtotal" => "100.00",
                "tax" => "20.00",
                "discount" => "3.00",
                "total" => "117.00",
                "currency" => "USD"
              }
            }
          }
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices/#{invoice.id}")

      response = json_response(conn, 200)
      assert response["data"]["subtotal"] == "100.00"
      assert response["data"]["tax_amount"] == "20.00"
      assert response["data"]["discount_amount"] == "3.00"
    end

    test "returns 404 for non-existent invoice", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/invoices/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/invoices" do
    test "creates a dated invoice without rewriting caller totals",
         %{
           conn: conn
         } do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices", %{
          "invoice_id" => "INV-CALC-DATE-1",
          "currency" => "USD",
          "total_amount" => "95.00",
          "document_date" => "2026-07-10",
          "issued_at" => "2026-07-10T12:30:00Z",
          "due_at" => "2026-08-09T12:30:00Z",
          "lines" => [
            %{
              "line_ref" => "subscription",
              "line_type" => "product",
              "description" => "Subscription",
              "amount" => "95.00",
              "quantity" => "1",
              "unit_amount" => "100.00",
              "discount_amount" => "5.00"
            }
          ]
        })

      response = json_response(conn, 201)
      assert response["data"]["total_amount"] == "95.00"
      assert response["data"]["document_date"] == "2026-07-10"
      assert Enum.map(response["data"]["lines"], & &1["line_type"]) == ["product"]

      receipt_conn =
        recycle(conn)
        |> bearer_auth(client)
        |> post("/v1/sales_receipts", %{
          "receipt_id" => "SR-ADDRESS-ONLY-1",
          "currency" => "USD",
          "total_amount" => "95.00",
          "receipt_date" => "2026-07-10",
          "line_items" => [
            %{
              "line_ref" => "subscription",
              "line_type" => "product",
              "description" => "Subscription",
              "amount" => "95.00",
              "quantity" => "1",
              "unit_amount" => "95.00"
            }
          ]
        })

      receipt = json_response(receipt_conn, 201)
      assert receipt["data"]["total_amount"] == "95.00"
      assert Enum.map(receipt["data"]["lines"], & &1["line_type"]) == ["product"]
    end

    test "retired tax provider settings fail closed for invoice and sales-receipt API writes", %{
      conn: conn
    } do
      client = api_client_fixture()

      {:ok, _tenant} =
        Backfill.Tenants.update_tenant(client.tenant, %{
          calculation_settings: %{
            "providers" => %{"tax" => "api-tax-test"},
            "provider_connections" => %{"tax" => Ecto.UUID.generate()}
          }
        })

      invoice_conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices", %{
          "invoice_id" => "INV-API-TAX-1",
          "currency" => "USD",
          "total_amount" => "100.00",
          "issued_at" => "2026-07-10T12:30:00Z",
          "lines" => [
            %{
              "line_ref" => "subscription",
              "line_type" => "product",
              "description" => "Subscription",
              "amount" => "100.00",
              "quantity" => "1",
              "unit_amount" => "100.00"
            }
          ]
        })

      assert json_response(invoice_conn, 422)["details"] == [
               %{
                 "code" => "retired_calculation_provider",
                 "message" =>
                   "This document uses a retired calculation provider. Review its saved tax and shipping amounts before editing."
               }
             ]

      receipt_conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/sales_receipts", %{
          "receipt_id" => "SR-API-TAX-1",
          "currency" => "USD",
          "total_amount" => "100.00",
          "receipt_date" => "2026-07-10",
          "line_items" => [
            %{
              "line_ref" => "subscription",
              "line_type" => "product",
              "description" => "Subscription",
              "amount" => "100.00",
              "quantity" => "1",
              "unit_amount" => "100.00"
            }
          ]
        })

      assert json_response(receipt_conn, 422)["details"] == [
               %{
                 "code" => "retired_calculation_provider",
                 "message" =>
                   "This document uses a retired calculation provider. Review its saved tax and shipping amounts before editing."
               }
             ]
    end

    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end
  end

  describe "PUT /v1/invoices/:id" do
    test "preserves omitted lists and clears lines and discounts on explicit empty lists", %{
      conn: conn
    } do
      client = api_client_fixture()

      invoice_id =
        create_api_invoice!(client, "draft", %{"discount_details" => [%{"amount" => "0"}]})

      path = "/v1/invoices/#{invoice_id}"
      conn = bearer_auth(conn, client)

      assert %{"data" => %{"lines" => [_], "discount_details" => [_]}} =
               conn |> put(path, %{"memo" => "Keep lines"}) |> json_response(200)

      edits = %{"lines" => [], "discount_details" => []}

      assert %{"data" => %{"lines" => [], "discount_details" => []}} =
               conn |> put(path, edits) |> json_response(200)

      assert %{"data" => %{"lines" => [], "discount_details" => []}} =
               conn |> get(path) |> json_response(200)
    end
  end

  describe "invoice lifecycle endpoints" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})
      invoice = invoice_fixture(client.tenant, %{approval_status: "draft"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices/#{invoice.id}/submit")

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "submits a draft invoice for approval", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices/#{invoice_id}/submit")

      response = json_response(conn, 200)
      assert response["object"] == "invoice"
      assert response["data"]["status"] == "pending_approval"
    end

    test "rejects a pending invoice", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client)

      build_conn()
      |> bearer_auth(client)
      |> post("/v1/invoices/#{invoice_id}/submit")
      |> json_response(200)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices/#{invoice_id}/reject")

      response = json_response(conn, 200)
      assert response["data"]["status"] == "rejected"
    end

    test "voids an invoice", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices/#{invoice_id}/void")

      response = json_response(conn, 200)
      assert response["data"]["status"] == "void"
    end

    test "returns 409 for an invalid lifecycle state", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client, "approved")

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/invoices/#{invoice_id}/submit")

      assert %{
               "status" => "error",
               "code" => "conflict",
               "message" => message
             } = json_response(conn, 409)

      assert message =~ "cannot submit"
    end

    test "returns 409 when an idempotency key is reused for a different action", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client)
      key = "invoice-lifecycle-command-reuse"

      conn
      |> bearer_auth(client)
      |> put_req_header("idempotency-key", key)
      |> post("/v1/invoices/#{invoice_id}/submit")
      |> json_response(200)

      reused =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/invoices/#{invoice_id}/approve")

      assert %{
               "status" => "error",
               "code" => "idempotency_key_conflict"
             } = json_response(reused, 409)
    end

    test "marks an invoice paid with the new and legacy aliases", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client)
      legacy_invoice_id = create_api_invoice!(client)

      conn
      |> bearer_auth(client)
      |> post("/v1/invoices/#{invoice_id}/mark_paid")
      |> json_response(200)

      build_conn()
      |> bearer_auth(client)
      |> post("/v1/invoices/#{legacy_invoice_id}/confirm")
      |> json_response(200)

      assert %{payment_status: :paid} =
               Ash.get!(Invoice, invoice_id, tenant: client.tenant.id, authorize?: false)

      assert %{payment_status: :paid} =
               Ash.get!(Invoice, legacy_invoice_id,
                 tenant: client.tenant.id,
                 authorize?: false
               )
    end

    test "keeps mark-paid and confirm draft-only with explicit conflicts" do
      client = api_client_fixture()

      for action <- ["mark_paid", "confirm"] do
        invoice_id = create_api_invoice!(client, "approved")

        conn =
          build_conn()
          |> bearer_auth(client)
          |> post("/v1/invoices/#{invoice_id}/#{action}")

        assert %{
                 "status" => "error",
                 "code" => "conflict",
                 "message" => message
               } = json_response(conn, 409)

        assert message =~ "cannot mark_paid"
      end
    end
  end

  describe "DELETE /v1/invoices/:id" do
    test "tombstones a draft invoice without physically deleting it", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/invoices/#{invoice_id}")

      response = json_response(conn, 200)
      assert response["object"] == "invoice"
      assert response["deleted"] == true
      assert response["tombstoned"] == true

      assert TenantRecords.get!(client.tenant.id, Invoice, invoice_id).approval_status == :void

      read_response =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/invoices/#{invoice_id}")
        |> json_response(200)

      assert read_response["id"] == invoice_id
      assert read_response["data"]["status"] == "void"
    end

    test "rejects deletion of an approved invoice marked paid", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client, "approved", %{"payment_status" => "paid"})

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/invoices/#{invoice_id}")

      assert %{"code" => "conflict", "message" => message} = json_response(conn, 409)
      assert message =~ "Remove payments or credits"

      invoice = TenantRecords.get!(client.tenant.id, Invoice, invoice_id)
      assert invoice.approval_status == :approved
      assert invoice.payment_status == :paid
    end

    test "returns 409 for a fresh delete command against an already-void invoice", %{conn: conn} do
      client = api_client_fixture()
      invoice_id = create_api_invoice!(client)

      conn
      |> bearer_auth(client)
      |> put_req_header("idempotency-key", "delete-invoice-first")
      |> delete("/v1/invoices/#{invoice_id}")
      |> json_response(200)

      retry_conn =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "delete-invoice-after-void")
        |> delete("/v1/invoices/#{invoice_id}")

      assert %{
               "status" => "error",
               "code" => "conflict",
               "message" => message
             } = json_response(retry_conn, 409)

      assert message =~ "cannot delete"
    end

    test "returns 404 for non-existent invoice", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/invoices/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  defp create_api_invoice!(client, status \\ "draft", attrs \\ %{}) do
    source_id = "api-lifecycle-invoice-#{System.unique_integer([:positive])}"

    conn =
      build_conn()
      |> bearer_auth(client)
      |> put_req_header(
        "idempotency-key",
        "create-lifecycle-#{System.unique_integer([:positive])}"
      )
      |> post(
        "/v1/invoices",
        Map.merge(
          %{
            "invoice_id" => source_id,
            "currency" => "USD",
            "total_amount" => "100.00",
            "status" => status,
            "document_date" => "2026-07-23",
            "issued_at" => "2026-07-23T12:00:00Z",
            "lines" => [
              %{
                "line_ref" => "api-lifecycle-line",
                "description" => "API lifecycle invoice",
                "amount" => "100.00"
              }
            ]
          },
          attrs
        )
      )

    json_response(conn, 201)["id"]
  end

  defp invoice_page(client, params) do
    build_conn()
    |> bearer_auth(client)
    |> get("/v1/invoices", params)
    |> json_response(200)
  end

  defp invoice_fixture(tenant, attrs) do
    {:ok, invoice} =
      Ash.create(
        Invoice,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "test-inv-#{System.unique_integer([:positive])}",
            document_number: "INV-#{System.unique_integer([:positive])}",
            document_type: "invoice",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            document_date: ~D[2026-04-01],
            recorded_at: ~U[2026-04-01 00:00:00Z],
            approval_status: "draft"
          },
          attrs
        ),
        action: :create,
        tenant: tenant.id,
        authorize?: false
      )

    invoice
  end

  defp customer_fixture(tenant, attrs \\ %{}) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical:
            Map.merge(
              %{
                "source_id" => "test-cust-#{System.unique_integer([:positive])}",
                "source_system" => "test",
                "name" => "Test Customer",
                "currency" => "USD"
              },
              attrs
            )
        },
        tenant: tenant.id,
        authorize?: false
      )

    customer
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end

  defp create_version_from_payload(tenant_id, document_id, document_type, payload) do
    payload_hash =
      :crypto.hash(
        :sha256,
        "#{document_id}-#{document_type}-#{System.unique_integer([:positive])}"
      )
      |> Base.encode16(case: :lower)

    canonical = %{
      total_amount: payload["total_amount"],
      currency: payload["currency"],
      status: payload["status"],
      issued_at: ~U[2026-04-20 12:00:00Z]
    }

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create_from_canonical,
      %{
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: document_type,
        canonical: canonical,
        payload_map: payload,
        payload_hash: payload_hash
      },
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end
end

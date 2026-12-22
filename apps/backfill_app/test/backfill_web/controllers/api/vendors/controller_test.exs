# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Vendors.ControllerTest do
  use BackfillWeb.ConnCase, async: true
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.ApiClientsFixtures

  alias Backfill.ApiClients
  alias Backfill.ApiClients.IdempotencyRecord
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Repo
  alias Backfill.Resources.Finance.Vendor
  alias Backfill.TenantContext

  describe "vendor response privacy" do
    test "editing returned metadata preserves the hidden TIN suffix on update and resync", %{
      conn: conn
    } do
      client = api_client_fixture()
      conn = bearer_auth(conn, client)
      identity = %{"vendor_id" => Ecto.UUID.generate(), "name" => "Directory vendor"}
      original = %{"tax_id_last4" => "0642", "is_1099" => true, "old" => "remove"}

      created =
        conn |> post("/v1/vendors", Map.put(identity, "metadata", original)) |> json_response(201)

      id = created["id"]
      path = "/v1/vendors/#{id}"
      fetched = conn |> get(path) |> json_response(200)
      public = Jason.decode!(fetched["data"]["metadata"])
      assert public == Map.delete(original, "tax_id_last4")

      edited = public |> Map.delete("old") |> Map.put("region", "west")
      updated = conn |> put(path, %{"metadata" => edited}) |> json_response(200)
      assert Jason.decode!(updated["data"]["metadata"]) == edited
      stored = Ledger.get_canonical_vendor!(id, tenant: client.tenant.id)
      assert stored.metadata == Map.put(edited, "tax_id_last4", "0642")

      synced = Map.put(edited, "region", "east")

      response =
        conn |> post("/v1/vendors", Map.put(identity, "metadata", synced)) |> json_response(201)

      assert response["id"] == id
      assert Jason.decode!(response["data"]["metadata"]) == synced

      assert Ledger.get_canonical_vendor!(id, tenant: client.tenant.id).metadata ==
               Map.put(synced, "tax_id_last4", "0642")

      conn |> put(path, %{"metadata" => %{"tax_id_last4" => "0521"}}) |> json_response(200)

      assert Ledger.get_canonical_vendor!(id, tenant: client.tenant.id).metadata == %{
               "tax_id_last4" => "0521"
             }

      # The suffix is now the only stored key, so a round trip sends an empty object.
      public =
        conn |> get(path) |> json_response(200) |> get_in(["data", "metadata"]) |> Jason.decode!()

      assert public == %{}
      conn |> put(path, %{"metadata" => public}) |> json_response(200)

      assert Ledger.get_canonical_vendor!(id, tenant: client.tenant.id).metadata == %{
               "tax_id_last4" => "0521"
             }
    end

    test "create, show, list and update keep tax IDs private and preserve unrelated metadata", %{
      conn: conn
    } do
      client = api_client_fixture()
      conn = bearer_auth(conn, client)
      tax_ids = [%{"value" => "000000001"}, %{"number" => "000000002"}]

      metadata = %{
        "is_1099" => true,
        "tax_ids" => [%{"value" => "000000003"}],
        "other" => [%{"tax_id_number" => "000000004", "label" => "retained"}],
        "taxIds" => [%{"value" => "000000011"}],
        "imported" => Jason.encode!(%{"TaX-Id-Number" => "000000012", "region" => "west"})
      }

      created =
        conn
        |> post("/v1/vendors", %{"name" => "Test", "tax_ids" => tax_ids, "metadata" => metadata})
        |> json_response(201)

      id = created["id"]
      path = "/v1/vendors/#{id}"
      shown = conn |> get(path) |> json_response(200)
      [listed] = (conn |> get("/v1/vendors") |> json_response(200))["data"]
      updated = conn |> put(path, %{"name" => "Changed"}) |> json_response(200)

      for response <- [created, shown, listed, updated] do
        assert %{"data" => %{"tax_ids" => nil, "metadata" => public_metadata}} = response

        refute String.contains?(
                 Jason.encode!(response),
                 ~w(000000001 000000002 000000003 000000004 000000011 000000012)
               )

        assert Jason.decode!(public_metadata) == %{
                 "is_1099" => true,
                 "imported" => Jason.encode!(%{"region" => "west"}),
                 "other" => [%{"label" => "retained"}]
               }
      end

      vendor = Ledger.get_canonical_vendor!(id, tenant: client.tenant.id)
      assert vendor.tax_ids == tax_ids
      assert vendor.metadata == metadata
    end

    test "a write-only sync cannot retrieve retained details from the response or retry cache", %{
      conn: conn
    } do
      owner = api_client_fixture()
      writer = api_client_fixture(%{tenant: owner.tenant, scopes: ["finance:write"]})
      params = %{"vendor_id" => Ecto.UUID.generate(), "name" => "Supplier"}
      tax_ids = [%{"value" => "000000005"}]
      metadata = %{"note" => "private note", "tax_id" => "000000006"}

      %{"id" => id} =
        conn
        |> bearer_auth(owner)
        |> post("/v1/vendors", Map.merge(params, %{"tax_ids" => tax_ids, "metadata" => metadata}))
        |> json_response(201)

      sync =
        conn |> bearer_auth(writer) |> put_req_header("idempotency-key", Ecto.UUID.generate())

      first = post(sync, "/v1/vendors", params)

      assert %{"id" => ^id, "data" => %{"tax_ids" => nil, "metadata" => nil}} =
               json_response(first, 201)

      refute String.contains?(first.resp_body, ["000000005", "000000006", "private note"])
      assert cached_response(writer).response_body == first.resp_body

      retry = post(sync, "/v1/vendors", params)
      assert get_resp_header(retry, "idempotency-replayed") == ["true"]
      assert response(retry, 201) == first.resp_body
      vendor = Ledger.get_canonical_vendor!(id, tenant: owner.tenant.id)
      assert vendor.tax_ids == tax_ids
      assert vendor.metadata == metadata

      replacement = Map.put(params, "metadata", %{"region" => "west"})

      result =
        conn |> bearer_auth(writer) |> post("/v1/vendors", replacement) |> json_response(201)

      assert %{"id" => ^id, "data" => %{"metadata" => nil}} = result

      assert Ledger.get_canonical_vendor!(id, tenant: owner.tenant.id).metadata ==
               %{"region" => "west", "tax_id" => "000000006"}
    end

    test "retries filter vendor responses cached before the privacy fix", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn |> bearer_auth(client) |> put_req_header("idempotency-key", Ecto.UUID.generate())

      params = %{"name" => "Legacy"}
      created = conn |> post("/v1/vendors", params) |> json_response(201)

      legacy =
        created
        |> put_in(["data", "tax_ids"], Jason.encode!([%{"value" => "000000007"}]))
        |> put_in(
          ["data", "metadata"],
          Jason.encode!(%{"taxIdNumber" => "000000008", "is_1099" => true})
        )

      cache_legacy_response(client, legacy)

      replay = post(conn, "/v1/vendors", params)
      assert get_resp_header(replay, "idempotency-replayed") == ["true"]
      assert %{"data" => %{"tax_ids" => nil, "metadata" => metadata}} = json_response(replay, 201)
      assert Jason.decode!(metadata) == %{"is_1099" => true}
      refute String.contains?(replay.resp_body, ~w(000000007 000000008))
      assert cached_response(client).response_body == replay.resp_body

      assert {:ok, _} = ApiClients.update_api_client(client, %{scopes: ["finance:write"]})
      restricted = post(conn, "/v1/vendors", params)
      assert get_resp_header(restricted, "idempotency-replayed") == ["true"]
      assert %{"data" => %{"tax_ids" => nil, "metadata" => nil}} = json_response(restricted, 201)
    end

    test "invalid values are absent from validation errors and saved retries", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn |> bearer_auth(client) |> put_req_header("idempotency-key", Ecto.UUID.generate())

      params = %{"name" => "Invalid", "tax_ids" => "000000009", "metadata" => "000000010"}
      invalid = post(conn, "/v1/vendors", params)
      assert %{"details" => %{"tax_ids" => _, "metadata" => _}} = json_response(invalid, 422)
      refute String.contains?(invalid.resp_body, ~w(000000009 000000010))
      assert cached_response(client).response_body == invalid.resp_body

      legacy =
        json_response(invalid, 422)
        |> put_in(["details", "tax_ids"], ["invalid JSON: 000000009"])
        |> Map.put("errors", [%{"field" => "tax_ids", "message" => ["invalid JSON: 000000009"]}])

      cache_legacy_response(client, legacy)
      replay = post(conn, "/v1/vendors", params)
      assert get_resp_header(replay, "idempotency-replayed") == ["true"]
      assert json_response(replay, 422)["details"] == json_response(invalid, 422)["details"]
      refute String.contains?(replay.resp_body, ~w(000000009 000000010))
    end
  end

  describe "GET /v1/vendors" do
    test "returns empty list when no vendors", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/vendors")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns vendors list", %{conn: conn} do
      client = api_client_fixture()
      _vendor = vendor_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/vendors")

      assert %{
               "object" => "list",
               "data" => [vendor],
               "pagination" => _
             } = json_response(conn, 200)

      assert vendor["object"] == "vendor"
      assert vendor["data"]["name"] == "Test Vendor"
    end

    test "filters by name", %{conn: conn} do
      client = api_client_fixture()
      _acme = vendor_fixture(client.tenant, %{name: "Acme Corp"})
      _globex = vendor_fixture(client.tenant, %{name: "Globex Inc"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/vendors?name=Acme")

      assert %{"data" => vendors} = json_response(conn, 200)
      assert length(vendors) == 1
      assert hd(vendors)["data"]["name"] == "Acme Corp"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for i <- 1..3 do
        vendor_fixture(client.tenant, %{name: "Vendor #{i}"})
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/vendors?limit=2&page=1")

      assert %{
               "data" => vendors,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(vendors) == 2
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/vendors")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/vendors/:id" do
    test "returns a single vendor", %{conn: conn} do
      client = api_client_fixture()
      vendor = vendor_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/vendors/#{vendor.id}")

      response = json_response(conn, 200)
      assert response["object"] == "vendor"
      assert response["id"] == vendor.id
      assert response["data"]["name"] == "Test Vendor"
    end

    test "returns 404 for non-existent vendor", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/vendors/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/vendors" do
    test "resyncing the same vendor preserves omitted tax fields and honors explicit lists", %{
      conn: conn
    } do
      client = api_client_fixture()
      conn = bearer_auth(conn, client)
      opts = [tenant: client.tenant.id]
      identity = %{"vendor_id" => Ecto.UUID.generate(), "name" => "Original"}
      tax_ids = [%{"type" => "ein", "value" => "00-0000001"}]

      metadata = %{"is_1099" => true, "w9_on_file" => true, "tax_id_last4" => "0002"}

      %{"id" => id} =
        conn
        |> post(
          "/v1/vendors",
          Map.merge(identity, %{"tax_ids" => tax_ids, "metadata" => metadata})
        )
        |> json_response(201)

      # The API surface only accepts the list. Seed a structured TIN on the
      # same vendor, as a separate canonical import can do.
      vendor = Ledger.get_canonical_vendor!(id, opts)
      assert vendor.tax_ids == tax_ids

      vendor
      |> Ash.Changeset.for_update(
        :update,
        %{tax_id_number: "00-0000002", tax_id_type: :ein},
        opts
      )
      |> Ash.update!()

      sync = Map.put(identity, "name", "Synced")
      response = conn |> post("/v1/vendors", sync) |> json_response(201)
      assert response["id"] == id
      refute Map.has_key?(response["data"], "tax_id_number")
      refute Map.has_key?(response["data"], "tax_id_type")

      assert [updated] = Ledger.list_canonical_vendors!(opts)
      assert updated.name == "Synced"
      assert updated.tax_id_number == "000000002"
      assert updated.tax_id_type == :ein
      assert updated.tax_ids == tax_ids
      assert updated.metadata == metadata

      for replacement <- [[%{"type" => "ein", "value" => "00-0000003"}], []] do
        response =
          conn
          |> post("/v1/vendors", Map.put(sync, "tax_ids", replacement))
          |> json_response(201)

        assert response["id"] == id
        stored = Ledger.get_canonical_vendor!(id, opts)
        assert stored.tax_ids == replacement
        assert stored.tax_id_number == "000000002"
        assert stored.tax_id_type == :ein
      end

      conn |> post("/v1/vendors", Map.put(sync, "metadata", %{})) |> json_response(201)
      assert Ledger.get_canonical_vendor!(id, opts).metadata == %{"tax_id_last4" => "0002"}
    end

    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/vendors", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "creates a vendor with foundation fields", %{conn: conn} do
      client = api_client_fixture()
      default_expense_account_id = Ecto.UUID.generate()
      accounts_payable_account_id = Ecto.UUID.generate()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/vendors", %{
          "vendor_id" => "api-vendor-foundation",
          "name" => "API Vendor",
          "company_name" => "API Vendor LLC",
          "currency" => "USD",
          "default_expense_account_id" => default_expense_account_id,
          "accounts_payable_account_id" => accounts_payable_account_id,
          "category_ids" => ["preferred"]
        })

      response = json_response(conn, 201)
      assert response["object"] == "vendor"
      assert response["data"]["vendor_id"] == "api-vendor-foundation"
      assert response["data"]["name"] == "API Vendor"
      assert response["data"]["company_name"] == "API Vendor LLC"
      assert response["data"]["default_expense_account_id"] == default_expense_account_id
      assert response["data"]["accounts_payable_account_id"] == accounts_payable_account_id
      assert response["data"]["category_ids"] == ~s(["preferred"])
    end
  end

  describe "PUT /v1/vendors/:id" do
    test "keeps tax IDs out of audit jobs while recording the API client and name change", %{
      conn: conn
    } do
      client = api_client_fixture()
      conn = bearer_auth(conn, client)

      created =
        conn
        |> post("/v1/vendors", %{
          "name" => "Original",
          "tax_ids" => [%{"type" => "ssn", "value" => "000000001"}],
          "metadata" => %{"tax_ids" => [%{"number" => "000000002"}]}
        })
        |> json_response(201)

      id = created["id"]

      conn
      |> put("/v1/vendors/#{id}", %{
        "name" => "Updated",
        "metadata" => %{"tax_ids" => [%{"number" => "000000003"}]}
      })
      |> json_response(200)

      jobs = all_enqueued(worker: Backfill.Workers.AuditLogWorker, args: %{resource_id: id})
      assert Enum.sort(Enum.map(jobs, & &1.args["action"])) == ["vendor.ingest", "vendor.update"]

      for job <- jobs do
        assert job.args["actor_type"] == "api_client"
        assert job.args["actor_id"] == client.id
        refute String.contains?(Jason.encode!(job.args), ~w(000000001 000000002 000000003))
      end

      update = Enum.find(jobs, &(&1.args["action"] == "vendor.update"))

      assert update.args["metadata"]["changes"]["name"] == %{
               "from" => "Original",
               "to" => "Updated"
             }
    end

    test "an empty category list clears existing categories", %{conn: conn} do
      client = api_client_fixture()
      vendor = vendor_fixture(client.tenant, %{category_ids: ["preferred"]})

      response =
        conn
        |> bearer_auth(client)
        |> put("/v1/vendors/#{vendor.id}", %{"category_ids" => []})
        |> json_response(200)

      assert response["data"]["category_ids"] == "[]"
    end

    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/vendors/#{Ecto.UUID.generate()}", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "updates vendor address in the update action", %{conn: conn} do
      client = api_client_fixture()
      vendor = vendor_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/vendors/#{vendor.id}", %{
          "address" => %{
            "line1" => "500 Vendor Ave",
            "city" => "Denver",
            "state" => "CO",
            "postal_code" => "80202"
          }
        })

      assert %{"object" => "vendor"} = json_response(conn, 200)

      assert {:ok, [billing]} =
               Finance.get_default_billing_address("vendor", vendor.id, tenant: client.tenant.id)

      assert billing.line1 == "500 Vendor Ave"
      assert billing.city == "Denver"
      assert billing.postal_code == "80202"
    end

    test "updates vendor foundation fields", %{conn: conn} do
      client = api_client_fixture()
      vendor = vendor_fixture(client.tenant)
      default_expense_account_id = Ecto.UUID.generate()
      accounts_payable_account_id = Ecto.UUID.generate()

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/vendors/#{vendor.id}", %{
          "company_name" => "Updated Vendor LLC",
          "default_expense_account_id" => default_expense_account_id,
          "accounts_payable_account_id" => accounts_payable_account_id,
          "category_ids" => ["strategic"]
        })

      response = json_response(conn, 200)
      assert response["object"] == "vendor"
      assert response["data"]["company_name"] == "Updated Vendor LLC"
      assert response["data"]["default_expense_account_id"] == default_expense_account_id
      assert response["data"]["accounts_payable_account_id"] == accounts_payable_account_id
      assert response["data"]["category_ids"] == ~s(["strategic"])
    end
  end

  describe "DELETE /v1/vendors/:id" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/vendors/#{Ecto.UUID.generate()}")

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "deletes a vendor", %{conn: conn} do
      client = api_client_fixture()
      vendor = vendor_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/vendors/#{vendor.id}")

      response = json_response(conn, 200)
      assert response["deleted"] == true
    end

    test "returns 404 for non-existent vendor", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/vendors/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  defp vendor_fixture(tenant, attrs \\ %{}) do
    {:ok, vendor} =
      Ash.create(
        Vendor,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "test-vendor-#{System.unique_integer([:positive])}",
            name: "Test Vendor",
            currency: "USD"
          },
          attrs
        ),
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    vendor
  end

  defp cached_response(client) do
    TenantContext.with(client.tenant.id, fn ->
      Repo.get_by!(IdempotencyRecord, tenant_id: client.tenant.id, api_client_id: client.id)
    end)
  end

  defp cache_legacy_response(client, body) do
    cached = cached_response(client)

    assert {:ok, _} =
             ApiClients.complete_idempotency_record(cached, %{
               status: cached.response_status,
               headers: cached.response_headers,
               body: Jason.encode!(body)
             })
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

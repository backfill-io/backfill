# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.CsvExportDownloadControllerTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.AccountsFixtures
  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures
  import Ecto.Query, only: [from: 2]

  alias Backfill.ApiClients.ApiClient
  alias Backfill.Contracts.Surface.CustomerProjectionMetadata
  alias Backfill.Domains.Platform
  alias Backfill.Repo
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads

  setup do
    tenant = tenant_fixture()

    base_dir = Path.join(System.tmp_dir!(), "backfill_csv_exports_test_#{tenant.id}")
    File.mkdir_p!(Path.join([base_dir, tenant.id]))
    on_exit(fn -> File.rm_rf!(base_dir) end)

    _dest =
      Platform.create_destination!(
        %{
          tenant_id: tenant.id,
          destination_type: "csv_export",
          enabled: true,
          config: %{"base_dir" => base_dir}
        },
        tenant: tenant.id
      )

    # Configure the CSV export base dir so find_existing_file_path can locate test files
    prev = Application.get_env(:backfill_core, :csv_export_base_dir)
    Application.put_env(:backfill_core, :csv_export_base_dir, base_dir)
    on_exit(fn -> Application.put_env(:backfill_core, :csv_export_base_dir, prev) end)

    {:ok, tenant: tenant, base_dir: base_dir}
  end

  test "API download returns csv for authenticated admin", %{
    conn: conn,
    tenant: tenant,
    base_dir: base_dir
  } do
    export_id = Ecto.UUID.generate()
    filename = "journal_entries_export_#{export_id}.csv"
    file_path = Path.join([base_dir, tenant.id, filename])
    File.write!(file_path, "a,b\n1,2\n")

    {user, _tenant, tenant_user} = user_with_tenant_fixture(%{tenant: tenant})

    conn =
      conn
      |> log_in_user(user, tenant, tenant_user)
      |> get("/csv_exports/#{export_id}/download?tenant_id=#{tenant.id}")

    assert response(conn, 200) =~ "a,b"
    assert get_resp_header(conn, "content-disposition") != []
  end

  test "API download rejects tenant_id that does not match authenticated tenant", %{
    conn: conn,
    tenant: tenant,
    base_dir: base_dir
  } do
    {user, _tenant, tenant_user} = user_with_tenant_fixture(%{tenant: tenant})
    other_tenant = tenant_fixture()

    File.mkdir_p!(Path.join([base_dir, other_tenant.id]))

    export_id = Ecto.UUID.generate()
    filename = "journal_entries_export_#{export_id}.csv"
    file_path = Path.join([base_dir, other_tenant.id, filename])
    File.write!(file_path, "secret,values\n1,2\n")

    conn =
      conn
      |> log_in_user(user, tenant, tenant_user)
      |> get("/csv_exports/#{export_id}/download?tenant_id=#{other_tenant.id}")

    assert json_response(conn, 403) == %{"error" => "tenant mismatch"}
  end

  test "presigned download returns csv without session", %{
    conn: conn,
    tenant: tenant,
    base_dir: base_dir
  } do
    export_id = Ecto.UUID.generate()
    filename = "journal_entries_export_#{export_id}.csv"
    file_path = Path.join([base_dir, tenant.id, filename])
    File.write!(file_path, "a,b\n1,2\n")

    token = ExportDownloads.sign_token!(tenant.id, export_id)

    conn = get(conn, "/downloads/csv_exports/#{export_id}?token=#{token}")
    assert response(conn, 200) =~ "a,b"
    assert get_resp_header(conn, "content-disposition") != []
  end

  for directory <- ~w(customer vendor) do
    test "a signed link cannot serve an older #{directory} CSV containing private fields", ctx do
      directory = unquote(directory)
      id = Ecto.UUID.generate()
      name = "#{directory}s_#{id}.csv"
      path = Path.join([ctx.base_dir, ctx.tenant.id, name])

      File.write!(
        path,
        "#{directory}_id,name,tax_ids,metadata\n1,Example,000000001,private-note\n"
      )

      url = ExportDownloads.download_url(ctx.tenant.id, id, name)
      assert response(get(ctx.conn, url), 410) == "Please export the #{directory} list again."
    end
  end

  test "directory downloads reject links to another tenant's file under the export root", ctx do
    id = Ecto.UUID.generate()
    name = "customers_#{id}.csv"
    other_dir = Path.join(ctx.base_dir, Ecto.UUID.generate())
    File.mkdir_p!(other_dir)
    target = Path.join(other_dir, name)
    headers = CustomerProjectionMetadata.csv_headers()
    File.write!(target, Backfill.Csv.encode_row(headers) <> "\n")
    File.ln_s!(target, Path.join([ctx.base_dir, ctx.tenant.id, name]))

    url = ExportDownloads.download_url(ctx.tenant.id, id, name)
    assert response(get(ctx.conn, url), 403) == "invalid token"
  end

  test "a link with a different target name cannot bypass the directory header check", ctx do
    id = Ecto.UUID.generate()
    name = "vendors_#{id}.csv"
    target = Path.join([ctx.base_dir, ctx.tenant.id, "other.csv"])
    File.write!(target, "vendor_id,name,tax_ids\n")
    File.ln_s!(target, Path.join([ctx.base_dir, ctx.tenant.id, name]))

    url = ExportDownloads.download_url(ctx.tenant.id, id, name)
    assert response(get(ctx.conn, url), 404) == "export not ready"
  end

  test "already issued PDF links use the original stored filename", ctx do
    export_id = Ecto.UUID.generate()
    file_name = "reconciliation_#{export_id}.pdf"
    File.write!(Path.join([ctx.base_dir, ctx.tenant.id, file_name]), "%PDF-original")

    token =
      Phoenix.Token.sign(BackfillWeb.Endpoint, Backfill.TokenSalts.salt!(:pdf_export_download), %{
        tenant_id: ctx.tenant.id,
        export_id: export_id,
        file_name: file_name
      })

    download = get(ctx.conn, ~p"/downloads/pdf_exports/#{export_id}?token=#{token}")
    assert response(download, 200) == "%PDF-original"
    assert [header] = get_resp_header(download, "content-disposition")
    assert header =~ ~s(filename="#{file_name}")
  end

  test "API keys require finance read permission for an existing journal export", %{
    conn: conn,
    tenant: tenant,
    base_dir: base_dir
  } do
    export_id = Ecto.UUID.generate()
    path = Path.join([base_dir, tenant.id, "journal_entries_export_#{export_id}.csv"])
    File.write!(path, "account,amount\nCash,100\n")

    for scopes <- [["finance:write"], ["reports:read"], ["reports:*"], []] do
      client = api_client_fixture(%{tenant: tenant, scopes: ["finance:write"]})

      Repo.with_tenant(tenant.id, fn ->
        assert {1, nil} =
                 from(api_client in ApiClient, where: api_client.id == ^client.id)
                 |> Repo.update_all(set: [scopes: scopes])
      end)

      denied =
        conn
        |> put_req_header("authorization", "Bearer #{client.token}")
        |> get("/csv_exports/#{export_id}/download?tenant_id=#{tenant.id}")

      assert json_response(denied, 403)["code"] == "forbidden"
    end

    for scopes <- [["finance:read"], ["finance:*"], ["*"]] do
      reader = api_client_fixture(%{tenant: tenant, scopes: scopes})

      allowed =
        conn
        |> put_req_header("authorization", "Bearer #{reader.token}")
        |> get("/csv_exports/#{export_id}/download?tenant_id=#{tenant.id}")

      assert response(allowed, 200) == "account,amount\nCash,100\n"
    end
  end

  test "API downloads require credentials", %{conn: conn, tenant: tenant} do
    export_id = Ecto.UUID.generate()
    conn = get(conn, "/csv_exports/#{export_id}/download?tenant_id=#{tenant.id}")
    assert json_response(conn, 401)["code"] == "unauthorized"
  end
end

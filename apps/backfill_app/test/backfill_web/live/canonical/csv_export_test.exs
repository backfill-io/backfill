# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CsvExportTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  import Phoenix.LiveViewTest

  alias Backfill.Accounts.Authentication
  alias Backfill.AccountsFixtures
  alias Backfill.Connectors.Csv.Parser

  alias Backfill.Contracts.Surface.{
    CustomerProjectionMetadata,
    InvoiceProjectionMetadata,
    PaymentProjectionMetadata,
    VendorProjectionMetadata
  }

  alias Backfill.Csv.ExportFile
  alias Backfill.Domains.{Finance, Platform}
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Customer, PurchaseOrder, Quote, Vendor}
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.CsvExportWorker
  alias BackfillWeb.ExportPath

  setup context do
    register_and_log_in_user(context, native_session: true)
  end

  for {scope, path, resource, party, legacy_key} <- [
        {:quotes, "/quotes", Quote, :customer_id, "customer_filter"},
        {:purchase_orders, "/purchase-orders", PurchaseOrder, :vendor_id, "vendor_filter"}
      ],
      {mode, count} <- [immediate: 1, queued: ExportFile.batch_size() + 1] do
    test "#{mode} #{scope} CSV keeps both #{party} and import_job_id", %{
      conn: conn,
      tenant: tenant
    } do
      party = unquote(party)
      party_id = Ecto.UUID.generate()
      job_id = Ecto.UUID.generate()
      count = unquote(count)
      params = %{Atom.to_string(party) => party_id, "import_job_id" => job_id}
      numbers = for n <- 1..count, do: "MATCH-#{n}"

      seed_orders(tenant.id, unquote(resource), {party, party_id}, job_id, numbers)
      {:ok, view, _} = live(conn, unquote(path) <> "?" <> URI.encode_query(params))
      render_click(element(view, "[phx-click=export_csv]"))
      finish_export(unquote(mode), params)
      assert_push_event(view, "download_url", %{url: url})
      export_path(tenant.id, unquote(scope), Path.basename(URI.parse(url).path))

      csv = conn |> get(url) |> response(200)
      {headers, rows} = Parser.preview(csv, limit: count + 1)
      column = Enum.find_index(headers, &(&1 == "document_number"))
      assert Enum.sort(Enum.map(rows, &Enum.at(&1, column))) == Enum.sort(numbers)

      legacy = %{unquote(legacy_key) => party_id, "import_job_id" => job_id}

      for filters <- [params, legacy] do
        saved = %{scope: unquote(scope), filters: filters}

        assert {:ok, %{rows: rows, total_count: ^count}} =
                 DatasetExecutor.execute(saved, tenant.id, limit: count)

        assert Enum.sort(Enum.map(rows, & &1["document_number"])) == Enum.sort(numbers)
      end
    end
  end

  for {party, resource, projection} <- [
        {"customer", Customer, CustomerProjectionMetadata},
        {"vendor", Vendor, VendorProjectionMetadata}
      ],
      {mode, count} <- [immediate: 1, queued: ExportFile.batch_size() + 1] do
    test "#{mode} #{party} directory download excludes tax IDs and raw metadata for a viewer", %{
      tenant: tenant
    } do
      party = unquote(party)
      count = unquote(count)
      seed_directory(tenant.id, unquote(resource), count)

      {user, _, membership} =
        AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant, role: :viewer})

      conn = log_in_user(build_conn(), user, tenant, membership, native_session: true)
      {:ok, view, _} = live(conn, "/#{party}s?source=api")
      render_click(element(view, "[phx-click=export_csv]"))
      finish_export(unquote(mode), %{"source" => "api"})
      assert_push_event(view, "download_url", %{url: url})
      export_path(tenant.id, "#{party}s", Path.basename(URI.parse(url).path))

      csv = conn |> get(url) |> response(200)
      {headers, rows} = Parser.preview(csv, limit: count + 1)
      refute String.contains?(csv, ~w(000000001 000000002 000000003 private-note))
      assert headers == unquote(projection).csv_headers()
      private_fields = ~w(tax_ids tax_id_number tax_id_last4 tax_exemption_certificate metadata)
      refute Enum.any?(headers, &(&1 in private_fields))
      assert length(rows) == count

      for row <- rows do
        entry = Map.new(Enum.zip(headers, row))
        assert "api-" <> number = entry["#{party}_id"]
        assert entry["name"] == "Example #{number}"
        assert entry["category_ids"] == ~s(["preferred"])
      end
    end
  end

  test "large invoice lists queue once and download the requested customer, sort and projected due dates",
       %{
         conn: conn,
         tenant: tenant,
         user: user,
         tenant_user: membership
       } do
    customer = customer(tenant)
    count = ExportFile.batch_size() + 1
    width = byte_size(Integer.to_string(count))
    seed_invoices(tenant.id, customer.id, count, width)
    {:ok, view, _} = live(conn, "/invoices?customer_id=#{customer.id}&sort=document_number:desc")
    button = element(view, "[phx-click=export_csv]")
    render_click(button)
    assert has_element?(view, "#flash-info", "Preparing CSV")
    render_click(button)
    assert [job] = all_enqueued(worker: CsvExportWorker)
    assert job.queue == "exports"
    assert job.args["tenant_id"] == tenant.id
    assert job.args["user_id"] == user.id
    assert job.args["membership_id"] == membership.id
    assert job.args["filters"]["customer_id"] == customer.id
    assert job.args["sort"] == ["document_number", "desc"]
    refute Map.has_key?(job.args, "actor")
    refute Map.has_key?(job.args, "user_token")
    path = export_path(tenant.id, "invoices", job.args["export_id"])
    refute File.exists?(path)

    assert :ok = perform_job(CsvExportWorker, job.args)
    assert_push_event(view, "download_url", %{url: url})
    assert has_element?(view, "#flash-success", "Exported #{count} records")
    refute has_element?(view, "#flash-info", "Preparing CSV")
    csv = conn |> get(url) |> response(200)
    [header | rows] = String.split(csv, "\n", trim: true)
    assert header == Backfill.Csv.encode_row(InvoiceProjectionMetadata.csv_headers())
    assert length(rows) == count
    assert hd(rows) =~ "INV-#{count}"
    assert List.last(rows) =~ "INV-#{String.pad_leading("1", width, "0")}"
    assert Enum.all?(rows, &String.contains?(&1, "2026-02-28"))
    assert Enum.all?(rows, &String.contains?(&1, customer.name))

    assert :ok = perform_job(CsvExportWorker, job.args, attempt: 2)
    assert File.read!(path) == csv
    assert [Path.basename(path)] == File.ls!(Path.dirname(path))
  end

  test "an expired session cannot receive a signed download", %{conn: conn, tenant: tenant} do
    seed_customers(tenant.id)
    {:ok, view, _} = live(conn, "/customers")
    render_click(element(view, "[phx-click=export_csv]"))
    assert [job] = all_enqueued(worker: CsvExportWorker)
    export_path(tenant.id, "customers", job.args["export_id"])

    :ok = Authentication.delete_session_token(Plug.Conn.get_session(conn, :user_token))
    assert :ok = perform_job(CsvExportWorker, job.args)
    assert_redirect(view, "/log-in")
    refute_push_event(view, "download_url", _)
  end

  test "a stale list count still queues all matching records", %{conn: conn, tenant: tenant} do
    {:ok, view, _} = live(conn, "/customers?source=api&sort=name:desc")
    seed_customers(tenant.id)
    render_click(element(view, "[phx-click=export_csv]"))
    assert [job] = all_enqueued(worker: CsvExportWorker)
    export_path(tenant.id, "customers", job.args["export_id"])
    assert :ok = perform_job(CsvExportWorker, job.args)
    assert_push_event(view, "download_url", %{url: url})

    [_header | rows] = conn |> get(url) |> response(200) |> String.split("\n", trim: true)
    assert length(rows) == ExportFile.batch_size() + 1
    refute Enum.any?(rows, &String.contains?(&1, "manual"))
    names = Enum.map(rows, &Enum.at(String.split(&1, ","), 1))
    assert names == Enum.sort(names, :desc)
  end

  test "revoked membership cancels a queued generic export without a download", %{
    conn: conn,
    tenant: tenant,
    tenant_user: membership
  } do
    seed_customers(tenant.id)
    {:ok, view, _} = live(conn, "/customers?source=api")
    render_click(element(view, "[phx-click=export_csv]"))
    assert [job] = all_enqueued(worker: CsvExportWorker)
    assert job.args["table"] == "customers"
    path = export_path(tenant.id, "customers", job.args["export_id"])

    assert :ok = Platform.destroy_tenant_user(membership, tenant: tenant.id)
    assert {:cancel, :unauthorized} = perform_job(CsvExportWorker, job.args)
    refute File.exists?(path)
    assert_redirect(view, "/log-in")
  end

  test "queued filters survive JSON and the worker reports final errors without signing a file",
       %{
         conn: conn,
         tenant: tenant
       } do
    seed_customers(tenant.id)
    {:ok, view, _} = live(conn, "/customers?source=api&sort=name:desc")
    render_click(element(view, "[phx-click=export_csv]"))
    assert [job] = all_enqueued(worker: CsvExportWorker)
    assert job.args["filters"]["source"] == "api"
    path = export_path(tenant.id, "customers", job.args["export_id"])

    invalid = %{job.args | "table" => "unknown"}
    assert {:error, KeyError} = perform_job(CsvExportWorker, invalid, attempt: 1)
    refute has_element?(view, "#flash-error", "CSV export failed")
    assert {:error, KeyError} = perform_job(CsvExportWorker, invalid, attempt: 2)
    assert has_element?(view, "#flash-error", "CSV export failed")
    refute File.exists?(path)
  end

  test "small payment downloads use the latest payload and projection headers", %{
    conn: conn,
    tenant: tenant
  } do
    customer = customer(tenant)

    Repo.with_tenant(tenant.id, fn ->
      Repo.query!(
        """
        WITH payment AS (
          INSERT INTO finance_payments (tenant_id, customer_id, source_system, source_id, status, currency, amount, occurred_at)
          VALUES ($1, $2, 'api', 'p-1', 'completed', 'USD', 10, now()) RETURNING id
        )
        INSERT INTO canonical_versions (tenant_id, document_id, document_type, currency, total_amount,
          document_date, payload_hash, payload, inserted_at, updated_at)
        SELECT $1, id, 'finance.payment', 'USD', 10, '2026-02-01', id::text, '{"reference_number":"REF-001"}', now(), now()
        FROM payment
        """,
        [Ecto.UUID.dump!(tenant.id), Ecto.UUID.dump!(customer.id)]
      )
    end)

    {:ok, view, _} = live(conn, "/payments")
    render_click(element(view, "[phx-click=export_csv]"))
    assert_push_event(view, "download_url", %{url: url})
    export_path(tenant.id, "payments", Path.basename(URI.parse(url).path))
    refute_enqueued(worker: CsvExportWorker)
    assert [header, row] = conn |> get(url) |> response(200) |> String.split("\n", trim: true)
    assert header == Backfill.Csv.encode_row(PaymentProjectionMetadata.csv_headers())
    assert row =~ "REF-001"
    assert row =~ customer.source_id

    assert {:ok, %{rows: [%{"reference_number" => "REF-001"}]}} =
             DatasetExecutor.execute(%{scope: :payments, filters: %{}}, tenant.id)
  end

  defp export_path(tenant_id, table, id) do
    path = Path.join([ExportPath.base_dir(), tenant_id, "#{table}_#{id}.csv"])
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp finish_export(:immediate, _params), do: refute_enqueued(worker: CsvExportWorker)

  defp finish_export(:queued, params) do
    assert [job] = all_enqueued(worker: CsvExportWorker)
    assert Map.take(job.args["filters"], Map.keys(params)) == params
    assert :ok = perform_job(CsvExportWorker, job.args)
  end

  defp seed_orders(tenant_id, resource, {party, party_id}, job_id, numbers) do
    time = ~U[2026-04-02 23:59:59.999999Z]

    order = fn number, party_value, job ->
      %{
        party => party_value,
        tenant_id: tenant_id,
        source_system: "api",
        source_id: number,
        document_number: number,
        metadata: %{"import_job_id" => job},
        currency: "USD",
        total_amount: Decimal.new("10.00"),
        issued_at: time,
        inserted_at: time,
        updated_at: time
      }
    end

    matches = Enum.map(numbers, &order.(&1, party_id, job_id))
    other_party = order.("OTHER-PARTY", Ecto.UUID.generate(), job_id)
    other_job = order.("OTHER-JOB", party_id, Ecto.UUID.generate())
    TenantRecords.insert_all(tenant_id, resource, [other_party, other_job | matches])
  end

  defp customer(tenant) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "api",
          "source_id" => "csv-customer",
          "name" => "CSV Customer"
        }
      },
      tenant: tenant.id
    )
  end

  defp seed_directory(tenant_id, resource, count) do
    now = DateTime.utc_now()

    private_fields =
      case resource do
        Customer -> %{tax_exemption_certificate: %{"tax_id_number" => "000000002"}}
        Vendor -> %{tax_id_number: "000000002"}
      end

    rows =
      for n <- 1..count do
        %{
          tenant_id: tenant_id,
          source_system: "api",
          source_id: "api-#{n}",
          name: "Example #{n}",
          category_ids: ["preferred"],
          tax_ids: [%{"value" => "000000001"}],
          metadata: %{"nested" => %{"tax_id" => "000000003"}, "note" => "private-note"},
          inserted_at: now,
          updated_at: now
        }
        |> Map.merge(private_fields)
      end

    TenantRecords.insert_all(tenant_id, resource, rows)
  end

  defp seed_customers(tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      Repo.query!(
        """
        INSERT INTO finance_customers (tenant_id, source_system, source_id, name)
        SELECT $1, CASE WHEN n = 0 THEN 'manual' ELSE 'api' END, n::text, 'C-' || n
        FROM generate_series(0, $2::int) n
        """,
        [Ecto.UUID.dump!(tenant_id), ExportFile.batch_size() + 1]
      )
    end)
  end

  defp seed_invoices(tenant_id, customer_id, count, width) do
    Repo.with_tenant(tenant_id, fn ->
      Repo.query!(
        """
        WITH invoices AS (
          INSERT INTO finance_invoices (tenant_id, customer_id, source_system, source_id, document_type,
            document_number, currency, total_amount, document_date, effective_date, recorded_at)
          SELECT $1, CASE WHEN n > 0 THEN $2::uuid END, 'api', n::text, 'finance.invoice',
            'INV-' || lpad(n::text, $4, '0'), 'USD', 10, '2026-02-01', '2026-02-01', now()
          FROM generate_series(0, $3::int) n RETURNING id
        )
        INSERT INTO canonical_versions (tenant_id, document_id, document_type, currency, total_amount,
          document_date, payload_hash, payload, inserted_at, updated_at)
        SELECT $1, id, 'finance.invoice', 'USD', 10, '2026-02-01', id::text,
          '{"due_at":"2026-02-28T00:00:00Z"}', now(), now() FROM invoices
        """,
        [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(customer_id), count, width]
      )
    end)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Csv.ExportFileTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Contracts.Surface.Customer
  alias Backfill.Csv.{ExportFile, ResourceExporter}
  alias Backfill.Finance.DirectoryList
  alias Backfill.TenantsFixtures

  @moduletag :tmp_dir

  @tag timeout: 120_000
  test "exports beyond 50,000 authorized records in stable order with one header", %{tmp_dir: dir} do
    tenant = TenantsFixtures.tenant_fixture()
    actor = Actor.for_api_client(tenant, scopes: ["finance:read"])
    seed_customers(tenant.id, 50_001)
    seed_customers(TenantsFixtures.tenant_fixture().id, 1)

    query = DirectoryList.customers(tenant.id, actor, %{}, {"name", :desc})

    assert {:ok, _id, name, 50_001} =
             ResourceExporter.export(Customer, query, tenant.id, base_dir: dir)

    [header | rows] = Path.join([dir, tenant.id, name]) |> File.stream!() |> Enum.to_list()
    assert header == Backfill.Csv.encode_row(Customer.csv_headers()) <> "\n"
    ids = Enum.map(rows, &hd(String.split(&1, ",", parts: 2)))
    assert length(ids) == 50_001
    assert ids == Enum.sort(Enum.uniq(ids))
  end

  test "the default read checks the caller and refuses tenant changes", %{tmp_dir: dir} do
    tenant = TenantsFixtures.tenant_fixture()
    seed_customers(tenant.id, 1)
    actor = Actor.for_api_client(tenant, scopes: ["reports:read"])
    query = DirectoryList.customers(tenant.id, actor, %{}, {"name", :asc})

    assert_raise Ash.Error.Forbidden, fn ->
      ResourceExporter.export(Customer, query, tenant.id, base_dir: dir)
    end

    assert_raise ArgumentError, fn ->
      ResourceExporter.export(Customer, query, Ecto.UUID.generate(), base_dir: dir)
    end

    assert File.ls!(Path.join(dir, tenant.id)) == []
  end

  test "a late projection error and an explicit limit leave no partial file", %{tmp_dir: dir} do
    tenant = TenantsFixtures.tenant_fixture()
    seed_customers(tenant.id, ExportFile.batch_size() + 1)
    actor = Actor.for_api_client(tenant, scopes: ["finance:read"])
    query = DirectoryList.customers(tenant.id, actor, %{}, {"name", :asc})
    opts = [base_dir: dir]

    assert_raise RuntimeError, "projection failed", fn ->
      ResourceExporter.export_projected("customers", ["id"], query, tenant.id, opts, fn
        [_] ->
          raise "projection failed"

        batch ->
          assert length(batch) == ExportFile.batch_size()
          Enum.map(batch, &[&1.id])
      end)
    end

    assert {:error, :max_rows_exceeded} =
             ResourceExporter.export(Customer, query, tenant.id, [max_rows: 1] ++ opts)

    assert File.ls!(Path.join(dir, tenant.id)) == []
  end

  test "pre-serialized rows stay lazy, escaped, and anchored to a tenant directory", %{
    tmp_dir: dir
  } do
    tenant_id = Ecto.UUID.generate()
    rows = Stream.map([%{"name" => "=1,2"}, ["café"]], &Function.identity/1)

    assert {:ok, _, name, 2} =
             ResourceExporter.export_rows("test", ["name"], rows, tenant_id, base_dir: dir)

    assert File.read!(Path.join([dir, tenant_id, name])) == "name\n\"'=1,2\"\ncafé\n"

    File.ln_s!(tenant_id, Path.join(dir, "alias"))

    assert_raise ArgumentError, fn ->
      ResourceExporter.export_rows("test", [], [], "alias", base_dir: dir)
    end
  end

  defp seed_customers(tenant_id, count) do
    Repo.with_tenant(tenant_id, fn ->
      Repo.query!(
        """
        INSERT INTO finance_customers (id, tenant_id, source_system, source_id, name)
        SELECT id, $1, 'api', id::text, 'Tied'
        FROM (SELECT gen_random_uuid() AS id FROM generate_series(1, $2::int)) customers
        """,
        [Ecto.UUID.dump!(tenant_id), count]
      )
    end)
  end
end

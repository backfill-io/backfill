# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ExportContracts.ItemTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.SavedViewsFixtures
  import BackfillWeb.ExportAssertions
  import Phoenix.LiveViewTest

  alias Backfill.Csv.ExportFile
  alias Backfill.Repo
  alias Backfill.Workers.CsvExportWorker

  @list_headers ~w(connection_id product_id name description sku active type unit_label
                   is_sold is_purchased track_inventory unit_price purchase_cost quantity_on_hand
                   reorder_point revenue_account_id expense_account_id asset_account_id
                   cogs_account_id preferred_vendor_id class_id subsidiary_id locations
                   source_system metadata)
  @dataset_headers ~w(product_id name sku item_type unit_price preferred_vendor_id class_id
                      subsidiary_id locations source_system active)
  @unsafe_skus ["=1+1", "+2", "-12.50", "@Item", "\t123"]
  @sample_skus @unsafe_skus ++ [~s(Kit, "standard")]
  @filters %{"type" => "good", "active" => "true", "q" => "Catalog"}

  setup context do
    session = register_and_log_in_user(context, native_session: true)
    cleanup_exports(session.tenant)
    session
  end

  test "a full batch downloads immediately from page two", %{conn: conn, tenant: tenant} do
    items = seed_items(tenant, ExportFile.batch_size())
    view = request_export(conn)
    refute_enqueued(worker: CsvExportWorker)
    assert_download(conn, view, items)
  end

  test "the worker exports two batches and the final tied item exactly once", %{
    conn: conn,
    tenant: tenant
  } do
    items = seed_items(tenant, 2 * ExportFile.batch_size() + 1)
    view = request_export(conn)
    assert [job] = all_enqueued(worker: CsvExportWorker)
    assert :ok = perform_job(CsvExportWorker, job.args)
    assert_download(conn, view, items)
  end

  test "all filtered dataset pages reconstruct the complete download", %{tenant: tenant} do
    count = ExportFile.batch_size() + 3
    items = seed_items(tenant, count)
    conn = reports_conn(tenant)

    view =
      saved_view_fixture(%{
        tenant_id: tenant.id,
        scope: :items,
        filters: @filters,
        sort: %{"by" => "name", "order" => "desc"}
      })

    full = assert_dataset_export(conn, view, @dataset_headers)
    assert_items(full, items, "item_type")

    # The cursor batch boundary falls inside a page.
    assert_dataset_pages(conn, view, @dataset_headers, full, 137)
  end

  defp request_export(conn) do
    query = URI.encode_query(Map.merge(@filters, %{"page" => 2, "sort" => "name:desc"}))
    {:ok, view, _} = live(conn, "/items?#{query}")
    assert has_element?(view, "[phx-click=prev_page]:not([disabled])")
    render_click(element(view, "[phx-click=export_csv]"))
    view
  end

  defp assert_download(conn, view, items) do
    assert_push_event(view, "download_url", %{url: url})
    rows = conn |> get(url) |> response(200) |> assert_csv(@list_headers)
    assert_items(rows, items, "type")
  end

  defp assert_items(rows, items, type_column) do
    assert_ordered_ids(rows, "product_id", Enum.map(items, & &1.source_id))

    Enum.each(Enum.zip(rows, items), fn {row, item} ->
      assert row["name"] == item.name
      assert row["active"] == "true"
      assert row[type_column] == "good"
      sku = if item.sku in @unsafe_skus, do: "'" <> item.sku, else: item.sku
      assert row["sku"] == sku
      assert Decimal.eq?(amount(row["unit_price"]), item.unit_price)
    end)
  end

  defp seed_items(tenant, count) do
    tenant_id = Ecto.UUID.dump!(tenant.id)
    <<prefix::binary-size(12), _::32>> = tenant_id

    # Insert in reverse ID order. Equal names and timestamps force a stable
    # tie-breaker on every page and across the stream's batch boundaries.
    items =
      for n <- 1..count do
        %{
          id: <<prefix::binary, n::32>>,
          tenant_id: tenant_id,
          source_system: "api",
          source_id: "item-#{n}",
          name: if(n == count, do: "Catalog Z", else: "Catalog A"),
          sku: Enum.at(@sample_skus, n - 1, "SKU-#{n}"),
          item_type: "good",
          type: "good",
          is_sold: false,
          active: true,
          unit_price: Decimal.new(1, n, -2),
          inserted_at: ~N[2026-01-01 00:00:00]
        }
      end

    sample = hd(items) |> Map.delete(:id)

    excluded = [
      %{sample | source_id: "inactive", active: false},
      %{sample | source_id: "service", item_type: "service", type: "service"},
      %{sample | source_id: "unrelated", name: "Other"}
    ]

    Repo.with_tenant(tenant.id, fn ->
      Repo.insert_all("finance_items", Enum.reverse(items))
      Repo.insert_all("finance_items", excluded)
    end)

    Enum.sort_by(items, & &1.name, :desc)
  end
end

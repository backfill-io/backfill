# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.OrderRefundCsvExportTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  import BackfillWeb.ExportAssertions
  import Phoenix.LiveViewTest

  alias Backfill.Csv.ExportFile
  alias Backfill.Domains.Finance
  alias Backfill.Resources.Finance.{RefundReceipt, SalesOrder}
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.CsvExportWorker

  @orders ~w(id issued_at document_number customer total_amount status approval_status currency
             source_system sales_order_id)
  @refunds ~w(refund_date document_number customer_name total_amount reason status net_amount source_system)
  @time ~U[2026-04-15 23:59:59.999999Z]
  @next_day ~U[2026-04-16 00:00:00.000000Z]

  setup context do
    session = register_and_log_in_user(context, native_session: true)
    cleanup_exports(session.tenant)
    Map.put(session, :customer, customer(session.tenant, "North"))
  end

  for {mode, count} <- [unfiltered: 2, filtered: 2, queued: ExportFile.batch_size() + 1] do
    test "#{mode} sales order CSV preserves customer search, status, source, day and sort", ctx do
      matches =
        for n <- 1..unquote(count) do
          document(ctx, n)
          |> Map.merge(%{
            issued_at: @time,
            status: :partially_fulfilled,
            approval_status: :approved
          })
        end

      filters = orders_filters(unquote(mode), ctx, hd(matches))

      TenantRecords.insert_all(ctx.tenant.id, SalesOrder, matches)
      rows = download(ctx.conn, "/sales-orders", filters, unquote(mode), @orders)

      assert_ordered_ids(
        rows,
        "document_number",
        matches |> Enum.reverse() |> Enum.map(& &1.document_number)
      )

      assert Decimal.eq?(amount(List.last(rows)["total_amount"]), Decimal.new("-1"))
      assert Enum.all?(rows, &(&1["customer"] == "North" and &1["approval_status"] == "approved"))
    end

    test "#{mode} refund receipt CSV preserves customer, status, day and signed net amount",
         ctx do
      matches =
        for n <- 1..unquote(count) do
          document(ctx, n)
          |> Map.merge(%{
            refund_date: @time,
            status: :succeeded,
            reason: "duplicate",
            net_amount: Decimal.new("-0.75")
          })
        end

      filters = refunds_filters(unquote(mode), ctx, hd(matches))

      TenantRecords.insert_all(ctx.tenant.id, RefundReceipt, matches)
      rows = download(ctx.conn, "/refund-receipts", filters, unquote(mode), @refunds)

      assert_ordered_ids(
        rows,
        "document_number",
        matches |> Enum.reverse() |> Enum.map(& &1.document_number)
      )

      assert Decimal.eq?(amount(List.last(rows)["total_amount"]), Decimal.new("-1"))
      assert Enum.all?(rows, &(&1["customer_name"] == "North" and &1["reason"] == "duplicate"))
      assert Enum.all?(rows, &Decimal.eq?(amount(&1["net_amount"]), Decimal.new("-0.75")))
    end
  end

  for {mode, count} <- [immediate: 2, queued: ExportFile.batch_size() + 1] do
    test "#{mode} sales order CSV sorts by approval status", ctx do
      orders =
        for n <- 1..unquote(count) do
          document(ctx, n)
          |> Map.merge(%{
            issued_at: if(n == 1, do: @next_day, else: @time),
            status: :open,
            approval_status: if(n == 1, do: :approved, else: :draft)
          })
        end

      TenantRecords.insert_all(ctx.tenant.id, SalesOrder, orders)

      rows =
        download(
          ctx.conn,
          "/sales-orders",
          %{sort: "approval_status:asc"},
          unquote(mode),
          @orders
        )

      assert Enum.map(rows, & &1["approval_status"]) == [
               "approved" | List.duplicate("draft", unquote(count) - 1)
             ]
    end

    test "#{mode} refund receipt CSV sorts by customer name", ctx do
      other = customer(ctx.tenant, "South")

      receipts =
        for n <- 1..unquote(count) do
          document(ctx, n)
          |> Map.merge(%{
            refund_date: if(n == 1, do: @next_day, else: @time),
            customer_id: if(n == 1, do: ctx.customer.id, else: other.id),
            status: :succeeded
          })
        end

      TenantRecords.insert_all(ctx.tenant.id, RefundReceipt, receipts)

      rows =
        download(
          ctx.conn,
          "/refund-receipts",
          %{sort: "customer_name:asc"},
          unquote(mode),
          @refunds
        )

      assert Enum.map(rows, & &1["customer_name"]) == [
               "North" | List.duplicate("South", unquote(count) - 1)
             ]
    end
  end

  defp orders_filters(:unfiltered, _, _), do: %{}

  defp orders_filters(_, ctx, control) do
    other = customer(ctx.tenant, "South")

    TenantRecords.insert_all(ctx.tenant.id, SalesOrder, [
      exclude(control, "source", source_system: "manual"),
      exclude(control, "customer", customer_id: other.id),
      exclude(control, "status", status: :open),
      exclude(control, "date", issued_at: @next_day)
    ])

    %{
      q: "North",
      source: "api",
      status: "partially_fulfilled",
      from: "2026-04-15",
      to: "2026-04-15"
    }
  end

  defp refunds_filters(:unfiltered, _, _), do: %{}

  defp refunds_filters(_, ctx, control) do
    other = customer(ctx.tenant, "South")

    TenantRecords.insert_all(ctx.tenant.id, RefundReceipt, [
      exclude(control, "customer", customer_id: other.id),
      exclude(control, "status", status: :pending),
      exclude(control, "date", refund_date: @next_day)
    ])

    %{customer_id: ctx.customer.id, status: "succeeded", from: "2026-04-15", to: "2026-04-15"}
  end

  defp download(conn, path, filters, mode, headers) do
    query = URI.encode_query(Map.put_new(filters, :sort, "total_amount:desc"))
    {:ok, view, _} = live(conn, "#{path}?#{query}")
    assert has_element?(view, "[phx-click=export_csv]")
    render_click(element(view, "[phx-click=export_csv]"))

    if mode == :queued do
      assert [job] = all_enqueued(worker: CsvExportWorker)
      assert :ok = perform_job(CsvExportWorker, job.args)
    else
      refute_enqueued(worker: CsvExportWorker)
    end

    assert_push_event(view, "download_url", %{url: url})
    conn |> get(url) |> response(200) |> assert_csv(headers)
  end

  defp customer(tenant, name) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{"source_system" => "api", "source_id" => "party-#{name}", "name" => name}
      },
      tenant: tenant.id
    )
  end

  defp document(ctx, n) do
    %{
      tenant_id: ctx.tenant.id,
      source_system: "api",
      source_id: "source-#{n}",
      document_number: "DOC-#{n}",
      customer_id: ctx.customer.id,
      currency: "USD",
      total_amount: Decimal.new(n - 2),
      inserted_at: @time,
      updated_at: @time
    }
  end

  defp exclude(document, id, changes) do
    control = %{document | source_id: id, document_number: "OTHER-#{id}"}
    Map.merge(control, Map.new(changes))
  end
end

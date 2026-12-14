# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.PartySavedViewTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Connectors.Csv.Parser
  alias Backfill.Domains.{Finance, Ledger, Platform}
  alias Backfill.SavedViews.DatasetExecutor

  setup [:register_and_log_in_user]

  for {scope, path, party, column} <- [
        {:quotes, "/quotes", :customer_id, "document_number"},
        {:credit_memos, "/credit-memos", :customer_id, "document_number"},
        {:sales_receipts, "/sales-receipts", :customer_id, "document_number"},
        {:purchase_orders, "/purchase-orders", :vendor_id, "document_number"},
        {:vendor_credits, "/vendor-credits", :vendor_id, "document_number"},
        {:vendor_bills, "/vendor-bills", :vendor_id, "document_number"},
        {:expenses, "/expenses", :vendor_id, "merchant"},
        {:bill_payments, "/bill-payments", :vendor_id, "payment_id"}
      ] do
    test "#{scope} retain #{party} alongside the source on reload and export", %{
      conn: conn,
      tenant: tenant
    } do
      scope = unquote(scope)
      path = unquote(path)
      party = unquote(party)
      column = unquote(column)
      selected = party_id(tenant, party, "Selected")
      other = party_id(tenant, party, "Other")
      included = document(scope, tenant, {party, selected}, "MATCH")
      different_party = document(scope, tenant, {party, other}, "OTHER")
      different_source = document(scope, tenant, {party, selected}, "MANUAL", "manual")
      params = %{Atom.to_string(party) => selected, "source" => "api"}

      {:ok, view, _} = live(conn, path <> "?" <> URI.encode_query(params))
      assert has_element?(view, row(included))
      refute has_element?(view, row(different_party))
      saved = save_view(view, scope, conn.assigns.actor)
      assert saved.filters == params

      {:ok, reloaded, _} = live(conn, path)
      assert has_element?(reloaded, row(different_party))
      assert has_element?(reloaded, row(different_source))

      reloaded
      |> element("button[phx-click=load_saved_view][phx-value-id='#{saved.id}']")
      |> render_click()

      query = reloaded |> assert_patch() |> URI.parse() |> Map.fetch!(:query)
      assert URI.decode_query(query) == params
      assert has_element?(reloaded, row(included))
      refute has_element?(reloaded, row(different_party))
      refute has_element?(reloaded, row(different_source))

      assert {:ok, %{rows: [result], total_count: 1}} = DatasetExecutor.execute(saved, tenant.id)
      assert result[column] == "MATCH"
      {headers, [values]} = DatasetExecutor.to_csv(scope, [result]) |> Parser.preview()
      assert Map.new(Enum.zip(headers, values))[column] == "MATCH"
    end
  end

  test "a malformed party or import job ID cannot widen a saved selection", %{tenant: tenant} do
    customer = party_id(tenant, :customer_id, "Account")
    document(:quotes, tenant, {:customer_id, customer}, "QUOTE")

    for filters <- [
          %{"customer_filter" => "invalid"},
          %{"customer_id" => false},
          %{"customer_id" => customer, "import_job_id" => false}
        ] do
      view = %{scope: :quotes, filters: filters}
      assert {:ok, %{rows: [], total_count: 0}} = DatasetExecutor.execute(view, tenant.id)
    end
  end

  test "text vendor references keep their exact source IDs", %{tenant: tenant} do
    document(:vendor_bills, tenant, {:vendor_id, "supplier-1"}, "ONE")
    document(:vendor_bills, tenant, {:vendor_id, "supplier-10"}, "TEN")
    view = %{scope: :vendor_bills, filters: %{"vendor_filter" => "supplier-1"}}

    assert {:ok, %{rows: [%{"document_number" => "ONE"}], total_count: 1}} =
             DatasetExecutor.execute(view, tenant.id)

    invalid = %{view | filters: %{"vendor_filter" => false}}
    assert {:ok, %{rows: [], total_count: 0}} = DatasetExecutor.execute(invalid, tenant.id)
  end

  defp row(record), do: "tr[phx-value-id='#{record.id}']"

  defp save_view(view, scope, actor) do
    view |> element("button[phx-click=open_save_view_modal]") |> render_click()

    view
    |> form("form[phx-submit=save_current_view]", %{"name" => "Selected party"})
    |> render_submit()

    [saved] = Platform.list_saved_views_for_scope!(scope, tenant: actor.tenant.id, actor: actor)
    saved
  end

  defp party_id(tenant, :customer_id, name) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{"source_system" => "api", "source_id" => name, "name" => name}
      },
      tenant: tenant.id
    ).id
  end

  defp party_id(tenant, :vendor_id, name) do
    Ledger.create_canonical_vendor!(
      %{tenant_id: tenant.id, source_system: "api", source_id: name, name: name},
      tenant: tenant.id
    ).id
  end

  defp document(scope, tenant, {key, id}, number, source \\ "api") do
    base = %{
      key => id,
      tenant_id: tenant.id,
      source_id: number,
      source_system: source,
      currency: "USD"
    }

    attrs = Map.merge(base, %{document_number: number, total_amount: Decimal.new("12.50")})
    issued = ~U[2026-04-01 12:00:00Z]
    date = DateTime.to_date(issued)
    opts = [tenant: tenant.id]

    case scope do
      :quotes ->
        ingest_quote!(Map.put(attrs, :issued_at, issued), opts)

      :credit_memos ->
        create_canonical_credit_memo!(Map.put(attrs, :issued_at, issued), opts)

      :sales_receipts ->
        ingest_sales_receipt!(
          Map.merge(attrs, %{receipt_date: date, amount: attrs.total_amount}),
          opts
        )

      :purchase_orders ->
        ingest_purchase_order!(Map.put(attrs, :issued_at, issued), opts)

      :vendor_credits ->
        ingest_vendor_credit!(Map.put(attrs, :credit_date, date), opts)

      :vendor_bills ->
        create_canonical_vendor_bill!(Map.put(attrs, :bill_date, date), opts)

      :expenses ->
        create_expense!(
          Map.merge(base, %{expense_date: date, amount: attrs.total_amount, vendor_name: number}),
          opts
        )

      :bill_payments ->
        create_canonical_bill_payment!(
          Map.merge(base, %{payment_date: date, amount: attrs.total_amount}),
          opts
        )
    end
  end
end

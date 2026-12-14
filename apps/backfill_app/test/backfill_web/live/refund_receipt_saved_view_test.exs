# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.RefundReceiptSavedViewTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures, only: [create_refund_receipt!: 2]
  import Phoenix.LiveViewTest

  alias Backfill.Connectors.Csv.Parser
  alias Backfill.Domains.{Finance, Platform}
  alias Backfill.SavedViews.DatasetExecutor

  setup [:register_and_log_in_user]

  test "refund receipt views retain the customer and status on reload and in exports", %{
    conn: conn,
    tenant: tenant
  } do
    customer = customer(tenant, "Customer A")
    other = customer(tenant, "Customer B")
    match = receipt(tenant, customer, "RR-1", :succeeded)
    other_customer = receipt(tenant, other, "RR-2", :succeeded)
    other_status = receipt(tenant, customer, "RR-3", :pending)
    other_reason = receipt(tenant, customer, "RR-4", :succeeded, "duplicate")

    params = %{
      "customer_id" => customer.id,
      "status" => "succeeded",
      "q" => "requested",
      "source" => "api"
    }

    {:ok, view, _} = live(conn, ~p"/refund-receipts?#{params}")
    view |> element("button[phx-click=open_save_view_modal]") |> render_click()

    view
    |> form("form[phx-submit=save_current_view]", %{"name" => "Customer refunds"})
    |> render_submit()

    [saved] =
      Platform.list_saved_views_for_scope!(:refund_receipts,
        tenant: tenant.id,
        actor: conn.assigns.actor
      )

    assert saved.filters == params

    {:ok, reloaded, _} = live(conn, ~p"/refund-receipts")
    assert has_element?(reloaded, "tr[phx-value-id='#{other_customer.id}']")

    reloaded
    |> element("button[phx-click=load_saved_view][phx-value-id='#{saved.id}']")
    |> render_click()

    query = reloaded |> assert_patch() |> URI.parse() |> Map.fetch!(:query)
    assert URI.decode_query(query) == params
    assert has_element?(reloaded, "input[name=search][value=requested]")
    assert has_element?(reloaded, "select[name=source] option[value=api][selected]")

    assert has_element?(reloaded, "tr[phx-value-id='#{match.id}']")
    refute has_element?(reloaded, "tr[phx-value-id='#{other_customer.id}']")
    refute has_element?(reloaded, "tr[phx-value-id='#{other_status.id}']")
    refute has_element?(reloaded, "tr[phx-value-id='#{other_reason.id}']")

    assert {:ok, %{rows: [row], total_count: 1}} = DatasetExecutor.execute(saved, tenant.id)
    assert row["document_number"] == "RR-1"

    {headers, [values]} = DatasetExecutor.to_csv(:refund_receipts, [row]) |> Parser.preview()
    assert Map.new(Enum.zip(headers, values))["document_number"] == "RR-1"
  end

  defp customer(tenant, name) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{"source_system" => "api", "source_id" => name, "name" => name}
      },
      tenant: tenant.id
    )
  end

  defp receipt(tenant, customer, number, status, reason \\ "requested_by_customer") do
    create_refund_receipt!(
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: number,
        document_number: number,
        customer_id: customer.id,
        status: status,
        reason: reason,
        currency: "USD",
        total_amount: Decimal.new("25.00"),
        refund_date: ~U[2026-04-12 09:30:00Z]
      },
      tenant: tenant.id
    )
  end
end

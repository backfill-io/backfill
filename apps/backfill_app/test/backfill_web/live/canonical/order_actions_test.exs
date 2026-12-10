# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.OrderActionsTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Document, Procurement}
  alias Backfill.FinanceFixtures

  setup [:register_and_log_in_user]

  for {first, second, status} <- [
        {"approve_po", "reject_po", :approved},
        {"reject_po", "approve_po", :rejected}
      ] do
    test "a stale purchase order tab shows the #{status} decision in the detail and list",
         %{
           conn: conn,
           tenant: tenant
         } do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]

      order =
        FinanceFixtures.create_purchase_order!(
          %{
            tenant_id: tenant.id,
            currency: "USD",
            total_amount: Decimal.new("25"),
            issued_at: DateTime.utc_now()
          },
          opts
        )
        |> Procurement.submit_purchase_order!(opts)

      {:ok, first_tab, _} = live(conn, ~p"/purchase-orders/#{order.id}")
      {:ok, second_tab, _} = live(conn, ~p"/purchase-orders/#{order.id}")

      first_tab |> element("#po-show button[phx-click=#{unquote(first)}]") |> render_click()
      second_tab |> element("#po-show button[phx-click=#{unquote(second)}]") |> render_click()

      status = unquote(status)
      label = status |> Atom.to_string() |> String.capitalize()
      assert render(second_tab) =~ "This purchase order was already #{status}."
      assert has_element?(second_tab, "#po-show", label)
      assert has_element?(second_tab, "#po-table tbody", label)
      refute has_element?(second_tab, "#po-show button[phx-click=approve_po]")
      refute has_element?(second_tab, "#po-show button[phx-click=reject_po]")

      assert %{approval_status: ^status} =
               Procurement.get_canonical_purchase_order!(order.id, opts)
    end
  end

  for {kind, path, event, label} <- [
        {:quote, "/quotes", "quote", "Quote"},
        {:purchase_order, "/purchase-orders", "po", "Purchase order"}
      ] do
    test "#{kind} void, retry and delete use the selected tenant and remove linked edges", %{
      conn: conn,
      tenant: tenant
    } do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]

      attrs = %{
        tenant_id: tenant.id,
        currency: "USD",
        total_amount: Decimal.new("25"),
        issued_at: DateTime.utc_now()
      }

      {create, get} =
        case unquote(kind) do
          :quote ->
            {&FinanceFixtures.create_quote!/2, &Procurement.get_canonical_quote/2}

          :purchase_order ->
            {&FinanceFixtures.create_purchase_order!/2,
             &Procurement.get_canonical_purchase_order/2}
        end

      order = create.(attrs, opts)

      Document.create_document_edge!(
        %{
          tenant_id: tenant.id,
          source_document_type: to_string(unquote(kind)),
          source_document_id: order.id,
          target_document_type: "invoice",
          target_document_id: Ecto.UUID.generate(),
          edge_type: :relates_to
        },
        opts
      )

      {:ok, view, _} = live(conn, "#{unquote(path)}/#{order.id}")

      assert render_click(view, "void_#{unquote(event)}", %{"id" => order.id}) =~
               "#{unquote(label)} voided"

      assert {:ok, %{approval_status: :void}} = get.(order.id, opts)

      assert render_click(view, "void_#{unquote(event)}", %{"id" => order.id}) =~
               "Failed to void #{String.downcase(unquote(label))}"

      assert [_edge] = Document.get_edges_for_document!(order.id, opts)

      render_click(view, "delete_#{unquote(event)}", %{"id" => order.id})
      assert {:error, _} = get.(order.id, opts)
      assert [] = Document.get_edges_for_document!(order.id, opts)
    end
  end
end

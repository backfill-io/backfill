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
        FinanceFixtures.create_purchase_order!(draft_attrs(tenant), opts)
        |> Procurement.submit_purchase_order!(opts)

      {:ok, first_tab, _} = live(conn, ~p"/purchase-orders/#{order.id}")
      {:ok, second_tab, _} = live(conn, ~p"/purchase-orders/#{order.id}")

      first_tab |> element("#po-show button[phx-click=#{unquote(first)}]") |> render_click()
      second_tab |> element("#po-show button[phx-click=#{unquote(second)}]") |> render_click()

      status = unquote(status)
      label = status |> Atom.to_string() |> String.capitalize()

      assert has_element?(
               second_tab,
               "#flash-error",
               "This purchase order was already #{status}."
             )

      assert has_element?(second_tab, "#po-show", label)
      assert has_element?(second_tab, "#po-table tbody", label)
      refute has_element?(second_tab, "#po-show button[phx-click=approve_po]")
      refute has_element?(second_tab, "#po-show button[phx-click=reject_po]")

      assert %{approval_status: ^status} =
               Procurement.get_canonical_purchase_order!(order.id, opts)
    end
  end

  test "a duplicate direct approval refreshes the saved decision without approving twice", %{
    conn: conn,
    tenant: tenant
  } do
    opts = [tenant: tenant.id, actor: conn.assigns.actor]
    order = FinanceFixtures.create_purchase_order!(draft_attrs(tenant), opts)
    {:ok, first, _} = live(conn, ~p"/purchase-orders/#{order.id}")
    {:ok, second, _} = live(conn, ~p"/purchase-orders/#{order.id}")
    approve = "#po-show button[phx-click=approve_po_direct]"

    first |> element(approve) |> render_click()
    approved = Procurement.get_canonical_purchase_order!(order.id, opts)
    assert approved.approved_by == conn.assigns.current_user.email
    assert approved.submitted_at

    second |> element(approve) |> render_click()
    assert has_element?(second, "#flash-error", "This purchase order was already approved.")
    assert has_element?(second, "#po-table tbody", "Approved")
    assert has_element?(second, "#po-show", "Approved")
    refute has_element?(second, approve)

    assert Procurement.get_canonical_purchase_order!(order.id, opts).approved_at ==
             approved.approved_at
  end

  @tag capture_log: true
  test "failed direct approval keeps the draft and shows a failure without exposing Ash details",
       %{
         conn: conn,
         tenant: tenant
       } do
    opts = [tenant: tenant.id, actor: conn.assigns.actor]

    order =
      FinanceFixtures.create_purchase_order!(Map.delete(draft_attrs(tenant), :issued_at), opts)

    {:ok, view, _} = live(conn, ~p"/purchase-orders/#{order.id}")
    approve = "#po-show button[phx-click=approve_po_direct]"

    view |> element(approve) |> render_click()
    assert has_element?(view, "#flash-error", "Failed to approve purchase order")
    assert has_element?(view, approve)
    refute has_element?(view, "#po-show button[phx-click=reject_po]")

    assert %{approval_status: :draft, submitted_at: nil, approved_by: nil} =
             Procurement.get_canonical_purchase_order!(order.id, opts)
  end

  test "a second submission shows the saved pending order", %{conn: conn, tenant: tenant} do
    {:ok, tenant} = Backfill.Tenants.update_tenant(tenant, %{posting_mode: :require_approval})
    opts = [tenant: tenant.id, actor: conn.assigns.actor]
    order = FinanceFixtures.create_purchase_order!(draft_attrs(tenant), opts)
    {:ok, view, _} = live(conn, ~p"/purchase-orders/#{order.id}")
    pending = Procurement.submit_purchase_order!(order, opts)
    view |> element("#po-show button[phx-click=submit_po]") |> render_click()

    assert has_element?(
             view,
             "#flash-error",
             "This purchase order was already submitted for approval."
           )

    assert has_element?(view, "#po-show button[phx-click=approve_po]")
    refute has_element?(view, "#po-show button[phx-click=submit_po]")

    assert Procurement.get_canonical_purchase_order!(order.id, opts).submitted_at ==
             pending.submitted_at
  end

  test "a stale quote submission refreshes the rejection in the detail and list", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, tenant} = Backfill.Tenants.update_tenant(tenant, %{posting_mode: :require_approval})
    opts = [tenant: tenant.id, actor: conn.assigns.actor]
    quote = FinanceFixtures.create_quote!(draft_attrs(tenant), opts)
    {:ok, view, _} = live(conn, ~p"/quotes/#{quote.id}")
    quote |> Procurement.submit_quote!(opts) |> Procurement.reject_quote!(opts)
    view |> element("#quote-show button[phx-click=submit_quote]") |> render_click()

    assert has_element?(view, "#flash-error", "This quote was already rejected.")
    assert has_element?(view, "#quotes-table tbody", "Rejected")
    assert has_element?(view, "#quote-show", "Rejected")
    refute has_element?(view, "#quote-show button[phx-click=submit_quote]")
    assert %{approval_status: :rejected} = Procurement.get_canonical_quote!(quote.id, opts)
  end

  test "a stale Mark as Sent button cannot reopen an accepted quote", %{
    conn: conn,
    tenant: tenant
  } do
    opts = [tenant: tenant.id, actor: conn.assigns.actor]
    quote = FinanceFixtures.create_quote!(draft_attrs(tenant), opts)
    {:ok, view, _} = live(conn, ~p"/quotes/#{quote.id}")
    quote |> Procurement.send_quote!(opts) |> Procurement.accept_quote!(opts)
    view |> element("#quote-show button[phx-click=send_to_customer]") |> render_click()

    assert has_element?(view, "#flash-error", "This quote was already accepted.")
    assert has_element?(view, "#quotes-table tbody", "Accepted")
    refute has_element?(view, "#quote-show button[phx-click=send_to_customer]")
    assert %{status: :accepted} = Procurement.get_canonical_quote!(quote.id, opts)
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

      attrs = draft_attrs(tenant)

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

  defp draft_attrs(tenant) do
    %{
      tenant_id: tenant.id,
      currency: "USD",
      total_amount: Decimal.new("25"),
      issued_at: DateTime.utc_now()
    }
  end
end

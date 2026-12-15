# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.OrderActionsTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Document, Finance, Ledger, Procurement}
  alias Backfill.FinanceFixtures
  alias Backfill.Inbound.Finance.{PurchaseOrderWorkflow, QuoteWorkflow}
  alias BackfillWeb.Live.Canonical.OrderActions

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
    test "duplicating an approved #{kind} opens an editable, independent draft", %{
      conn: conn,
      tenant: tenant
    } do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      path = unquote(path)
      prefix = unquote(event)
      {source, get, party_key, due_key} = duplicate_source(unquote(kind), tenant, opts)
      assert source.approval_status == :approved

      {:ok, detail, _} = live(conn, "#{path}/#{source.id}")
      duplicate_path = "#{path}/new?duplicate_from=#{source.id}"
      assert has_element?(detail, ~s(.dropdown button[aria-label="More actions"]))

      assert has_element?(detail, ~s(.dropdown-content a[href="#{duplicate_path}"]), "Duplicate")
      {:ok, editor, _} = live(conn, duplicate_path)

      today = Date.utc_today()
      due = Date.add(today, 30)
      assert has_element?(editor, ~s(input[name="#{prefix}[document_number]"][value=""]))
      assert has_element?(editor, ~s(input[name="#{prefix}[issued_at]"][value="#{today}"]))
      assert has_element?(editor, ~s(input[name="#{prefix}[#{due_key}]"][value="#{due}"]))
      assert has_element?(editor, ~s(input[name="lines[0][description]"][value="Installation"]))

      editor
      |> form("##{prefix}-form", %{prefix => %{"document_number" => "NEW"}})
      |> render_submit(%{"save_action" => "save"})

      {new_path, _} = assert_redirect(editor)
      copy = get.(Path.basename(new_path), opts)
      refute copy.id == source.id
      refute copy.source_id == source.source_id
      assert copy.document_number == "NEW"
      assert copy.approval_status == :draft
      assert copy.source_system == "manual"
      assert copy.currency == source.currency
      assert copy.description == "Deliver by noon"
      assert Map.fetch!(copy, party_key) == Map.fetch!(source, party_key)
      assert DateTime.to_date(copy.issued_at) == today
      assert Calendar.strftime(Map.fetch!(copy, due_key), "%Y-%m-%d") == Date.to_iso8601(due)
      assert Decimal.equal?(copy.total_amount, "72")
      assert [] = Document.get_edges_for_document!(copy.id, opts)

      version = Document.get_latest_document_version!(copy.id, opts)
      assert version.payload["dimensions"]["class"] == "Maintenance"
      assert [line] = version.payload["lines"]
      assert line["dimensions"]["project"] == "North"
      assert Decimal.equal?(line["quantity"], "3")
      assert Decimal.equal?(line["unit_amount"], "24")
      assert %{approval_status: :approved, document_number: "ORIGINAL"} = get.(source.id, opts)
    end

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

  defp duplicate_source(kind, tenant, opts) do
    payload = %{
      "document_number" => "ORIGINAL",
      "source_system" => "api",
      "issued_at" => "2024-01-01T00:00:00Z",
      "currency" => "CAD",
      "total_amount" => "72",
      "dimensions" => %{"class" => "Maintenance"},
      "lines" => [
        %{
          "description" => "Installation",
          "dimensions" => %{"project" => "North"},
          "quantity" => "3",
          "unit_amount" => "24",
          "amount" => "72"
        }
      ]
    }

    {result, get, party, due} = create_order(kind, tenant, payload, opts)

    assert {:ok, source} =
             OrderActions.finish_create(result, kind, %{description: "Deliver by noon"}, opts)

    {source, get, party, due}
  end

  defp create_order(:quote, tenant, payload, opts) do
    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "api",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Customer"
          }
        },
        opts
      )

    payload =
      Map.merge(payload, %{
        "quote_id" => Ecto.UUID.generate(),
        "customer_id" => customer.id,
        "status" => "accepted",
        "expires_at" => "2024-02-01T00:00:00Z"
      })

    {QuoteWorkflow.process(tenant, payload, opts), &Procurement.get_canonical_quote!/2,
     :customer_id, :expires_at}
  end

  defp create_order(:purchase_order, tenant, payload, opts) do
    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: Ecto.UUID.generate(),
          name: "Vendor"
        },
        opts
      )

    payload =
      Map.merge(payload, %{
        "po_id" => Ecto.UUID.generate(),
        "vendor_id" => vendor.id,
        "status" => "approved",
        "expected_date" => "2024-02-01"
      })

    {PurchaseOrderWorkflow.process(tenant, payload, opts),
     &Procurement.get_canonical_purchase_order!/2, :vendor_id, :expected_date}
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

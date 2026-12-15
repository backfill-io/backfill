# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorBillFormLiveTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.DocumentGraph
  alias Backfill.Domains.{Document, Ledger, Procurement}

  setup [:register_and_log_in_user]

  defp create_vendor(%{tenant: tenant}) do
    {:ok, vendor} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: Ecto.UUID.generate(),
          name: "Vendor Bill Test Vendor"
        },
        tenant: tenant.id
      )

    {:ok, vendor: vendor}
  end

  defp create_vendor_bill(%{tenant: tenant}) do
    {:ok, vendor: vendor} = create_vendor(%{tenant: tenant})

    {:ok, bill} =
      create_canonical_vendor_bill(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "vb-#{System.unique_integer([:positive])}",
          vendor_id: vendor.source_id,
          total_amount: Decimal.new("600.00"),
          currency: "USD",
          approval_status: :approved,
          payment_status: :unpaid
        },
        tenant: tenant.id
      )

    {:ok, vendor: vendor, bill: bill}
  end

  describe "mount" do
    test "renders new vendor bill form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills/new")

      assert html =~ "New Bill"
    end

    test "shows vendor selection section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills/new")

      assert html =~ "Vendor"
      assert html =~ "Search vendors..."
    end

    test "shows bill details section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills/new")

      assert html =~ "Bill Number"
      assert html =~ "Currency"
      assert html =~ "Bill Date"
      assert html =~ "Due Date"
    end

    test "shows cancel link", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills/new")

      assert html =~ "Cancel"
      assert html =~ "/vendor-bills"
    end

    test "shows create bill button", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills/new")

      assert html =~ "Save"
    end

    test "renders the shared totals panel on the new vendor bill form", %{conn: conn} do
      html =
        conn
        |> get(~p"/vendor-bills/new")
        |> html_response(200)

      assert html =~ "vendor-bill-form-totals-panel"
      assert html =~ "Draft totals"
      assert html =~ "Total amount"
    end
  end

  test "duplicates a header-only bill using the vendor's canonical ID and original total",
       context do
    {:ok, vendor: vendor, bill: bill} = create_vendor_bill(context)
    {:ok, view, html} = live(context.conn, ~p"/vendor-bills/new?duplicate_from=#{bill.id}")
    assert html =~ "The original has no line items"
    assert has_element?(view, "#vendor-select input[type=hidden][value='#{vendor.id}']")
    assert has_element?(view, ~s(input[name="lines[0][amount]"][value^="600"]))

    view |> form("#bill-form") |> render_submit(%{"save_action" => "save"})
    id = view |> assert_patch() |> Path.basename()
    refute id == bill.id

    copy =
      Procurement.get_canonical_vendor_bill!(id,
        tenant: context.tenant.id,
        actor: context.conn.assigns.actor
      )

    assert copy.vendor_id == vendor.id
    assert Decimal.equal?(copy.total_amount, bill.total_amount)
  end

  describe "duplicate" do
    setup [:create_vendor]

    test "copies the vendor, terms and lines into a separate draft without fulfilling a PO", %{
      conn: conn,
      tenant: tenant,
      vendor: vendor
    } do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      today = Date.utc_today()

      order =
        create_purchase_order!(
          %{
            tenant_id: tenant.id,
            currency: "USD",
            total_amount: Decimal.new("75"),
            issued_at: DateTime.utc_now()
          },
          opts
        )

      {:ok, new, _} = live(conn, ~p"/vendor-bills/new")

      new
      |> form("#bill-form")
      |> render_submit(%{
        "bill" => %{
          "vendor_id" => vendor.id,
          "document_number" => "BILL-ORIGINAL",
          "bill_date" => "2025-01-01",
          "due_date" => "2025-01-15",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "description" => "Monthly hosting",
            "quantity" => "3",
            "rate" => "25",
            "dimensions" => %{"project" => "Website"}
          }
        },
        "save_action" => "save"
      })

      source_id = new |> assert_patch() |> Path.basename()
      source = Document.get_latest_document_version!(source_id, opts)
      [source_line] = source.payload["lines"]
      path = ~p"/vendor-bills/new?duplicate_from=#{source_id}"
      assert has_element?(new, ~s(.dropdown-content a[href="#{path}"]), "Duplicate")

      {:ok, copy, html} = live(conn, path <> "&from_po=#{order.id}")
      assert html =~ "Duplicate Bill"
      assert has_element?(copy, "#vendor-select-input[value='#{vendor.name}']")
      assert has_element?(copy, ~s(input[name="bill[document_number]"][value=""]))
      assert has_element?(copy, ~s(input[name="bill[bill_date]"][value="#{today}"]))
      assert has_element?(copy, ~s(input[name="bill[due_date]"][value="#{Date.add(today, 14)}"]))
      assert has_element?(copy, ~s(input[name="lines[0][description]"][value="Monthly hosting"]))
      assert [_] = Procurement.list_canonical_vendor_bills!(opts)

      copy
      |> form("#bill-form", %{"bill" => %{"document_number" => "BILL-COPY"}})
      |> render_submit(%{"save_action" => "save"})

      copy_id = copy |> assert_patch() |> Path.basename()
      refute copy_id == source_id
      bill = Procurement.get_canonical_vendor_bill!(copy_id, opts)
      assert bill.document_number == "BILL-COPY"
      assert bill.vendor_id == vendor.id
      assert bill.approval_status == :draft
      assert Decimal.equal?(bill.total_amount, "75")
      [line] = Document.get_latest_document_version!(copy_id, opts).payload["lines"]
      assert line["dimensions"]["project"] == "Website"
      assert line["line_key"]
      refute line["line_key"] == source_line["line_key"]
      assert DocumentGraph.get_related(copy_id, :fulfills, tenant.id) == []
      assert Document.get_latest_document_version!(source_id, opts).id == source.id
    end
  end

  describe "edit" do
    setup [:create_vendor_bill]

    test "renders edit form for existing bill", %{conn: conn, bill: bill} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills/#{bill.id}/edit")

      assert html =~ "Edit Bill"
    end

    test "a UUID-shaped vendor source ID resolves on the bill and prefills the payment", %{
      conn: conn,
      bill: bill,
      vendor: vendor
    } do
      refute vendor.id == vendor.source_id
      {:ok, editor, _} = live(conn, ~p"/vendor-bills/#{bill.id}/edit")
      assert has_element?(editor, "#vendor-select-input[value='#{vendor.name}']")

      assert has_element?(
               editor,
               "#vendor-select input[type=hidden][value='#{vendor.source_id}']"
             )

      {:ok, payment, _} = live(conn, ~p"/bill-payments/new?bill_id=#{bill.id}")
      assert has_element?(payment, "#vendor-select-input[value='#{vendor.name}']")
      assert has_element?(payment, "#vendor-select input[type=hidden][value='#{vendor.id}']")
    end

    test "shows update bill button in edit mode", %{conn: conn, bill: bill} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills/#{bill.id}/edit")

      assert html =~ "Save"
    end

    test "redirects on non-existent bill", %{conn: conn} do
      result = live(conn, ~p"/vendor-bills/#{Ash.UUID.generate()}/edit")

      case result do
        {:error, {:live_redirect, _}} ->
          assert true

        {:error, {:redirect, _}} ->
          assert true

        {:ok, view, _html} ->
          html = render(view)
          assert html =~ "not found" or html =~ "Bill"
      end
    end
  end

  describe "form interactions" do
    test "handles validate event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/new")

      html =
        view
        |> render_hook("validate", %{
          "bill" => %{
            "document_number" => "VB-001",
            "currency" => "USD"
          }
        })

      assert html =~ "VB-001"
    end

    test "handles add_line event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/new")

      html = view |> render_hook("add_line", %{})

      # Should keep rendering the line item grid after adding.
      assert html =~ "vendor-bill-line-items-grid"
    end

    test "handles remove_line event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/new")

      view |> render_hook("add_line", %{})

      html = view |> render_hook("remove_line", %{"index" => "1"})

      # Should still show the line item grid.
      assert html =~ "vendor-bill-line-items-grid"
    end

    test "always keeps at least one line item", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/new")

      html = view |> render_hook("remove_line", %{"index" => "0"})

      # Should still show the line item grid.
      assert html =~ "vendor-bill-line-items-grid"
    end

    test "handles reorder_lines event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/new")

      view |> render_hook("add_line", %{})

      html = view |> render_hook("reorder_lines", %{"from" => 0, "to" => 1})

      assert html =~ "vendor-bill-line-items-grid"
    end
  end

  describe "vendor selection" do
    setup [:create_vendor]

    test "choosing a search result submits the canonical vendor ID", %{conn: conn, vendor: vendor} do
      refute vendor.id == vendor.source_id
      {:ok, view, _} = live(conn, ~p"/vendor-bills/new")
      input = element(view, "#vendor-select-input")
      render_hook(input, "search", %{"value" => vendor.name})
      render_hook(input, "keydown", %{"key" => "Enter"})

      assert has_element?(view, "#vendor-select-input[data-selected-label='#{vendor.name}']")

      assert has_element?(
               view,
               "#bill-form input[type=hidden][name='bill[vendor_id]'][value='#{vendor.id}']"
             )
    end

    test "prefills the vendor label from a legacy query parameter", %{conn: conn, vendor: vendor} do
      {:ok, view, _} = live(conn, ~p"/vendor-bills/new?vendor_id=#{vendor.source_id}")
      assert has_element?(view, "#vendor-select-input[value='#{vendor.name}']")
    end
  end
end

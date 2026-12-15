# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesOrderLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Documents.LinesPersistence
  alias Backfill.Domains.{Document, Finance, Procurement}
  alias BackfillWeb.Canonical.SalesOrderLive.Form

  setup [:register_and_log_in_user]

  defp create_customer(%{tenant: tenant}) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => "customer-#{System.unique_integer([:positive])}",
            "name" => "Sales Order Customer",
            "email" => "sales-order@example.com"
          }
        },
        tenant: tenant.id
      )

    {:ok, customer: customer}
  end

  describe "list page" do
    test "shows the new sales order button", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-orders")

      assert html =~ "New Sales Order"
    end
  end

  describe "new form" do
    test "renders the sales order form in the details pane", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-orders/new")

      assert html =~ "sales-order-detail-pane"
      assert html =~ "sales-order-form"
      assert html =~ "sales-order-form-totals-panel"
      assert html =~ "sales-order-line-items-grid"
    end

    test "handles validate event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sales-orders/new")

      html =
        render_change(view, "validate", %{
          "sales_order" => %{
            "document_number" => "SO-1001",
            "status" => "draft",
            "currency" => "USD",
            "issued_at" => Date.to_iso8601(Date.utc_today())
          },
          "lines" => %{
            "0" => %{
              "description" => "Annual plan",
              "quantity" => "2",
              "rate" => "50.00",
              "amount" => ""
            }
          }
        })

      assert html =~ "SO-1001"
      assert html =~ "Annual plan"
      assert html =~ "$100.00"
    end

    test "loads customers for selection", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-orders/new")

      assert html =~ "Search customers..."
    end

    test "creates a sales order from line items and persists the lines", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/sales-orders/new")

      render_submit(view, "save", %{
        "sales_order" => %{
          "document_number" => "SO-2001",
          "status" => "draft",
          "currency" => "USD",
          "issued_at" => Date.to_iso8601(Date.utc_today())
        },
        "lines" => %{
          "0" => %{
            "description" => "Implementation",
            "quantity" => "2",
            "rate" => "150.00",
            "amount" => ""
          }
        },
        "save_action" => "close"
      })

      assert_redirect(view, ~p"/sales-orders")

      {:ok, sales_orders} =
        Procurement.list_canonical_sales_orders(tenant: tenant.id, actor: conn.assigns.actor)

      sales_order = Enum.find(sales_orders, &(&1.document_number == "SO-2001"))

      assert sales_order
      {:ok, list, _html} = live(conn, ~p"/sales-orders")

      list
      |> element(~s(tr[phx-click="select_record"][phx-value-id="#{sales_order.id}"]))
      |> render_click()

      assert URI.parse(assert_patch(list)).path == ~p"/sales-orders/#{sales_order.id}"
      assert Decimal.eq?(sales_order.total_amount, Decimal.new("300.00"))

      {:ok, versions} = Document.list_document_versions(sales_order.id, tenant: tenant.id)
      assert versions != []

      {:ok, persisted_lines} = LinesPersistence.load_lines_for_document(sales_order.id, tenant.id)
      assert length(persisted_lines) == 1
      line = Enum.at(persisted_lines, 0)
      assert line.description == "Implementation"
      assert Decimal.eq?(line.amount, Decimal.new("300.00"))
    end
  end

  describe "with customers" do
    setup [:create_customer]

    test "duplicates an open order into a separate draft with today's date", %{
      conn: conn,
      tenant: tenant,
      customer: customer
    } do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]

      params = %{
        "document_number" => "SO-ORIGINAL",
        "customer_id" => customer.id,
        "status" => "open",
        "currency" => "CAD",
        "issued_at" => "2025-04-24"
      }

      line = %{
        "description" => "Hosting",
        "quantity" => "2",
        "rate" => "45.00",
        "dimensions" => %{"class" => "services"}
      }

      {:ok, source} = Form.create_sales_order(tenant, params, [line], conn.assigns.actor)
      path = ~p"/sales-orders/new?duplicate_from=#{source.id}"
      {:ok, detail, _} = live(conn, ~p"/sales-orders/#{source.id}")
      assert has_element?(detail, ~s(.dropdown-content a[href="#{path}"]), "Duplicate")

      {:ok, view, _} = live(conn, path)
      assert [_] = Procurement.list_canonical_sales_orders!(opts)

      assert has_element?(
               view,
               ~s(#sales-order-form input[name="sales_order[document_number]"][value=""])
             )

      assert has_element?(
               view,
               ~s(#sales-order-form input[name="lines[0][description]"][value="Hosting"])
             )

      refute has_element?(view, ~s(#sales-order-form input[name="lines[0][line_ref]"]))

      view |> form("#sales-order-form") |> render_submit()
      assert_redirect(view, ~p"/sales-orders")
      [copy] = Enum.reject(Procurement.list_canonical_sales_orders!(opts), &(&1.id == source.id))
      assert copy.source_id != source.source_id
      assert copy.document_number == nil
      assert copy.approval_status == :draft
      assert copy.status == :draft
      assert DateTime.to_date(copy.issued_at) == Date.utc_today()
      assert copy.customer_id == customer.id
      assert copy.currency == "CAD"
      assert Decimal.equal?(copy.total_amount, Decimal.new("90.00"))
      assert {:ok, [saved]} = LinesPersistence.load_lines_for_document(copy.id, tenant.id)
      assert saved.dimensions["class"] == "services"
      assert Procurement.get_canonical_sales_order!(source.id, opts).status == :open
      assert [_] = Document.list_document_versions!(source.id, opts)
    end

    test "renders the customer section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-orders/new")

      assert html =~ "Customer"
    end
  end
end

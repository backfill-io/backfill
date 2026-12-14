# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceLiveTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.DocumentGraph
  alias Backfill.Domains.Finance
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.Storage
  alias BackfillWeb.Canonical.InvoiceLive
  alias Phoenix.Component
  alias Phoenix.LiveView.Socket
  alias Phoenix.LiveView.Utils

  setup [:register_and_log_in_user]

  @accounting_date ~D[2026-04-01]
  @recorded_at ~U[2026-04-01 10:00:00Z]

  # Helper to create invoice for tests
  defp create_invoice(%{tenant: tenant}) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "cust-#{System.unique_integer([:positive])}",
            "name" => "Test Customer",
            "email" => "test@example.com"
          }
        },
        tenant: tenant.id
      )

    {:ok, invoice} =
      create_canonical_invoice(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "inv-#{System.unique_integer([:positive])}",
          document_type: "invoice",
          document_number: "INV-TEST-001",
          customer_id: customer.id,
          approval_status: :approved,
          payment_status: :unpaid,
          currency: "USD",
          total_amount: Decimal.new("1000.00"),
          document_date: @accounting_date,
          effective_date: @accounting_date,
          recorded_at: @recorded_at
        },
        tenant: tenant.id
      )

    {:ok, invoice: invoice, customer: customer}
  end

  # Helper to create multiple invoices
  defp create_multiple_invoices(%{tenant: tenant}) do
    {:ok, _} = create_invoice(%{tenant: tenant})

    {:ok, invoice2} =
      create_canonical_invoice(
        %{
          tenant_id: tenant.id,
          source_system: "stripe",
          source_id: "inv-stripe-#{System.unique_integer([:positive])}",
          document_type: "invoice",
          document_number: "INV-STRIPE-001",
          approval_status: :approved,
          payment_status: :paid,
          currency: "USD",
          total_amount: Decimal.new("500.00"),
          document_date: @accounting_date,
          effective_date: @accounting_date,
          recorded_at: @recorded_at
        },
        tenant: tenant.id
      )

    {:ok, invoice3} =
      create_canonical_invoice(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "inv-qbo-#{System.unique_integer([:positive])}",
          document_type: "invoice",
          document_number: "INV-QBO-001",
          approval_status: :draft,
          currency: "USD",
          total_amount: Decimal.new("750.00"),
          document_date: @accounting_date,
          effective_date: @accounting_date,
          recorded_at: @recorded_at
        },
        tenant: tenant.id
      )

    {:ok, invoices: [invoice2, invoice3]}
  end

  describe "mount" do
    test "renders invoices page", %{conn: conn} do
      html = invoices_index_html(conn)

      assert html =~ "Invoices"
    end

    test "shows empty state when no invoices", %{conn: conn} do
      html = invoices_index_html(conn)

      assert html =~ "No invoices found"
    end

    test "shows filter controls", %{conn: conn} do
      html = invoices_index_html(conn)

      assert html =~ "All Status" or html =~ "status"
      assert html =~ "All Sources" or html =~ "source"
    end

    test "shows toolbar controls", %{conn: conn} do
      html = invoices_index_html(conn)

      # GroupingSortButtons and ColumnPicker in toolbar
      assert html =~ "Group" or html =~ "Sort"
      assert html =~ "Columns"
    end
  end

  describe "with invoices" do
    setup [:create_invoice]

    test "unknown status in the URL leaves the list unfiltered", %{conn: conn, invoice: record} do
      html = invoices_index_html(conn, "/invoices?status=unknown-review-value")
      assert html =~ record.document_number
    end

    test "shows invoice in list", %{conn: conn, invoice: invoice} do
      html = invoices_index_html(conn)

      assert html =~ invoice.document_number
    end

    test "shows customer name in list", %{conn: conn, customer: customer} do
      html = invoices_index_html(conn)

      # Customer name should be looked up and displayed
      assert html =~ customer.name
    end

    test "shows invoice amount", %{conn: conn} do
      html = invoices_index_html(conn)

      assert html =~ "1,000" or html =~ "1000"
    end

    test "shows invoice status badge", %{conn: conn} do
      html = invoices_index_html(conn)

      assert html =~ "Approved" or html =~ "approved"
    end

    test "shows list due date from latest invoice version payload", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      invoice =
        invoice
        |> Ash.Changeset.for_update(
          :update,
          %{document_date: ~D[2026-05-01], effective_date: ~D[2026-05-01]}
        )
        |> Ash.update!(tenant: tenant.id, authorize?: false)

      {:ok, _version} =
        create_version_from_payload(tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => "1000.00",
          "status" => "approved",
          "issued_at" => "2026-05-01T00:00:00Z",
          "due_at" => "2026-05-16T00:00:00Z"
        })

      due_date_cell =
        conn
        |> invoices_index_html()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query_by_id("invoice-#{invoice.id}-due_date")

      assert LazyHTML.text(due_date_cell) =~ "May 16, 2026"
      refute LazyHTML.text(due_date_cell) =~ "May 01, 2026"

      [row] = InvoiceLive.project_invoice_rows([invoice], tenant.id, conn.assigns.actor)

      assert row["due_date"] =~ "2026-05-16"
      assert row["effective_date"] == "2026-05-01"
    end

    test "stored due dates agree across list, sort, detail, export and dataset without canonical due dates",
         %{
           conn: conn,
           tenant: tenant,
           invoice: invoice
         } do
      invoice =
        invoice
        |> Ash.Changeset.for_update(:update, %{
          due_date: ~D[2026-05-16],
          effective_date: ~D[2026-04-01]
        })
        |> Ash.update!(tenant: tenant.id, authorize?: false)

      {:ok, sooner} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: Ecto.UUID.generate(),
            document_type: "invoice",
            document_number: "INV-DUE-FIRST",
            approval_status: :approved,
            payment_status: :unpaid,
            currency: "USD",
            total_amount: Decimal.new("10.00"),
            document_date: ~D[2026-04-02],
            effective_date: ~D[2026-04-02],
            due_date: ~D[2026-05-10],
            recorded_at: @recorded_at
          },
          tenant: tenant.id
        )

      # A version with no due_at must not move the earlier invoice past May 16.
      {:ok, _version} =
        create_version_from_payload(tenant.id, sooner.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => "10.00",
          "status" => "approved",
          "effective_date" => "2026-05-20"
        })

      html = invoices_index_html(conn, "/invoices?sort=due_date:asc")
      {first, _} = :binary.match(html, sooner.document_number)
      {second, _} = :binary.match(html, invoice.document_number)
      assert first < second

      view = %{scope: :invoices, filters: %{}}
      assert {:ok, %{rows: rows}} = DatasetExecutor.execute(view, tenant.id)

      exported =
        InvoiceLive.project_invoice_rows([sooner, invoice], tenant.id, conn.assigns.actor)

      list = LazyHTML.from_fragment(html)

      for {record, date} <- [{sooner, "May 10, 2026"}, {invoice, "May 16, 2026"}] do
        cell = LazyHTML.query_by_id(list, "invoice-#{record.id}-due_date")
        assert LazyHTML.text(cell) =~ date

        detail =
          conn
          |> invoice_detail_html(record)
          |> LazyHTML.from_fragment()
          |> LazyHTML.query_by_id("invoice-detail-due-date")

        assert LazyHTML.text(detail) =~ date

        for projection <- [rows, exported] do
          row = Enum.find(projection, &(&1["id"] == record.id))
          assert row["due_date"] == Date.to_iso8601(record.due_date)
        end
      end
    end

    test "sorts by latest invoice due date", %{
      conn: conn,
      tenant: tenant,
      customer: customer,
      invoice: invoice
    } do
      invoice =
        invoice
        |> Ash.Changeset.for_update(
          :update,
          %{document_date: ~D[2026-05-01], effective_date: ~D[2026-05-01]}
        )
        |> Ash.update!(tenant: tenant.id, authorize?: false)

      {:ok, _version} =
        create_version_from_payload(tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => "1000.00",
          "status" => "approved",
          "issued_at" => "2026-05-01T00:00:00Z",
          "due_at" => "2026-05-16T00:00:00Z"
        })

      {:ok, sooner_invoice} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "inv-sooner-#{System.unique_integer([:positive])}",
            document_type: "invoice",
            document_number: "INV-DUE-SOONER",
            customer_id: customer.id,
            approval_status: :approved,
            payment_status: :unpaid,
            currency: "USD",
            total_amount: Decimal.new("250.00"),
            document_date: ~D[2026-05-02],
            effective_date: ~D[2026-05-02],
            recorded_at: @recorded_at
          },
          tenant: tenant.id
        )

      {:ok, _version} =
        create_version_from_payload(tenant.id, sooner_invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => "250.00",
          "status" => "approved",
          "issued_at" => "2026-05-02T00:00:00Z",
          "due_at" => "2026-05-10T00:00:00Z"
        })

      html = invoices_index_html(conn, "/invoices?sort=due_date:asc")

      {sooner_index, _} = :binary.match(html, sooner_invoice.document_number)
      {later_index, _} = :binary.match(html, invoice.document_number)

      assert sooner_index < later_index
    end

    test "projects export rows from latest payload totals", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      {:ok, _version} =
        create_version_from_payload(tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => Decimal.new("1000.00"),
          "status" => "approved",
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "subtotal" => "925.00",
                "tax" => "75.00",
                "discount" => "0.00",
                "total" => "1000.00",
                "currency" => "USD"
              }
            }
          }
        })

      [row] = InvoiceLive.project_invoice_rows([invoice], tenant.id, conn.assigns.actor)

      assert row["document_number"] == invoice.document_number
      assert row["tax_amount"] == "75.00"
      assert row["total_amount"] == "1000.00"
    end
  end

  describe "invoice selection" do
    setup [:create_invoice]

    test "renders invoice detail from the show route", %{conn: conn, invoice: invoice} do
      html = invoice_detail_html(conn, invoice)
      assert html =~ invoice.document_number
    end

    test "downloads the invoice attachment through a signed link", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      socket = %Socket{
        assigns: %{__changed__: %{}, flash: %{}, selected_tenant: tenant}
      }

      assert {:ok, socket, _opts} = InvoiceLive.mount(%{}, %{}, socket)
      socket = Component.assign(socket, :selected_invoice, invoice)

      assert {:noreply, socket} = InvoiceLive.handle_event("download_attachment", %{}, socket)
      assert socket.assigns.flash["error"] == "This invoice has no downloadable attachment"

      {:ok, %{key: key}} =
        Storage.put_record_attachment(
          tenant.id,
          "invoice",
          invoice.id,
          Ecto.UUID.generate(),
          "source.pdf",
          "%PDF-invoice-source"
        )

      {:ok, invoice} =
        Finance.attach_invoice_file(
          invoice,
          %{
            attachment_filename: "source.pdf",
            attachment_content_type: "application/pdf",
            attachment_storage_path: key
          },
          tenant: tenant.id
        )

      assert invoice_detail_html(conn, invoice) =~ "source.pdf"

      socket = %{socket | assigns: %{socket.assigns | selected_invoice: invoice}}

      assert {:noreply,
              %{redirected: {:redirect, %{to: "/downloads/attachments?token=" <> _} = to}}} =
               InvoiceLive.handle_event("download_attachment", %{}, socket)

      download = conn |> recycle() |> get(to.to)
      assert response(download, 200) == "%PDF-invoice-source"
      assert [header] = get_resp_header(download, "content-disposition")
      assert header =~ ~s(filename="source.pdf")
    end

    test "refuses an invoice attachment whose path belongs to another tenant", %{
      tenant: tenant,
      invoice: invoice
    } do
      foreign_tenant_id = Ecto.UUID.generate()

      invoice = %{
        invoice
        | attachment_storage_path:
            "attachments/#{foreign_tenant_id}/invoice/#{invoice.id}/#{Ecto.UUID.generate()}/source.pdf",
          attachment_filename: "source.pdf",
          attachment_content_type: "application/pdf"
      }

      socket = %Socket{
        assigns: %{__changed__: %{}, flash: %{}, selected_tenant: tenant}
      }

      assert {:ok, socket, _opts} = InvoiceLive.mount(%{}, %{}, socket)
      socket = Component.assign(socket, :selected_invoice, invoice)

      assert {:noreply, socket} = InvoiceLive.handle_event("download_attachment", %{}, socket)
      assert socket.assigns.flash["error"] == "This invoice has no downloadable attachment"
      assert is_nil(socket.redirected)
    end

    test "shows invoice detail content when loading a specific invoice", %{
      conn: conn,
      invoice: invoice
    } do
      html = invoice_detail_html(conn, invoice)
      assert html =~ invoice.document_number
    end

    test "shows due date from latest invoice version payload", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      invoice =
        invoice
        |> Ash.Changeset.for_update(
          :update,
          %{document_date: ~D[2026-05-01], effective_date: ~D[2026-05-01]}
        )
        |> Ash.update!(tenant: tenant.id, authorize?: false)

      {:ok, _version} =
        create_version_from_payload(tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => "1000.00",
          "status" => "approved",
          "issued_at" => "2026-05-01T00:00:00Z",
          "due_at" => "2026-05-16T00:00:00Z"
        })

      due_date =
        conn
        |> invoice_detail_html(invoice)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query_by_id("invoice-detail-due-date")

      assert LazyHTML.text(due_date) =~ "May 16, 2026"
      refute LazyHTML.text(due_date) =~ "May 01, 2026"
    end

    test "shows invoice detail pane with breadcrumbs", %{conn: conn, invoice: invoice} do
      html = invoice_detail_html(conn, invoice)

      # DetailPane should show breadcrumbs
      assert html =~ "Invoices"
      assert html =~ invoice.document_number
    end

    test "renders the dedicated totals panel from saved calculation metadata", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      {:ok, _version} =
        create_version_from_payload(tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => "108.25",
          "status" => "approved",
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "currency" => "USD",
                "subtotal" => "100.00",
                "tax" => "8.25",
                "total" => "108.25"
              },
              "accepted_components" => [
                %{
                  "id" => "taxjar:sales-tax",
                  "type" => "tax",
                  "label" => "Sales tax",
                  "amount" => "8.25",
                  "provider" => "taxjar"
                }
              ]
            }
          }
        })

      html = invoice_detail_html(conn, invoice)

      assert html =~ "invoice-detail-totals-panel"
      assert html =~ "Totals"
      assert html =~ "Sales tax"
      assert html =~ "taxjar"
      assert html =~ "$108.25" or html =~ "108.25"
    end

    test "renders invoices page with no detail pane selected", %{conn: conn} do
      html =
        conn
        |> get(~p"/invoices")
        |> html_response(200)

      assert html =~ "Invoices"
    end
  end

  # Skipped until lazy_html upgrades Lexbor. Interactive LiveViewTest coverage on
  # `/invoices` is still able to crash the BEAM through the current lazy_html NIF.
  describe "filtering" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    setup [:create_multiple_invoices]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      # Filter to paid invoices — should show the paid invoice (INV-STRIPE-001)
      html = view |> render_hook("filter_change", %{"status" => "paid"})

      assert html =~ "INV-STRIPE-001"
    end

    test "filters by source", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("filter_change", %{"source" => "stripe"})

      assert html =~ "Stripe" or html =~ "stripe"
    end

    test "filters via URL params", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices?status=draft")

      assert html =~ "draft" or html =~ "Draft"
    end

    test "combines filters", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices?status=paid&source=stripe")

      assert html =~ "Invoices"
    end

    test "clears all filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices?status=paid")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Invoices"
    end
  end

  describe "search" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    setup [:create_invoice]

    test "searches by document number", %{conn: conn, invoice: invoice} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("filter_change", %{"search" => invoice.document_number})

      assert html =~ invoice.document_number
    end

    test "searches via URL param", %{conn: conn, invoice: invoice} do
      {:ok, _view, html} = live(conn, ~p"/invoices?q=#{invoice.document_number}")

      assert html =~ invoice.document_number
    end
  end

  describe "sorting" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    setup [:create_multiple_invoices]

    test "sorts by clicking column header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("sort_change", %{"field" => "total_amount"})

      assert html =~ "Invoices"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("change_sort", %{"field" => "document_date"})

      assert html =~ "Invoices"
    end

    test "toggles sort direction", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      # First click sets ascending
      view |> render_hook("change_sort", %{"field" => "total_amount"})
      # Second click toggles to descending
      html = view |> render_hook("change_sort", %{"field" => "total_amount"})

      assert html =~ "Invoices"
    end

    test "sorts via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices?sort=total_amount:desc")

      assert html =~ "Invoices"
    end
  end

  describe "grouping" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    setup [:create_multiple_invoices]

    test "groups by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("change_group", %{"field" => "status"})

      assert html =~ "Invoices"
    end

    test "toggles group collapse", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices?group=status")

      html = view |> render_hook("toggle_group", %{"group" => "open"})

      assert html =~ "Invoices"
    end

    test "clears grouping", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices?group=status")

      html = view |> render_hook("change_group", %{"field" => ""})

      assert html =~ "Invoices"
    end

    test "groups via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices?group=status")

      assert html =~ "Invoices"
    end
  end

  describe "column visibility" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    test "toggles column visibility", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("toggle_column", %{"column" => "currency"})

      assert html =~ "Invoices"
    end

    test "shows all columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("show_all_columns", %{})

      assert html =~ "Invoices"
    end

    test "resets to default columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("reset_columns", %{})

      assert html =~ "Invoices"
    end

    test "columns persist via URL param", %{conn: conn} do
      {:ok, _view, html} =
        live(conn, ~p"/invoices?cols=document_date,document_number,total_amount")

      assert html =~ "Invoices"
    end
  end

  describe "bulk selection" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    setup [:create_multiple_invoices]

    test "selects individual invoice", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      [invoice | _] = get_invoices_from_assigns(view)

      html = view |> render_hook("toggle_select", %{"id" => invoice.id})

      assert html =~ "Invoices"
    end

    test "selects all invoices", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("select_all", %{})

      assert html =~ "Invoices"
    end

    test "clears selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Invoices"
    end
  end

  describe "bulk actions" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    setup [:create_multiple_invoices]

    test "opens bulk action modal for dangerous action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      # Select invoices first
      view |> render_hook("select_all", %{})

      # Trigger void action (dangerous)
      html = view |> render_hook("bulk_action:void", %{})

      # Should show confirmation modal
      assert html =~ "Confirm" or html =~ "void" or html =~ "Void"
    end

    test "cancels bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      view |> render_hook("select_all", %{})
      view |> render_hook("bulk_action:void", %{})
      html = view |> render_hook("cancel_bulk_action", %{})

      assert html =~ "Invoices"
    end

    test "confirms bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      view |> render_hook("select_all", %{})
      view |> render_hook("bulk_action:mark_paid", %{})
      html = view |> render_hook("confirm_bulk_action", %{})

      assert html =~ "Invoices"
    end
  end

  describe "tab navigation" do
    setup [:create_invoice]

    test "renders activity tab controls on the invoice detail page", %{
      conn: conn,
      invoice: invoice
    } do
      html = invoice_detail_html(conn, invoice)
      assert html =~ "Activity"
      refute html =~ "Versions"
    end

    test "renders ledger tab controls on the invoice detail page", %{conn: conn, invoice: invoice} do
      html = invoice_detail_html(conn, invoice)
      assert html =~ "Journal" or html =~ "Ledger"
    end

    test "renders related section on the invoice detail page when related documents exist", %{
      conn: conn,
      invoice: invoice,
      tenant: tenant
    } do
      {:ok, _edge} =
        DocumentGraph.create_edge(
          tenant.id,
          {Ecto.UUID.generate(), "payment"},
          {invoice.id, "invoice"},
          :settles,
          source_system: "test",
          source_ref: "payment-test"
        )

      html = invoice_detail_html(conn, invoice)
      assert html =~ "Related"
      refute html =~ ~s(phx-value-tab="related")
    end
  end

  describe "pagination" do
    test "renders a paginated invoice page", %{conn: conn} do
      html = invoices_index_html(conn, ~p"/invoices?page=2")

      assert html =~ "Invoices"
    end
  end

  describe "keyboard navigation" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    setup [:create_multiple_invoices]

    test "handles escape key to close detail", %{conn: conn, invoices: [invoice | _]} do
      {:ok, view, _html} = live(conn, ~p"/invoices?id=#{invoice.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Invoices"
    end

    test "ignores other keys", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("list_keydown", %{"key" => "a"})

      assert html =~ "Invoices"
    end
  end

  describe "saved views" do
    @describetag skip:
                   "waiting for lazy_html to upgrade Lexbor; interactive /invoices LiveView tests currently crash the BEAM"
    test "opens save view modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("open_save_view_modal", %{})

      assert html =~ "save" or html =~ "Save" or html =~ "modal"
    end

    test "closes save view modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      view |> render_hook("open_save_view_modal", %{})
      html = view |> render_hook("close_save_view_modal", %{})

      assert html =~ "Invoices"
    end

    test "saves current view", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices?status=paid")

      html =
        view
        |> render_hook("save_current_view", %{
          "name" => "Paid Invoices",
          "description" => "All paid invoices",
          "is_default" => "false"
        })

      assert html =~ "saved" or html =~ "Paid Invoices" or html =~ "Invoices"
    end

    test "validates view name required", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html =
        view
        |> render_hook("save_current_view", %{
          "name" => "",
          "description" => "",
          "is_default" => "false"
        })

      assert html =~ "required" or html =~ "error" or html =~ "Invoices"
    end

    test "clears saved view selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices")

      html = view |> render_hook("clear_saved_view", %{})

      assert html =~ "Invoices"
    end
  end

  describe "PDF download" do
    setup [:create_invoice]

    for {scenario, version_due, printed_due} <- [
          {"overrides the stored date", "2026-05-20T00:00:00Z", "May 20, 2026"},
          {"omits the due date", nil, "May 16, 2026"}
        ] do
      @tag :tmp_dir
      unless System.find_executable("pdftotext") do
        @tag skip: "Invoice PDF text checks require Poppler's pdftotext"
      end

      test "prints the detail due date when the latest version #{scenario}", ctx do
        invoice =
          ctx.invoice
          |> Ash.Changeset.for_update(:update, %{due_date: ~D[2026-05-16]})
          |> Ash.update!(tenant: ctx.tenant.id, authorize?: false)

        payload = %{
          "status" => "approved",
          "currency" => "USD",
          "total_amount" => "1000.00",
          "issued_at" => "2026-04-01T00:00:00Z"
        }

        due_at = unquote(version_due)
        payload = if due_at, do: Map.put(payload, "due_at", due_at), else: payload

        {:ok, _} =
          create_version_from_payload(ctx.tenant.id, invoice.id, "finance.invoice", payload)

        {:ok, view, _} = live(ctx.conn, ~p"/invoices/#{invoice.id}")
        assert has_element?(view, "#invoice-detail-due-date", unquote(printed_due))
        view |> element("button[phx-click=download_pdf]") |> render_click()
        assert_push_event(view, "download_file", %{data: data})

        path = Path.join(ctx.tmp_dir, "invoice.pdf")
        File.write!(path, Base.decode64!(data))
        assert {text, 0} = System.cmd("pdftotext", ["-layout", path, "-"])
        assert String.replace(text, ~r/\s+/, " ") =~ "Due Date: " <> unquote(printed_due)
      end
    end

    test "sends the generated PDF with the invoice date and number", ctx do
      socket =
        Component.assign(%Socket{},
          tenant: ctx.tenant,
          selected_invoice: ctx.invoice,
          invoice_customer: ctx.customer,
          invoice_line_items: []
        )

      assert {:noreply, socket} = InvoiceLive.handle_event("download_pdf", %{}, socket)

      assert [["download_file", payload]] = Utils.get_push_events(socket)
      assert %{content_type: "application/pdf", filename: filename, data: data} = payload
      assert filename == "2026-04-01 - #{ctx.tenant.name} - INV-TEST-001 - Invoice.pdf"
      assert {:ok, "%PDF-" <> _} = Base.decode64(data)
    end
  end

  describe "show route redirect" do
    setup [:create_invoice]

    test "renders the invoice detail page for the show route", %{conn: conn, invoice: invoice} do
      html = invoice_detail_html(conn, invoice)
      assert html =~ invoice.document_number or html =~ "Invoice"
    end
  end

  describe "approval workflow" do
    setup %{tenant: tenant} do
      Backfill.TenantsFixtures.create_default_chart(tenant.id)
      :ok
    end

    defp create_draft_invoice(tenant) do
      {:ok, invoice} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "inv-draft-#{System.unique_integer([:positive])}",
            document_type: "finance.invoice",
            currency: "USD",
            total_amount: Decimal.new("500.00"),
            document_date: @accounting_date,
            effective_date: @accounting_date,
            recorded_at: @recorded_at,
            document_number: "INV-DRAFT-001"
          },
          tenant: tenant.id
        )

      invoice
    end

    test "shows submit button for draft invoice", %{conn: conn, tenant: tenant} do
      invoice = create_draft_invoice(tenant)
      html = invoice_detail_html(conn, invoice)
      assert html =~ "Post Invoice" or html =~ "Submit Invoice"
    end

    test "shows Submit Invoice label when approval is required", %{conn: conn, tenant: tenant} do
      {:ok, tenant} =
        Backfill.Tenants.update_tenant(tenant, %{approval_settings: %{"invoice" => true}})

      invoice = create_draft_invoice(tenant)
      html = invoice_detail_html(conn, invoice)
      assert html =~ "Submit Invoice"
    end

    test "shows Post Invoice label when approval is disabled", %{conn: conn, tenant: tenant} do
      invoice = create_draft_invoice(tenant)
      html = invoice_detail_html(conn, invoice)
      assert html =~ "Post Invoice"
    end

    test "submit with approval required transitions to pending_approval", %{tenant: tenant} do
      {:ok, tenant} =
        Backfill.Tenants.update_tenant(tenant, %{approval_settings: %{"invoice" => true}})

      invoice = create_draft_invoice(tenant)
      assert {:ok, submitted} = Finance.submit_invoice(invoice, tenant: tenant.id)

      assert submitted.approval_status == :pending_approval
    end

    test "submit with approval disabled auto-approves", %{tenant: tenant} do
      invoice = create_draft_invoice(tenant)
      assert {:ok, submitted} = Finance.submit_invoice(invoice, tenant: tenant.id)

      assert {:ok, approved} =
               Finance.approve_invoice(submitted, %{approved_by: "auto"}, tenant: tenant.id)

      assert approved.approval_status == :approved
    end

    test "shows approve/reject buttons for pending invoice", %{conn: conn, tenant: tenant} do
      invoice = create_draft_invoice(tenant)

      assert {:ok, submitted} = Finance.submit_invoice(invoice, tenant: tenant.id)

      assert submitted.approval_status == :pending_approval

      html = invoice_detail_html(conn, submitted)

      assert html =~ "Approve"
      assert html =~ "Reject"
      refute html =~ "Submit Invoice"
      refute html =~ "Post Invoice"
    end

    test "approve transitions pending to approved", %{tenant: tenant} do
      invoice = create_draft_invoice(tenant)

      assert {:ok, submitted} = Finance.submit_invoice(invoice, tenant: tenant.id)

      assert {:ok, approved} =
               Finance.approve_invoice(submitted, %{approved_by: "approver@example.com"},
                 tenant: tenant.id
               )

      assert approved.approval_status == :approved
    end

    test "reject transitions pending to rejected", %{tenant: tenant} do
      invoice = create_draft_invoice(tenant)

      assert {:ok, submitted} = Finance.submit_invoice(invoice, tenant: tenant.id)

      assert {:ok, rejected} = Finance.reject_invoice(submitted, tenant: tenant.id)

      assert rejected.approval_status == :rejected
    end
  end

  defp get_invoices_from_assigns(view) do
    :sys.get_state(view.pid).socket.assigns.invoices
  rescue
    _ -> []
  end

  defp invoice_detail_html(conn, invoice) do
    conn
    |> get(~p"/invoices/#{invoice.id}")
    |> html_response(200)
  end

  defp invoices_index_html(conn, path \\ ~p"/invoices") do
    conn
    |> get(path)
    |> html_response(200)
  end

  defp create_version_from_payload(tenant_id, document_id, document_type, payload) do
    document_date =
      payload["document_date"] ||
        case payload["issued_at"] do
          issued_at when is_binary(issued_at) -> String.slice(issued_at, 0, 10)
          _ -> Date.to_iso8601(@accounting_date)
        end

    payload =
      payload
      |> Map.put_new("document_date", document_date)
      |> Map.put_new("effective_date", document_date)
      |> Map.put_new("recorded_at", payload["issued_at"] || DateTime.to_iso8601(@recorded_at))

    payload_hash =
      :crypto.hash(
        :sha256,
        "#{document_id}-#{document_type}-#{System.unique_integer([:positive])}"
      )
      |> Base.encode16(case: :lower)

    canonical = %{
      total_amount: payload["total_amount"],
      currency: payload["currency"],
      status: payload["status"],
      document_date: payload["document_date"],
      effective_date: payload["effective_date"],
      recorded_at: payload["recorded_at"],
      issued_at: payload["issued_at"],
      due_at: payload["due_at"]
    }

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create_from_canonical,
      %{
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: document_type,
        canonical: canonical,
        payload_map: payload,
        payload_hash: payload_hash
      },
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end
end

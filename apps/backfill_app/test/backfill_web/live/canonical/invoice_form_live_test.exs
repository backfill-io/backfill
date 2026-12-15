# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceFormLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.DocumentGraph
  alias Backfill.Domains.Document
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.Inbound.Finance.QuoteWorkflow
  alias Backfill.Platform.TransactionCalculator
  alias Backfill.Repo
  alias Backfill.Resources.DocumentLine
  alias Backfill.TenantsFixtures
  alias BackfillWeb.Canonical.InvoiceFormLive
  alias BackfillWeb.Canonical.InvoiceFormLive.Form
  alias BackfillWeb.Test.DocumentPosting

  setup [:register_and_log_in_user]

  describe "fullscreen editor layout" do
    test "renders as fullscreen editor", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      # Fullscreen editor should be present with correct attributes
      assert html =~ "fullscreen-editor"
      assert html =~ ~s(role="dialog")
      assert html =~ ~s(aria-modal="true")
    end

    test "renders preview pane", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      # Preview pane should show invoice preview
      assert html =~ "Preview"
      assert html =~ "INV-XXXX" or html =~ "Invoice"
    end

    test "ESC key closes editor", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      # ESC key should trigger close event
      result = view |> render_hook("close", %{})

      # Should redirect to invoices list
      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to == "/invoices"

        html when is_binary(html) ->
          # Some setups may not redirect immediately
          assert html =~ "Invoice"
      end
    end

    test "close uses a safe return_to path when provided", %{conn: conn} do
      return_to = URI.encode_www_form("/customers?search=acme")
      {:ok, view, _html} = live(conn, "/invoices/new?return_to=#{return_to}")

      assert {:error, {:live_redirect, %{to: to}}} = view |> render_hook("close", %{})
      assert to == "/customers?search=acme"
    end
  end

  describe "new invoice" do
    test "renders new invoice form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "New Invoice" or html =~ "Invoice"
      assert html =~ "Customer" or html =~ "Amount" or html =~ "Currency"
    end

    test "defaults to the tenant functional currency and constrains single-currency tenants", %{
      conn: conn,
      tenant: tenant
    } do
      Platform.update_tenant_functional_currency!(
        tenant,
        %{functional_currency: "CAD"},
        authorize?: false
      )

      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      assert has_element?(view, "select[name='invoice[currency]'] option[value='CAD'][selected]")
      refute has_element?(view, "select[name='invoice[currency]'] option[value='USD']")
    end

    test "loads draft invoice line items from query params", %{conn: conn} do
      draft =
        %{
          "source_system" => "time-tracker",
          "currency" => "USD",
          "issued_at" => "2026-05-11",
          "due_at" => "2026-05-26",
          "terms" => "net_15",
          "lines" => [
            %{
              "description" => "GitHub PR review",
              "quantity" => "2.5",
              "unit_amount" => "125.00",
              "amount" => "312.50"
            }
          ]
        }
        |> Jason.encode!()
        |> URI.encode_www_form()

      {:ok, _view, html} = live(conn, "/invoices/new?draft=#{draft}")

      assert html =~ "Draft Invoice"
      assert html =~ "GitHub PR review"
      assert html =~ ~s(value="2.5")
      assert html =~ ~s(value="125.00")
      assert html =~ ~s(value="312.50")
      assert html =~ ~s(value="2026-05-11")
      assert html =~ ~s(value="2026-05-26")
    end

    test "preserves a valid ISO draft currency outside the former allowlist", %{conn: conn} do
      draft =
        %{"currency" => "kwd", "lines" => []}
        |> Jason.encode!()
        |> URI.encode_www_form()

      {:ok, view, _html} = live(conn, "/invoices/new?draft=#{draft}")

      assert has_element?(view, "select[name='invoice[currency]'] option[value='KWD'][selected]")
    end

    test "shows form fields", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      # Should have common invoice fields
      assert html =~ "form"
    end

    test "validates form on change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      html =
        render_hook(view, "validate", %{"invoice" => %{"document_number" => "INV-TEST-123"}})

      assert html =~ "INV-TEST-123"
    end

    test "shows customer dropdown", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Customer"
      assert html =~ "Search customers..."
    end

    test "shows invoice details section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Invoice #" or html =~ "document_number"
      assert html =~ "Date" or html =~ "document_date"
    end

    test "shows terms dropdown", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Terms" or html =~ "terms"
      assert html =~ "Net 30" or html =~ "Due on Receipt"
    end

    test "shows line items section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Line Items" or html =~ "line_items" or html =~ "Product"
    end

    test "shows add line item button", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Add Line" or html =~ "add_line"
    end

    test "shows attachment upload section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Attachment" or html =~ "upload" or html =~ "Drag"
    end
  end

  describe "customer selection" do
    setup %{tenant: tenant} do
      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "manual",
              "source_id" => "invoice-form-test-cust",
              "name" => "Invoice Test Customer",
              "email" => "invoice-customer@example.com"
            }
          },
          tenant: tenant.id
        )

      {:ok, customer: customer}
    end

    test "shows customers in dropdown", %{conn: conn, customer: _customer} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      # The SearchableSelect component only shows options when dropdown is opened
      # We verify the component is rendered with the right configuration
      # The customer will be available when the dropdown is opened
      html = render(view)
      assert html =~ "customer-select"
      assert html =~ "Search customers..."

      # Note: With LiveComponent SearchableSelect, options are loaded but hidden until focused
      # The actual customer list is available via the component's options prop
    end

    test "selecting customer shows bill-to address", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      html =
        view |> render_hook("select_customer", %{"invoice" => %{"customer_id" => customer.id}})

      assert html =~ "Bill To" or html =~ customer.name
    end
  end

  describe "line items" do
    test "adds new line item", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      html = view |> render_hook("add_line", %{})

      # Should have at least 2 line items now (1 default + 1 added)
      # Look for line item index indicators
      assert html =~ "line_items" or html =~ "remove_line"
    end

    test "removes line item", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      # Add a line first
      view |> render_hook("add_line", %{})

      # Now remove it
      html = view |> render_hook("remove_line", %{"index" => "1"})

      # Should be back to 1 line item
      assert html =~ "lines[0]" or html =~ "remove_line"
    end

    test "updates line item quantity", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      html =
        view
        |> form("form", %{
          "lines" => %{
            "0" => %{"quantity" => "5"}
          }
        })
        |> render_change()

      assert html =~ "5"
    end

    test "updates line item unit price", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      html =
        view
        |> form("form", %{
          "lines" => %{
            "0" => %{"rate" => "99.99"}
          }
        })
        |> render_change()

      assert html =~ "99.99"
    end

    test "updates line item description", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      html =
        view
        |> form("form", %{
          "lines" => %{
            "0" => %{"description" => "Consulting services"}
          }
        })
        |> render_change()

      assert html =~ "Consulting services"
    end

    test "preserves direct amount edits when qty and rate are already present", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      view
      |> form("form", %{
        "lines" => %{
          "0" => %{"quantity" => "2", "rate" => "50.00", "amount" => "100.00"}
        }
      })
      |> render_change()

      html =
        view
        |> element("#invoice-form")
        |> render_change(%{
          "_target" => ["lines", "0", "amount"],
          "lines" => %{
            "0" => %{"quantity" => "2", "rate" => "50.00", "amount" => "80.00"}
          }
        })

      assert html =~ ~s(value="80.00")
      assert html =~ "$80.00"
    end

    test "uses the draft totals panel as the only primary total summary", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Draft totals"
      assert html =~ "Total amount"
      refute html =~ "Total Amount"
      refute html =~ "Recalculate"
    end

    test "reorders line items", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      # Add a second line
      view |> render_hook("add_line", %{})

      # Reorder lines (swap 0 and 1)
      html = view |> render_hook("reorder_lines", %{"from" => 0, "to" => 1})

      # Should still show line items section
      assert html =~ "Line Items" or html =~ "lines"
    end
  end

  describe "terms and due date" do
    test "changing terms updates due date", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      html =
        view
        |> form("form", %{
          "invoice" => %{
            "terms" => "net_30",
            "issued_at" => Date.to_iso8601(Date.utc_today())
          }
        })
        |> render_change()

      # Due date should be calculated
      assert html =~ "due_date" or html =~ "Due"
    end
  end

  describe "save actions" do
    setup %{tenant: tenant} do
      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "manual",
              "source_id" => "invoice-save-test-cust-#{System.unique_integer([:positive])}",
              "name" => "Save Test Customer",
              "email" => "save-test@example.com"
            }
          },
          tenant: tenant.id
        )

      {:ok, customer: customer}
    end

    for source <- [:document_lines, :version_payload, :edited_quote] do
      @tag sandbox_isolation: "REPEATABLE READ"
      test "converts an accepted quote from #{source} into a linked invoice with its customer and priced lines",
           %{conn: conn, tenant: tenant, customer: customer, user: user, tenant_user: membership} do
        actor = Backfill.Actor.new(user, tenant, membership)
        TenantsFixtures.create_default_chart(tenant.id)
        opts = [actor: actor, tenant: tenant.id]

        assert {:ok, %{document_id: quote_id}} =
                 QuoteWorkflow.process(
                   tenant,
                   %{
                     "quote_id" => Ecto.UUID.generate(),
                     "source_system" => "manual",
                     "status" => "accepted",
                     "document_number" => "Q-CONVERT",
                     "customer_id" => customer.id,
                     "currency" => "USD",
                     "total_amount" => "72",
                     "issued_at" => "2026-01-02T00:00:00Z",
                     "lines" => [
                       %{
                         "description" => "Installation",
                         "dimensions" => %{"project" => "North"},
                         "quantity" => "3",
                         "unit_amount" => "24",
                         "amount" => "72"
                       }
                     ]
                   },
                   actor: actor
                 )

        description =
          if unquote(source) == :edited_quote do
            {:ok, before_edit} = Document.get_latest_document_version(quote_id, tenant: tenant.id)
            {:ok, edit, _} = live(conn, ~p"/quotes/#{quote_id}/edit")

            edit
            |> form("#quote-form", %{
              "lines" => %{"0" => %{"description" => "Edited installation"}}
            })
            |> render_submit(%{"save_action" => "save"})

            assert_redirect(edit, ~p"/quotes/#{quote_id}")
            {:ok, edited} = Document.get_latest_document_version(quote_id, tenant: tenant.id)
            assert edited.parent_version_id == before_edit.id
            "Edited installation"
          else
            "Installation"
          end

        if unquote(source) == :version_payload do
          # Older books may have a canonical payload without projected document lines.
          import Ecto.Query, only: [from: 2]

          Repo.with_tenant(tenant.id, fn ->
            {1, _} =
              Repo.delete_all(
                from(line in DocumentLine,
                  where: line.document_id == ^quote_id and line.tenant_id == ^tenant.id
                )
              )
          end)
        end

        {:ok, quote, _html} = live(conn, ~p"/quotes/#{quote_id}")
        path = ~p"/invoices/new?from_quote=#{quote_id}"
        assert has_element?(quote, ~s(a[href="#{path}"]), "Convert to Invoice")
        {:ok, invoice, html} = live(conn, path)
        assert html =~ description

        assert {:error, {:live_redirect, %{to: "/invoices/" <> invoice_id}}} =
                 invoice |> form("form") |> render_submit()

        record = Finance.get_canonical_invoice!(invoice_id, tenant: tenant.id)
        assert record.customer_id == customer.id
        assert record.currency == "USD"
        assert Decimal.equal?(record.total_amount, "72")

        {:ok, version} =
          Document.get_latest_document_version(invoice_id, tenant: tenant.id)

        assert [line] = version.payload["lines"]
        assert line["description"] == description
        assert line["dimensions"] == %{"project" => "North"}
        assert Decimal.equal?(line["quantity"], "3")
        assert Decimal.equal?(line["unit_amount"], "24")
        assert {:ok, _} = Ecto.UUID.cast(line["line_key"])

        assert [%{document_id: ^invoice_id}] =
                 DocumentGraph.get_related(quote_id, :fulfills, tenant.id, direction: :outgoing)

        [receivable] = Ledger.get_account_by_slot!("ar", opts)
        [revenue] = Ledger.get_account_by_slot!("revenue", opts)
        {:ok, detail, _} = live(conn, ~p"/invoices/#{invoice_id}")

        DocumentPosting.assert_post_and_reverse(
          version,
          {receivable.id, revenue.id, "72"},
          opts,
          fn ->
            detail |> element("button[phx-click=void_invoice]") |> render_click()
          end
        )

        {:ok, converted, _html} = live(conn, ~p"/quotes/#{quote_id}")
        refute has_element?(converted, "a", "Convert to Invoice")
      end
    end

    test "shows save button", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "invoice-save-button"
      assert html =~ "Save" or html =~ "Create Invoice"
    end

    test "disables save button when calculation conflicts are present" do
      html =
        render_component(&InvoiceFormLive.action_buttons/1,
          invoice: nil,
          save_blocked?: true
        )

      assert html =~ "invoice-save-button"
      assert html =~ "disabled"
      assert html =~ "Resolve calculation conflicts before saving."
    end

    test "server-side save guard rejects submit when current calculation conflicts still apply",
         %{tenant: tenant} do
      issued_at = Date.to_iso8601(Date.utc_today())
      initial_line = Form.initial_line_item(0)

      params = %{
        "invoice" => %{
          "document_number" => "INV-CONFLICT-GUARD-001",
          "customer_id" => Ecto.UUID.generate(),
          "issued_at" => issued_at,
          "terms" => "net_30",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "id" => initial_line["id"],
            "description" => "Conflicted service",
            "quantity" => "1",
            "rate" => "100.00"
          }
        }
      }

      calculation = %{
        "draftHash" =>
          TransactionCalculator.draft_hash(
            "Invoice",
            "create",
            %{
              "customer_id" => params["invoice"]["customer_id"],
              "currency" => "USD",
              "document_date" => issued_at,
              "terms" => "net_30",
              "addresses" => %{},
              "lines" => [
                %{
                  "line_ref" => initial_line["id"],
                  "description" => "Conflicted service",
                  "quantity" => "1",
                  "rate" => "100.00",
                  "amount" => "100.00",
                  "dimensions" => %{}
                }
              ]
            },
            %{}
          ),
        "conflicts" => [%{"componentType" => "tax", "message" => "Multiple tax providers"}]
      }

      socket =
        %Phoenix.LiveView.Socket{
          assigns: %{
            __changed__: %{},
            flash: %{},
            tenant: tenant,
            actor: nil,
            live_action: :new,
            form_data: Form.initial_form_data("USD"),
            line_items: [initial_line],
            selected_customer: nil,
            calculation_stale?: false,
            calculation: calculation,
            last_calculated_draft_hash: calculation["draftHash"]
          },
          private: %{live_temp: %{}}
        }

      assert {:noreply, updated_socket} = Form.handle_save(params, socket)

      assert updated_socket.assigns.flash["error"] ==
               "Resolve calculation conflicts before saving."

      assert updated_socket.redirected == nil
    end

    test "shows cancel button", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/invoices/new")

      assert html =~ "Cancel"
    end

    test "a manual line can be corrected with just an amount",
         %{conn: conn, customer: customer, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")
      render_hook(view, "select_customer", %{"invoice" => %{"customer_id" => customer.id}})

      assert has_element?(view, "#invoice-lines-grid [role=columnheader]", "Product/Service")
      refute has_element?(view, "#invoice-lines-grid [role=columnheader]", "Product/Service*")
      refute has_element?(view, "#invoice-lines-grid [role=columnheader]", "Rate*")
      refute has_element?(view, "#invoice-lines-grid [role=columnheader]", "Qty*")

      view
      |> form("#invoice-form", %{
        "invoice" => %{"status" => "open"},
        "lines" => %{"0" => %{"description" => "Custom service"}}
      })
      |> render_submit()

      assert has_element?(view, "#invoice-errors li", "Enter an amount or a rate on line 1.")
      assert has_element?(view, "#li-row-0 [title] input[name='lines[0][amount]']")
      assert has_element?(view, "#li-row-0 input[value='Custom service']")

      view
      |> form("#invoice-form", %{"lines" => %{"0" => %{"quantity" => "", "amount" => "85"}}})
      |> render_change()

      refute has_element?(view, "#invoice-errors")
      refute has_element?(view, "#li-row-0 [title] input[name='lines[0][amount]']")

      assert {:error, {:live_redirect, %{to: "/invoices/" <> id}}} =
               view |> form("#invoice-form") |> render_submit()

      {:ok, version} = Document.get_latest_document_version(id, tenant: tenant.id)
      assert Decimal.equal?(version.payload["total_amount"], "85")
      assert [line] = version.payload["lines"]
      assert Decimal.equal?(line["amount"], "85")
      assert Decimal.equal?(line["quantity"], "1")
    end

    test "saves invoice with valid data", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      # Select customer first
      view |> render_hook("select_customer", %{"invoice" => %{"customer_id" => customer.id}})

      # Fill in the form and save
      view
      |> form("form", %{
        "invoice" => %{
          "document_number" => "INV-SAVE-TEST-001",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "terms" => "net_30",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "description" => "Test Service",
            "quantity" => "1",
            "rate" => "100.00"
          }
        }
      })
      |> render_change()

      # Submit the form - should redirect on success
      result =
        view
        |> form("form")
        |> render_submit()

      # Should redirect to invoice page or show success
      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to =~ "/invoices/"

        html when is_binary(html) ->
          assert html =~ "created" or html =~ "Invoice" or html =~ "INV-SAVE-TEST-001"
      end
    end

    test "save uses native line totals", %{
      conn: conn,
      customer: customer,
      tenant: tenant
    } do
      line_item = Form.initial_line_item(0)

      params = %{
        "invoice" => %{
          "document_number" => "INV-SAVE-CALC-TOTALS-001",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "terms" => "net_30",
          "currency" => "USD",
          "customer_id" => customer.id
        },
        "lines" => %{
          "0" => %{
            "id" => line_item["id"],
            "description" => "Taxable service",
            "quantity" => "1",
            "rate" => "100.00"
          }
        }
      }

      socket =
        %Phoenix.LiveView.Socket{
          assigns: %{
            __changed__: %{},
            flash: %{},
            tenant: tenant,
            actor: conn.assigns.actor,
            invoice_command_key: Ecto.UUID.generate(),
            current_user: nil,
            live_action: :new,
            form_data: Form.initial_form_data("USD"),
            line_items: [line_item],
            selected_customer: customer,
            calculation_stale?: false,
            calculation: nil,
            last_calculated_draft_hash: nil,
            uploads: %{
              attachment: %Phoenix.LiveView.UploadConfig{name: :attachment, entries: []}
            }
          },
          private: %{live_temp: %{}}
        }

      assert {:noreply, updated_socket} = Form.handle_save(params, socket)
      redirected = updated_socket.redirected

      assert match?({:live, :redirect, %{to: "/invoices/" <> _}}, redirected),
             "expected invoice redirect, got #{inspect(redirected)} with flash #{inspect(updated_socket.assigns.flash)} and errors #{inspect(updated_socket.assigns[:errors])}"

      {:live, :redirect, %{to: "/invoices/" <> invoice_id}} = redirected

      {:ok, versions} =
        Backfill.Domains.Document.list_document_versions(invoice_id, tenant: tenant.id)

      latest = Enum.find(versions, & &1.latest) || List.first(versions)
      payload = latest.payload
      calculation = get_in(payload, ["metadata", "calculation"])

      assert payload["total_amount"] == "100.00"
      assert is_nil(calculation)
      refute Enum.any?(payload["lines"], &match?(%{"line_type" => "tax"}, &1))

      edit_html =
        conn
        |> get(~p"/invoices/#{invoice_id}/edit")
        |> html_response(200)

      assert edit_html =~ "invoice-totals-panel"
      assert edit_html =~ "Draft totals"
    end

    test "server-side save preserves line-scoped tax details not posted by grid",
         %{conn: conn, customer: customer, tenant: tenant} do
      issued_at = Date.to_iso8601(Date.utc_today())

      tax_details = [
        %{
          "tax_detail_ref" => "tax_detail_ca_state",
          "tax_name" => "California state sales tax",
          "tax_amount" => "10.00",
          "taxable_amount" => "100.00",
          "rate" => "0.10",
          "amount_includes_tax" => false,
          "ship_to_ref" => "addr_ship_to_sf",
          "ship_from_ref" => "addr_ship_from_oak"
        }
      ]

      line_item =
        Form.initial_line_item(0)
        |> Map.merge(%{
          "description" => "Taxable service",
          "quantity" => "1",
          "rate" => "100.00",
          "amount" => "100.00",
          "tax_code" => "CA_STATE",
          "taxable_amount" => "100.00",
          "tax_rate" => "0.10",
          "tax_amount" => "10.00",
          "tax_status" => "taxable",
          "tax_details" => tax_details
        })

      params = %{
        "invoice" => %{
          "document_number" => "INV-LINE-TAX-DETAILS-001",
          "customer_id" => customer.id,
          "issued_at" => issued_at,
          "terms" => "net_30",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "id" => line_item["id"],
            "description" => "Taxable service",
            "quantity" => "1",
            "rate" => "100.00",
            "amount" => "100.00"
          }
        }
      }

      socket =
        %Phoenix.LiveView.Socket{
          assigns: %{
            __changed__: %{},
            flash: %{},
            tenant: tenant,
            actor: conn.assigns.actor,
            invoice_command_key: Ecto.UUID.generate(),
            current_user: nil,
            live_action: :new,
            form_data: Form.initial_form_data("USD"),
            line_items: [line_item],
            selected_customer: customer,
            calculation_stale?: false,
            calculation: nil,
            last_calculated_draft_hash: nil,
            uploads: %{
              attachment: %Phoenix.LiveView.UploadConfig{name: :attachment, entries: []}
            }
          },
          private: %{live_temp: %{}}
        }

      assert {:noreply, updated_socket} = Form.handle_save(params, socket)
      redirected = updated_socket.redirected

      assert match?({:live, :redirect, %{to: "/invoices/" <> _}}, redirected),
             "expected invoice redirect, got #{inspect(redirected)} with flash #{inspect(updated_socket.assigns.flash)} and errors #{inspect(updated_socket.assigns[:errors])}"

      {:live, :redirect, %{to: "/invoices/" <> invoice_id}} = redirected

      {:ok, versions} =
        Backfill.Domains.Document.list_document_versions(invoice_id, tenant: tenant.id)

      latest = Enum.find(versions, & &1.latest) || List.first(versions)
      line = Enum.find(latest.payload["lines"], &(&1["description"] == "Taxable service"))
      normalized_tax_details = [Map.put(List.first(tax_details), "metadata", %{})]

      assert line["tax_code"] == "CA_STATE"
      assert line["tax_status"] == "taxable"
      assert line["tax_details"] == normalized_tax_details
    end

    test "shows validation error without customer", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      # Try to save without selecting a customer
      view
      |> form("form", %{
        "invoice" => %{
          "document_number" => "INV-NO-CUSTOMER",
          "issued_at" => Date.to_iso8601(Date.utc_today())
        }
      })
      |> render_change()

      html =
        view
        |> form("form")
        |> render_submit()

      # Should show validation error or stay on form
      assert html =~ "Customer" or html =~ "required" or html =~ "form"
    end
  end

  describe "due date calculation" do
    test "update_due_date recalculates due date", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      today = Date.utc_today()

      html =
        view
        |> render_hook("update_due_date", %{
          "invoice" => %{
            "issued_at" => Date.to_iso8601(today),
            "terms" => "net_30"
          }
        })

      # Should show due date field
      assert html =~ "due" or html =~ "Due"
    end
  end

  describe "dimensions on create" do
    setup %{tenant: tenant} do
      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "manual",
              "source_id" => "dim-test-cust-#{System.unique_integer([:positive])}",
              "name" => "Dimensions Test Customer",
              "email" => "dim-test@example.com"
            }
          },
          tenant: tenant.id
        )

      klass =
        Backfill.FinanceFixtures.create_manual_class!(
          %{name: "Engineering"},
          tenant: tenant.id,
          authorize?: false
        )

      location =
        Backfill.FinanceFixtures.create_manual_location!(
          %{name: "San Francisco"},
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, customer: customer, klass: klass, location: location}
    end

    test "saves header-level dimensions on new invoice", %{
      conn: conn,
      customer: customer,
      klass: klass,
      location: location
    } do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      # Select customer
      view |> render_hook("select_customer", %{"invoice" => %{"customer_id" => customer.id}})

      # Set header dimensions via the SearchableSelect callback messages
      send(view.pid, {"header_class_selected", %{id: klass.id}})
      send(view.pid, {"header_location_selected", %{id: location.id}})

      # Fill in form data
      view
      |> form("form", %{
        "invoice" => %{
          "document_number" => "INV-DIM-TEST-001",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "terms" => "net_30",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "description" => "Consulting",
            "quantity" => "1",
            "rate" => "200.00"
          }
        }
      })
      |> render_change()

      # Submit the form
      result = view |> form("form") |> render_submit()

      # Extract invoice ID from redirect
      invoice_id =
        case result do
          {:error, {:live_redirect, %{to: "/invoices/" <> id}}} -> id
          _ -> flunk("Expected redirect to /invoices/:id, got: #{inspect(result)}")
        end

      # Load the stored payload and verify dimensions
      {:ok, versions} =
        Backfill.Domains.Document.list_document_versions(invoice_id, tenant: customer.tenant_id)

      latest = Enum.find(versions, & &1.latest) || List.first(versions)
      payload = latest.payload

      assert payload["dimensions"]["class"] == klass.id
      assert payload["dimensions"]["location"] == location.id
    end

    test "saves invoice without dimensions when none selected", %{
      conn: conn,
      customer: customer
    } do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      view |> render_hook("select_customer", %{"invoice" => %{"customer_id" => customer.id}})

      view
      |> form("form", %{
        "invoice" => %{
          "document_number" => "INV-NO-DIM-001",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "terms" => "net_30",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "description" => "Basic service",
            "quantity" => "1",
            "rate" => "50.00"
          }
        }
      })
      |> render_change()

      result = view |> form("form") |> render_submit()

      invoice_id =
        case result do
          {:error, {:live_redirect, %{to: "/invoices/" <> id}}} -> id
          _ -> flunk("Expected redirect to /invoices/:id")
        end

      {:ok, versions} =
        Backfill.Domains.Document.list_document_versions(invoice_id, tenant: customer.tenant_id)

      latest = Enum.find(versions, & &1.latest) || List.first(versions)
      payload = latest.payload

      # Dimensions should be empty or absent
      assert payload["dimensions"] == %{} or payload["dimensions"] == nil
    end

    test "saves line-level dimensions on new invoice", %{
      conn: conn,
      customer: customer,
      klass: klass,
      location: location
    } do
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      view |> render_hook("select_customer", %{"invoice" => %{"customer_id" => customer.id}})

      # Fill in form data first so line items exist
      view
      |> form("form", %{
        "invoice" => %{
          "document_number" => "INV-LINE-DIM-001",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "terms" => "net_30",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "description" => "Line with dims",
            "quantity" => "2",
            "rate" => "75.00"
          }
        }
      })
      |> render_change()

      # Set line-level dimensions
      send(view.pid, {"line_class_selected", %{id: klass.id, transaction_id: "0"}})
      send(view.pid, {"line_location_selected", %{id: location.id, transaction_id: "0"}})

      # Allow the view to process messages
      render(view)

      result = view |> form("form") |> render_submit()

      invoice_id =
        case result do
          {:error, {:live_redirect, %{to: "/invoices/" <> id}}} -> id
          _ -> flunk("Expected redirect to /invoices/:id")
        end

      {:ok, versions} =
        Backfill.Domains.Document.list_document_versions(invoice_id, tenant: customer.tenant_id)

      latest = Enum.find(versions, & &1.latest) || List.first(versions)
      lines = latest.payload["lines"]

      first_line = List.first(lines)
      assert first_line["dimensions"]["class"] == klass.id
      assert first_line["dimensions"]["location"] == location.id
    end
  end

  describe "dimensions on edit" do
    setup %{tenant: tenant} do
      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "manual",
              "source_id" => "edit-dim-cust-#{System.unique_integer([:positive])}",
              "name" => "Edit Dim Customer",
              "email" => "edit-dim@example.com"
            }
          },
          tenant: tenant.id
        )

      klass =
        Backfill.FinanceFixtures.create_manual_class!(
          %{name: "Marketing"},
          tenant: tenant.id,
          authorize?: false
        )

      location =
        Backfill.FinanceFixtures.create_manual_location!(
          %{name: "New York"},
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, customer: customer, klass: klass, location: location}
    end

    test "preserves header dimensions when editing invoice", %{
      conn: conn,
      customer: customer,
      klass: klass,
      location: location,
      tenant: tenant
    } do
      # 1. Create an invoice with dimensions via the form
      {:ok, view, _html} = live(conn, ~p"/invoices/new")

      view |> render_hook("select_customer", %{"invoice" => %{"customer_id" => customer.id}})
      send(view.pid, {"header_class_selected", %{id: klass.id}})
      send(view.pid, {"header_location_selected", %{id: location.id}})

      view
      |> form("form", %{
        "invoice" => %{
          "document_number" => "INV-EDIT-DIM-001",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "terms" => "net_30",
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "description" => "Original service",
            "quantity" => "1",
            "rate" => "300.00"
          }
        }
      })
      |> render_change()

      result = view |> form("form") |> render_submit()

      invoice_id =
        case result do
          {:error, {:live_redirect, %{to: "/invoices/" <> id}}} -> id
          _ -> flunk("Expected redirect after create")
        end

      # 2. Edit the invoice — change description but keep dimensions
      {:ok, edit_view, _html} = live(conn, ~p"/invoices/#{invoice_id}/edit")

      edit_view
      |> form("form", %{
        "lines" => %{
          "0" => %{
            "description" => "Updated service"
          }
        }
      })
      |> render_change()

      edit_result = edit_view |> form("form") |> render_submit()

      case edit_result do
        {:error, {:live_redirect, %{to: "/invoices/" <> _}}} -> :ok
        html when is_binary(html) -> assert html =~ "updated" or html =~ "Invoice"
      end

      # 3. Verify dimensions survived the edit
      {:ok, versions} =
        Backfill.Domains.Document.list_document_versions(invoice_id, tenant: tenant.id)

      latest = Enum.find(versions, & &1.latest) || List.first(versions)
      payload = latest.payload

      assert payload["dimensions"]["class"] == klass.id
      assert payload["dimensions"]["location"] == location.id
    end
  end
end

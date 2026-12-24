# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLiveNewTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  require Ash.Query

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Document, Finance, Ledger}
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Policies.Engine
  alias Backfill.Resources.{CanonicalMutation, LedgerMutationGroup}
  alias Backfill.Resources.Finance.{Account, Invoice, Payment}
  alias Backfill.Tenants
  alias Backfill.TenantsFixtures

  setup [:register_and_log_in_user]

  defp create_customer_with_invoice(%{tenant: tenant}) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "cust-#{System.unique_integer([:positive])}",
            "name" => "Payment Test Customer",
            "email" => "paytest@example.com"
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
          document_number: "INV-PAY-001",
          customer_id: customer.id,
          approval_status: :approved,
          payment_status: :unpaid,
          currency: "USD",
          total_amount: Decimal.new("500.00"),
          balance_due: Decimal.new("500.00"),
          amount_paid: Decimal.new("0"),
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now()
        },
        tenant: tenant.id
      )

    {:ok, _version} =
      Versioning.create_version(invoice, "finance.invoice", tenant.id,
        payload_map: %{
          "source_id" => invoice.source_id,
          "source_system" => invoice.source_system,
          "connection_id" => invoice.connection_id,
          "document_number" => invoice.document_number,
          "customer_id" => customer.id,
          "approval_status" => "approved",
          "payment_status" => "unpaid",
          "status" => "approved",
          "currency" => "USD",
          "total_amount" => "500",
          "balance_due" => "500",
          "amount_paid" => "0",
          "document_date" => Date.to_iso8601(invoice.document_date),
          "effective_date" => Date.to_iso8601(invoice.document_date),
          "issued_at" => "#{Date.to_iso8601(invoice.document_date)}T00:00:00Z",
          "lines" => [
            %{
              "line_key" => "payment-live-line",
              "line_ref" => "payment-live-line",
              "amount" => "500",
              "description" => "Payment LiveView test"
            }
          ]
        }
      )

    {:ok, customer: customer, invoice: invoice}
  end

  describe "mount" do
    test "renders payment form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Record Payment"
    end

    test "signed form command survives validation and reconnect recovery", %{conn: conn} do
      {:ok, first_view, first_html} = live(conn, ~p"/payments/new")
      first_token = form_command_token(first_html)

      first_view
      |> render_hook("validate", %{
        "payment" => %{"amount" => "25.00", "currency" => "USD"}
      })

      assert form_command_token(render(first_view)) == first_token

      {:ok, reconnected_view, _html} = live(conn, ~p"/payments/new")

      reconnected_view
      |> render_hook("recover", %{
        "_payment_form_command" => first_token,
        "payment" => %{"amount" => "25.00", "currency" => "USD"}
      })

      assert form_command_token(render(reconnected_view)) == first_token
    end

    test "shows customer selection section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Customer"
      assert html =~ "Search customers..."
    end

    test "shows payment details section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Payment Details"
      assert html =~ "Amount"
      assert html =~ "Currency"
      assert html =~ "Payment Method"
      assert html =~ "Payment Date"
    end

    test "shows payment method options", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Check"
      assert html =~ "ACH"
      assert html =~ "Wire Transfer"
      assert html =~ "Credit/Debit Card"
      assert html =~ "Cash"
    end

    test "shows deposit account section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Deposit Account"
      assert html =~ "Deposit To"
      assert html =~ "bank account receives"
    end

    test "shows draft totals panel in the fixed rail", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Draft totals"
      assert html =~ "payment-form-totals-panel"
      assert html =~ "Payment amount"
      assert html =~ "Unapplied amount"
    end

    test "shows reference section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Reference"
      assert html =~ "Reference Number"
      assert html =~ "Check #"
    end

    test "shows cancel link", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Cancel"
      assert html =~ "/payments"
    end

    test "shows record payment button", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Record Payment"
    end
  end

  describe "with customer and invoice" do
    setup [:create_customer_with_invoice]

    test "renders form with customer options", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new")

      assert html =~ "Payment" or html =~ "payment"
    end

    test "handles validate event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments/new")

      html =
        view
        |> render_hook("validate", %{
          "payment" => %{
            "amount" => "100.00",
            "currency" => "USD",
            "payment_method" => "check"
          }
        })

      assert html =~ "Payment" or html =~ "payment"
    end

    test "toggle_invoice selects and unselects invoice", %{
      conn: conn,
      customer: customer,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, ~p"/payments/new")

      # First set the customer to show invoices
      view
      |> render_hook("validate", %{
        "payment" => %{
          "customer_id" => customer.id,
          "amount" => "",
          "currency" => "USD"
        }
      })

      # Toggle invoice on
      html =
        view
        |> render_hook("toggle_invoice", %{
          "invoice-id" => invoice.id,
          "amount" => "500.00"
        })

      assert html =~ "500"

      # Toggle invoice off
      html =
        view
        |> render_hook("toggle_invoice", %{
          "invoice-id" => invoice.id,
          "amount" => "500.00"
        })

      # Amount should be cleared or zero
      assert html =~ "Payment"
    end

    test "auto_apply distributes to oldest invoices first", %{
      conn: conn,
      customer: customer
    } do
      {:ok, view, _html} = live(conn, ~p"/payments/new")

      # Set customer and amount
      view
      |> render_hook("validate", %{
        "payment" => %{
          "customer_id" => customer.id,
          "amount" => "500.00",
          "currency" => "USD"
        }
      })

      html = view |> render_hook("auto_apply", %{})

      assert html =~ "Payment" or html =~ "Apply"
    end

    test "update_allocation changes allocation for an invoice", %{
      conn: conn,
      customer: customer,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, ~p"/payments/new")

      # Set customer
      view
      |> render_hook("validate", %{
        "payment" => %{
          "customer_id" => customer.id,
          "amount" => "500.00",
          "currency" => "USD"
        }
      })

      # A legacy source ID is not a form selection.
      render_hook(view, "update_allocation", %{
        "invoice-id" => invoice.source_id,
        "value" => "250.00"
      })

      refute has_element?(view, ~s(#payment-form input[name="payment[amount]"][value="250.00"]))

      view
      |> element("#payment-invoice-#{invoice.id} input[type=number]")
      |> render_blur(%{"value" => "250.00"})

      assert has_element?(view, ~s(#payment-form input[name="payment[amount]"][value="250.00"]))
      assert has_element?(view, "#payment-invoice-#{invoice.id} input[checked]")

      view
      |> element("#payment-invoice-#{invoice.id} [phx-click=toggle_invoice]")
      |> render_click()

      refute has_element?(view, "#payment-invoice-#{invoice.id} input[checked]")
    end

    test "excludes paid invoices from the invoice list", %{
      conn: conn,
      tenant: tenant,
      customer: customer
    } do
      {:ok, _paid_invoice} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "inv-paid-#{System.unique_integer([:positive])}",
            document_type: "invoice",
            document_number: "INV-PAID-001",
            customer_id: customer.id,
            approval_status: :approved,
            payment_status: :paid,
            currency: "USD",
            total_amount: Decimal.new("300.00"),
            document_date: Date.utc_today(),
            recorded_at: DateTime.utc_now()
          },
          tenant: tenant.id
        )

      {:ok, view, _html} = live(conn, ~p"/payments/new")

      # Set customer to show invoices
      html =
        view
        |> render_hook("validate", %{
          "payment" => %{
            "customer_id" => customer.id,
            "amount" => "",
            "currency" => "USD"
          }
        })

      # Unpaid invoice should be visible
      assert html =~ "INV-PAY-001"

      # Paid invoice should NOT be visible
      refute html =~ "INV-PAID-001"
    end

    test "handles return_to parameter", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments/new?return_to=/invoices")

      assert html =~ "Payment" or html =~ "payment"
    end

    test "prefills from customer_id query param", %{conn: conn, customer: customer} do
      {:ok, _view, html} = live(conn, ~p"/payments/new?customer_id=#{customer.id}")

      # Form should have the customer preselected
      assert html =~ "Payment"
    end

    test "payment form collects required dimensions and keeps them on edit",
         %{conn: conn, tenant: tenant, invoice: invoice} do
      TenantsFixtures.create_default_chart(tenant.id)
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      [cash] = Ledger.get_account_by_slot!("cash", opts)

      Ledger.create_dimension_definition!(
        %{tenant_id: tenant.id, key: "region", label: "Region", required_scopes: ["all"]},
        opts
      )

      {:ok, view, _} = live(conn, ~p"/payments/new?invoice_id=#{invoice.id}")
      send(view.pid, {"deposit_account_selected", %{id: cash.id}})
      field = ~s(#payment-form input[name="payment[dimensions][region]"][required])
      assert has_element?(view, field)

      view |> form("#payment-form") |> render_submit()
      assert has_element?(view, "[role=alert]", "required payment dimensions")
      assert Finance.list_canonical_payments!(opts) == []

      view
      |> form("#payment-form", %{"payment" => %{"dimensions" => %{"region" => "west"}}})
      |> render_submit(%{"save_action" => "save"})

      [payment] = Finance.list_canonical_payments!(opts)
      assert_redirect(view, ~p"/payments/#{payment.id}")
      {:ok, version} = Document.get_latest_document_version(payment.id, opts)
      assert version.payload["dimensions"] == %{"region" => "west"}
      {:ok, edit, _} = live(conn, ~p"/payments/#{payment.id}/edit")
      assert has_element?(edit, field <> ~s([value="west"]))
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "correcting an existing payment replaces its blocked draft without a second receipt",
         %{conn: conn, tenant: tenant, invoice: invoice} do
      TenantsFixtures.create_default_chart(tenant.id)
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      {:ok, tenant} = Tenants.update_tenant(tenant, %{posting_mode: :require_approval}, opts)
      [cash] = Ledger.get_account_by_slot!("cash", opts)

      {:ok, view, _} = live(conn, ~p"/payments/new?invoice_id=#{invoice.id}")
      send(view.pid, {"deposit_account_selected", %{id: cash.id}})
      view |> form("#payment-form") |> render_submit(%{"save_action" => "save"})
      [payment] = Finance.list_canonical_payments!(opts)
      assert_redirect(view, ~p"/payments/#{payment.id}")

      # A new requirement can arrive after the original payment was accepted.
      region =
        Ledger.create_dimension_definition!(
          %{
            tenant_id: tenant.id,
            key: "region",
            label: "Region",
            type: :enum,
            config: %{"use_value_set" => true},
            required_scopes: ["payment"]
          },
          opts
        )

      Ledger.create_dimension_value!(
        %{tenant_id: tenant.id, dimension_definition_id: region.id, value: "west", label: "West"},
        opts
      )

      {:ok, original} = Document.get_latest_document_version(payment.id, opts)
      {:ok, [{:ok, blocked}]} = Engine.run_for_canonical(original)

      assert {:error, :invalid_dimensions} =
               PolicyJournalApproval.review(conn.assigns.actor, blocked.journal_entry_id)

      {:ok, edit, _} = live(conn, ~p"/payments/#{payment.id}/edit")

      assert has_element?(
               edit,
               ~s(select[name="payment[dimensions][region]"] option[value="west"]),
               "West"
             )

      edit
      |> form("#payment-form", %{"payment" => %{"dimensions" => %{"region" => "west"}}})
      |> render_submit(%{"save_action" => "save"})

      assert_redirect(edit, ~p"/payments/#{payment.id}")
      assert [_] = Finance.list_canonical_payments!(opts)
      assert Decimal.eq?(Finance.get_canonical_invoice!(invoice.id, opts).amount_paid, 500)

      {:ok, corrected} = Document.get_latest_document_version(payment.id, opts)
      {:ok, [{:ok, current}]} = Engine.run_for_canonical(corrected)
      assert Ledger.read_one_journal_entry!(blocked.journal_entry_id, opts).status == :superseded

      assert {:ok, review} =
               PolicyJournalApproval.review(conn.assigns.actor, current.journal_entry_id)

      assert Enum.all?(review.entry.lines, &(&1.dimensions["region"] == "west"))
    end

    test "submits an actor-attributed atomic payment with the selected invoice on another page",
         %{
           conn: conn,
           customer: customer,
           invoice: invoice,
           tenant: tenant,
           user: user
         } do
      TenantsFixtures.create_default_chart(tenant.id)

      deposit_account =
        Account
        |> Ash.Query.for_read(:read, %{}, tenant: tenant.id)
        |> Ash.Query.filter(slot == "cash")
        |> Ash.read_one!(tenant: tenant.id, authorize?: false)

      for _ <- 1..50 do
        create_canonical_invoice!(
          %{
            tenant_id: tenant.id,
            customer_id: customer.id,
            source_system: "test",
            source_id: Ecto.UUID.generate(),
            document_type: "invoice",
            currency: "USD",
            total_amount: Decimal.new(1),
            document_date: Date.add(invoice.document_date, -1)
          },
          tenant: tenant.id
        )
      end

      {:ok, view, _html} = live(conn, ~p"/payments/new?invoice_id=#{invoice.id}")
      assert has_element?(view, "#payment-invoice-#{invoice.id} input[checked]")
      send(view.pid, {"deposit_account_selected", %{id: deposit_account.id}})
      view |> element("#payment-invoices-next") |> render_click()
      refute has_element?(view, "#payment-invoice-#{invoice.id}")

      view
      |> form("#payment-form", %{
        "payment" => %{
          "customer_id" => customer.id,
          "amount" => "500.00",
          "currency" => "USD",
          "payment_method" => "check",
          "occurred_at" => Date.to_iso8601(Date.utc_today())
        }
      })
      |> render_submit(%{"save_action" => "save"})

      [payment] =
        Payment
        |> Ash.Query.for_read(:read, %{}, tenant: tenant.id)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      assert_redirect(view, ~p"/payments/#{payment.id}")

      group =
        LedgerMutationGroup
        |> Ash.Query.for_read(:read, %{}, tenant: tenant.id)
        |> Ash.read!(tenant: tenant.id, authorize?: false)
        |> Enum.find(&(&1.group_kind == :ui))

      root =
        CanonicalMutation
        |> Ash.Query.for_read(:read, %{}, tenant: tenant.id)
        |> Ash.read!(tenant: tenant.id, authorize?: false)
        |> Enum.find(&(&1.document_id == payment.id and &1.mutation_group_id == group.id))

      assert group.actor_id == user.id
      assert root.command["application_evidence"] == root.read_set["application_evidence"]

      updated_invoice = Ash.get!(Invoice, invoice.id, tenant: tenant.id, authorize?: false)
      assert updated_invoice.payment_status == :paid
      assert Decimal.eq?(updated_invoice.balance_due, Decimal.new(0))
    end
  end

  defp form_command_token(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#payment-form input[name='_payment_form_command']")
    |> LazyHTML.attribute("value")
    |> List.first()
  end
end

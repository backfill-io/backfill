# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BillPaymentFormLiveTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias Backfill.Domains.{Ledger, Procurement}
  alias Backfill.Inbound.Finance.VendorBillWorkflow
  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Provenance.Specs.BillPayment, as: BillPaymentSpec

  setup [:register_and_log_in_user]

  @mutation_skip if GlMutationRegistry.registered_spec?(BillPaymentSpec),
                   do: false,
                   else: "BillPayment provenance spec is unregistered"

  defp create_vendor_with_bill(%{
         tenant: tenant,
         user: user,
         tenant_user: tenant_user
       }) do
    {:ok, vendor} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "vendor-#{System.unique_integer([:positive])}",
          name: "Bill Payment Vendor"
        },
        tenant: tenant.id
      )

    bill =
      if GlMutationRegistry.registered_spec?(BillPaymentSpec) do
        source_id = "vb-#{System.unique_integer([:positive])}"
        command_key = Ecto.UUID.generate()

        {:ok, result} =
          VendorBillWorkflow.process(
            tenant,
            %{
              "bill_id" => source_id,
              "source_id" => source_id,
              "source_system" => "ui",
              "vendor_id" => vendor.id,
              "total_amount" => "800",
              "amount_paid" => "0",
              "amount_remaining" => "800",
              "currency" => "USD",
              "bill_date" => "2026-07-30",
              "document_date" => "2026-07-30",
              "effective_date" => "2026-07-30",
              "status" => "approved",
              "approval_status" => "approved",
              "payment_status" => "unpaid",
              "lines" => []
            },
            actor: Actor.new(user, tenant, tenant_user),
            actor_provenance: [
              surface: :ui,
              action: :create,
              idempotency_key: command_key,
              correlation_id: command_key,
              executor_id: "BillPaymentFormLiveTest:vendor_bill"
            ],
            quarantine?: false
          )

        Procurement.get_canonical_vendor_bill!(result.document_id,
          tenant: tenant.id,
          authorize?: false
        )
      else
        {:ok, bill} =
          create_canonical_vendor_bill(
            %{
              tenant_id: tenant.id,
              source_system: "manual",
              source_id: "vb-#{System.unique_integer([:positive])}",
              vendor_id: vendor.source_id,
              total_amount: Decimal.new("800.00"),
              currency: "USD",
              approval_status: :approved,
              payment_status: :unpaid
            },
            tenant: tenant.id
          )

        bill
      end

    {:ok, vendor: vendor, bill: bill}
  end

  describe "mount" do
    test "renders bill payment form in the details pane", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bill-payments/new")

      assert html =~ "New Bill Payment"
      assert html =~ "bill-payment-form"
      assert html =~ "bill-payment-form-totals-panel"
    end
  end

  describe "with vendor and bill" do
    setup [:create_vendor_with_bill]

    test "shows vendors in form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bill-payments/new")

      assert html =~ "Search vendors..."
    end

    test "handles validate event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bill-payments/new")

      html =
        view
        |> render_hook("validate", %{
          "payment" => %{
            "amount" => "400.00",
            "currency" => "USD",
            "payment_method" => "check"
          }
        })

      assert html =~ "400.00"
    end

    test "renders form fields", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bill-payments/new")

      assert html =~ "Amount"
      assert html =~ "Currency"
      assert html =~ "Payment Method"
    end

    @tag skip: @mutation_skip
    test "submits an authenticated recoverable command through the workflow", %{
      conn: conn,
      tenant: tenant,
      vendor: vendor,
      bill: bill
    } do
      {:ok, view, _html} = live(conn, ~p"/bill-payments/new")
      send(view.pid, {"bill_selected", %{id: to_string(bill.id)}})
      _html = render(view)

      assert has_element?(view, "#payment-form-1099-type option[value=''][selected]")

      view
      |> form("#bill-payment-form", %{
        "payment" => %{
          "vendor_id" => vendor.id,
          "bill_id" => bill.id,
          "amount" => "400",
          "currency" => "USD",
          "payment_date" => "2026-07-30",
          "form_1099_type" => "1099-MISC-10",
          "payment_method" => "ach"
        }
      })
      |> render_submit()

      assert_redirect(view)

      [payment] =
        Procurement.list_canonical_bill_payments!(tenant: tenant.id, authorize?: false)

      assert payment.vendor_id == vendor.id
      assert payment.bill_id == bill.id
      assert payment.is_1099_eligible
      assert payment.form_1099_type == "1099-MISC-10"
      assert Decimal.eq?(payment.amount, Decimal.new("400"))
    end

    @tag skip: @mutation_skip
    test "marking a vendor includes a previously recorded ACH payment in the correct tax year",
         %{conn: conn, vendor: vendor, bill: bill} do
      {:ok, payment, _} = live(conn, ~p"/bill-payments/new")
      send(payment.pid, {"bill_selected", %{id: bill.id}})
      render(payment)

      payment
      |> form("#bill-payment-form", %{
        "payment" => %{
          "vendor_id" => vendor.id,
          "bill_id" => bill.id,
          "amount" => "700",
          "currency" => "USD",
          "payment_date" => "2026-07-30",
          "payment_method" => "ach"
        }
      })
      |> render_submit()

      assert_redirect(payment)
      report_path = ~p"/reports/form-1099?preset=custom&year=2026"
      {:ok, before_edit, _} = live(conn, report_path)
      refute has_element?(before_edit, "#form-1099-vendor-#{vendor.id}")

      {:ok, editor, _} = live(conn, ~p"/vendors/#{vendor.id}/edit")
      editor |> form("#vendor-form", %{"vendor" => %{"is_1099" => "true"}}) |> render_submit()
      assert_redirect(editor)

      {:ok, report, _} = live(conn, report_path)
      row = "#form-1099-vendor-#{vendor.id}"
      assert has_element?(report, row, vendor.name)
      assert has_element?(report, row, "700.00")
      assert has_element?(report, row, "Below threshold")
    end

    test "excludes paid bills from the bill list", %{conn: conn, tenant: tenant, vendor: vendor} do
      {:ok, _paid_bill} =
        create_canonical_vendor_bill(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "vb-paid-#{System.unique_integer([:positive])}",
            document_number: "BILL-PAID-001",
            vendor_id: vendor.source_id,
            total_amount: Decimal.new("600.00"),
            currency: "USD",
            approval_status: :approved,
            payment_status: :paid
          },
          tenant: tenant.id
        )

      {:ok, view, _html} = live(conn, ~p"/bill-payments/new")

      # Paid bill should NOT appear in the bill selector options
      refute render(view) =~ "BILL-PAID-001"
    end
  end
end

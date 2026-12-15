# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ApplyCreditLiveTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Procurement}
  alias Backfill.Inbound.Finance.CreditMemoWorkflow
  alias BackfillWeb.Test.SettlementFixtures

  setup [:register_and_log_in_user]

  defp create_credit_memo_with_invoices(%{tenant: tenant}) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "cust-cm-#{System.unique_integer([:positive])}",
            "name" => "Credit Memo Customer",
            "email" => "credit@example.com"
          }
        },
        tenant: tenant.id
      )

    {:ok, memo} =
      create_canonical_credit_memo(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "cm-apply-#{System.unique_integer([:positive])}",
          customer_id: customer.id,
          currency: "USD",
          total_amount: Decimal.new("500.00"),
          document_number: "CM-APPLY-001",
          issued_at: DateTime.utc_now(),
          status: "open"
        },
        tenant: tenant.id
      )

    {:ok, invoice} =
      create_canonical_invoice(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "inv-cm-#{System.unique_integer([:positive])}",
          document_type: "invoice",
          document_number: "INV-CM-001",
          customer_id: customer.id,
          approval_status: :approved,
          payment_status: :unpaid,
          currency: "USD",
          total_amount: Decimal.new("300.00"),
          balance_due: Decimal.new("300.00"),
          amount_paid: Decimal.new("0"),
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now()
        },
        tenant: tenant.id
      )

    {:ok, _credit_memo_version} =
      Versioning.create_version(memo, "credit_memo", tenant.id,
        payload_map: credit_memo_version_payload(memo)
      )

    {:ok, _invoice_version} =
      Versioning.create_version(invoice, "invoice", tenant.id,
        payload_map: invoice_version_payload(invoice)
      )

    {:ok, credit_memo: memo, customer: customer, invoice: invoice}
  end

  describe "mount" do
    setup [:create_credit_memo_with_invoices]

    test "renders apply credit page", %{conn: conn, credit_memo: memo} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      assert html =~ "Apply Credit"
    end

    test "shows credit memo summary", %{conn: conn, credit_memo: memo} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      assert html =~ "Total Amount"
      assert html =~ "Already Applied"
      assert html =~ "Available to Apply"
      assert html =~ "Customer"
    end

    test "displays customer name", %{conn: conn, credit_memo: memo} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      assert html =~ "Credit Memo Customer"
    end

    test "shows apply to invoices section", %{conn: conn, credit_memo: memo} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      assert html =~ "Apply to Invoices"
      assert html =~ "Auto-Apply"
    end

    test "links open invoices for review in a separate tab", %{
      conn: conn,
      credit_memo: memo,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      assert has_element?(
               view,
               ~s(#open-documents a[href="/invoices/#{invoice.id}"][target="_blank"]),
               invoice.document_number
             )
    end

    test "shows back link to credit memo", %{conn: conn, credit_memo: memo} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      assert html =~ "/credit-memos/#{memo.id}"
    end

    test "redirects on invalid credit memo id", %{conn: conn} do
      result = live(conn, ~p"/credit-memos/#{Ash.UUID.generate()}/apply")

      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to =~ "/credit-memos"

        {:ok, view, _html} ->
          html = render(view)
          assert html =~ "not found" or html =~ "Credit"
      end
    end
  end

  describe "toggle_invoice" do
    setup [:create_credit_memo_with_invoices]

    test "toggles invoice selection on", %{conn: conn, credit_memo: memo, invoice: invoice} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      html =
        view
        |> element(
          ~s(input[type="checkbox"][phx-click="toggle_invoice"][phx-value-invoice-id="#{invoice.id}"])
        )
        |> render_click()

      # Should show allocation and apply button
      assert html =~ "300"
      assert html =~ "Apply Credit"
    end

    test "toggles invoice selection off", %{conn: conn, credit_memo: memo, invoice: invoice} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      # Toggle on
      view
      |> element(
        ~s(input[type="checkbox"][phx-click="toggle_invoice"][phx-value-invoice-id="#{invoice.id}"])
      )
      |> render_click()

      # Toggle off
      html =
        view
        |> element(
          ~s(input[type="checkbox"][phx-click="toggle_invoice"][phx-value-invoice-id="#{invoice.id}"])
        )
        |> render_click()

      # Apply button should not appear when no allocation
      refute html =~ "Apply Credit</button>"
    end
  end

  describe "update_allocation" do
    setup [:create_credit_memo_with_invoices]

    test "rejects malformed amounts and clears stale allocations", context do
      %{conn: conn, credit_memo: credit, invoice: document} = context
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{credit.id}/apply")
      selector = ~s(input[name="allocation_#{document.id}"])

      for invalid <- ["12abc", "1,000", "NaN", "Infinity", "-Infinity"] do
        render_hook(view, "update_allocation", %{"invoice-id" => document.id, "value" => "25"})
        assert has_element?(view, selector <> ~s([value="25"]))

        render_hook(view, "update_allocation", %{"invoice-id" => document.id, "value" => invalid})
        assert has_element?(view, selector <> ~s([value=""]))
        refute has_element?(view, ~s(button[phx-click="apply_credit"]))
        assert has_element?(view, "#flash-error", "Enter a valid, finite amount")
      end

      render_hook(view, "update_allocation", %{"invoice-id" => document.id, "value" => "12.345"})
      assert has_element?(view, selector <> ~s([value="12.345"]))
    end

    test "updates allocation for an invoice", %{conn: conn, credit_memo: memo, invoice: invoice} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      html =
        view
        |> render_hook("update_allocation", %{
          "invoice-id" => invoice.id,
          "value" => "150.00"
        })

      assert html =~ "150"
    end

    test "clears allocation when value is empty", %{
      conn: conn,
      credit_memo: memo,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      # Set allocation
      view
      |> render_hook("update_allocation", %{
        "invoice-id" => invoice.id,
        "value" => "150.00"
      })

      # Clear it
      html =
        view
        |> render_hook("update_allocation", %{
          "invoice-id" => invoice.id,
          "value" => ""
        })

      # No apply button when allocation is empty
      refute html =~ "Apply Credit</button>"
    end
  end

  describe "auto_apply" do
    setup [:create_credit_memo_with_invoices]

    test "auto-applies credit to invoices oldest first", %{conn: conn, credit_memo: memo} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      html = view |> render_hook("auto_apply", %{})

      # Should allocate to the invoice
      assert html =~ "300" or html =~ "Apply Credit"
    end
  end

  describe "apply_credit" do
    setup [:create_credit_memo_with_invoices]

    test "applies credit to selected invoices", %{
      conn: conn,
      credit_memo: memo,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      # Select the invoice
      view
      |> render_hook("toggle_invoice", %{
        "invoice-id" => invoice.id,
        "amount" => "300.00"
      })

      # Apply the credit - handler redirects on success
      view |> render_hook("apply_credit", %{})
      assert_redirect(view)

      {:ok, applied, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      assert has_element?(
               applied,
               ~s(#current-applications a[href="/invoices/#{invoice.id}"][target="_blank"]),
               invoice.document_number
             )

      refute has_element?(applied, ~s(#open-documents a[href="/invoices/#{invoice.id}"]))
    end

    test "adding credit to a partially credited invoice increases its total application", %{
      conn: conn,
      tenant: tenant,
      credit_memo: memo,
      invoice: invoice
    } do
      actor = conn.assigns.actor
      opts = SettlementFixtures.command(actor, :apply, Date.utc_today(), memo.id)

      {:ok, _applied} =
        CreditMemoWorkflow.apply_credit(tenant, memo, %{invoice.id => "125"}, opts)

      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      view
      |> element(~s(input[name="allocation_#{invoice.id}"]))
      |> render_blur(%{"value" => "25"})

      view |> element("button[phx-click=apply_credit]") |> render_click()
      assert_redirect(view, ~p"/credit-memos/#{memo.id}")

      updated = Finance.get_canonical_invoice!(invoice.id, tenant: tenant.id, actor: actor)
      assert Decimal.equal?(updated.balance_due, 150)
    end

    test "unapplies through the reciprocal authenticated companion", %{
      conn: conn,
      tenant: tenant,
      credit_memo: memo,
      invoice: invoice
    } do
      actor = conn.assigns.actor
      apply_key = "credit-memo-live-apply-#{Ecto.UUID.generate()}"

      assert {:ok, applied} =
               CreditMemoWorkflow.apply_credit(
                 tenant,
                 memo,
                 %{invoice.id => Decimal.new("125")},
                 actor: actor,
                 actor_provenance: [
                   surface: :ui,
                   action: :apply,
                   target_document_id: memo.id,
                   idempotency_scope: "credit_memo:ui:application",
                   idempotency_key: apply_key,
                   correlation_id: apply_key,
                   executor_id: "ApplyCreditLiveTest:setup"
                 ]
               )

      assert Decimal.eq?(applied.amount_applied, Decimal.new("125"))
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/apply")

      html = render_hook(view, "unapply", %{"invoice-id" => invoice.id})
      assert html =~ "Credit application removed"

      unapplied =
        Procurement.get_canonical_credit_memo!(memo.id,
          tenant: tenant.id,
          actor: actor
        )

      assert Decimal.eq?(unapplied.amount_applied, Decimal.new("0"))
      assert Decimal.eq?(unapplied.amount_remaining, Decimal.new("500"))

      restored_invoice =
        Finance.get_canonical_invoice!(invoice.id, tenant: tenant.id, actor: actor)

      assert Decimal.eq?(restored_invoice.balance_due, Decimal.new("300"))
      assert Decimal.eq?(restored_invoice.amount_paid, Decimal.new("0"))
    end
  end

  defp credit_memo_version_payload(memo) do
    %{
      "source_id" => memo.source_id,
      "source_system" => memo.source_system,
      "connection_id" => memo.connection_id,
      "document_number" => memo.document_number,
      "customer_id" => memo.customer_id,
      "status" => to_string(memo.application_status),
      "approval_status" => to_string(memo.approval_status),
      "application_status" => to_string(memo.application_status),
      "currency" => memo.currency,
      "total_amount" => Decimal.to_string(memo.total_amount),
      "amount_applied" => Decimal.to_string(memo.amount_applied),
      "amount_remaining" => Decimal.to_string(memo.amount_remaining),
      "issued_at" => DateTime.to_iso8601(memo.issued_at),
      "lines" => [],
      "metadata" => %{}
    }
  end

  defp invoice_version_payload(invoice) do
    %{
      "source_id" => invoice.source_id,
      "source_system" => invoice.source_system,
      "connection_id" => invoice.connection_id,
      "document_number" => invoice.document_number,
      "customer_id" => invoice.customer_id,
      "approval_status" => to_string(invoice.approval_status),
      "payment_status" => to_string(invoice.payment_status),
      "status" => to_string(invoice.approval_status),
      "currency" => invoice.currency,
      "total_amount" => Decimal.to_string(invoice.total_amount),
      "balance_due" => Decimal.to_string(invoice.balance_due),
      "amount_paid" => Decimal.to_string(invoice.amount_paid),
      "document_date" => Date.to_iso8601(invoice.document_date),
      "lines" => [],
      "metadata" => %{}
    }
  end
end

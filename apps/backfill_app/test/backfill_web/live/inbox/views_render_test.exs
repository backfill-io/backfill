# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.ViewsRenderTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias BackfillWeb.InboxLive.Views

  describe "detail_content/1" do
    test "renders bank transaction details in sections without monospace detail values" do
      transaction = %{
        id: Ecto.UUID.generate(),
        merchant_name: "Example Bank",
        description: "EXAMPLE BANK CARD PAYMENT",
        amount: Decimal.new("1250.50"),
        currency: "USD",
        posted_at: ~D[2025-01-15],
        status: :pending
      }

      html =
        render_component(&Views.detail_content/1,
          detail_source: :bank_transaction,
          detail: transaction,
          categorize_form: %{},
          expense_accounts: [],
          revenue_accounts: [],
          transfer_accounts: [],
          customers: [],
          vendors: [],
          active_inbox_txn_tab: "details"
        )

      document = LazyHTML.from_fragment(html)
      transaction_section = LazyHTML.query_by_id(document, "inbox-transaction-details")
      merchant_section = LazyHTML.query_by_id(document, "inbox-merchant-details")

      assert Enum.count(transaction_section) == 1
      assert Enum.count(merchant_section) == 1
      assert LazyHTML.text(transaction_section) =~ "Transaction Details"
      assert LazyHTML.text(transaction_section) =~ "Transaction ID"
      assert LazyHTML.text(merchant_section) =~ "Merchant Details"
      assert LazyHTML.text(merchant_section) =~ "Full Description"

      refute LazyHTML.to_html(transaction_section) =~ "font-mono"
      refute LazyHTML.to_html(merchant_section) =~ "font-mono"
      refute LazyHTML.text(transaction_section) =~ "Status"
    end

    test "renders bank transaction categorize fields in grouped sections" do
      transaction = %{
        id: Ecto.UUID.generate(),
        merchant_name: "EXAMPLE HOSTING",
        description: "EXAMPLE HOSTING",
        amount: Decimal.new("-32.50"),
        currency: "USD",
        posted_at: ~D[2025-01-17],
        status: :pending
      }

      html =
        render_component(&Views.detail_content/1,
          detail_source: :bank_transaction,
          detail: transaction,
          categorize_form: %{},
          expense_accounts: [],
          revenue_accounts: [],
          transfer_accounts: [],
          customers: [],
          vendors: [],
          active_inbox_txn_tab: "overview"
        )

      document = LazyHTML.from_fragment(html)
      classification = LazyHTML.query_by_id(document, "inbox-categorize-classification")
      details = LazyHTML.query_by_id(document, "inbox-categorize-details")
      automation = LazyHTML.query_by_id(document, "inbox-categorize-automation")

      assert Enum.count(classification) == 1
      assert Enum.count(details) == 1
      assert Enum.count(automation) == 1
      assert LazyHTML.text(classification) =~ "Categorization"
      assert LazyHTML.text(details) =~ "Customer / Vendor"
      assert LazyHTML.text(automation) =~ "Save as rule"
      assert LazyHTML.text(automation) =~ "using description \"EXAMPLE HOSTING\""
    end

    test "renders import error validation details instead of only the raw reason" do
      task = %{
        id: Ecto.UUID.generate(),
        status: :open,
        task_type: :import_error,
        source_type: "quarantine_record",
        source_id: Ecto.UUID.generate(),
        description: "Invalid payload",
        metadata: %{
          "workflow" => "inbound.invoice",
          "reason" => "invalid_payload",
          "details" => %{"errors" => %{"invoice_id" => ["can't be blank"]}},
          "payload" => %{"source_system" => "mcp"}
        }
      }

      html = render_inbox_task_detail(task)
      document = LazyHTML.from_fragment(html)
      summary = LazyHTML.query_by_id(document, "inbox-import-error-summary")
      field_errors = LazyHTML.query_by_id(document, "inbox-import-error-fields")

      assert Enum.count(summary) == 1
      assert Enum.count(field_errors) == 1
      assert LazyHTML.text(field_errors) =~ "Invoice ID"
      assert LazyHTML.text(field_errors) =~ "can't be blank"
      refute LazyHTML.text(summary) =~ "invalid_payload"
    end
  end

  describe "detail_footer/1" do
    test "hides retry for non-retryable import quarantine workflows" do
      task = import_error_task("import.invoices")

      html = render_import_error_footer(task)
      document = LazyHTML.from_fragment(html)

      refute LazyHTML.text(document) =~ "Retry Import"
      assert LazyHTML.text(document) =~ "Resolving or dismissing will not post"
    end

    test "shows retry for retryable quarantine workflows" do
      task = import_error_task("inbound.customer")

      html = render_import_error_footer(task)
      document = LazyHTML.from_fragment(html)

      assert LazyHTML.text(document) =~ "Retry Import"
    end

    test "hides retired GL replay controls and displays the fail-closed contract" do
      task = import_error_task("inbound.invoice")

      detail_html = render_inbox_task_detail(task)
      footer_html = render_import_error_footer(task)
      detail = LazyHTML.from_fragment(detail_html)
      footer = LazyHTML.from_fragment(footer_html)

      assert LazyHTML.text(detail) =~
               "cannot be replayed without authenticated host evidence"

      assert LazyHTML.text(footer) =~
               "cannot be replayed without authenticated host evidence"

      assert LazyHTML.text(footer) =~ "Dismiss"
      assert LazyHTML.text(footer) =~ "Resolve"
      refute LazyHTML.text(footer) =~ "Retry Import"
      refute LazyHTML.text(footer) =~ "Edit & Resubmit"
      refute footer_html =~ ~s(phx-click="retry_import")
      refute footer_html =~ ~s(phx-click="open_resubmit_editor")
    end
  end

  defp render_inbox_task_detail(task) do
    render_component(&Views.detail_content/1,
      detail_source: :inbox_task,
      detail: task,
      tenant: %{id: Ecto.UUID.generate()},
      categorize_form: %{},
      expense_accounts: [],
      revenue_accounts: [],
      transfer_accounts: [],
      document_form: %{},
      selected_transaction_ids: [],
      doc_review_bank_accounts: [],
      selected_bank_account_id: nil,
      line_items: [],
      line_visible_columns: [],
      line_column_picker_open: false,
      customers: [],
      vendors: [],
      items: [],
      selected_customer: nil,
      document_preview_url: nil,
      document_preview_content_type: nil,
      active_inbox_txn_tab: "details"
    )
  end

  defp render_import_error_footer(task) do
    render_component(&Views.detail_footer/1,
      detail_source: :inbox_task,
      detail: task,
      selected_transaction_ids: MapSet.new(),
      detail_quarantine: nil
    )
  end

  defp import_error_task(workflow) do
    %{
      id: Ecto.UUID.generate(),
      status: :open,
      task_type: :import_error,
      source_type: "quarantine_record",
      source_id: Ecto.UUID.generate(),
      description: "Invalid payload",
      metadata: %{
        "workflow" => workflow,
        "reason" => "invalid_payload",
        "details" => %{"errors" => %{"invoice_id" => ["can't be blank"]}},
        "payload" => %{"source_system" => "mcp"}
      }
    }
  end
end

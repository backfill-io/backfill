# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.RecordContext do
  @moduledoc "Authorized, bounded summaries of records selected in financial detail panes."

  alias Backfill.{Assistant, DocumentExtractionEvidence}
  alias Backfill.Domains.{Banking, Finance, Inbox, Ledger, Procurement, Stripe}

  # Never resolve modules, functions, or attributes from browser-supplied names.
  @readers %{
    "expense" => {Finance, :get_expense},
    "sales_receipt" => {Finance, :get_sales_receipt},
    "customer" => {Finance, :get_canonical_customer},
    "item" => {Finance, :get_canonical_item},
    "vendor" => {Ledger, :get_canonical_vendor},
    "account" => {Ledger, :get_canonical_account},
    "journal_entry" => {Ledger, :read_one_journal_entry},
    "deposit" => {Banking, :get_canonical_deposit},
    "bank_transfer" => {Banking, :get_bank_transfer},
    "vendor_bill" => {Procurement, :get_canonical_vendor_bill},
    "bill_payment" => {Procurement, :get_canonical_bill_payment},
    "quote" => {Procurement, :get_canonical_quote},
    "sales_order" => {Procurement, :get_canonical_sales_order},
    "purchase_order" => {Procurement, :get_canonical_purchase_order},
    "credit_memo" => {Procurement, :get_canonical_credit_memo},
    "vendor_credit" => {Procurement, :get_canonical_vendor_credit},
    "refund_receipt" => {Procurement, :get_canonical_refund_receipt},
    "payout" => {Stripe, :get_canonical_payout}
  }

  # Only scalar accounting fields; exclude raw provider payloads and internal metadata.
  @fields ~w(id source_id source_system name display_name description memo document_number
    expense_number receipt_number entry_number document_date effective_date due_date
    entry_date expense_date receipt_date payment_date transfer_date occurred_at arrival_date
    amount total_amount subtotal tax_amount discount_amount balance_due amount_paid
    currency functional_currency status approval_status payment_status posted_at updated_at
    customer_id customer_name vendor_id vendor_name invoice_id vendor_bill_id
    deposit_account_id bank_account_id account_id expense_account_id revenue_account_id
    from_account_id to_account_id payment_account_id payment_method payment_method_type
    fee_amount net_amount type sub_type active parent_account_id code sku unit_price
    purchase_cost quantity_on_hand item_type is_sold is_purchased track_inventory unit_label
    asset_account_id cogs_account_id company_name credit_limit email phone
    payment_number transfer_number bill_id issued_at expected_date expires_at
    destination_amount destination_currency exchange_rate residual_account_id
    method payout_type destination failure_code failure_message gross_amount fees_amount
    refunds_amount adjustments_amount)a

  @line_fields ~w(id account_id account_name description memo debit_amount credit_amount
    amount quantity unit_price total_amount currency class_id location_id)a

  # Extracted document fields; the approval evidence and provider payload stay internal.
  @document_fields ~w(document_type confidence filename content_type extraction_failed error
    vendor_name customer_name invoice_number invoice_date due_date terms currency
    total_amount subtotal tax_amount notes merchant_name receipt_date receipt_total category
    payment_method account_name account_number_last4 statement_period_start
    statement_period_end beginning_balance ending_balance)
  @document_rows 100

  def selected_record(actor, %{"type" => "inbox_task", "id" => id})
      when is_binary(id) and id != "" do
    with {:ok, task} <- Inbox.get_task(id, Assistant.opts(actor)) do
      summarize_task(actor, task)
    end
  end

  def selected_record(actor, %{"type" => "bank_account", "id" => id})
      when is_binary(id) and id != "" do
    with {:ok, account} <- Banking.get_bank_account(id, Assistant.opts(actor)) do
      {:ok,
       account
       |> Map.take([:id, :name, :institution_name, :mask, :account_type, :currency])
       |> Map.put(:type, "bank_account")}
    end
  end

  def selected_record(actor, %{"type" => type, "id" => id}) when is_binary(id) and id != "" do
    options = Assistant.opts(actor)
    options = if type == "journal_entry", do: Keyword.put(options, :load, [:lines]), else: options

    with {:ok, {domain, reader}} <- Map.fetch(@readers, type),
         {:ok, record} <- apply(domain, reader, [id, options]) do
      {:ok, summarize(record, type)}
    else
      :error -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  def selected_record(_actor, _selection), do: {:ok, nil}

  defp summarize(record, type) do
    summary = record |> Map.take(@fields) |> Map.put(:type, type)

    case type do
      "account" ->
        Map.put(summary, :account_type, record.type)

      "journal_entry" ->
        Map.put(summary, :lines, Enum.map(record.lines, &Map.take(&1, @line_fields)))

      _ ->
        summary
    end
  end

  @doc """
  Summarizes an uploaded document's extraction with any saved review corrections
  applied, matching the values the Finance Inbox review form shows.
  """
  def document_summary(task) do
    metadata = task.metadata || %{}
    draft = Map.get(metadata, DocumentExtractionEvidence.review_draft_key(), %{})
    transactions = metadata["transactions"] || []

    lines =
      draft["line_items"] ||
        extracted_document_lines(metadata["line_items"] || [])

    metadata
    |> Map.take(@document_fields)
    |> Map.merge(Map.delete(draft, "line_items"))
    |> Map.merge(%{
      "line_items" => Enum.take(lines, @document_rows),
      "transactions" => Enum.take(transactions, @document_rows),
      "transaction_count" => if(transactions != [], do: length(transactions)),
      "corrected_fields" => Map.keys(draft)
    })
    |> Map.reject(fn {_key, value} -> value in [nil, "", []] end)
  end

  defp extracted_document_lines(lines) do
    Enum.map(lines, fn line ->
      %{
        "description" => line["description"],
        "quantity" => to_string(line["quantity"] || "1"),
        "rate" => to_string(line["rate"] || line["unit_price"] || ""),
        "amount" => to_string(line["amount"] || "")
      }
    end)
  end

  defp summarize_task(actor, task) do
    summary =
      task
      |> Map.take([
        :id,
        :title,
        :description,
        :task_type,
        :status,
        :priority,
        :source_type,
        :source_id,
        :inserted_at
      ])
      |> Map.put(:type, "inbox_task")

    cond do
      task.source_type == "journal_entry" and task.source_id ->
        with {:ok, entry} <-
               selected_record(actor, %{"type" => "journal_entry", "id" => task.source_id}) do
          {:ok, Map.put(summary, :journal_entry, entry)}
        end

      task.task_type == :document_review ->
        {:ok, Map.put(summary, :document, document_summary(task))}

      true ->
        {:ok, summary}
    end
  end
end

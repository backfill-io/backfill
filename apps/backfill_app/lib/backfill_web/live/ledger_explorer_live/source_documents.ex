# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.SourceDocuments do
  @moduledoc "Resolves posted document identities to readable source records for ledger drill-down."

  alias Ash.Query
  alias Backfill.Platform.AppRoutes
  alias Backfill.Resources.Finance

  require Ash.Query

  # Only records with a detail route are eligible. The source ID is a display
  # fallback for imported records, never a route parameter.
  @documents %{
    "account" => {Finance.Account, [:name]},
    "bank_account" => {Finance.BankAccount, [:name]},
    "bank_transaction" => {Finance.BankTransaction, [:reference_number]},
    "bank_transfer" => {Finance.BankTransfer, [:transfer_number]},
    "bill_payment" => {Finance.BillPayment, [:payment_number]},
    "credit_memo" => {Finance.CreditMemo, [:document_number]},
    "customer" => {Finance.Customer, [:name]},
    "deposit" => {Finance.Deposit, [:document_number]},
    "expense" => {Finance.Expense, [:expense_number]},
    "invoice" => {Finance.Invoice, [:document_number]},
    "item" => {Finance.Item, [:name]},
    "payment" => {Finance.Payment, []},
    "payout" => {Finance.Payout, []},
    "purchase_order" => {Finance.PurchaseOrder, [:document_number]},
    "quote" => {Finance.Quote, [:document_number]},
    "refund_receipt" => {Finance.RefundReceipt, [:document_number]},
    "sales_order" => {Finance.SalesOrder, [:document_number]},
    "sales_receipt" => {Finance.SalesReceipt, [:document_number, :receipt_number]},
    "vendor" => {Finance.Vendor, [:name]},
    "vendor_bill" => {Finance.VendorBill, [:document_number]},
    "vendor_credit" => {Finance.VendorCredit, [:document_number]}
  }

  def for_entry(
        %{canonical_document_version: %{document_type: type, document_id: id}} = entry,
        opts
      ) do
    key = source_key(type, id, entry.canonical_document_id)
    Map.get(load([key], opts), key)
  end

  def for_entry(_entry, _opts), do: nil

  def for_activity(rows, opts) do
    keys =
      Enum.map(
        rows,
        &source_key(&1.document_type, &1.source_document_id, &1.canonical_document_id)
      )

    documents = load(keys, opts)
    Enum.zip_with(rows, keys, &Map.put(&1, :source_document, Map.get(documents, &2)))
  end

  # Some historical entries only have the version FK. If both pointers are
  # present, they must identify the same canonical row.
  defp source_key(type, id, entry_document_id)
       when is_binary(id) and entry_document_id in [nil, id] do
    kind = kind(type)
    if Map.has_key?(@documents, kind), do: {kind, id}
  end

  defp source_key(_, _, _), do: nil

  defp kind("finance.sales_receipt.manual"), do: "sales_receipt"
  defp kind("stripe.payout"), do: "payout"
  defp kind("finance." <> type), do: normalize_kind(type)
  defp kind(type) when is_binary(type), do: normalize_kind(type)
  defp kind(_), do: nil

  defp normalize_kind(type) do
    case Macro.underscore(type) do
      "payment_receipt" -> "payment"
      "product" -> "item"
      normalized -> normalized
    end
  end

  defp load(keys, opts) do
    keys
    |> Enum.uniq()
    |> Enum.reject(&is_nil/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {kind, ids} -> load_kind(kind, ids, opts) end)
    |> Map.new()
  end

  defp load_kind(kind, ids, opts) do
    {resource, number_fields} = Map.fetch!(@documents, kind)
    reference_fields = number_fields ++ [:source_id]

    query =
      resource
      |> Query.filter(id in ^ids)
      |> Query.select(reference_fields)
      |> load_bank_account(kind)

    case Ash.read(query, Keyword.put(opts, :authorize?, true)) do
      {:ok, records} ->
        Enum.flat_map(records, &link(kind, &1, reference_fields))

      {:error, %Ash.Error.Forbidden{}} ->
        []

      {:error, error} ->
        raise error
    end
  end

  # The banking detail route also requires read access to the parent account.
  defp load_bank_account(query, "bank_transaction") do
    Query.load(query, bank_account: Query.select(Finance.BankAccount, [:id]))
  end

  defp load_bank_account(query, _kind), do: query

  defp link(kind, record, reference_fields) do
    case AppRoutes.path(kind, route_params(record)) do
      {:ok, path} ->
        type_label = kind |> String.split("_") |> Enum.map_join(" ", &String.capitalize/1)
        reference = Enum.find_value(reference_fields, &present_reference(Map.fetch!(record, &1)))
        label = Enum.join(Enum.reject([type_label, reference], &is_nil/1), " ")
        [{{kind, record.id}, %{label: label, path: path}}]

      {:error, _} ->
        []
    end
  end

  defp route_params(%Finance.BankTransaction{id: id, bank_account: %{id: account_id}}),
    do: %{id: id, account_id: account_id}

  defp route_params(record), do: %{id: record.id}

  defp present_reference(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      reference -> reference
    end
  end

  defp present_reference(_), do: nil
end

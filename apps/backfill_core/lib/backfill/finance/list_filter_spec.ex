# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.ListFilterSpec do
  @moduledoc """
  Filter keys for finance list URLs, saved views and exports.

  Ordinary fields live in assigns.filters. IDs live on the socket separately.
  The first name for a field is the public URL key. An older key supplies the
  value only when the public key is absent or empty.
  """

  alias Backfill.Documents.DateRange

  @common ~w(search status source date_from date_to)a
  @job [import_job_id: :import_job_id]
  @customer [customer_id: :customer_filter]
  @vendor [vendor_id: :vendor_filter]

  @scopes %{
    invoices: {@common, @customer ++ @job},
    credit_memos: {@common, @customer ++ @job},
    payments: {@common, @customer ++ @job},
    quotes: {[:approval_status | @common], @customer ++ @job},
    sales_orders: {@common, []},
    purchase_orders: {@common, @vendor ++ @job},
    vendor_credits: {@common, @vendor ++ @job},
    vendor_bills: {@common, @vendor},
    bill_payments: {@common, @vendor},
    expenses: {[:category | @common], @vendor ++ @job},
    sales_receipts: {[:category | @common], @customer},
    refund_receipts: {@common, @customer},
    deposits: {[:account | @common], []},
    transfers: {[:from_acct, :to_acct | @common], []},
    customers: {[:search, :source], @job},
    vendors: {[:search, :source], @job},
    items: {[:search, :type, :active], []},
    accounts: {[:search, :type, :sub_type, :active, :source, :slot], []}
  }

  @date_inputs ~w(expenses vendor_bills bill_payments sales_receipts refund_receipts)a

  def scopes, do: Map.keys(@scopes)
  def ids(scope), do: elem(Map.fetch!(@scopes, scope), 1)

  def spec(scope) do
    {fields, ids} = Map.fetch!(@scopes, scope)
    fields = Enum.map(fields, &{&1, input(scope, &1)})
    %{scope: scope, fields: fields, ids: ids}
  end

  defp input(scope, key) when scope in @date_inputs and key in [:date_from, :date_to],
    do: {hd(names(scope, key)), :date}

  defp input(scope, key), do: hd(names(scope, key))

  defp names(scope, :search) when scope in [:accounts, :expenses, :vendor_bills, :vendors],
    do: ~w(search q)

  defp names(_, :search), do: ~w(q search)

  defp names(scope, :status) when scope in [:sales_receipts, :expenses],
    do: ~w(status approval_status status_filter)

  defp names(_, :status), do: ~w(status status_filter)
  defp names(_, :approval_status), do: ~w(approval approval_status)
  defp names(_, :source), do: ~w(source source_filter)
  defp names(_, :date_from), do: ~w(from date_from)
  defp names(_, :date_to), do: ~w(to date_to)
  defp names(_, :category), do: ~w(category category_filter)
  defp names(_, :customer_id), do: ~w(customer_id customer_filter)
  defp names(_, :vendor_id), do: ~w(vendor_id vendor_filter)
  defp names(_, :from_acct), do: ~w(from_acct from_account_id)
  defp names(_, :to_acct), do: ~w(to_acct to_account_id)
  defp names(:items, :type), do: ~w(type item_type type_filter)
  defp names(_, :type), do: ~w(type type_filter)
  defp names(_, :sub_type), do: ~w(sub_type sub_type_filter)
  defp names(_, :slot), do: ~w(slot slot_filter)
  defp names(_, :active), do: ~w(active active_filter)
  defp names(_, key), do: [Atom.to_string(key)]

  # Existing payment views persist the longer field names.
  def saved_key(:payments, key), do: List.last(names(:payments, key))
  def saved_key(scope, key), do: hd(names(scope, key))

  @doc "Public key followed by legacy names for each filter, in precedence order."
  def keys(scope) do
    {fields, ids} = Map.fetch!(@scopes, scope)
    Enum.map(fields ++ Keyword.keys(ids), &{&1, names(scope, &1)})
  end

  defp value(params, names) do
    # A malformed ID, including false, must reach the query and fail closed.
    key = Enum.find(names, &(params[&1] not in [nil, ""]))
    if key, do: params[key]
  end

  def url_params(scope, params) do
    Enum.reduce(keys(scope), %{}, fn {_, [url | _] = names}, acc ->
      case value(params, names) do
        nil -> acc
        value -> Map.put(acc, url, value)
      end
    end)
  end

  def from_saved(scope, params) do
    Map.new(keys(scope), fn {key, names} ->
      raw = value(params, names)

      case input(scope, key) do
        {_, :date} -> {key, DateRange.parse(raw)}
        _ -> {key, raw}
      end
    end)
  end

  @doc "Direct text attributes searched by both Ash and Ecto. Joined and cast fields stay explicit."
  def search_fields(scope) when scope in [:invoices, :credit_memos, :deposits],
    do: [:document_number, :source_id]

  def search_fields(scope) when scope in [:vendor_credits, :purchase_orders],
    do: [:document_number, :source_id, :vendor_name]

  def search_fields(:quotes), do: [:document_number, :source_id, :customer_name]
  def search_fields(:vendor_bills), do: [:document_number, :source_id, :vendor_id]
  def search_fields(:bill_payments), do: [:source_id, :payment_number, :bill_id, :vendor_id]
  def search_fields(:refund_receipts), do: [:document_number, :reason, :source_id]

  def search_fields(:sales_receipts),
    do: [:document_number, :receipt_number, :source_id, :customer_name, :description]

  def search_fields(:expenses), do: [:source_id, :vendor_name, :description, :category]
  def search_fields(:transfers), do: [:source_id, :transfer_number, :memo]
  def search_fields(scope) when scope in [:customers, :vendors], do: [:name, :email, :source_id]
  def search_fields(:items), do: [:name, :sku, :description]
end

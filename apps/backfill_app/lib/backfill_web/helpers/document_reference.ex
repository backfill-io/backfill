# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.DocumentReference do
  @moduledoc """
  Display references for accounting documents. Canonical IDs are for links only.
  """

  alias BackfillWeb.Helpers.Formatting

  @types %{
    invoice: {"Invoice", :document_date},
    payment: {"Payment", :occurred_at},
    vendor_bill: {"Bill", :bill_date},
    bill_payment: {"Bill payment", :payment_date},
    vendor_credit: {"Vendor credit", :credit_date},
    credit_memo: {"Credit memo", :issued_at}
  }

  @opaque_id ~r/^(?:[a-z0-9_.-]+[-_:])?(?:[0-9a-f]{32,}|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}|[0-9a-f]{8}(?:\.{2,3}|…))$/i

  @doc "Prefer document numbers and readable external references, then the type and date."
  def label(record, type) do
    reference(record) || dated_label(record, type)
  end

  def title(record, type) do
    {name, _} = Map.fetch!(@types, type)

    case reference(record) do
      nil -> dated_label(record, type)
      number -> "#{name} • #{number}"
    end
  end

  defp dated_label(record, type) do
    {name, date_field} = Map.fetch!(@types, type)
    date = field(record, date_field) || field(record, :document_date)

    case Formatting.format_date(date, nil_placeholder: nil) do
      nil -> name
      text -> "#{name} · #{text}"
    end
  end

  def reference(record) do
    Enum.find_value([:document_number, :payment_number, :reference_number, :source_id], fn key ->
      visible(field(record, key))
    end)
  end

  def visible(value) when is_binary(value) do
    value = String.trim(value)
    unless value == "" or Regex.match?(@opaque_id, value), do: value
  end

  def visible(_value), do: nil

  defp field(record, key) when is_map(record),
    do: Map.get(record, key) || Map.get(record, Atom.to_string(key))

  defp field(_record, _key), do: nil
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.DocumentReference do
  @moduledoc """
  Display references for accounting documents. Canonical IDs are for links only.
  """

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Helpers.Formatting

  @types %{
    invoice: {"Invoice", :document_date},
    payment: {"Payment", :occurred_at},
    vendor_bill: {"Bill", :bill_date},
    bill_payment: {"Bill payment", :payment_date},
    vendor_credit: {"Vendor credit", :credit_date},
    credit_memo: {"Credit memo", :issued_at}
  }

  @doc "Prefer document numbers and readable external references, then the type and date."
  def label(record, type, opts \\ []) do
    reference(record, opts) || dated_label(record, type)
  end

  def title(record, type, opts \\ []) do
    {name, _} = Map.fetch!(@types, type)

    case reference(record, opts) do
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

  def reference(record, opts \\ []) do
    if is_map(record), do: RecordDisplay.reference(record, opts)
  end

  defdelegate visible(value), to: RecordDisplay, as: :identifier

  defp field(record, key) when is_map(record),
    do: Map.get(record, key) || Map.get(record, Atom.to_string(key))

  defp field(_record, _key), do: nil
end

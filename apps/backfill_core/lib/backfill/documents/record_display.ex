# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.RecordDisplay do
  @moduledoc """
  Display names for finance records, including partially loaded rows and projections.

  Reads only the supplied fields. Keep the original IDs for links and mutations
  and the original number fields for exports.
  """

  import Backfill.Canonical.Document, only: [get_field: 2]
  alias Backfill.Money.Currency

  @numbers ~w(document_number receipt_number expense_number transfer_number entry_number
              payment_number reference_number check_number invoice_number bill_number)a
  @dates ~w(receipt_date expense_date transfer_date payment_date deposit_date bill_date
            credit_date refund_date entry_date arrival_date document_date issued_at occurred_at
            posted_at recorded_at created_at)a
  @descriptions ~w(customer_name vendor_name merchant_name description memo entry_memo)a

  # Some writers copy the generated source identity into the document number.
  @opaque_id ~r/^(?:[a-z0-9_.-]+[-_:])?(?:[0-9a-f]{32,}|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}(?::.*)?|[0-9a-f]{8}(?:\.{2,3}|…))$/i
  @generated ~r/^(?:(?:ui-|api-|mcp-|manual-je:)[0-9a-f]{64}:reversal:[0-9a-f]{64}|manual-\d{13})$/i

  @doc """
  A human-readable label for a heading, list row or link. Payments may supply
  their latest version's reference via the `:reference_number` option. Pass
  `include_amount: false` when the amount is rendered alongside the label.
  """
  def label(record, opts \\ []) do
    reference(record, opts) || description(record, opts) || short_id(get_field(record, :id))
  end

  @doc "The business number, directory name or readable source identifier, when available."
  def reference(record, opts \\ []) do
    text(get_field(record, :name)) || text(get_field(record, :display_name)) ||
      number(record, opts) ||
      identifier(get_field(record, :source_id))
  end

  @doc "The business number alone, for fields explicitly labelled as a number."
  def number(record, opts \\ []) do
    identifier(opts[:reference_number]) ||
      Enum.find_value(@numbers, &identifier(get_field(record, &1))) ||
      payment_reference(record)
  end

  defp payment_reference(record) do
    if is_struct(record, Backfill.Resources.Finance.Payment) or
         get_field(record, :type) in [:payment, "payment"] do
      case get_field(record, :metadata) do
        metadata when is_map(metadata) -> identifier(get_field(metadata, :reference_number))
        _ -> nil
      end
    end
  end

  @doc "A trimmed reference suitable for display, excluding generated IDs and UUID fragments."
  def identifier(value) do
    value = text(value)

    unless is_nil(value) or Regex.match?(@opaque_id, value) or Regex.match?(@generated, value),
      do: value
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp text(_), do: nil

  defp description(record, opts) do
    subject = Enum.find_value(@descriptions, &identifier(get_field(record, &1)))
    date = Enum.find_value(@dates, &date(get_field(record, &1)))
    amount = if Keyword.get(opts, :include_amount, true), do: amount(record)

    [subject_label(subject), date, amount]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
    |> text()
  end

  defp subject_label("Reversal of " <> ref = memo) do
    if identifier(ref), do: memo, else: "Reversal"
  end

  defp subject_label(nil), do: nil

  defp subject_label(subject) do
    subject = String.replace(subject, ~r/\s+/u, " ")
    if String.length(subject) > 80, do: String.slice(subject, 0, 79) <> "…", else: subject
  end

  defp date(%type{} = date) when type in [Date, DateTime, NaiveDateTime],
    do: Calendar.strftime(date, "%b %d, %Y")

  defp date(<<iso::binary-size(10), _rest::binary>>) do
    case Date.from_iso8601(iso) do
      {:ok, date} -> date(date)
      _ -> nil
    end
  end

  defp date(_), do: nil

  defp amount(record) do
    currency = text(get_field(record, :currency))

    if currency do
      Enum.find_value([:total_amount, :amount], &format_amount(get_field(record, &1), currency))
    end
  end

  defp format_amount(value, currency) do
    case Currency.round(value, currency) do
      {:ok, amount} -> "#{String.upcase(currency)} #{Decimal.to_string(amount, :normal)}"
      _ -> nil
    end
  end

  defp short_id(id) when is_binary(id) and byte_size(id) > 8, do: String.slice(id, 0, 8) <> "..."
  defp short_id(id), do: text(id) || "—"
end

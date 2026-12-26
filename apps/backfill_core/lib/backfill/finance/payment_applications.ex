# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.PaymentApplications do
  @moduledoc """
  Current invoice and bill applications for payment screens and counterparty balances.
  Settlement edges supersede historical payloads, even when all were withdrawn.
  """

  def references(payment, payload, edges) do
    target = if Map.has_key?(payment, :bill_id), do: "vendor_bill", else: "invoice"

    settlements =
      Enum.filter(edges, fn edge ->
        edge.source_document_id == payment.id and edge.edge_type == :settles and
          edge.target_document_type == target
      end)

    case settlements do
      [] -> payload_references(payment, payload)
      edges -> edge_references(edges)
    end
  end

  @doc "Available cash in payment currency, or nil when the applications cannot be valued."
  def unapplied(%{status: :completed} = payment, references) do
    Enum.reduce_while(references, cash_amount(payment.amount), &deduct(&1, &2, payment.currency))
  end

  def unapplied(_payment, _references), do: nil

  defp deduct(ref, remaining, currency) do
    with true <- ref.settlement_currency in [nil, currency],
         %Decimal{} = cash <- cash_amount(ref.settlement_amount || ref.amount),
         false <- is_nil(remaining) or Decimal.gt?(cash, remaining) do
      {:cont, Decimal.sub(remaining, cash)}
    else
      _ -> {:halt, nil}
    end
  end

  defp cash_amount(value) do
    case Decimal.cast(value) do
      {:ok, amount} ->
        unless Decimal.nan?(amount) or Decimal.inf?(amount) or Decimal.negative?(amount),
          do: amount

      :error ->
        nil
    end
  end

  defp edge_references(edges) do
    # Legacy links without an amount contribute zero in PaymentApplication.
    for edge <- edges,
        edge.metadata["application_status"] != "withdrawn",
        edge.metadata["amount"] not in [nil, ""] do
      reference(edge.target_document_id, edge.metadata["amount"], edge.metadata)
    end
  end

  # An empty canonical list explicitly leaves all cash unapplied. Only older
  # records without a list need references from metadata or the payment header.
  defp payload_references(_payment, %{"allocations" => []}), do: []

  defp payload_references(payment, payload) do
    metadata = payload["metadata"] || payment.metadata || %{}
    allocations = if is_map(metadata), do: metadata["allocations"], else: :invalid

    field = if Map.has_key?(payment, :bill_id), do: :bill_id, else: :invoice_id

    case payload["allocations"] do
      [_ | _] = rows ->
        Enum.map(rows, &payload_reference(&1, allocations, Atom.to_string(field)))

      empty when empty in [nil, %{}] ->
        legacy_references(Map.get(payment, field), payment.amount, allocations)

      _ ->
        [unresolved_reference()]
    end
  end

  defp payload_reference(row, allocations, key) do
    case row do
      %{^key => id} when is_binary(id) ->
        fallback = if is_map(allocations), do: allocations[id]
        reference(id, row["amount"] || fallback, row)

      _ ->
        unresolved_reference()
    end
  end

  defp legacy_references(_id, _amount, allocations)
       when is_map(allocations) and map_size(allocations) > 0 do
    Enum.map(allocations, fn {id, amount} -> reference(id, amount, %{}) end)
  end

  defp legacy_references(id, amount, empty) when empty in [nil, [], %{}] do
    if id in [nil, ""],
      do: [],
      else: [reference(id, amount, %{})]
  end

  defp legacy_references(_, _, _), do: [unresolved_reference()]

  # Keep an unresolved row so the editor cannot silently discard the application.
  defp unresolved_reference, do: reference(nil, nil, %{})

  defp reference(id, amount, fields) do
    %{
      invoice_source_id: id,
      amount: amount,
      allocation_id: fields["allocation_id"],
      settlement_amount: fields["settlement_amount"],
      settlement_currency: fields["settlement_currency"]
    }
  end
end

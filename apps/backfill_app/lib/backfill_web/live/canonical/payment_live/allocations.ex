# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive.Allocations do
  @moduledoc """
  Resolves the same invoice references for payment details and editing.
  Settlement edges supersede historical payloads, even when all were withdrawn.
  """

  alias Backfill.Domains.Finance

  def load(payment, payload, edges, opts) do
    settlements =
      Enum.filter(edges, fn edge ->
        edge.source_document_id == payment.id and edge.edge_type == :settles and
          edge.target_document_type == "invoice"
      end)

    references =
      case settlements do
        [] -> payload_references(payment, payload)
        edges -> edge_references(edges)
      end

    invoices = invoices_by_reference(references, payment, opts)

    Enum.map(references, fn {reference, amount, allocation_id} ->
      invoice = Map.get(invoices, normalize(reference))

      %{
        invoice_source_id: reference,
        invoice: invoice,
        amount: amount,
        allocation_id: allocation_id
      }
    end)
  end

  defp edge_references(edges) do
    # Legacy payment links without an amount contribute zero in PaymentApplication.
    for edge <- edges,
        edge.metadata["application_status"] != "withdrawn",
        edge.metadata["amount"] not in [nil, ""] do
      {edge.target_document_id, edge.metadata["amount"], edge.metadata["allocation_id"]}
    end
  end

  defp payload_references(payment, payload) do
    metadata = payload["metadata"] || payment.metadata || %{}

    case payload["allocations"] do
      [_ | _] = allocations ->
        for allocation <- allocations do
          reference = allocation["invoice_id"]
          amount = allocation["amount"] || get_in(metadata, ["allocations", reference])
          {reference, amount, allocation["allocation_id"]}
        end

      _ ->
        legacy_references(payment, metadata["allocations"])
    end
  end

  defp legacy_references(_payment, allocations) when is_map(allocations) do
    Enum.map(allocations, fn {reference, amount} -> {reference, amount, nil} end)
  end

  defp legacy_references(%{invoice_id: id, amount: amount}, _) when id not in [nil, ""],
    do: [{id, amount, nil}]

  defp legacy_references(_payment, _allocations), do: []

  defp invoices_by_reference(references, payment, opts) do
    {ids, source_ids} =
      references
      |> Enum.map(fn {ref, _, _} -> normalize(ref) end)
      |> Enum.split_with(&match?({:ok, _}, Ecto.UUID.dump(&1)))

    by_id =
      case ids do
        [] ->
          %{}

        ids ->
          opts
          |> Keyword.put(:query, filter: [id: [in: ids]])
          |> Finance.list_canonical_invoices!()
          |> Map.new(&{&1.id, &1})
      end

    Map.merge(by_id, by_source(source_ids, payment, opts))
  end

  defp by_source([], _payment, _opts), do: %{}

  defp by_source(source_ids, payment, opts) do
    filter = [
      source_id: [in: source_ids],
      source_system: payment.source_system,
      connection_id: payment.connection_id || [is_nil: true]
    ]

    opts
    |> Keyword.put(:query, filter: filter)
    |> Finance.list_canonical_invoices!()
    |> Enum.group_by(& &1.source_id)
    |> Map.new(fn
      {reference, [invoice]} -> {reference, invoice}
      {reference, _ambiguous} -> {reference, nil}
    end)
  end

  # UUID.cast/1 also accepts arbitrary 16-byte legacy source IDs as binary UUIDs.
  defp normalize(reference) do
    case Ecto.UUID.dump(reference) do
      {:ok, _} -> String.downcase(reference)
      :error -> reference
    end
  end
end

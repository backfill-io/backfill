# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive.Allocations do
  @moduledoc """
  Resolves the same invoice references for payment details and editing.
  Settlement edges supersede historical payloads, even when all were withdrawn.
  """

  alias Backfill.Domains.Finance
  alias Backfill.Finance.PaymentApplications
  alias BackfillWeb.Canonical.PaymentLive.Invoices

  def load(payment, payload, edges, opts) do
    references = PaymentApplications.references(payment, payload, edges)

    ids =
      for %{invoice_source_id: id} when is_binary(id) <- references,
          into: %{},
          do: {id, Invoices.uuid(id)}

    invoices = invoices_by_reference(ids, payment, opts)

    Enum.map(references, fn ref ->
      id = ref.invoice_source_id
      Map.put(ref, :invoice, Map.get(invoices, ids[id] || id))
    end)
  end

  defp invoices_by_reference(references, payment, opts) do
    ids = for {_, id} when not is_nil(id) <- references, do: id
    source_ids = for {ref, nil} <- references, do: ref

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
end

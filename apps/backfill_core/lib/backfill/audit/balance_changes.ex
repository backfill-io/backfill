# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Audit.BalanceChanges do
  @moduledoc false

  alias Ash.Query
  alias Backfill.Resources.{CanonicalMutation, CanonicalUtils}
  require Query

  # Attribute a balance change only to the command that caused it. An edit
  # to a document total, for instance, is not evidence of a payment.
  def load(type, mutations, parents, opts) do
    {field, sources} = target(type)
    children = Enum.filter(mutations, &balance_update?/1)
    ids = Enum.map(children, & &1.root_mutation_id)

    query =
      CanonicalMutation
      |> Query.filter(
        id in ^ids and document_type in ^sources and outcome in [:version_created, :no_op]
      )
      |> Query.select([
        :command,
        :document_type,
        :operation,
        :expected_base_version_id,
        :accepted_at
      ])

    with {:ok, roots} <- Ash.read(query, opts) do
      by_id = Map.new(roots, &{&1.id, &1})

      changes =
        for child <- children,
            root = by_id[child.root_mutation_id],
            previous = parents[child.expected_base_version_id],
            fact = change(child, previous, root, field),
            into: %{},
            do: {child.id, fact}

      {:ok, changes}
    end
  end

  defp target("invoice"), do: {"balance_due", ["finance.payment", "finance.credit_memo"]}

  defp target("vendor_bill"),
    do: {"amount_remaining", ["finance.bill_payment", "finance.vendor_credit"]}

  defp balance_update?(m) do
    m.root_mutation_id && m.result_version_id &&
      m.command["semantic_action"] in ["update_payment_balance", "update_balance"]
  end

  defp change(child, previous, root, field) do
    current = child.command["payload"]
    source = root.command["payload"]

    with true <- previous["currency"] == current["currency"],
         {:ok, from} <- Decimal.cast(previous[field]),
         {:ok, to} <- Decimal.cast(current[field]),
         false <- Decimal.eq?(from, to) do
      %{
        from: from,
        to: to,
        delta: Decimal.sub(from, to),
        currency: current["currency"],
        operation: root.operation,
        source: root.document_type,
        number:
          source["document_number"] || source["payment_number"] || source["reference_number"] ||
            source["source_id"],
        effective_at: effective_at(root, child.document_id)
      }
    else
      _missing -> nil
    end
  end

  # Use the original allocation date only for the initial payment. An edit
  # or reversal retains that date in its payload, even if accepted much later.
  defp effective_at(%{operation: :create, expected_base_version_id: nil} = root, id) do
    payload = root.command["payload"]

    allocation =
      Enum.find(payload["allocations"] || [], %{}, fn item ->
        (item["invoice_id"] || item["bill_id"]) == id
      end)

    CanonicalUtils.to_datetime(allocation["allocated_at"] || allocation["allocated_on"]) ||
      CanonicalUtils.to_datetime(
        payload["payment_date"] || payload["settled_at"] || payload["occurred_at"]
      ) ||
      root.accepted_at
  end

  defp effective_at(root, _id), do: root.accepted_at
end

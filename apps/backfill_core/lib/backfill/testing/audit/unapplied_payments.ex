# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Testing.Audit.UnappliedPayments do
  @moduledoc false

  import Ecto.Query

  alias Backfill.Ledger.Reports.AgingHistory
  alias Backfill.Policies.PaymentLifecycle
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion}

  @zero Decimal.new(0)
  @types %{
    payment: ["payment", "finance.payment"],
    bill_payment: ["bill_payment", "finance.bill_payment"]
  }

  # Initial receipts follow their accounting date. Replacements and voids
  # take effect when accepted, as they do in the aging history. Select the
  # version first so a void cannot expose an older completed payment.
  def total(tenant_id, kind, as_of, currency) do
    cutoff = DateTime.new!(as_of, ~T[23:59:59.999999])
    types = Map.fetch!(@types, kind)

    from(v in CanonicalVersion,
      left_join: m in CanonicalMutation,
      on: m.tenant_id == ^tenant_id and m.id == v.mutation_id,
      where: v.tenant_id == ^tenant_id and v.document_type in ^types,
      where: v.version_type == :initial or coalesce(m.accepted_at, v.inserted_at) <= ^cutoff,
      distinct: v.document_id,
      order_by: [asc: v.document_id, desc: v.version_sequence, desc: v.inserted_at],
      select:
        map(v, [:document_type, :document_date, :version_type, :currency, :total_amount, :payload])
    )
    |> Repo.all()
    |> sum_amounts(&unused(&1, as_of, currency))
  end

  defp sum_amounts(items, read) do
    Enum.reduce_while(items, @zero, fn item, sum ->
      case read.(item) do
        nil -> {:halt, nil}
        amount -> {:cont, Decimal.add(sum, amount)}
      end
    end)
  end

  defp unused(version, as_of, currency) do
    if version.version_type == :tombstone or Date.after?(version.document_date, as_of) or
         not PaymentLifecycle.completed?(version) do
      @zero
    else
      remainder(version, as_of, currency)
    end
  end

  # Compute the offset from the payment itself. Inferring it from the GL
  # difference would also cancel genuine posting errors.
  defp remainder(version, as_of, currency) do
    applied = applied_amount(version.payload["allocations"] || [], version, as_of)

    with %Decimal{} <- applied,
         unused = Decimal.sub(version.total_amount, applied),
         false <- Decimal.negative?(unused),
         true <- version.currency == currency or Decimal.eq?(unused, 0) do
      unused
    else
      _ -> nil
    end
  end

  # A legacy single-document reference applies the entire payment.
  defp applied_amount([], version, _as_of) do
    key = if version.document_type in @types.payment, do: "invoice_id", else: "bill_id"
    if version.payload[key] in [nil, ""], do: @zero, else: version.total_amount
  end

  defp applied_amount(allocations, version, as_of) when is_list(allocations) do
    sum_amounts(allocations, &allocation_amount(&1, version, as_of))
  end

  defp applied_amount(_, _, _), do: nil

  defp allocation_amount(allocation, version, as_of) when is_map(allocation) do
    # Valued allocations may settle a different amount in document currency.
    cash = allocation["settlement_amount"] || allocation["amount"]

    date =
      AgingHistory.initial_allocation_date(allocation, version.payload, version.document_date)

    with {:ok, amount} <- Decimal.cast(cash),
         false <- Decimal.negative?(amount),
         true <- allocation["settlement_currency"] in [nil, version.currency] do
      if version.version_type == :initial and Date.after?(date, as_of), do: @zero, else: amount
    else
      _ -> nil
    end
  end

  defp allocation_amount(_, _, _), do: nil
end

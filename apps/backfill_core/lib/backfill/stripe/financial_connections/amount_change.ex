# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.AmountChange do
  @moduledoc """
  Keeps one Finance Inbox warning per posted transaction. The sync worker
  holds the transaction row lock through the lookup and any task writes.
  """

  alias Backfill.Domains.Inbox
  alias Backfill.Money.Currency

  @source "stripe_bank_transaction_amount"

  # The transformer defaults missing amounts to zero. Only compare an amount
  # Stripe actually supplied, including an explicit zero.
  def sync(_posted, _payload, raw_amount) when not is_integer(raw_amount), do: :unchanged

  def sync(posted, payload, _raw_amount) do
    opts = [tenant: posted.tenant_id, authorize?: false]
    lookup = Keyword.put(opts, :query, lock: :for_update)

    with {:ok, task} <- Inbox.get_task_for_source(@source, posted.id, lookup) do
      if posted.currency == payload["currency"] and
           Decimal.equal?(posted.amount, payload["amount"]) do
        clear(task, opts)
      else
        warn(task, posted, details(posted, payload), opts)
      end
    end
  end

  defp clear(%{status: status} = task, opts) when status in [:open, :in_progress, :snoozed] do
    Inbox.auto_resolve_task(
      task,
      %{resolution_notes: "Stripe now matches the posted amount."},
      opts
    )
  end

  # Keep a manual resolution, but distinguish a later recurrence from a retry.
  defp clear(%{resolution_type: type, metadata: data} = task, opts)
       when type in [:completed, :dismissed] and not is_map_key(data, "matched_after_review") do
    Inbox.update_task(task, %{metadata: Map.put(data, "matched_after_review", true)}, opts)
  end

  defp clear(_task, _opts), do: :unchanged

  defp warn(nil, posted, details, opts) do
    Inbox.create_task(
      Map.merge(details, %{
        tenant_id: posted.tenant_id,
        task_type: :bank_amount_change,
        priority: :high,
        source_type: @source,
        source_id: posted.id,
        title: "Bank amount changed after posting"
      }),
      opts
    )
  end

  # Retrying the same discrepancy must respect a reviewer's decision. A new
  # amount, or a discrepancy that returned after clearing, needs review again.
  defp warn(%{metadata: data, resolution_type: type}, _, %{metadata: data}, _)
       when type != :auto_resolved,
       do: :unchanged

  defp warn(task, _posted, details, opts) do
    with {:ok, updated} <- Inbox.update_task(task, details, opts) do
      if updated.status in [:resolved, :dismissed],
        do: Inbox.reopen_task(updated, opts),
        else: {:ok, updated}
    end
  end

  defp details(posted, payload) do
    original = amount_text(posted.amount, posted.currency)
    current = amount_text(payload["amount"], payload["currency"])
    label = posted.merchant_name || posted.description || "Bank transaction"

    %{
      description:
        "#{label} (#{DateTime.to_date(posted.posted_at)}) was posted at #{original} #{posted.currency}. " <>
          "Stripe now reports #{current} #{payload["currency"]}. Review the difference.",
      metadata: %{
        "bank_account_id" => posted.bank_account_id,
        "posted_amount" => original,
        "posted_currency" => posted.currency,
        "feed_amount" => current,
        "feed_currency" => payload["currency"]
      }
    }
  end

  defp amount_text(amount, currency) do
    amount |> Currency.round!(currency) |> Decimal.to_string(:normal)
  end
end

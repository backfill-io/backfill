# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.TransactionWarning do
  @moduledoc """
  Keeps one Finance Inbox warning per transaction with posting history. The sync worker
  holds the transaction row lock through the lookup and any task writes.
  """

  alias Backfill.Domains.Inbox
  alias Backfill.Money.Currency

  # Keep the existing task identity when an amount discrepancy becomes a void.
  @source "stripe_bank_transaction_amount"

  # Only Stripe's void status maps to excluded. It supersedes any amount,
  # including a previously reported change on this same transaction.
  def sync(transaction, %{"status" => "excluded"}, _raw_amount), do: review(transaction, :void)

  # The transformer defaults missing amounts to zero. Only compare an amount
  # Stripe actually supplied, including an explicit zero.
  def sync(_transaction, _payload, raw_amount) when not is_integer(raw_amount), do: :unchanged

  def sync(transaction, payload, _raw_amount) do
    if transaction.currency == payload["currency"] and
         Decimal.equal?(transaction.amount, payload["amount"]) do
      review(transaction, :match)
    else
      review(transaction, {:amount, payload["amount"], payload["currency"]})
    end
  end

  defp review(transaction, change) do
    opts = [tenant: transaction.tenant_id, authorize?: false]
    lookup = Keyword.put(opts, :query, lock: :for_update)

    with {:ok, task} <- Inbox.get_task_for_source(@source, transaction.id, lookup) do
      case change do
        :match -> clear(task, opts)
        _ -> warn(task, transaction, details(transaction, change), opts)
      end
    end
  end

  defp clear(%{status: status} = task, opts) when status in [:open, :in_progress, :snoozed] do
    Inbox.auto_resolve_task(
      task,
      %{resolution_notes: "Stripe now agrees with the recorded transaction."},
      opts
    )
  end

  # Keep a manual resolution, but distinguish a later recurrence from a retry.
  defp clear(%{resolution_type: type, metadata: data} = task, opts)
       when type in [:completed, :dismissed] and not is_map_key(data, "matched_after_review") do
    Inbox.update_task(task, %{metadata: Map.put(data, "matched_after_review", true)}, opts)
  end

  defp clear(_task, _opts), do: :unchanged

  defp warn(nil, transaction, details, opts) do
    Inbox.create_task(
      Map.merge(details, %{
        tenant_id: transaction.tenant_id,
        task_type: :bank_amount_change,
        priority: :high,
        source_type: @source,
        source_id: transaction.id
      }),
      opts
    )
  end

  # Retrying the same discrepancy must respect a reviewer's decision. A new
  # amount, or a discrepancy that returned after clearing, needs review again.
  defp warn(task, _transaction, details, opts) do
    # Original amount alerts linked to the posted register by default.
    previous = Map.put_new(task.metadata || %{}, "transaction_status", "posted")

    if task.resolution_type != :auto_resolved and previous == details.metadata do
      :unchanged
    else
      case Inbox.update_task(task, details, opts) do
        {:ok, %{status: status} = updated} when status in [:resolved, :dismissed] ->
          Inbox.reopen_task(updated, opts)

        result ->
          result
      end
    end
  end

  defp details(transaction, change) do
    original = amount_text(transaction.amount, transaction.currency)
    label = transaction.merchant_name || transaction.description || "Bank transaction"
    purchase = "#{label} (#{DateTime.to_date(transaction.posted_at)})"
    amount = "#{original} #{transaction.currency}"

    metadata = %{
      "bank_account_id" => transaction.bank_account_id,
      "transaction_status" => to_string(transaction.status),
      "posted_amount" => original,
      "posted_currency" => transaction.currency
    }

    {title, report, evidence} = report(change, transaction.status)

    description =
      if transaction.status == :pending do
        "#{purchase} was unposted. #{report} If you repost now, Backfill will record #{amount}."
      else
        "#{purchase} was posted at #{amount}. #{report} Review the posting."
      end

    %{title: title, description: description, metadata: Map.merge(metadata, evidence)}
  end

  defp report(:void, _status) do
    {"Bank transaction voided by Stripe", "Stripe has voided this transaction.",
     %{"feed_status" => "void"}}
  end

  defp report({:amount, amount, currency}, status) do
    current = amount_text(amount, currency)

    title =
      if status == :pending,
        do: "Bank amount changed after unposting",
        else: "Bank amount changed after posting"

    {title, "Stripe now reports #{current} #{currency}.",
     %{"feed_amount" => current, "feed_currency" => currency}}
  end

  defp amount_text(amount, currency) do
    amount |> Currency.round!(currency) |> Decimal.to_string(:normal)
  end
end

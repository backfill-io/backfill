# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.BankTransactionRuleEvaluationWorker do
  @moduledoc """
  Applies enabled categorization rules to pending, uncategorized bank transactions.

  The worker never posts transactions. It runs tenant-wide after a rule is created
  or updated, and across all tenants after the daily bank-feed sync so existing
  pending transactions can pick up newly available rules.
  """
  use Oban.Worker,
    queue: :ledger,
    max_attempts: 3,
    priority: 3,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      states: [:available, :scheduled, :retryable]
    ],
    tags: ["ledger", "bank_transaction_rules"]

  alias Backfill.Actor
  alias Backfill.Matching.RuleMatcher
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.Tenants

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"evaluate_all_tenants" => true}}) do
    case list_tenant_ids() do
      {:ok, tenant_ids} ->
        Enum.each(tenant_ids, fn tenant_id ->
          __MODULE__.new(
            %{tenant_id: tenant_id, evaluate_pending: true},
            meta: %{tenant_id: tenant_id}
          )
          |> Oban.insert()
        end)

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def perform(%Oban.Job{
        args: %{"tenant_id" => tenant_id, "evaluate_pending" => true}
      }) do
    Backfill.TenantContext.with(tenant_id, fn ->
      case Tenants.get_tenant(tenant_id) do
        {:ok, tenant} -> evaluate_pending_transactions(tenant)
        {:error, _reason} -> {:cancel, :tenant_not_found}
      end
    end)
  end

  defp evaluate_pending_transactions(tenant) do
    case load_pending_transactions(tenant.id) do
      {:ok, transactions} ->
        evaluate_transactions(transactions, tenant)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp evaluate_transactions(transactions, tenant) do
    stats =
      Enum.reduce(transactions, %{matched: 0, unmatched: 0, failed: 0}, fn transaction, stats ->
        case RuleMatcher.evaluate_transaction(transaction, tenant, actor: Actor.system()) do
          {:ok, {:matched, _rule}, _updated} ->
            Map.update!(stats, :matched, &(&1 + 1))

          {:ok, _outcome, _transaction} ->
            Map.update!(stats, :unmatched, &(&1 + 1))

          {:error, reason} ->
            Logger.warning("Failed to evaluate bank transaction rule",
              tenant_id: tenant.id,
              bank_transaction_id: transaction.id,
              reason: inspect(reason)
            )

            Map.update!(stats, :failed, &(&1 + 1))
        end
      end)

    Logger.info("Pending bank transaction rule evaluation completed",
      tenant_id: tenant.id,
      context: inspect(stats)
    )

    if stats.failed == 0, do: :ok, else: {:error, {:evaluation_failed, stats.failed}}
  end

  defp load_pending_transactions(tenant_id) do
    BankTransaction
    |> Ash.Query.filter(
      status == :pending and
        is_nil(canonical_document_version_id) and
        is_nil(expense_account_id) and
        is_nil(revenue_account_id) and
        is_nil(transfer_account_id)
    )
    |> Ash.read(tenant: tenant_id, actor: Actor.system())
  end

  defp list_tenant_ids do
    {:ok, Enum.map(Tenants.list_tenants(), &to_string(&1.id))}
  rescue
    error ->
      Logger.error("Failed to list tenants for bank transaction rule evaluation",
        error: Exception.message(error)
      )

      {:error, error}
  end
end

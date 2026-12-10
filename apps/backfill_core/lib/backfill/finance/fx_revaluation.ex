# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.FxRevaluation do
  @moduledoc """
  Previews and posts period-end foreign monetary remeasurement.

  Posting requires a verified tenant-bound API client service principal and a
  stable command key. The operator request and complete source/output authority
  are persisted before the dedicated FX writer can create a canonical version,
  policy journal, or scheduled reversal.
  """

  alias Backfill.Finance.{
    FxExposures,
    FxRateQuote,
    FxRates,
    FxRevaluationOperator,
    FxRevaluationWriter
  }

  alias Backfill.Ledger.PeriodLock
  alias Backfill.Money.Currency
  alias Backfill.Policies.Transition
  alias Backfill.Provenance.FxRevaluationOccurrence
  alias Backfill.Tenants
  alias Backfill.Workers.FxRevaluationReversalWorker

  @spec preview(String.t(), Date.t()) :: {:ok, map()} | {:error, map()}
  def preview(tenant_id, %Date{} = period_end) do
    with {:ok, tenant} <- tenant(tenant_id) do
      items =
        tenant_id
        |> FxExposures.list(period_end, tenant.functional_currency)
        |> Enum.map(&value_exposure(&1, tenant_id, period_end, tenant.functional_currency))

      {resolved, unresolved} = Enum.split_with(items, &(&1.status == :resolved))

      {:ok,
       %{
         tenant_id: tenant_id,
         period_end: period_end,
         functional_currency: tenant.functional_currency,
         resolved: resolved,
         unresolved: unresolved,
         proposed_line_count:
           Enum.count(resolved, &(not Decimal.equal?(&1.adjustment_amount, 0))),
         net_adjustment: sum(resolved, :adjustment_amount)
       }}
    end
  end

  @doc "Posts one authenticated and idempotent manual FX operator occurrence."
  @spec post(String.t(), Date.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def post(tenant_id, %Date{} = period_end, opts \\ []) do
    operator = Keyword.get(opts, :operator)
    command_key = Keyword.get(opts, :command_key)

    with %FxRevaluationOperator{tenant_id: ^tenant_id} <- operator,
         true <- is_binary(command_key) and String.trim(command_key) != "",
         :ok <- FxRevaluationOperator.revalidate(operator),
         {:ok, tenant} <- tenant(tenant_id),
         :ok <- ensure_period_open(tenant, period_end),
         :ok <- ensure_enabled(tenant),
         {:ok, preview} <- preview(tenant_id, period_end),
         {:ok, plan} <-
           FxRevaluationOccurrence.prepare(tenant, preview, operator, command_key, opts),
         {:ok, request} <-
           FxRevaluationWriter.approve_request(plan.request_attrs, operator),
         {:ok, result} <-
           with_policy_document_locks(plan.items, tenant_id, fn ->
             FxRevaluationWriter.post(request, plan, operator, command_key, opts)
           end) do
      {:ok, result}
    else
      nil ->
        {:error, %{type: :fx_revaluation_operator_required}}

      false ->
        {:error, %{type: :fx_revaluation_command_key_required}}

      %FxRevaluationOperator{} ->
        {:error, %{type: :fx_revaluation_operator_tenant_mismatch}}

      {:error, _reason} = error ->
        error
    end
  end

  # The deterministic run IDs are the canonical document IDs. Acquire every
  # policy lock in a stable order before the writer opens its serializable
  # snapshot; the writer still revalidates the complete plan inside it.
  defp with_policy_document_locks(items, tenant_id, fun) do
    items
    |> Enum.map(& &1.run_id)
    |> Enum.uniq()
    |> Enum.sort(:desc)
    |> Enum.reduce(fun, fn document_id, next ->
      fn -> Transition.with_document_lock(tenant_id, document_id, next) end
    end)
    |> then(& &1.())
  end

  @doc "Enqueues the exact reversal evidence through the registered FX host."
  def enqueue_reversal(request, run, entry, evidence, opts) do
    FxRevaluationReversalWorker.enqueue(request, run, entry, evidence, opts)
  end

  @doc "Returns the registered reversal worker identity recorded in request evidence."
  def reversal_worker_name, do: inspect(FxRevaluationReversalWorker)

  defp value_exposure(exposure, tenant_id, period_end, functional_currency) do
    case FxRates.rate_on(
           tenant_id,
           exposure.transaction_currency,
           functional_currency,
           period_end,
           rate_type: :closing,
           max_age_days: 0
         ) do
      {:ok, quote} ->
        remeasured =
          exposure.native_balance
          |> Decimal.mult(quote.rate)
          |> Currency.round!(functional_currency)

        exposure
        |> Map.merge(%{
          status: :resolved,
          period_end: period_end,
          closing_rate: quote.rate,
          closing_rate_date: quote.effective_date,
          closing_rate_source: quote.source,
          closing_rate_metadata: quote_metadata(quote),
          remeasured_functional_amount: remeasured,
          adjustment_amount: Decimal.sub(remeasured, exposure.functional_carrying_amount)
        })

      {:error, reason} ->
        Map.merge(exposure, %{
          status: :unresolved,
          period_end: period_end,
          error: reason
        })
    end
  end

  defp ensure_period_open(tenant, period_end) do
    case PeriodLock.status(tenant, period_end) do
      :open ->
        :ok

      {:error, _reason} = error ->
        error

      {:locked, closed_through} ->
        {:error,
         %{
           type: :period_closed,
           period_end: period_end,
           books_closed_through: closed_through
         }}
    end
  end

  defp ensure_enabled(%{currency_capability: :multi_currency}), do: :ok

  defp ensure_enabled(tenant) do
    {:error,
     %{
       type: :fx_revaluation_disabled,
       currency_capability: tenant.currency_capability,
       required: :multi_currency
     }}
  end

  defp tenant(tenant_id) do
    case Tenants.get_tenant(tenant_id) do
      {:ok, tenant} -> {:ok, tenant}
      {:error, _reason} -> {:error, %{type: :tenant_not_found, tenant_id: tenant_id}}
    end
  end

  defp sum(items, field) do
    Enum.reduce(items, Decimal.new(0), fn item, total ->
      Decimal.add(total, Map.fetch!(item, field))
    end)
  end

  defp quote_metadata(%FxRateQuote{} = quote) do
    %{
      lookup_method: quote.lookup_method,
      requested_date: quote.requested_date,
      effective_date: quote.effective_date,
      source: quote.source,
      rate_record_ids: quote.rate_record_ids,
      metadata: quote.metadata
    }
  end
end

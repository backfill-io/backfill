# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.FxRates do
  @moduledoc "Deterministic tenant exchange-rate lookup with complete provenance."

  alias Backfill.Domains.Finance
  alias Backfill.Finance.FxRateQuote
  alias Backfill.Money.Currency
  alias Backfill.Money.OperationalEvents
  alias Backfill.Resources.Finance.ExchangeRate
  alias Backfill.Telemetry

  require Ash.Query

  @default_max_age_days 5
  @default_pivot "USD"

  @doc "Returns the default number of prior days eligible for FX carry-forward."
  @spec default_max_age_days() :: pos_integer()
  def default_max_age_days, do: @default_max_age_days

  @spec rate_on(String.t(), String.t(), String.t(), Date.t(), keyword()) ::
          {:ok, FxRateQuote.t()} | {:error, term()}
  def rate_on(tenant_id, from_currency, to_currency, rate_date, opts \\ []) do
    from_currency = Currency.normalize_code!(from_currency)
    to_currency = Currency.normalize_code!(to_currency)

    if from_currency == to_currency do
      {:ok,
       %FxRateQuote{
         rate: Decimal.new(1),
         from_currency: from_currency,
         to_currency: to_currency,
         requested_date: rate_date,
         effective_date: rate_date,
         source: "not_required",
         lookup_method: :not_required,
         rate_record_ids: []
       }}
    else
      max_age = Keyword.get(opts, :max_age_days, @default_max_age_days)
      pivot = opts |> Keyword.get(:pivot, @default_pivot) |> Currency.normalize_code!()
      rate_type = Keyword.get(opts, :rate_type, :spot)
      oldest_date = Date.add(rate_date, -max_age)

      read_opts =
        case Keyword.fetch(opts, :actor) do
          {:ok, actor} -> [tenant: tenant_id, actor: actor, authorize?: true]
          :error -> [tenant: tenant_id, authorize?: false]
        end

      currencies = Enum.uniq([from_currency, to_currency, pivot])

      with {:ok, rates} <- bounded_rates(currencies, rate_type, oldest_date, rate_date, read_opts),
           {:ok, reason} <-
             direct_reason(
               rates,
               from_currency,
               to_currency,
               rate_type,
               oldest_date,
               rate_date,
               max_age,
               read_opts
             ) do
        lookup(rates, tenant_id, from_currency, to_currency, rate_date, max_age, pivot, reason)
      end
    end
  end

  @doc "Resolves a quote from an immutable manifest rate snapshot without database reads."
  @spec rate_from_snapshot([map()], String.t(), String.t(), Date.t(), keyword()) ::
          {:ok, FxRateQuote.t()} | {:error, :rate_unavailable | :stale_rate}
  def rate_from_snapshot(rates, from_currency, to_currency, rate_date, opts \\ [])
      when is_list(rates) do
    from_currency = Currency.normalize_code!(from_currency)
    to_currency = Currency.normalize_code!(to_currency)

    if from_currency == to_currency do
      {:ok,
       %FxRateQuote{
         rate: Decimal.new(1),
         from_currency: from_currency,
         to_currency: to_currency,
         requested_date: rate_date,
         effective_date: rate_date,
         source: "not_required",
         lookup_method: :not_required,
         rate_record_ids: []
       }}
    else
      max_age = Keyword.get(opts, :max_age_days, @default_max_age_days)
      pivot = opts |> Keyword.get(:pivot, @default_pivot) |> Currency.normalize_code!()
      tenant_id = Keyword.get(opts, :tenant_id)

      spot_rates =
        Enum.filter(rates, fn rate ->
          Map.get(rate, :rate_type) == :spot or Map.get(rate, "rate_type") == "spot"
        end)

      direct_reason =
        case pair_quote(spot_rates, from_currency, to_currency, rate_date, max_age) do
          {:error, :stale_rate} -> :stale_rate
          _result -> :rate_unavailable
        end

      lookup(
        spot_rates,
        tenant_id,
        from_currency,
        to_currency,
        rate_date,
        max_age,
        pivot,
        direct_reason
      )
    end
  end

  defp lookup(
         rates,
         tenant_id,
         from_currency,
         to_currency,
         rate_date,
         max_age,
         pivot,
         direct_reason
       ) do
    case pair_quote(rates, from_currency, to_currency, rate_date, max_age) do
      {:ok, quote} ->
        {:ok, quote}

      {:error, _reason} ->
        inverse_or_triangulated(
          rates,
          tenant_id,
          from_currency,
          to_currency,
          rate_date,
          max_age,
          pivot,
          direct_reason
        )
    end
  end

  defp bounded_rates(currencies, rate_type, oldest_date, rate_date, opts) do
    query =
      ExchangeRate
      |> Ash.Query.filter(
        active == true and rate_type == ^rate_type and rate_date >= ^oldest_date and
          rate_date <= ^rate_date
      )
      |> Ash.Query.filter(from_currency in ^currencies and to_currency in ^currencies)

    Finance.list_exchange_rates(Keyword.put(opts, :query, query))
  end

  defp direct_reason(rates, from, to, rate_type, oldest_date, rate_date, max_age, opts) do
    case pair_quote(rates, from, to, rate_date, max_age) do
      {:ok, _quote} ->
        {:ok, :rate_unavailable}

      {:error, _reason} ->
        query =
          ExchangeRate
          |> Ash.Query.filter(
            active == true and rate_type == ^rate_type and
              from_currency == ^from and to_currency == ^to and rate_date < ^oldest_date
          )
          |> Ash.Query.limit(1)
          |> Ash.Query.select([:id])

        with {:ok, rows} <- Finance.list_exchange_rates(Keyword.put(opts, :query, query)) do
          {:ok, if(rows == [], do: :rate_unavailable, else: :stale_rate)}
        end
    end
  end

  defp pair_quote(rates, from_currency, to_currency, rate_date, max_age) do
    candidates =
      rates
      |> Enum.filter(&eligible?(&1, from_currency, to_currency, rate_date))
      |> Enum.sort_by(fn rate ->
        {
          -Date.to_gregorian_days(rate.rate_date),
          rate.source != "manual",
          -DateTime.to_unix(rate.observed_at, :microsecond)
        }
      end)

    case Enum.find(candidates, &(&1.rate_date == rate_date and &1.source == "manual")) ||
           Enum.find(candidates, &(&1.rate_date == rate_date)) || List.first(candidates) do
      nil ->
        {:error, :rate_unavailable}

      rate ->
        age = Date.diff(rate_date, rate.rate_date)

        if age <= max_age do
          {:ok,
           quote(
             rate,
             from_currency,
             to_currency,
             rate_date,
             if(age == 0, do: :exact, else: :carry_forward)
           )}
        else
          {:error, :stale_rate}
        end
    end
  end

  defp eligible?(rate, from_currency, to_currency, rate_date) do
    rate.from_currency == from_currency and rate.to_currency == to_currency and
      Date.compare(rate.rate_date, rate_date) in [:lt, :eq]
  end

  defp inverse_or_triangulated(
         rates,
         tenant_id,
         from_currency,
         to_currency,
         rate_date,
         max_age,
         pivot,
         direct_reason
       ) do
    case pair_quote(rates, to_currency, from_currency, rate_date, max_age) do
      {:ok, inverse} ->
        {:ok,
         %{
           inverse
           | rate: Decimal.div(Decimal.new(1), inverse.rate),
             from_currency: from_currency,
             to_currency: to_currency,
             lookup_method: :inverse
         }}

      {:error, _inverse_reason} when pivot not in [from_currency, to_currency] ->
        triangulate(
          rates,
          tenant_id,
          from_currency,
          to_currency,
          rate_date,
          max_age,
          pivot,
          direct_reason
        )

      {:error, _inverse_reason} ->
        unavailable(direct_reason, tenant_id, from_currency, to_currency, rate_date)
    end
  end

  defp triangulate(
         rates,
         tenant_id,
         from_currency,
         to_currency,
         rate_date,
         max_age,
         pivot,
         direct_reason
       ) do
    with {:ok, first} <- pair_or_inverse(rates, from_currency, pivot, rate_date, max_age),
         {:ok, second} <- pair_or_inverse(rates, pivot, to_currency, rate_date, max_age) do
      {:ok,
       %FxRateQuote{
         rate: Decimal.mult(first.rate, second.rate),
         from_currency: from_currency,
         to_currency: to_currency,
         requested_date: rate_date,
         effective_date:
           case Date.compare(first.effective_date, second.effective_date) do
             :gt -> second.effective_date
             _ -> first.effective_date
           end,
         source: Enum.join(Enum.uniq([first.source, second.source]), "+"),
         lookup_method: :triangulated,
         rate_record_ids: first.rate_record_ids ++ second.rate_record_ids,
         metadata: %{pivot: pivot, legs: [first.metadata, second.metadata]}
       }}
    else
      _ -> unavailable(direct_reason, tenant_id, from_currency, to_currency, rate_date)
    end
  end

  defp pair_or_inverse(rates, from_currency, to_currency, rate_date, max_age) do
    case pair_quote(rates, from_currency, to_currency, rate_date, max_age) do
      {:ok, quote} -> {:ok, quote}
      {:error, _reason} -> inverse_pair(rates, from_currency, to_currency, rate_date, max_age)
    end
  end

  defp inverse_pair(rates, from_currency, to_currency, rate_date, max_age) do
    with {:ok, inverse} <- pair_quote(rates, to_currency, from_currency, rate_date, max_age) do
      {:ok,
       %{
         inverse
         | rate: Decimal.div(Decimal.new(1), inverse.rate),
           from_currency: from_currency,
           to_currency: to_currency,
           lookup_method: :inverse
       }}
    end
  end

  defp quote(rate, from_currency, to_currency, requested_date, method) do
    %FxRateQuote{
      rate: rate.rate,
      from_currency: from_currency,
      to_currency: to_currency,
      requested_date: requested_date,
      effective_date: rate.rate_date,
      source: rate.source,
      lookup_method: method,
      rate_record_ids: [rate.id],
      metadata: %{source_reference: rate.source_reference, observed_at: rate.observed_at}
    }
  end

  defp unavailable(reason, tenant_id, from_currency, to_currency, rate_date) do
    if is_nil(tenant_id) do
      {:error, reason}
    else
      record_unavailable(reason, tenant_id, from_currency, to_currency, rate_date)
    end
  end

  defp record_unavailable(reason, tenant_id, from_currency, to_currency, rate_date) do
    event = if reason == :stale_rate, do: :stale_rate, else: :missing_rate
    Telemetry.currency_event(event, %{from: from_currency, to: to_currency, rate_date: rate_date})

    OperationalEvents.record(tenant_id, event,
      currency: from_currency,
      reason: "#{from_currency}->#{to_currency} on #{rate_date}",
      source: "fx_rates",
      metadata: %{
        "fromCurrency" => from_currency,
        "toCurrency" => to_currency,
        "rateDate" => Date.to_iso8601(rate_date)
      }
    )

    {:error, reason}
  end
end

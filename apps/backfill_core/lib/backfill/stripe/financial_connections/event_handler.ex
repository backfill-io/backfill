# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.EventHandler do
  @moduledoc """
  Handles platform Stripe Financial Connections webhook events.

  Return values distinguish transient failures, where Stripe should retry, from
  permanent outcomes that can be acknowledged.
  """

  alias Backfill.Domains.Banking
  alias Backfill.Money.Currency
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Stripe.FinancialConnections.AccountLink
  alias Backfill.Stripe.FinancialConnections.Client
  alias Backfill.Stripe.FinancialConnections.TransactionTransformer
  alias Backfill.Workers.FcAccountLinkWorker
  alias Backfill.Workers.FcSyncWorker

  require Ash.Query
  require Logger

  @transactions_feature ["transactions"]

  def handle_event(%{"type" => "financial_connections.account.created"} = event, opts) do
    tenant = Keyword.fetch!(opts, :tenant)

    with {:ok, fc_account} <- fc_account_from_event(event),
         {:ok, _currency} <- TransactionTransformer.account_currency(fc_account),
         {:ok, bank_account} <- create_bank_account_with_gl(fc_account, tenant) do
      best_effort_subscribe(fc_account["id"], bank_account.id)

      case enqueue_initial_sync(bank_account, tenant) do
        {:ok, sync_result} ->
          {:ok,
           Map.merge(sync_result, %{
             bank_account_created: true,
             bank_account_id: bank_account.id
           })}

        error ->
          error
      end
    else
      {:error, :currency_unavailable} ->
        FcAccountLinkWorker.enqueue(get_in(event, ["data", "object", "id"]), tenant.id)

      {:error, :multiple_account_currencies} ->
        {:error, :permanent, :multiple_account_currencies}

      error ->
        error
    end
  end

  def handle_event(%{"type" => "financial_connections.account.deactivated"} = event, opts) do
    update_account_status(
      event,
      Keyword.fetch!(opts, :tenant),
      :inactive,
      "FC account deactivated"
    )
  end

  def handle_event(%{"type" => "financial_connections.account.disconnected"} = event, opts) do
    update_account_status(
      event,
      Keyword.fetch!(opts, :tenant),
      :inactive,
      "FC account disconnected"
    )
  end

  def handle_event(%{"type" => "financial_connections.account.reactivated"} = event, opts) do
    tenant = Keyword.fetch!(opts, :tenant)

    with {:ok, %{bank_account: bank_account, fc_account_id: fc_account_id} = status_result} <-
           update_account_status(event, tenant, :active, "FC account reactivated") do
      best_effort_subscribe(fc_account_id, bank_account.id)

      case enqueue_initial_sync(bank_account, tenant) do
        {:ok, sync_result} -> {:ok, Map.merge(status_result, sync_result)}
        error -> error
      end
    end
  end

  def handle_event(%{"type" => "financial_connections.account.refreshed_balance"} = event, opts) do
    handle_balance_refreshed(event, Keyword.fetch!(opts, :tenant))
  end

  def handle_event(%{"type" => "financial_connections.account.refreshed_ownership"} = event, opts) do
    handle_ownership_refreshed(event, Keyword.fetch!(opts, :tenant))
  end

  def handle_event(
        %{"type" => "financial_connections.account.refreshed_transactions"} = event,
        opts
      ) do
    handle_transactions_refreshed(event, Keyword.fetch!(opts, :tenant))
  end

  def handle_event(%{"type" => event_type}, _opts) do
    Logger.info("Ignoring unsupported FC event", event_type: event_type)
    {:ok, %{status: :ignored}}
  end

  defp update_account_status(event, tenant, new_status, log_message) do
    with {:ok, fc_account} <- fc_account_from_event(event),
         {:ok, bank_account} <- find_bank_account_by_fc_id(fc_account["id"], tenant.id) do
      Logger.info(log_message, fc_account_id: fc_account["id"], tenant_id: tenant.id)
      apply_status_update(bank_account, tenant, fc_account["id"], new_status)
    end
  end

  defp apply_status_update(bank_account, tenant, fc_account_id, new_status) do
    bank_account
    |> Ash.Changeset.for_update(:update, %{status: new_status})
    |> Ash.update(tenant: tenant.id, authorize?: false)
    |> case do
      {:ok, updated} ->
        if new_status == :inactive do
          best_effort_unsubscribe(fc_account_id, updated.id)
        end

        {:ok,
         %{
           status_updated: true,
           bank_account: updated,
           bank_account_id: updated.id,
           fc_account_id: fc_account_id
         }}

      {:error, reason} ->
        Logger.error("Failed to update FC bank account status",
          fc_account_id: fc_account_id,
          tenant_id: tenant.id,
          reason: inspect(reason)
        )

        {:error, :transient, reason}
    end
  end

  defp create_bank_account_with_gl(fc_account, tenant) do
    case AccountLink.sync_account(fc_account, tenant.id) do
      {:ok, bank_account} ->
        Logger.info("Created FC bank account from account.created webhook",
          fc_account_id: fc_account["id"],
          bank_account_id: bank_account.id,
          tenant_id: tenant.id
        )

        {:ok, bank_account}

      {:error, reason} ->
        Logger.error("Failed to create FC bank account from account.created webhook",
          fc_account_id: fc_account["id"],
          tenant_id: tenant.id,
          reason: inspect(reason)
        )

        {:error, :transient, reason}
    end
  end

  defp enqueue_initial_sync(%BankAccount{status: status} = bank_account, tenant)
       when status != :active do
    Logger.info("Skipping initial FC transaction sync for inactive bank account",
      bank_account_id: bank_account.id,
      tenant_id: tenant.id,
      status: inspect(status)
    )

    {:ok, %{sync_enqueued: false, status: :inactive}}
  end

  defp enqueue_initial_sync(bank_account, tenant) do
    insert_sync_job(
      %{bank_account_id: bank_account.id, tenant_id: tenant.id, trigger_source: "webhook"},
      bank_account,
      tenant
    )
  end

  defp handle_balance_refreshed(event, tenant) do
    with {:ok, fc_account} <- fc_account_from_event(event),
         {:ok, bank_account} <- find_bank_account_by_fc_id(fc_account["id"], tenant.id) do
      Logger.info("FC balance refreshed",
        fc_account_id: fc_account["id"],
        tenant_id: tenant.id
      )

      current_balance = balance_amount(fc_account, "current", bank_account.currency)
      available_balance = balance_amount(fc_account, "available", bank_account.currency)

      case Banking.update_bank_balance(
             bank_account,
             %{
               current_balance: current_balance,
               available_balance: available_balance
             },
             tenant: tenant.id,
             authorize?: false
           ) do
        {:ok, updated} ->
          {:ok, %{balance_updated: true, bank_account_id: updated.id}}

        {:error, reason} ->
          Logger.error("Failed to update FC bank account balance",
            fc_account_id: fc_account["id"],
            tenant_id: tenant.id,
            reason: inspect(reason)
          )

          {:error, :transient, reason}
      end
    end
  end

  defp balance_amount(fc_account, balance_type, currency) do
    case get_in(fc_account, ["balance", balance_type]) do
      amounts when is_map(amounts) ->
        amount = Map.get(amounts, String.downcase(currency)) || Map.get(amounts, currency)
        if is_integer(amount), do: Currency.minor_units_to_major!(amount, currency)

      _ ->
        nil
    end
  end

  defp handle_ownership_refreshed(event, tenant) do
    with {:ok, fc_account} <- fc_account_from_event(event) do
      Logger.info("FC ownership refreshed",
        fc_account_id: fc_account["id"],
        tenant_id: tenant.id
      )

      {:ok, %{ownership_refreshed: true}}
    end
  end

  defp handle_transactions_refreshed(event, tenant) do
    with {:ok, fc_account} <- fc_account_from_event(event),
         {:ok, bank_account} <- find_bank_account_by_fc_id(fc_account["id"], tenant.id) do
      case get_in(fc_account, ["transaction_refresh", "status"]) do
        "succeeded" ->
          enqueue_transaction_sync(
            bank_account,
            tenant,
            get_in(fc_account, ["transaction_refresh", "id"])
          )

        "failed" ->
          record_refresh_error(bank_account, tenant.id, fc_account)

        other ->
          Logger.info("Skipping FC transaction refresh with unsupported status",
            fc_account_id: fc_account["id"],
            tenant_id: tenant.id,
            status: inspect(other)
          )

          {:ok, %{sync_enqueued: false, status: other}}
      end
    end
  end

  defp enqueue_transaction_sync(%BankAccount{status: status} = bank_account, tenant, _refresh_id)
       when status != :active do
    Logger.info("Skipping FC transaction sync for inactive bank account",
      bank_account_id: bank_account.id,
      tenant_id: tenant.id,
      status: inspect(status)
    )

    {:ok, %{sync_enqueued: false, status: :inactive}}
  end

  defp enqueue_transaction_sync(bank_account, tenant, refresh_id) do
    %{
      bank_account_id: bank_account.id,
      tenant_id: tenant.id,
      skip_refresh: true,
      trigger_source: "webhook",
      transaction_refresh_id: refresh_id
    }
    |> insert_sync_job(bank_account, tenant)
  end

  defp insert_sync_job(args, bank_account, tenant) do
    args
    |> FcSyncWorker.new_account_sync(
      meta: %{tenant_id: tenant.id, tenant_name: tenant_name(tenant)}
    )
    |> Oban.insert()
    |> case do
      {:ok, job} ->
        {:ok, %{sync_enqueued: true, job_id: job.id}}

      {:error, reason} ->
        Logger.error("Failed to enqueue FC transaction sync",
          bank_account_id: bank_account.id,
          tenant_id: tenant.id,
          reason: inspect(reason)
        )

        {:error, :transient, reason}
    end
  end

  defp record_refresh_error(bank_account, tenant_id, fc_account) do
    error = "Stripe transaction refresh failed: #{inspect(fc_account["transaction_refresh"])}"

    bank_account
    |> Ash.Changeset.for_update(:update, %{last_refresh_error: error})
    |> Ash.update(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, updated} ->
        Logger.warning("FC transaction refresh failed",
          bank_account_id: bank_account.id,
          tenant_id: tenant_id
        )

        {:ok, %{sync_enqueued: false, bank_account_id: updated.id, status: :failed}}

      {:error, reason} ->
        Logger.error("Failed to record FC refresh error",
          bank_account_id: bank_account.id,
          tenant_id: tenant_id,
          reason: inspect(reason)
        )

        {:error, :transient, reason}
    end
  end

  defp fc_account_from_event(event) do
    case get_in(event, ["data", "object"]) do
      %{"id" => id} = account when is_binary(id) and id != "" ->
        {:ok, account}

      _ ->
        {:error, :permanent, :missing_fc_account}
    end
  end

  defp find_bank_account_by_fc_id(fc_account_id, tenant_id) do
    BankAccount
    |> Ash.Query.filter(
      source_system == "stripe_financial_connections" and source_id == ^fc_account_id
    )
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, nil} -> {:error, :permanent, :bank_account_not_found}
      {:ok, account} -> {:ok, account}
      {:error, reason} -> {:error, :transient, reason}
    end
  end

  defp best_effort_unsubscribe(fc_account_id, bank_account_id) do
    case System.get_env("STRIPE_API_KEY") do
      nil ->
        Logger.warning("STRIPE_API_KEY not configured, skipping FC unsubscribe",
          bank_account_id: bank_account_id
        )

      "" ->
        Logger.warning("STRIPE_API_KEY not configured, skipping FC unsubscribe",
          bank_account_id: bank_account_id
        )

      api_key ->
        case Client.unsubscribe_account(fc_account_id, @transactions_feature, api_key) do
          {:ok, _} ->
            Logger.info("Unsubscribed FC account from transaction refreshes",
              fc_account_id: fc_account_id,
              bank_account_id: bank_account_id
            )

          {:error, reason} ->
            Logger.warning("Failed to unsubscribe FC account from transaction refreshes",
              fc_account_id: fc_account_id,
              bank_account_id: bank_account_id,
              reason: inspect(reason)
            )
        end
    end
  end

  defp best_effort_subscribe(fc_account_id, bank_account_id) do
    case System.get_env("STRIPE_API_KEY") do
      nil ->
        Logger.warning("STRIPE_API_KEY not configured, skipping FC subscribe",
          bank_account_id: bank_account_id
        )

      "" ->
        Logger.warning("STRIPE_API_KEY not configured, skipping FC subscribe",
          bank_account_id: bank_account_id
        )

      api_key ->
        case Client.subscribe_account(fc_account_id, @transactions_feature, api_key) do
          {:ok, _} ->
            Logger.info("Subscribed FC account to transaction refreshes",
              fc_account_id: fc_account_id,
              bank_account_id: bank_account_id
            )

          {:error, reason} ->
            Logger.warning("Failed to subscribe FC account to transaction refreshes",
              fc_account_id: fc_account_id,
              bank_account_id: bank_account_id,
              reason: inspect(reason)
            )
        end
    end
  end

  defp tenant_name(%{name: name}) when is_binary(name), do: name
  defp tenant_name(_tenant), do: nil
end

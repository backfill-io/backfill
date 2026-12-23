# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.FcSyncWorker do
  @moduledoc """
  Oban worker for syncing transactions from Stripe Financial Connections.

  This worker fetches new transactions from linked bank accounts and ingests
  them into the canonical BankTransaction resource.

  ## Usage

  Enqueue a sync for a specific bank account:

      FcSyncWorker.new(%{
        bank_account_id: account.id,
        tenant_id: account.tenant_id
      })
      |> Oban.insert()

  Enqueue a sync for all FC-linked accounts for a tenant:

      FcSyncWorker.new(%{tenant_id: tenant_id, sync_all: true})
      |> Oban.insert()

  ## Scheduling

  The worker can be scheduled to run periodically via Oban cron:

      config :backfill_core, Oban,
        plugins: [
          {Oban.Plugins.Cron,
           crontab: [
             {"0 6 * * *", Backfill.Workers.FcSyncWorker, args: %{sync_all_tenants: true}}
           ]}
        ]
  """
  use Oban.Worker,
    queue: :bank_sync,
    max_attempts: 3,
    priority: 2,
    tags: ["bank_sync"]

  require Logger

  alias Backfill.Domains.Banking
  alias Backfill.Platform.CapabilityBroker
  alias Backfill.Repo
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Stripe.Config, as: StripeConfig
  alias Backfill.Stripe.FinancialConnections.Client, as: StripeClient
  alias Backfill.Stripe.FinancialConnections.RelinkDuplicates
  alias Backfill.Stripe.FinancialConnections.TransactionTransformer
  alias Backfill.Stripe.FinancialConnections.TransactionWarning
  alias Backfill.Tenants
  alias Ecto.Adapters.SQL

  import Backfill.Workers.Helpers, only: [get_tenant: 1]

  @account_sync_unique [
    period: 60,
    fields: [:args],
    keys: [:bank_account_id, :tenant_id, :transaction_refresh_id, :refresh_poll_attempt],
    states: [:available, :scheduled, :executing]
  ]

  @refresh_poll_delay_seconds 30
  @max_refresh_poll_attempts 10

  def new_account_sync(args, opts \\ []) do
    __MODULE__.new(args, Keyword.put_new(opts, :unique, @account_sync_unique))
  end

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    case CapabilityBroker.authorize(:connector_read) do
      :ok ->
        perform_authorized(job)

      {:error, %CapabilityBroker.DeniedError{capability: capability}} ->
        {:cancel, {:capability_denied, capability}}
    end
  end

  defp perform_authorized(%Oban.Job{args: %{"sync_all_tenants" => true}}) do
    # Sync all tenants with FC-linked bank accounts
    case list_tenants_with_fc_accounts() do
      {:ok, tenant_ids} ->
        Enum.each(tenant_ids, fn tenant_id ->
          __MODULE__.new(%{tenant_id: tenant_id, sync_all: true, trigger_source: "cron"},
            meta: %{tenant_id: tenant_id}
          )
          |> Oban.insert()
        end)

        :ok

      {:error, reason} ->
        Logger.error("Failed to list tenants with FC accounts", reason: inspect(reason))
        {:error, reason}
    end
  end

  defp perform_authorized(%Oban.Job{
         args: %{"tenant_id" => tenant_id, "sync_all" => true} = args
       }) do
    # Sync all FC-linked bank accounts for a tenant
    trigger_source = sync_trigger_source(args, "cron")

    with {:ok, tenant} <- get_tenant(tenant_id),
         {:ok, accounts} <- list_fc_bank_accounts(tenant_id) do
      results =
        Enum.map(accounts, fn account ->
          sync_tenant_bank_account(account, tenant, tenant_id, trigger_source)
        end)

      failed_ids =
        accounts
        |> Enum.zip(results)
        |> Enum.flat_map(fn
          {account, {:error, _reason}} -> [account.id]
          _success -> []
        end)

      if failed_ids == [] do
        :ok
      else
        Logger.warning("Some FC accounts failed to sync",
          tenant_id: tenant_id,
          total: length(results),
          failed: length(failed_ids)
        )

        {:error, {:account_sync_failed, failed_ids}}
      end
    else
      {:error, reason} ->
        Logger.error("Failed to sync FC accounts for tenant",
          tenant_id: tenant_id,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  defp perform_authorized(%Oban.Job{
         args: %{"bank_account_id" => bank_account_id, "tenant_id" => tenant_id} = args
       }) do
    # Sync a specific bank account
    # skip_refresh: true when triggered by webhook (refresh already complete)
    skip_refresh = Map.get(args, "skip_refresh", false)
    trigger_source = sync_trigger_source(args, if(skip_refresh, do: "webhook", else: "manual"))
    current_refresh_id = Map.get(args, "transaction_refresh_id")

    with {:ok, tenant} <- get_tenant(tenant_id),
         {:ok, account} <- get_bank_account(bank_account_id, tenant_id) do
      case sync_bank_account(account, tenant,
             skip_refresh: skip_refresh,
             trigger_source: trigger_source,
             transaction_refresh_id: current_refresh_id,
             verify_refresh_status: skip_refresh and trigger_source != "webhook"
           ) do
        {:ok, _stats} ->
          broadcast_sync_complete(tenant_id, bank_account_id)
          :ok

        {:refresh_failed, _current_refresh_id} ->
          :ok

        {:refresh_pending, current_refresh_id} when not skip_refresh ->
          handle_initial_pending_sync(
            account,
            tenant_id,
            bank_account_id,
            trigger_source,
            current_refresh_id
          )

        {:refresh_pending, current_refresh_id} ->
          handle_poll_pending_sync(
            account,
            tenant_id,
            bank_account_id,
            trigger_source,
            current_refresh_id,
            args
          )

        {:error, reason} ->
          Logger.error("FC sync failed",
            bank_account_id: bank_account_id,
            tenant_id: tenant_id,
            trigger_source: trigger_source,
            reason: inspect(reason)
          )

          {:error, reason}
      end
    else
      {:error, reason} ->
        Logger.error("FC sync failed",
          bank_account_id: bank_account_id,
          tenant_id: tenant_id,
          trigger_source: trigger_source,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  defp sync_tenant_bank_account(account, tenant, tenant_id, trigger_source) do
    case sync_bank_account(account, tenant, trigger_source: trigger_source) do
      {:ok, _stats} = result ->
        broadcast_sync_complete(tenant_id, account.id)
        result

      {:refresh_pending, current_refresh_id} ->
        schedule_follow_up_sync(account, tenant_id, trigger_source, current_refresh_id, 1)

      other ->
        other
    end
  end

  defp handle_initial_pending_sync(
         account,
         tenant_id,
         bank_account_id,
         trigger_source,
         current_refresh_id
       ) do
    # Refresh was initiated but not yet complete. Schedule a delayed
    # follow-up to fetch transactions once the refresh finishes.
    Logger.info("FC refresh pending, scheduling follow-up sync",
      bank_account_id: bank_account_id,
      tenant_id: tenant_id
    )

    case schedule_follow_up_sync(account, tenant_id, trigger_source, current_refresh_id, 1) do
      {:ok, :scheduled_retry} ->
        :ok

      {:error, :follow_up_schedule_failed} = error ->
        error
    end
  end

  defp handle_poll_pending_sync(
         account,
         tenant_id,
         bank_account_id,
         trigger_source,
         current_refresh_id,
         args
       ) do
    poll_attempt = refresh_poll_attempt(args)

    if trigger_source != "webhook" and poll_attempt < @max_refresh_poll_attempts do
      schedule_poll_follow_up(
        account,
        tenant_id,
        bank_account_id,
        trigger_source,
        current_refresh_id,
        poll_attempt
      )
    else
      finish_pending_poll(account, tenant_id)
    end
  end

  defp schedule_poll_follow_up(
         account,
         tenant_id,
         bank_account_id,
         trigger_source,
         current_refresh_id,
         poll_attempt
       ) do
    Logger.info("FC refresh still pending, scheduling another follow-up sync",
      bank_account_id: bank_account_id,
      tenant_id: tenant_id
    )

    case schedule_follow_up_sync(
           account,
           tenant_id,
           trigger_source,
           current_refresh_id,
           poll_attempt + 1
         ) do
      {:ok, :scheduled_retry} ->
        :ok

      {:error, :follow_up_schedule_failed} = error ->
        error
    end
  end

  defp finish_pending_poll(account, tenant_id) do
    # Refresh still not complete after polling — rely on the webhook or next cron.
    Logger.warning("FC refresh still pending after retry",
      bank_account_id: account.id,
      tenant_id: tenant_id
    )

    record_sync_error(
      account,
      tenant_id,
      "Bank refresh is still pending. The next automatic sync will check again."
    )

    :ok
  end

  defp get_bank_account(bank_account_id, tenant_id) do
    case Ash.get(BankAccount, bank_account_id, tenant: tenant_id, authorize?: false) do
      {:ok, nil} -> {:error, :bank_account_not_found}
      {:ok, account} -> {:ok, account}
      {:error, _} -> {:error, :bank_account_not_found}
    end
  end

  defp list_fc_bank_accounts(tenant_id) do
    import Ash.Query

    BankAccount
    |> filter(source_system == "stripe_financial_connections" and status == :active)
    |> Ash.read(tenant: tenant_id, authorize?: false)
  end

  defp list_tenants_with_fc_accounts do
    # Only tenant discovery has a cross-tenant policy. Banking records must stay
    # scoped even in a trusted global scheduler.
    Enum.reduce_while(Tenants.list_tenants(), {:ok, []}, fn tenant, {:ok, ids} ->
      result =
        Repo.with_tenant(tenant.id, fn ->
          # credo:disable-for-next-line Credo.Check.Refactor.Nesting
          case SQL.query(
                 Repo,
                 """
                 SELECT 1
                 FROM finance_bank_accounts
                 WHERE tenant_id = $1 AND source_system = 'stripe_financial_connections'
                   AND status = 'active'
                   AND (last_import_at IS NULL OR last_import_at < now() - interval '24 hours')
                 LIMIT 1
                 """,
                 [Ecto.UUID.dump!(tenant.id)]
               ) do
            {:ok, %{rows: rows}} -> {:ok, rows != []}
            {:error, reason} -> {:error, reason}
          end
        end)

      case result do
        {:ok, true} -> {:cont, {:ok, [tenant.id | ids]}}
        {:ok, false} -> {:cont, {:ok, ids}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp sync_bank_account(account, tenant, opts) do
    fc_account_id = account.source_id
    skip_refresh = Keyword.get(opts, :skip_refresh, false)
    trigger_source = Keyword.get(opts, :trigger_source, "manual")
    queued_refresh_id = Keyword.get(opts, :transaction_refresh_id)
    verify_refresh_status = Keyword.get(opts, :verify_refresh_status, false)

    with {:ok, api_key} <- get_fc_api_key(),
         # Refresh transactions first - required by Stripe FC API
         # Skip if triggered by webhook (refresh already complete)
         {:ok, refresh_state} <-
           maybe_refresh_transactions(
             fc_account_id,
             api_key,
             skip_refresh,
             queued_refresh_id,
             verify_refresh_status
           ) do
      sync_ready_transactions(
        refresh_state,
        fc_account_id,
        account,
        tenant,
        trigger_source,
        api_key
      )
    end
    |> case do
      {:error, reason} = error ->
        message =
          case reason do
            {:ingest_failed, stats} ->
              "Transaction import incomplete: #{stats.failed} failed, #{stats.imported} imported, " <>
                "#{stats.skipped} skipped. Last successful import is unchanged."

            _ ->
              "Bank sync failed. Please try syncing again."
          end

        record_sync_error(account, tenant.id, message)
        error

      result ->
        result
    end
  end

  defp sync_ready_transactions(
         {:pending, current_refresh_id},
         _fc_account_id,
         _account,
         _tenant,
         _trigger_source,
         _api_key
       ) do
    {:refresh_pending, current_refresh_id}
  end

  defp sync_ready_transactions(
         {:failed, current_refresh_id},
         _fc_account_id,
         account,
         tenant,
         _trigger_source,
         _api_key
       ) do
    with {:ok, _account} <- record_refresh_failure(account, tenant.id, current_refresh_id) do
      {:refresh_failed, current_refresh_id}
    end
  end

  defp sync_ready_transactions(
         {:ready, current_refresh_id},
         fc_account_id,
         account,
         tenant,
         trigger_source,
         api_key
       ) do
    with {:ok, transactions} <- fetch_fc_transactions(fc_account_id, account, api_key) do
      ingest_ready_transactions(transactions, account, tenant, trigger_source, current_refresh_id)
    end
  end

  defp ingest_ready_transactions(
         :refresh_pending,
         _account,
         _tenant,
         _trigger_source,
         current_refresh_id
       ) do
    {:refresh_pending, current_refresh_id}
  end

  defp ingest_ready_transactions(
         transactions,
         account,
         tenant,
         trigger_source,
         current_refresh_id
       ) do
    with {:ok, stats} <- ingest_transactions(transactions, account, tenant),
         {:ok, _updated_account} <-
           update_last_import(account, transactions, tenant.id, current_refresh_id) do
      emit_sync_completed(account, tenant, trigger_source, stats)

      if stats.imported > 0 do
        Logger.info("Imported bank transactions (pending review)",
          bank_account_id: account.id,
          count: stats.imported,
          trigger_source: trigger_source
        )
      end

      {:ok, stats}
    end
  end

  defp maybe_refresh_transactions(fc_account_id, api_key, true = _skip_refresh, refresh_id, true) do
    Logger.info("Checking FC refresh status before fetching transactions",
      fc_account_id: fc_account_id
    )

    current_refresh_state(fc_account_id, api_key, refresh_id)
  end

  defp maybe_refresh_transactions(
         _fc_account_id,
         _api_key,
         true = _skip_refresh,
         refresh_id,
         false
       ) do
    Logger.info("Skipping FC refresh (triggered by webhook)")
    {:ok, {:ready, refresh_id}}
  end

  defp maybe_refresh_transactions(fc_account_id, api_key, false, _refresh_id, _verify_status) do
    refresh_fc_transactions(fc_account_id, api_key)
  end

  defp refresh_fc_transactions(fc_account_id, api_key) do
    Logger.info("Refreshing FC transactions", fc_account_id: fc_account_id)

    case StripeClient.refresh_account(fc_account_id, ["transactions"], api_key) do
      {:ok, %{"transaction_refresh" => %{"id" => refresh_id, "status" => status}}} ->
        Logger.info("FC refresh status", fc_account_id: fc_account_id, status: status)
        refresh_state(refresh_id, status)

      {:ok, response} ->
        refresh_state(
          get_in(response, ["transaction_refresh", "id"]),
          get_in(response, ["transaction_refresh", "status"])
        )

      {:error, {:api_error, 400, %{"error" => %{"code" => "feature_not_supported"}}}} ->
        # Account doesn't support transaction refresh, try fetching anyway
        Logger.info("FC account doesn't support refresh, fetching directly",
          fc_account_id: fc_account_id
        )

        {:ok, {:ready, nil}}

      {:error, {:api_error, 400, %{"error" => %{"code" => "refresh_already_in_progress"}}}} ->
        # A refresh is already running. Poll for completion instead of
        # fetching stale transactions and advancing the cursor prematurely.
        Logger.info("FC refresh already in progress", fc_account_id: fc_account_id)
        {:ok, {:pending, nil}}

      {:error, reason} ->
        Logger.warning("Failed to refresh FC transactions",
          fc_account_id: fc_account_id,
          reason: inspect(reason)
        )

        # Don't fail the sync if refresh fails, try fetching anyway
        {:ok, {:ready, nil}}
    end
  end

  defp current_refresh_state(fc_account_id, api_key, fallback_refresh_id) do
    case StripeClient.get_account(fc_account_id, api_key) do
      {:ok, response} ->
        refresh_id = get_in(response, ["transaction_refresh", "id"]) || fallback_refresh_id
        status = get_in(response, ["transaction_refresh", "status"])
        refresh_state(refresh_id, status)

      {:error, reason} ->
        Logger.warning("Failed to check FC refresh status",
          fc_account_id: fc_account_id,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  defp refresh_state(refresh_id, "pending"), do: {:ok, {:pending, refresh_id}}

  defp refresh_state(refresh_id, "failed") do
    {:ok, {:failed, refresh_id}}
  end

  defp refresh_state(refresh_id, _status), do: {:ok, {:ready, refresh_id}}

  defp record_refresh_failure(account, tenant_id, refresh_id) do
    error = "Stripe transaction refresh failed"
    error = if refresh_id, do: "#{error}: #{refresh_id}", else: error

    record_sync_error(account, tenant_id, error)
  end

  defp record_sync_error(account, tenant_id, error) do
    result =
      case Banking.update_bank_account(account, %{last_refresh_error: error},
             tenant: tenant_id,
             authorize?: false
           ) do
        {:ok, updated} ->
          Logger.warning("FC sync error recorded",
            bank_account_id: account.id,
            tenant_id: tenant_id
          )

          {:ok, updated}

        {:error, reason} ->
          Logger.error("Failed to record FC sync error",
            bank_account_id: account.id,
            tenant_id: tenant_id,
            reason: inspect(reason)
          )

          {:error, reason}
      end

    Phoenix.PubSub.broadcast(
      Backfill.PubSub,
      "tenant:#{tenant_id}:bank_accounts",
      {:bank_account_sync_failed, account.id, error}
    )

    result
  end

  defp get_fc_api_key do
    # FC always uses the platform Stripe API key
    case StripeConfig.api_key() do
      nil ->
        Logger.error("STRIPE_API_KEY not configured")
        {:error, :api_key_not_found}

      api_key ->
        {:ok, api_key}
    end
  end

  defp fetch_fc_transactions(fc_account_id, account, api_key) do
    params =
      case account.last_transaction_refresh_id do
        refresh_id when is_binary(refresh_id) and refresh_id != "" ->
          %{"transaction_refresh[after]" => refresh_id, "limit" => 100}

        _ ->
          start_date =
            account.last_transaction_date ||
              account.import_start_date ||
              Date.add(Date.utc_today(), -90)

          {:ok, start_datetime} = DateTime.new(start_date, ~T[00:00:00], "Etc/UTC")

          %{
            "transacted_at[gte]" => DateTime.to_unix(start_datetime),
            "limit" => 100
          }
      end

    fetch_all_pages(fc_account_id, api_key, params)
  end

  defp fetch_all_pages(fc_account_id, api_key, params, acc \\ []) do
    case StripeClient.list_transactions(fc_account_id, params, api_key) do
      {:ok, %{"data" => data, "has_more" => true}} ->
        last_id = List.last(data)["id"]
        next_params = Map.put(params, "starting_after", last_id)
        fetch_all_pages(fc_account_id, api_key, next_params, acc ++ data)

      {:ok, %{"data" => data}} ->
        {:ok, acc ++ data}

      {:error, {:rate_limited, retry_after}} ->
        Logger.warning("FC rate limited, will retry",
          fc_account_id: fc_account_id,
          retry_after: retry_after
        )

        {:error, {:rate_limited, retry_after}}

      {:error,
       {:api_error, 400,
        %{"error" => %{"code" => "financial_connections_no_successful_transaction_refresh"}}}} ->
        # No successful refresh yet - transactions not available
        # Return :refresh_pending so callers can schedule a delayed retry
        Logger.info("FC account has no successful transaction refresh yet",
          fc_account_id: fc_account_id
        )

        {:ok, :refresh_pending}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ingest_transactions(transactions, account, tenant) do
    opts = [account_type: to_string(account.account_type), currency: account.currency]

    results =
      Enum.map(transactions, fn transaction ->
        payload = TransactionTransformer.to_bank_transaction(transaction, account.id, opts)
        ingest_transaction(payload, tenant.id, transaction["amount"])
      end)

    notify_inbox(results, tenant.id)

    stats = %{
      imported: Enum.count(results, &match?({:ok, _}, &1)),
      skipped: Enum.count(results, &match?({:skip, _}, &1)),
      failed: Enum.count(results, &match?({:error, _}, &1))
    }

    if stats.failed == 0 do
      {:ok, stats}
    else
      {:error, {:ingest_failed, stats}}
    end
  end

  defp notify_inbox(results, tenant_id) do
    # Either notification refreshes the queue. A changed warning also
    # refreshes its detail pane when a reviewer already has it open.
    change =
      cond do
        {:skip, :warning_changed} in results -> :bank_amount_change
        {:skip, :voided} in results -> :bank_transaction
        true -> nil
      end

    if change do
      Phoenix.PubSub.broadcast(Backfill.PubSub, "inbox:#{tenant_id}", {:inbox_updated, change})
    end
  end

  defp ingest_transaction(%{"source_id" => id} = payload, tenant_id, raw_amount)
       when is_binary(id) and id != "" do
    bank_id = payload["bank_account_id"]
    identity = [source_system: payload["source_system"], source_id: id]

    Repo.with_tenant(tenant_id, fn ->
      # Serialize first deliveries as well as retries. Once the row exists, lock
      # it against concurrent posting or categorization until the upsert finishes.
      Repo.advisory_xact_lock(tenant_id, "fc_transaction:#{bank_id}:#{id}")

      with {:ok, rows} <-
             Banking.list_bank_transactions_for_account(bank_id,
               tenant: tenant_id,
               authorize?: false,
               query: [filter: identity, lock: :for_update]
             ),
           {:ok, prepared} <- prepare_transaction(rows, payload, tenant_id, raw_amount) do
        Banking.ingest_bank_transaction(
          %{"tenant_id" => tenant_id, "bank_account_id" => bank_id, "canonical" => prepared},
          tenant: tenant_id,
          authorize?: false
        )
      end
    end)
    |> case do
      {:error, _reason} = error ->
        # A failed nested write can return the entire bank transaction changeset.
        Logger.warning("Failed to ingest FC transaction", source_id: id, bank_account_id: bank_id)
        error

      result ->
        result
    end
  end

  defp ingest_transaction(_payload, _tenant_id, _raw_amount),
    do: {:error, :missing_transaction_id}

  defp prepare_transaction([], payload, tenant_id, _raw_amount),
    do: RelinkDuplicates.flag(payload, tenant_id)

  defp prepare_transaction([%{status: :excluded}], %{"status" => "excluded"}, _, _),
    do: {:skip, :already_excluded}

  defp prepare_transaction([existing], payload, tenant_id, raw_amount) do
    cond do
      existing.status in [:posted, :reconciled] or posting_history?(existing) ->
        review_protected(existing, payload, raw_amount)

      existing.status == :pending and payload["status"] == "excluded" ->
        # The shared upsert preserves local status. Apply a provider void
        # explicitly, without replacing the original charge or its category.
        with {:ok, _} <-
               Banking.exclude_bank_transaction(existing, %{reason: "Voided by Stripe"},
                 tenant: tenant_id,
                 authorize?: false
               ) do
          {:skip, :voided}
        end

      true ->
        prepare_update(existing, payload, tenant_id)
    end
  end

  defp posting_history?(transaction) do
    markers = ~w(bank_mutation_attempt_id bank_unpost_attempt_id bank_successor_attempt_id)
    Enum.any?(markers, &Map.has_key?(transaction.metadata || %{}, &1))
  end

  # Even a metadata-only write invalidates the saved state used for unposting,
  # reconciliation or reposting after an authenticated unpost.
  defp review_protected(%{status: :excluded}, _, _), do: {:skip, :already_excluded}

  defp review_protected(transaction, payload, raw_amount) do
    case TransactionWarning.sync(transaction, payload, raw_amount) do
      :unchanged -> {:skip, :already_posted}
      {:ok, _task} -> {:skip, :warning_changed}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp prepare_update(existing, payload, tenant_id) do
    payload =
      payload
      |> Map.update!("metadata", &Map.merge(existing.metadata || %{}, &1))
      |> preserve_categorization(existing)

    if existing.status == :pending,
      do: RelinkDuplicates.flag(payload, tenant_id, existing.inserted_at),
      else: {:ok, payload}
  end

  defp preserve_categorization(payload, existing) do
    # An API user can also edit just the type or label, before choosing an
    # account. Compare with the last feed values to recognize those edits.
    previous = existing.metadata || %{}

    assigned =
      existing.expense_account_id || existing.revenue_account_id || existing.transfer_account_id

    edited? =
      existing.category != previous["fc_category"] or
        existing.transaction_type !=
          Map.get(previous, "fc_transaction_type", existing.transaction_type)

    if assigned || edited? do
      Map.merge(payload, %{
        "transaction_type" => existing.transaction_type,
        "category" => existing.category
      })
    else
      payload
    end
  end

  defp broadcast_sync_complete(tenant_id, bank_account_id) do
    Phoenix.PubSub.broadcast(
      Backfill.PubSub,
      "tenant:#{tenant_id}:bank_accounts",
      {:bank_account_updated, bank_account_id}
    )
  end

  defp update_last_import(account, transactions, tenant_id, current_refresh_id) do
    last_txn_date =
      transactions
      |> Enum.map(& &1["transacted_at"])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&(DateTime.from_unix!(&1) |> DateTime.to_date()))
      |> Enum.max(Date, fn -> nil end)

    params = %{
      last_transaction_date: last_txn_date,
      last_transaction_refresh_id: current_refresh_id
    }

    Banking.record_bank_import(account, params, tenant: tenant_id, authorize?: false)
  end

  defp sync_trigger_source(args, default) do
    case Map.get(args, "trigger_source", default) do
      source when source in ["webhook", "cron", "manual"] -> source
      _ -> default
    end
  end

  defp refresh_poll_attempt(args) do
    case Map.get(args, "refresh_poll_attempt", 0) do
      attempt when is_integer(attempt) -> attempt
      _ -> 0
    end
  end

  defp schedule_follow_up_sync(account, tenant_id, trigger_source, refresh_id, poll_attempt) do
    args =
      %{
        bank_account_id: account.id,
        tenant_id: tenant_id,
        skip_refresh: true,
        trigger_source: trigger_source,
        refresh_poll_attempt: poll_attempt
      }
      |> maybe_put_transaction_refresh_id(refresh_id)

    case __MODULE__.new_account_sync(args,
           schedule_in: @refresh_poll_delay_seconds,
           meta: %{tenant_id: tenant_id}
         )
         |> Oban.insert() do
      {:ok, _} ->
        {:ok, :scheduled_retry}

      {:error, reason} ->
        Logger.error("Failed to schedule follow-up FC sync",
          bank_account_id: account.id,
          tenant_id: tenant_id,
          reason: inspect(reason)
        )

        record_sync_error(
          account,
          tenant_id,
          "Bank sync could not schedule a follow-up. Please try syncing again."
        )

        {:error, :follow_up_schedule_failed}
    end
  end

  defp maybe_put_transaction_refresh_id(args, refresh_id)
       when is_binary(refresh_id) and refresh_id != "" do
    Map.put(args, :transaction_refresh_id, refresh_id)
  end

  defp maybe_put_transaction_refresh_id(args, _refresh_id), do: args

  defp emit_sync_completed(account, tenant, trigger_source, stats) do
    Logger.info("FC sync completed",
      bank_account_id: account.id,
      tenant_id: tenant.id,
      trigger_source: trigger_source,
      imported: stats.imported,
      skipped: stats.skipped,
      failed: stats.failed
    )

    :telemetry.execute(
      [:backfill, :fc_sync, :completed],
      %{imported: stats.imported, skipped: stats.skipped, failed: stats.failed},
      %{
        bank_account_id: account.id,
        tenant_id: tenant.id,
        trigger_source: trigger_source
      }
    )
  end
end

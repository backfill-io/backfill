# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

# credo:disable-for-this-file Credo.Check.Refactor.Nesting

defmodule BackfillWeb.Api.BankTransactions.Controller do
  @moduledoc """
  API controller for bank transaction management.

  Provides listing, viewing, and categorization of bank transactions.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"] when action in [:categorize, :reconcile, :unreconcile]
  )

  plug(BackfillWeb.Plugs.BookkeepingScope, :bank_expenses when action == :batch)
  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Finance.BankTransactionSuccessorService
  alias Backfill.Matching.{BillMatcher, InvoiceMatcher}
  alias Backfill.Resources.Finance.BankTransaction
  alias BackfillWeb.Api.BankTransactions.{Batch, Params, Projection, Query}
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.ResponseHelpers

  action_fallback(BackfillWeb.Api.FallbackController)

  @doc """
  GET /v1/bank/transactions

  Returns bank transactions with optional filtering.

  Query params:
    - bank_account_id: Filter by bank account
    - status: Filter by status (pending, posted, reconciled, excluded)
    - start_date: Filter by posted_at >= start_date
    - end_date: Filter by posted_at <= end_date
    - limit: Max records (default: 50, max: 200)
    - page: Page number (default: 1)
  """
  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, parsed} <- Params.parse_index(params) do
      pagination_params = %{limit: parsed.limit, page: parsed.page, offset: parsed.offset}
      query = Query.list(params, parsed)

      {transactions, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      conn
      |> put_status(:ok)
      |> json(%{
        "object" => "list",
        "data" => Enum.map(transactions, &Projection.transaction/1),
        "pagination" => pagination
      })
    end
  end

  @doc """
  GET /v1/bank/transactions/pending

  Returns pending bank transactions that need categorization.

  Query params:
    - bank_account_id: Filter by bank account
    - limit: Max records (default: 50, max: 200)
    - page: Page number (default: 1)
  """
  def pending(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, parsed} <- Params.parse_pending(params) do
      pagination_params = %{limit: parsed.limit, page: parsed.page, offset: parsed.offset}
      query = Query.pending(params, parsed)

      {transactions, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      conn
      |> put_status(:ok)
      |> json(%{
        "object" => "list",
        "data" => Enum.map(transactions, &Projection.transaction/1),
        "total_pending" => pagination.total_count,
        "pagination" => pagination
      })
    end
  end

  @doc """
  GET /v1/bank/transactions/:id

  Returns a single bank transaction.
  """
  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case BankTransaction
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Bank transaction not found"}}

      {:ok, transaction} ->
        conn
        |> put_status(:ok)
        |> json(Projection.transaction(transaction))

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bank transaction"}}
    end
  end

  @doc """
  POST /v1/bank/transactions/:id/categorize

  Categorizes a bank transaction.

  Body params:
    - transaction_type: Type (deposit, expense, transfer_in, transfer_out, etc.)
    - expense_account_id: Account UUID for expense categorization
    - revenue_account_id: Account UUID for revenue categorization
    - transfer_account_id: Account UUID for transfer categorization
    - customer_id: Customer UUID (optional)
    - vendor_id: Vendor UUID (optional)
  """
  def categorize(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case BankTransaction
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Bank transaction not found"}}

      {:ok, transaction} ->
        with {:ok, update_attrs} <- Params.categorization_attrs(params) do
          result =
            if transaction.status in [:posted, :reconciled] do
              with {:ok, opts} <- successor_opts(conn, :amend) do
                BankTransactionSuccessorService.amend(
                  transaction,
                  update_attrs,
                  conn.assigns.current_tenant,
                  Keyword.put(opts, :actor, actor)
                )
              end
            else
              Ash.update(transaction, update_attrs,
                action: :categorize,
                actor: actor,
                tenant: tenant_id
              )
            end

          case result do
            {:ok, updated} ->
              conn
              |> put_status(:ok)
              |> json(Projection.transaction(updated))

            {:error, error} ->
              {:error, {:invalid_payload, H.format_ash_error(error)}}
          end
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bank transaction"}}
    end
  end

  @doc """
  POST /v1/bank/transactions/:id/reconcile

  Marks a posted bank transaction as reconciled.
  """
  def reconcile(conn, %{"id" => id}) do
    lifecycle_action(conn, id, :reconcile)
  end

  @doc """
  POST /v1/bank/transactions/:id/unreconcile

  Returns a reconciled bank transaction to posted state.
  """
  def unreconcile(conn, %{"id" => id}) do
    lifecycle_action(conn, id, :unreconcile)
  end

  @doc """
  GET /v1/bank/transactions/:id/matches

  Returns suggested document matches for a bank transaction.
  """
  def matches(conn, %{"id" => id}) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor
    query = filter(BankTransaction, id == ^id)

    with {:ok, %BankTransaction{} = transaction} <-
           Ash.read_one(query, actor: actor, tenant: tenant.id, authorize?: true),
         {:ok, invoices} <- InvoiceMatcher.suggest_matches(transaction, tenant, actor: actor),
         {:ok, bills} <- BillMatcher.suggest_matches(transaction, tenant, actor: actor) do
      matches = invoices ++ bills
      count = length(matches)

      json(conn, %{
        "object" => "list",
        "data" => Enum.map(matches, &Projection.match/1),
        "pagination" => %{page: 1, limit: count, total_count: count, has_more: false}
      })
    else
      {:ok, nil} ->
        {:error, {:not_found, "Bank transaction not found"}}

      {:error, %Ash.Error.Forbidden{}} ->
        conn
        |> put_status(:forbidden)
        |> json(
          ResponseHelpers.with_request_id(conn, %{
            status: "error",
            code: "forbidden",
            message: "You do not have permission to view match suggestions."
          })
        )

      {:error, _reason} ->
        {:error, {:server_error, "Failed to fetch match suggestions"}}
    end
  end

  @doc """
  POST /v1/bank/transactions/batch

  Batch categorizes multiple bank transactions.

  Body params:
    - transactions: Array of objects with:
      - id: Transaction UUID (required)
      - transaction_type: Type (optional)
      - expense_account_id: Account UUID (optional)
      - revenue_account_id: Account UUID (optional)
      - transfer_account_id: Account UUID (optional)
      - action: "categorize" or "exclude" (default: "categorize")
      - exclude_reason: Reason for exclusion (if action is "exclude")
  """
  def batch(conn, %{"transactions" => transactions}) when is_list(transactions) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    results = Batch.process(transactions, tenant_id, actor)

    successes = Enum.filter(results, &match?({:ok, _}, &1))
    failures = Enum.filter(results, &match?({:error, _}, &1))

    conn
    |> put_status(:ok)
    |> json(%{
      "object" => "batch_result",
      "data" => %{
        "processed" => length(results),
        "succeeded" => length(successes),
        "failed" => length(failures),
        "results" =>
          Enum.map(results, fn
            {:ok, txn} -> %{id: txn.id, status: "success"}
            {:error, {id, reason}} -> %{id: id, status: "error", reason: reason}
          end)
      }
    })
  end

  def batch(_conn, _params) do
    {:error, {:invalid_payload, %{transactions: "must be an array"}}}
  end

  # Private helpers

  defp lifecycle_action(conn, id, action) when action in [:reconcile, :unreconcile] do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case BankTransaction
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Bank transaction not found"}}

      {:ok, transaction} ->
        result =
          with {:ok, opts} <- successor_opts(conn, action) do
            apply(BankTransactionSuccessorService, action, [
              transaction,
              conn.assigns.current_tenant,
              Keyword.put(opts, :actor, actor)
            ])
          end

        case result do
          {:ok, updated} ->
            conn
            |> put_status(:ok)
            |> json(Projection.transaction(updated))

          {:error, error} ->
            Params.lifecycle_error(error)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bank transaction"}}
    end
  end

  defp successor_opts(conn, action) do
    request_id = conn |> get_resp_header("x-request-id") |> List.first()

    if is_binary(request_id) do
      case H.command_idempotency_key(request_id, get_req_header(conn, "idempotency-key")) do
        {:ok, key} ->
          {:ok,
           [
             surface: :api,
             idempotency_scope: "bank-transaction:api:#{action}",
             idempotency_key: key,
             correlation_id: request_id,
             executor_id: "BackfillWeb.Api.BankTransactions.Controller"
           ]}

        {:error, reason} ->
          {:error, {:invalid_payload, %{idempotency_key: reason}}}
      end
    else
      {:error, {:server_error, "Authenticated API request identity is required"}}
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Accounts.Controller do
  @moduledoc """
  API controller for chart of accounts and account activity.

  Provides account listing with balances and detailed transaction history.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"] when action in [:create, :bulk_create, :update]
  )

  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Contracts.Surface.Account, as: Contract
  alias Backfill.Ledger.AccountIngest
  alias Backfill.Ledger.ListFilters
  alias Backfill.Resources.Finance.Account
  alias BackfillWeb.Api.Accounts.Data
  alias BackfillWeb.Api.ControllerHelpers, as: H

  action_fallback(BackfillWeb.Api.FallbackController)

  @sort_fields %{
    "code" => :code,
    "name" => :name,
    "type" => :type
  }

  @doc """
  GET /v1/accounts

  Returns all accounts with current balances.

  Query params:
    - as_of_date: Balance as of date (default: today)
    - type: Filter by account type (asset, liability, equity, revenue, expense)
    - active: Filter by active status (default: true)
  """
  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = H.pagination_params(params)

    with {:ok, as_of_date} <- Data.parse_date(params["as_of_date"]),
         {:ok, type_filter} <- ListFilters.validate_account_type(params["type"]),
         {:ok, active_filter} <- Data.parse_boolean(params["active"], true),
         {:ok, sort} <- H.sort_param(params, @sort_fields, code: :asc) do
      query = Data.account_query(type_filter, active_filter, sort, pagination_params)

      {accounts, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      conn
      |> put_status(:ok)
      |> json(%{
        "object" => "list",
        "data" => Data.serialize_accounts(accounts, tenant_id, as_of_date),
        "pagination" => pagination,
        "as_of_date" => Date.to_iso8601(as_of_date)
      })
    else
      {:error, message} when is_binary(message) ->
        {:error, {:invalid_payload, %{"type" => message}}}

      {:error, {:invalid_payload, _errors}} = error ->
        error
    end
  end

  @doc """
  GET /v1/accounts/:id

  Returns a single account by UUID.
  """
  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, account_id} <- Ecto.UUID.cast(id),
         {:ok, account} <-
           Account
           |> filter(id == ^account_id)
           |> Ash.read_one(actor: actor, tenant: tenant_id) do
      case account do
        nil ->
          {:error, {:not_found, "Account not found: #{id}"}}

        account ->
          conn
          |> put_status(:ok)
          |> json(Data.serialize_show(account, tenant_id))
      end
    else
      :error ->
        {:error, {:not_found, "Account not found: #{id}"}}

      {:error, _} ->
        {:error, {:not_found, "Account not found: #{id}"}}
    end
  end

  @doc """
  POST /v1/accounts

  Creates a new account via the canonical ingest pipeline.
  """
  def create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case AccountIngest.create(params, tenant_id, actor, "api") do
      {:ok, record} ->
        conn
        |> put_status(:created)
        |> json(H.serialize_record(record, Contract))

      {:error, {:invalid_payload, errors}} ->
        {:error, {:invalid_payload, errors}}

      {:error, error} ->
        {:error, {:invalid_payload, H.format_ash_error(error)}}
    end
  end

  @doc """
  PUT /v1/accounts/:id

  Updates an account by UUID.
  """
  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, account_id} <- Ecto.UUID.cast(id),
         {:ok, %Account{} = account} <-
           Account
           |> filter(id == ^account_id)
           |> Ash.read_one(actor: actor, tenant: tenant_id),
         {:ok, updated} <- AccountIngest.update(account, params, tenant_id, actor) do
      conn
      |> put_status(:ok)
      |> json(Data.serialize_show(updated, tenant_id))
    else
      :error ->
        {:error, {:not_found, "Account not found: #{id}"}}

      {:ok, nil} ->
        {:error, {:not_found, "Account not found: #{id}"}}

      {:error, {:invalid_payload, errors}} ->
        {:error, {:invalid_payload, errors}}

      {:error, error} ->
        {:error, {:invalid_payload, H.format_ash_error(error)}}
    end
  end

  @doc """
  POST /v1/accounts/bulk

  Creates or upserts multiple accounts via the canonical ingest pipeline.
  """
  def bulk_create(conn, %{"accounts" => accounts}) when is_list(accounts) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    results = AccountIngest.bulk_create(accounts, tenant_id, actor, "api")

    conn
    |> put_status(:ok)
    |> json(%{
      "object" => "bulk_result",
      "data" => %{
        "processed" => length(results),
        "succeeded" => Enum.count(results, &match?({:ok, _index, _record}, &1)),
        "failed" => Enum.count(results, &match?({:error, _index, _reason}, &1)),
        "results" =>
          Enum.map(results, fn
            {:ok, index, record} ->
              %{
                "index" => index,
                "status" => "success",
                "account" => H.serialize_record(record, Contract)
              }

            {:error, index, reason} ->
              %{"index" => index, "status" => "error", "reason" => reason}
          end)
      }
    })
  end

  def bulk_create(_conn, _params) do
    {:error, {:invalid_payload, %{accounts: "must be an array"}}}
  end
end

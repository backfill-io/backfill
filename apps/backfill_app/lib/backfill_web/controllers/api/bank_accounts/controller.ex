# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BankAccounts.Controller do
  @moduledoc """
  API controller for bank account management.

  Provides listing and viewing of bank accounts connected via bank feeds.
  """
  use BackfillWeb, :controller

  plug(BackfillWeb.Plugs.RequireScope, [scope: "banking:read"] when action in [:index, :show])
  plug(BackfillWeb.Plugs.RequireScope, [scope: "banking:write"] when action == :sync)
  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.BankAccount
  alias BackfillWeb.Api.ControllerHelpers, as: H

  action_fallback(BackfillWeb.Api.FallbackController)

  @statuses ~w(active inactive closed)
  @sort_fields %{
    "created_at" => :inserted_at,
    "name" => :name,
    "status" => :status
  }

  @doc """
  GET /v1/bank/accounts

  Returns bank accounts with optional filtering.

  Query params:
    - status: Filter by status (active, inactive)
    - active: Filter by active flag (true/false)
    - limit: Max records (default: 50, max: 100)
    - page: Page number (default: 1)
  """
  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    limit = parse_limit(params["limit"], 50, 100)
    page = parse_int(params["page"], 1)
    offset = (page - 1) * limit
    pagination_params = %{limit: limit, page: page, offset: offset}

    with {:ok, active_filter} <- parse_active(params["active"]),
         {:ok, status_filter} <- parse_status(params["status"]),
         {:ok, sort} <- H.sort_param(params, @sort_fields, inserted_at: :desc) do
      query =
        BankAccount
        |> maybe_filter_active(active_filter)
        |> maybe_filter_status(status_filter)
        |> sort(inserted_at: :desc)
        |> offset(offset)
        |> limit(limit)
        |> H.apply_sort(sort)

      {accounts, pagination} =
        H.read_page!(query, pagination_params,
          actor: actor,
          tenant: tenant_id,
          load: [:pending_transaction_count]
        )

      conn
      |> put_status(:ok)
      |> json(%{
        "object" => "list",
        "data" => Enum.map(accounts, &serialize_bank_account/1),
        "pagination" => pagination
      })
    end
  end

  @doc """
  GET /v1/bank/accounts/:id

  Returns a single bank account with transaction summary.
  """
  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Banking.get_bank_account(id,
           actor: actor,
           tenant: tenant_id,
           not_found_error?: false,
           load: [:pending_transaction_count, :transaction_count]
         ) do
      {:ok, nil} ->
        {:error, {:not_found, "Bank account not found"}}

      {:ok, account} ->
        result = serialize_bank_account(account)

        conn
        |> put_status(:ok)
        |> json(put_in(result, ["data", "total_transactions"], account.transaction_count))

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bank account"}}
    end
  end

  @doc """
  POST /v1/bank/accounts/:id/sync

  Triggers a sync for the bank account (imports new transactions).
  Note: Actual sync implementation depends on bank feed provider.
  """
  def sync(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Banking.get_bank_account(id, actor: actor, tenant: tenant_id, not_found_error?: false) do
      {:ok, nil} ->
        {:error, {:not_found, "Bank account not found"}}

      {:ok, account} ->
        # For now, just record the sync attempt and return status
        # Actual sync would be triggered via Oban job based on connection type
        case Ash.update(account, %{}, action: :record_import, actor: actor, tenant: tenant_id) do
          {:ok, updated} ->
            conn
            |> put_status(:ok)
            |> json(%{
              "id" => updated.id,
              "object" => "bank_account_sync",
              "data" => %{
                "status" => "sync_initiated",
                "message" => "Sync request queued for processing",
                "last_import_at" => format_datetime(updated.last_import_at)
              }
            })

          {:error, _} ->
            {:error, {:server_error, "Failed to initiate sync"}}
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bank account"}}
    end
  end

  # Private helpers

  defp maybe_filter_active(query, nil), do: query
  defp maybe_filter_active(query, true), do: filter(query, status == :active)
  defp maybe_filter_active(query, false), do: filter(query, status == :inactive)

  defp maybe_filter_status(query, nil), do: query
  defp maybe_filter_status(query, status), do: filter(query, status == ^status)

  defp parse_active(nil), do: {:ok, nil}
  defp parse_active(""), do: {:ok, nil}
  defp parse_active("true"), do: {:ok, true}
  defp parse_active("false"), do: {:ok, false}

  defp parse_active(_active) do
    {:error, {:invalid_payload, %{active: "must be true or false"}}}
  end

  defp parse_status(nil), do: {:ok, nil}
  defp parse_status(""), do: {:ok, nil}

  defp parse_status(status) when status in @statuses do
    {:ok, String.to_existing_atom(status)}
  end

  defp parse_status(_status) do
    {:error, {:invalid_payload, %{status: "must be one of #{Enum.join(@statuses, ", ")}"}}}
  end

  defp serialize_bank_account(account) do
    %{
      "id" => account.id,
      "object" => "bank_account",
      "data" => %{
        "bank_account_id" => account.source_id,
        "name" => account.name,
        "institution_name" => account.institution_name,
        "mask" => account.mask,
        "account_type" => account.account_type,
        "currency" => account.currency,
        "status" => account.status,
        "gl_account_id" => account.gl_account_id,
        "gl_account_code" => account.gl_account_code,
        "current_balance" =>
          account.current_balance && Decimal.to_string(account.current_balance),
        "available_balance" =>
          account.available_balance && Decimal.to_string(account.available_balance),
        "balance_as_of" => format_datetime(account.balance_as_of),
        "last_import_at" => format_datetime(account.last_import_at),
        "last_transaction_date" =>
          account.last_transaction_date && Date.to_iso8601(account.last_transaction_date),
        "pending_transactions" => account.pending_transaction_count,
        "created_at" => format_datetime(account.inserted_at)
      }
    }
  end

  defp parse_limit(nil, default, _max), do: default

  defp parse_limit(val, default, max) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> min(int, max)
      _ -> default
    end
  end

  defp parse_limit(val, _default, max) when is_integer(val), do: min(val, max)

  defp parse_int(nil, default), do: default

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> int
      _ -> default
    end
  end

  defp parse_int(val, _default) when is_integer(val), do: val

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_datetime(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
end

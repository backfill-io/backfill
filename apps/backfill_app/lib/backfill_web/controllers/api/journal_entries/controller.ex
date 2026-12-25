# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.JournalEntries.Controller do
  @moduledoc """
  API controller for journal entry management.

  Provides CRUD operations for journal entries with support for
  draft/post workflow.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scopes: ["ledger:write", "finance:write"]]
    when action in [:update, :delete, :confirm, :update_memo]
  )

  plug(BackfillWeb.Plugs.BookkeepingScope, :journal_create when action == :create)
  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Inbound.Finance.JournalEntryWorkflow
  alias Backfill.Ledger.ListFilters
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Resources.Finance.JournalEntry
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.JournalEntries.Serializer

  action_fallback(BackfillWeb.Api.FallbackController)

  @sort_fields %{
    "created_at" => :inserted_at,
    "entry_date" => :entry_date,
    "status" => :status,
    "updated_at" => :updated_at
  }

  @doc """
  GET /v1/journal_entries

  Returns journal entries with optional filtering.

  Query params:
    - status: Filter by status (draft, posted, reversed, etc.)
    - start_date: Filter by entry_date >= start_date
    - end_date: Filter by entry_date <= end_date
    - limit: Max records (default: 50, max: 200)
    - page: Page number (default: 1)
  """
  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    limit = parse_limit(params["limit"], 50, 200)
    page = parse_int(params["page"], 1)
    offset = (page - 1) * limit
    pagination_params = %{limit: limit, page: page, offset: offset}
    actor = conn.assigns.actor

    with {:ok, query} <- ListFilters.journal_entry_status(JournalEntry, params["status"]),
         {:ok, query} <- filter_date_range(query, params["start_date"], params["end_date"]),
         {:ok, sort} <- H.sort_param(params, @sort_fields, inserted_at: :desc) do
      query =
        query
        |> sort(inserted_at: :desc)
        |> offset(offset)
        |> limit(limit)
        |> H.apply_sort(sort)

      {entries, pagination} =
        H.read_page!(query, pagination_params,
          actor: actor,
          tenant: tenant_id,
          load: [lines: :account]
        )

      conn
      |> put_status(:ok)
      |> json(%{
        "object" => "list",
        "data" => Enum.map(entries, &Serializer.serialize/1),
        "pagination" => pagination
      })
    else
      {:error, message} when is_binary(message) ->
        {:error, {:invalid_payload, %{"status" => message}}}

      {:error, {:invalid_payload, _errors}} = error ->
        error
    end
  end

  @doc """
  GET /v1/journal_entries/:id

  Returns a single journal entry with lines.
  """
  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case JournalEntry
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id, load: [lines: :account]) do
      {:ok, nil} ->
        {:error, {:not_found, "Journal entry not found"}}

      {:ok, entry} ->
        conn
        |> put_status(:ok)
        |> json(Serializer.serialize(entry))

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch journal entry"}}
    end
  end

  @doc """
  POST /v1/journal_entries

  Creates a new journal entry (defaults to draft status).

  Body params:
    - entry_date: Date in ISO format (required)
    - memo: Description (optional)
    - lines: Array of line objects (required)
      - account_id: Account UUID (required)
      - account_code: Account code snapshot (optional)
      - debit_amount: Decimal amount (optional)
      - credit_amount: Decimal amount (optional)
      - memo: Line memo (optional)
    - status: "draft" or "posted" (default: "draft")
  """
  # Creation may append a second authenticated post command when requested.
  def create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    {period_unlock_password, params} = Map.pop(params, "period_unlock_password")

    with {:ok, command_key} <- idempotency_key(conn) do
      workflow_opts =
        [
          actor: actor,
          tenant: tenant_id,
          actor_provenance: actor_provenance(:create, command_key),
          context:
            PeriodLock.context_for_password(period_unlock_password,
              reason: "API journal entry create",
              context: %{"source" => "api"}
            )
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      case params["status"] || "draft" do
        status when status in ["draft", "posted"] ->
          create_payload = Map.put(params, "status", "draft")

          # Creating-and-posting is two explicit roots recovered from one REST request.
          # credo:disable-for-lines:20 Credo.Check.Refactor.Nesting
          with {:ok, entry} <-
                 JournalEntryWorkflow.create(tenant_id, create_payload, workflow_opts),
               {:ok, entry} <-
                 if(status == "posted",
                   do:
                     JournalEntryWorkflow.post(
                       entry,
                       Keyword.put(
                         workflow_opts,
                         :actor_provenance,
                         actor_provenance(:post, command_key <> ":post", entry.id)
                       )
                     ),
                   else: {:ok, entry}
                 ) do
            entry = Ash.load!(entry, [lines: :account], actor: actor, tenant: tenant_id)

            conn
            |> put_status(:created)
            |> json(Serializer.serialize(entry))
          end

        _ ->
          {:error, {:invalid_payload, %{status: "must be draft or posted"}}}
      end
    end
  end

  @doc """
  PUT /v1/journal_entries/:id

  Updates a draft journal entry.
  """
  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    {period_unlock_password, params} = Map.pop(params, "period_unlock_password")

    with {:ok, command_key} <- idempotency_key(conn) do
      workflow_opts =
        [
          actor: actor,
          tenant: tenant_id,
          actor_provenance: actor_provenance(:update_draft, command_key, id),
          context:
            PeriodLock.context_for_password(period_unlock_password,
              reason: "API journal entry update",
              context: %{"source" => "api"}
            )
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      case JournalEntry
           |> filter(id == ^id and status == :draft and lineage_kind == :manual_workflow)
           |> Ash.read_one(actor: actor, tenant: tenant_id) do
        {:ok, nil} ->
          {:error, {:not_found, "Draft journal entry not found"}}

        {:ok, entry} ->
          # credo:disable-for-next-line Credo.Check.Refactor.Nesting
          with {:ok, updated} <-
                 JournalEntryWorkflow.update_draft(entry, params, workflow_opts) do
            updated = Ash.load!(updated, [lines: :account], actor: actor, tenant: tenant_id)

            conn
            |> put_status(:ok)
            |> json(Serializer.serialize(updated))
          end

        {:error, _} ->
          {:error, {:server_error, "Failed to fetch journal entry"}}
      end
    end
  end

  @doc """
  POST /v1/journal_entries/:id/confirm

  Posts a draft journal entry (changes status from draft to posted).
  """
  def confirm(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, command_key} <- idempotency_key(conn) do
      workflow_opts =
        [
          actor: actor,
          tenant: tenant_id,
          actor_provenance: actor_provenance(:post, command_key, id),
          context:
            PeriodLock.context_for_password(params["period_unlock_password"],
              reason: "API journal entry post",
              context: %{"source" => "api"}
            )
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      case JournalEntry
           |> filter(id == ^id and status == :draft and lineage_kind == :manual_workflow)
           |> Ash.read_one(actor: actor, tenant: tenant_id) do
        {:ok, nil} ->
          {:error, {:not_found, "Draft journal entry not found"}}

        {:ok, entry} ->
          # credo:disable-for-next-line Credo.Check.Refactor.Nesting
          case JournalEntryWorkflow.post(entry, workflow_opts) do
            {:ok, posted} ->
              posted = Ash.load!(posted, [:lines], actor: actor, tenant: tenant_id)

              conn
              |> put_status(:ok)
              |> json(Serializer.serialize(posted))

            {:error, error} ->
              {:error, error}
          end

        {:error, _} ->
          {:error, {:server_error, "Failed to fetch journal entry"}}
      end
    end
  end

  @doc """
  PATCH /v1/journal_entries/:id/memo

  Updates the memo on any journal entry (regardless of status).
  """
  def update_memo(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, command_key} <- idempotency_key(conn) do
      case JournalEntry
           |> filter(id == ^id and lineage_kind == :manual_workflow)
           |> Ash.read_one(actor: actor, tenant: tenant_id, load: [lines: :account]) do
        {:ok, nil} ->
          {:error, {:not_found, "Journal entry not found"}}

        {:ok, entry} ->
          # credo:disable-for-next-line Credo.Check.Refactor.Nesting
          case JournalEntryWorkflow.update_memo(entry, params["memo"],
                 actor: actor,
                 tenant: tenant_id,
                 actor_provenance: actor_provenance(:update_memo, command_key, id)
               ) do
            {:ok, updated} ->
              updated = Ash.load!(updated, [lines: :account], actor: actor, tenant: tenant_id)

              conn
              |> put_status(:ok)
              |> json(Serializer.serialize(updated))

            {:error, error} ->
              {:error, {:server_error, "Failed to update memo: #{inspect(error)}"}}
          end

        {:error, _} ->
          {:error, {:server_error, "Failed to fetch journal entry"}}
      end
    end
  end

  @doc """
  DELETE /v1/journal_entries/:id

  Deletes a draft journal entry.
  """
  def delete(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, command_key} <- idempotency_key(conn) do
      case JournalEntry
           |> filter(id == ^id and status == :draft and lineage_kind == :manual_workflow)
           |> Ash.read_one(actor: actor, tenant: tenant_id) do
        {:ok, nil} ->
          {:error, {:not_found, "Draft journal entry not found"}}

        {:ok, entry} ->
          # credo:disable-for-next-line Credo.Check.Refactor.Nesting
          case JournalEntryWorkflow.delete_draft(entry,
                 actor: actor,
                 tenant: tenant_id,
                 actor_provenance: actor_provenance(:delete_draft, command_key, id)
               ) do
            :ok ->
              conn
              |> put_status(:ok)
              |> json(%{"id" => id, "object" => "journal_entry", "deleted" => true})

            {:error, _} ->
              {:error, {:server_error, "Failed to delete journal entry"}}
          end

        {:error, _} ->
          {:error, {:server_error, "Failed to fetch journal entry"}}
      end
    end
  end

  # Private helpers

  defp idempotency_key(conn) do
    case get_req_header(conn, "idempotency-key") do
      [key] when byte_size(key) in 1..255 ->
        {:ok, key}

      _missing ->
        {:error, {:invalid_payload, %{idempotency_key: "Idempotency-Key header is required"}}}
    end
  end

  defp actor_provenance(action, command_key, target_document_id \\ nil) do
    [
      surface: :api,
      action: action,
      idempotency_key: command_key,
      target_document_id: target_document_id
    ]
  end

  defp filter_date_range(query, nil, nil), do: {:ok, query}

  defp filter_date_range(query, start_date, nil) do
    case Date.from_iso8601(start_date) do
      {:ok, date} -> {:ok, filter(query, entry_date >= ^date)}
      _ -> {:error, {:invalid_payload, %{start_date: "invalid date format, expected YYYY-MM-DD"}}}
    end
  end

  defp filter_date_range(query, nil, end_date) do
    case Date.from_iso8601(end_date) do
      {:ok, date} -> {:ok, filter(query, entry_date <= ^date)}
      _ -> {:error, {:invalid_payload, %{end_date: "invalid date format, expected YYYY-MM-DD"}}}
    end
  end

  defp filter_date_range(query, start_date, end_date) do
    with {:ok, query} <- filter_date_range(query, start_date, nil) do
      filter_date_range(query, nil, end_date)
    end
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
end

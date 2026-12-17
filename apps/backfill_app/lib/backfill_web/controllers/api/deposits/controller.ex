# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Deposits.Controller do
  @moduledoc """
  API controller for deposit management.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"] when action in [:create, :update, :delete]
  )

  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Domains.Banking
  alias Backfill.Inbound.Finance.DepositWorkflow
  alias Backfill.Resources.Finance.Deposit
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.Deposits.Params, as: Params
  alias BackfillWeb.Api.Deposits.Payloads, as: DepositsControllerPayloads
  alias BackfillWeb.Api.Deposits.Projection, as: DepositsControllerProjection
  alias BackfillWeb.Api.Deposits.Query, as: DepositsControllerQuery

  action_fallback(BackfillWeb.Api.FallbackController)
  @object_name "deposit"
  @sort_fields %{
    "created_at" => :inserted_at,
    "deposit_date" => :deposit_date,
    "status" => :status,
    "updated_at" => :updated_at
  }

  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <-
           H.sort_param(params, @sort_fields, deposit_date: :desc, inserted_at: :desc) do
      query =
        params
        |> DepositsControllerQuery.build_index_query(%{limit: limit, offset: offset})
        |> H.apply_sort(sort)

      {records, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      payloads = DepositsControllerPayloads.fetch_latest_payloads(records, tenant_id, actor)

      conn
      |> put_status(:ok)
      |> json(
        H.serialize_projected_list(
          records,
          @object_name,
          fn record ->
            DepositsControllerProjection.project_deposit(
              record,
              Map.get(payloads, record.id, %{})
            )
          end,
          pagination
        )
      )
    end
  end

  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Deposit
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Deposit not found"}}

      {:ok, record} ->
        payload = DepositsControllerPayloads.fetch_latest_payload(record.id, tenant_id, actor)

        projection =
          DepositsControllerProjection.project_deposit(record, payload)

        conn
        |> put_status(:ok)
        |> json(H.serialize_projected_record(record, @object_name, projection))

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch deposit"}}
    end
  end

  def create(conn, params) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor
    payload = Params.normalize_create_payload(params, "api")

    result =
      with {:ok, provenance} <- actor_provenance(conn, :create) do
        DepositWorkflow.process(tenant, payload,
          actor: actor,
          actor_provenance: provenance,
          quarantine?: false
        )
      end

    case result do
      {:ok, %{document_id: id}} ->
        render_deposit(conn, :created, tenant.id, actor, id)

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, {:invalid_payload, errors}}

      {:error, {:processing_failed, %{reason: reason}}} ->
        mutation_error(reason)

      {:error, reason} ->
        mutation_error(reason)
    end
  end

  # Updating the status to "void" invokes the deposit's void action.
  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    status = params["status"]

    case Deposit
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Deposit not found"}}

      {:ok, record} when status in ["void", :void] ->
        if Map.drop(params, ["id", "status"]) == %{} do
          semantic_action(conn, record, :void)
        else
          {:error, {:invalid_payload, %{status: "void must be sent without other edits"}}}
        end

      {:ok, record} ->
        latest_payload =
          DepositsControllerPayloads.fetch_latest_payload(record.id, tenant_id, actor)

        payload = Params.normalize_update_payload(record, latest_payload, params)

        with {:ok, provenance} <- actor_provenance(conn, :update, target_document_id: record.id),
             {:ok, %{document_id: updated_id}} <-
               DepositWorkflow.process(conn.assigns.current_tenant, payload,
                 actor: actor,
                 actor_provenance: provenance,
                 quarantine?: false
               ) do
          render_deposit(conn, :ok, tenant_id, actor, updated_id)
        else
          {:error, error} -> mutation_error(error)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch deposit"}}
    end
  end

  def delete(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Deposit
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Deposit not found"}}

      {:ok, record} ->
        semantic_action(conn, record, :delete)

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch deposit"}}
    end
  end

  defp semantic_action(conn, %Deposit{} = record, action) when action in [:void, :delete] do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor

    with {:ok, provenance} <-
           actor_provenance(conn, action, target_document_id: record.id),
         {:ok, updated} <-
           DepositWorkflow.perform_action(tenant, record, action,
             actor: actor,
             actor_provenance: provenance,
             quarantine?: false
           ) do
      if action == :delete do
        conn
        |> put_status(:ok)
        |> json(H.serialize_deleted_object(updated.id, @object_name, :tombstoned))
      else
        render_deposit(conn, :ok, tenant.id, actor, updated.id)
      end
    else
      {:error, reason} -> mutation_error(reason)
    end
  end

  defp render_deposit(conn, status, tenant_id, actor, id) do
    case Banking.get_canonical_deposit(id, tenant: tenant_id, actor: actor) do
      {:ok, nil} ->
        {:error, {:not_found, "Deposit not found"}}

      {:ok, record} ->
        payload = DepositsControllerPayloads.fetch_latest_payload(record.id, tenant_id, actor)

        conn
        |> put_status(status)
        |> json(
          H.serialize_projected_record(
            record,
            @object_name,
            DepositsControllerProjection.project_deposit(record, payload)
          )
        )

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch deposit"}}
    end
  end

  defp actor_provenance(conn, action, opts \\ []) do
    request_id = conn |> get_resp_header("x-request-id") |> List.first()

    if is_binary(request_id) do
      case H.command_idempotency_key(request_id, get_req_header(conn, "idempotency-key")) do
        {:ok, command_key} ->
          provenance = [
            surface: :api,
            action: action,
            idempotency_scope: "deposit:api:command",
            idempotency_key: command_key,
            correlation_id: request_id,
            executor_id: "BackfillWeb.Api.Deposits.Controller:#{action}"
          ]

          {:ok, Keyword.merge(provenance, Keyword.take(opts, [:target_document_id]))}

        {:error, message} ->
          {:error, {:invalid_idempotency_key, message}}
      end
    else
      {:error, {:server_error, "Authenticated API request identity is required"}}
    end
  end

  defp mutation_error({:invalid_payload, errors, _meta}),
    do: {:error, {:invalid_payload, errors}}

  defp mutation_error({:invalid_payload, _errors} = error), do: {:error, error}
  defp mutation_error({:invalid_idempotency_key, _message} = error), do: {:error, error}

  defp mutation_error(%Ash.Error.Invalid{} = error),
    do: {:error, {:invalid_payload, H.format_ash_error(error)}}

  defp mutation_error({:processing_failed, %{detail: detail}}), do: mutation_error(detail)
  defp mutation_error({:processing_failed, %{reason: reason}}), do: mutation_error(reason)

  defp mutation_error(reason)
       when reason in [
              :event_idempotency_conflict,
              :group_idempotency_conflict,
              :resource_head_integrity_invalid,
              :resource_head_missing,
              :resource_mutation_intent_conflict,
              :resource_update_target_ambiguous,
              :resource_update_target_mismatch,
              :resource_update_target_missing,
              :stale_expected_base
            ],
       do:
         {:error,
          {:conflict, "Deposit command conflicts with its accepted identity or current head"}}

  defp mutation_error(reason),
    do: {:error, {:invalid_payload, %{base: "Deposit command failed: #{inspect(reason)}"}}}
end

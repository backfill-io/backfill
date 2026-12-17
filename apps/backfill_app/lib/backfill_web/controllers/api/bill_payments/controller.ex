# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BillPayments.Controller do
  @moduledoc """
  API controller for bill payment management.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"] when action in [:create, :update, :delete]
  )

  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.BillPaymentWorkflow
  alias Backfill.Resources.Finance.BillPayment
  alias BackfillWeb.Api.BillPayments.Params, as: Params
  alias BackfillWeb.Api.BillPayments.Payloads, as: BillPaymentsControllerPayloads
  alias BackfillWeb.Api.BillPayments.Projection, as: BillPaymentsControllerProjection
  alias BackfillWeb.Api.BillPayments.Query, as: BillPaymentsControllerQuery
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.SettlementErrors

  action_fallback(BackfillWeb.Api.FallbackController)
  @object_name "bill_payment"
  @sort_fields %{
    "created_at" => :inserted_at,
    "payment_date" => :payment_date,
    "status" => :status,
    "updated_at" => :updated_at
  }

  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <-
           H.sort_param(params, @sort_fields, payment_date: :desc, inserted_at: :desc) do
      query =
        params
        |> BillPaymentsControllerQuery.build_index_query(%{limit: limit, offset: offset})
        |> H.apply_sort(sort)

      {records, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      payloads = BillPaymentsControllerPayloads.fetch_latest_payloads(records, tenant_id, actor)

      conn
      |> put_status(:ok)
      |> json(
        H.serialize_projected_list(
          records,
          @object_name,
          fn record ->
            BillPaymentsControllerProjection.project_bill_payment(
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

    case BillPayment
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Bill payment not found"}}

      {:ok, record} ->
        payload =
          case BillPaymentsControllerPayloads.fetch_latest_payload(record.id, tenant_id, actor) do
            {:ok, payload} -> payload
            {:error, _reason} -> %{}
          end

        conn
        |> put_status(:ok)
        |> json(
          H.serialize_projected_record(
            record,
            @object_name,
            BillPaymentsControllerProjection.project_bill_payment(record, payload)
          )
        )

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bill payment"}}
    end
  end

  def create(conn, params) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor

    with {:ok, provenance} <- actor_provenance(conn, :create),
         payload = Params.normalize_create_payload(params, "api"),
         {:ok, %{document_id: id}} <-
           BillPaymentWorkflow.process(tenant, payload,
             actor: actor,
             actor_provenance: provenance
           ) do
      render_bill_payment(conn, :created, tenant.id, actor, id)
    else
      {:error, reason} -> mutation_error(reason)
    end
  end

  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case BillPayment
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Bill payment not found"}}

      {:ok, record} ->
        tenant = conn.assigns.current_tenant

        with :ok <- Params.validate_update_params(params),
             {:ok, latest_payload} <-
               BillPaymentsControllerPayloads.fetch_latest_payload(id, tenant_id, actor),
             payload = Params.normalize_update_payload(record, latest_payload, params),
             {:ok, provenance} <-
               actor_provenance(conn, :update, target_document_id: record.id),
             {:ok, %{document_id: updated_id}} <-
               BillPaymentWorkflow.process(tenant, payload,
                 actor: actor,
                 actor_provenance: provenance
               ) do
          render_bill_payment(conn, :ok, tenant_id, actor, updated_id)
        else
          {:error, reason} -> mutation_error(reason)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bill payment"}}
    end
  end

  def delete(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case BillPayment
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Bill payment not found"}}

      {:ok, record} ->
        tenant = conn.assigns.current_tenant

        with {:ok, provenance} <-
               actor_provenance(conn, :delete, target_document_id: record.id),
             {:ok, updated} <-
               BillPaymentWorkflow.delete(tenant, record, :delete,
                 actor: actor,
                 actor_provenance: provenance
               ) do
          conn
          |> put_status(:ok)
          |> json(%{
            "id" => updated.id,
            "object" => @object_name,
            "deleted" => true,
            "deletion_mode" => "tombstoned"
          })
        else
          {:error, reason} -> mutation_error(reason)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bill payment"}}
    end
  end

  defp render_bill_payment(conn, status, tenant_id, actor, id) do
    case Procurement.get_canonical_bill_payment(id, tenant: tenant_id, actor: actor) do
      {:ok, nil} ->
        {:error, {:not_found, "Bill payment not found"}}

      {:ok, record} ->
        case BillPaymentsControllerPayloads.fetch_latest_payload(record.id, tenant_id, actor) do
          {:ok, payload} ->
            conn
            |> put_status(status)
            |> json(
              H.serialize_projected_record(
                record,
                @object_name,
                BillPaymentsControllerProjection.project_bill_payment(record, payload)
              )
            )

          {:error, reason} ->
            mutation_error(reason)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch bill payment"}}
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
            idempotency_scope: "bill_payment:api:command",
            idempotency_key: command_key,
            correlation_id: request_id,
            executor_id: "BackfillWeb.Api.BillPayments.Controller:#{action}"
          ]

          {:ok, Keyword.merge(provenance, Keyword.take(opts, [:target_document_id]))}

        {:error, message} ->
          {:error, {:invalid_idempotency_key, message}}
      end
    else
      {:error, {:server_error, "Authenticated API request identity is required"}}
    end
  end

  defp mutation_error(reason) do
    case SettlementErrors.fetch(reason) do
      {:ok, error} -> {:error, error}
      :error -> unclassified_mutation_error(reason)
    end
  end

  defp unclassified_mutation_error({:invalid_payload, errors, _meta}),
    do: {:error, {:invalid_payload, errors}}

  defp unclassified_mutation_error({:invalid_payload, _errors} = error), do: {:error, error}

  defp unclassified_mutation_error({:invalid_idempotency_key, _message} = error),
    do: {:error, error}

  defp unclassified_mutation_error(%Ash.Error.Invalid{} = error),
    do: {:error, {:invalid_payload, H.format_ash_error(error)}}

  defp unclassified_mutation_error({:processing_failed, %{detail: detail}}),
    do: mutation_error(detail)

  defp unclassified_mutation_error({:processing_failed, %{reason: reason}}),
    do: mutation_error(reason)

  defp unclassified_mutation_error(reason)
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
          {:conflict, "Bill payment command conflicts with its accepted identity or current head"}}

  defp unclassified_mutation_error(reason) do
    {:error, {:invalid_payload, %{base: "Bill payment command failed: #{inspect(reason)}"}}}
  end
end

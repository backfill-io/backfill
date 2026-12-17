# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.CreditMemos.Controller do
  @moduledoc """
  API controller for credit memo management.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"]
    when action in [:create, :update, :delete, :submit, :approve, :reject, :void]
  )

  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Inbound.Finance.{CreditMemoAcceptedCommand, CreditMemoWorkflow}
  alias Backfill.Provenance.Digest
  alias Backfill.Resources.Finance.CreditMemo
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.CreditMemos.Payloads, as: CreditMemosControllerPayloads
  alias BackfillWeb.Api.CreditMemos.Projection, as: CreditMemosControllerProjection
  alias BackfillWeb.Api.CreditMemos.Query, as: CreditMemosControllerQuery
  alias BackfillWeb.Api.CreditMemos.Params, as: Params

  action_fallback(BackfillWeb.Api.FallbackController)
  @object_name "credit_memo"
  @sort_fields %{
    "created_at" => :inserted_at,
    "document_date" => :document_date,
    "status" => :application_status,
    "updated_at" => :updated_at
  }
  @credit_memo_input_errors [
    :credit_memo_account_dependency_invalid,
    :credit_memo_account_id_invalid,
    :credit_memo_customer_dependency_ambiguous,
    :credit_memo_customer_dependency_missing,
    :credit_memo_customer_id_invalid,
    :credit_memo_dependency_payload_missing,
    :credit_memo_total_below_live_application
  ]
  @credit_memo_input_provenance_errors ~w(
    credit_memo_account_id_invalid
    credit_memo_account_id_required
    credit_memo_command_schema_unsupported
    credit_memo_header_schema_unsupported
    credit_memo_line_key_duplicate
    credit_memo_line_key_missing
    credit_memo_line_key_unstable
    credit_memo_line_schema_unsupported
    credit_memo_lines_schema_unsupported
  )
  @credit_memo_conflict_errors [
    :authenticated_after_save_hook_unsupported,
    :credit_memo_account_dependency_changed,
    :credit_memo_action_identity_mismatch,
    :credit_memo_create_locator_conflict,
    :credit_memo_customer_dependency_changed,
    :credit_memo_provenance_context_conflict,
    :credit_memo_update_target_missing,
    :event_idempotency_conflict,
    :expected_base_content_hash_mismatch,
    :expected_base_reference_invalid,
    :group_idempotency_conflict,
    :hook_execution_evidence_unavailable,
    :resource_document_type_transition_required,
    :resource_head_document_type_invalid,
    :resource_head_integrity_invalid,
    :resource_head_missing,
    :resource_mutation_document_type_mismatch,
    :resource_mutation_intent_conflict,
    :resource_update_locator_missing,
    :resource_update_target_ambiguous,
    :resource_update_target_mismatch,
    :resource_update_target_missing,
    :stale_expected_base
  ]
  @credit_memo_conflict_provenance_errors ~w(
    credit_memo_base_account_id_required
    credit_memo_base_line_key_duplicate
    credit_memo_base_line_key_missing
    credit_memo_base_line_key_unstable
    credit_memo_base_schema_unsupported
    credit_memo_dependency_evidence_invalid
    credit_memo_dependency_verification_required
  )
  @credit_memo_input_error_messages Enum.flat_map(
                                      @credit_memo_input_errors,
                                      &[Atom.to_string(&1), inspect(&1)]
                                    )
  @credit_memo_conflict_error_messages Enum.flat_map(
                                         @credit_memo_conflict_errors,
                                         &[Atom.to_string(&1), inspect(&1)]
                                       )
  @credit_memo_input_provenance_error_messages Enum.flat_map(
                                                 @credit_memo_input_provenance_errors,
                                                 &[
                                                   &1,
                                                   ":#{&1}",
                                                   inspect({:invalid_provenance, &1})
                                                 ]
                                               )
  @credit_memo_conflict_provenance_error_messages Enum.flat_map(
                                                    @credit_memo_conflict_provenance_errors,
                                                    &[
                                                      &1,
                                                      ":#{&1}",
                                                      inspect({:invalid_provenance, &1})
                                                    ]
                                                  )
  @credit_memo_input_messages @credit_memo_input_error_messages ++
                                @credit_memo_input_provenance_error_messages
  @credit_memo_conflict_messages @credit_memo_conflict_error_messages ++
                                   @credit_memo_conflict_provenance_error_messages
  @credit_memo_lifecycle_conflict_messages [
    "can only submit",
    "can only approve",
    "can only reject",
    "already voided"
  ]

  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <- H.sort_param(params, @sort_fields, inserted_at: :desc),
         {:ok, query} <-
           CreditMemosControllerQuery.build_index_query(params, %{limit: limit, offset: offset}) do
      query = H.apply_sort(query, sort)

      {records, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      payloads = CreditMemosControllerPayloads.fetch_latest_payloads(records, tenant_id, actor)

      conn
      |> put_status(:ok)
      |> json(
        H.serialize_projected_list(
          records,
          @object_name,
          fn record ->
            CreditMemosControllerProjection.project_credit_memo(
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

    case CreditMemo
         |> filter(id == ^id)
         |> CreditMemosControllerQuery.load_relationships()
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Credit memo not found"}}

      {:ok, record} ->
        payload =
          CreditMemosControllerPayloads.fetch_latest_payload(record.id, tenant_id, actor)

        projection =
          CreditMemosControllerProjection.project_credit_memo(record, payload)

        conn
        |> put_status(:ok)
        |> json(H.serialize_projected_record(record, @object_name, projection))

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch credit memo"}}
    end
  end

  def create(conn, params) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor

    with {:ok, provenance} <- actor_provenance(conn, :create, params),
         {:ok, payload} <- Params.normalize_rest_create_payload(params),
         {:ok, %{document_id: id}} <-
           CreditMemoWorkflow.process(tenant, payload,
             actor: actor,
             actor_provenance: provenance
           ) do
      render_credit_memo(conn, :created, tenant.id, actor, id)
    else
      {:error, reason} ->
        credit_memo_mutation_error(reason)
    end
  end

  def update(conn, %{"id" => id}) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor
    body_params = conn.body_params

    case actor_provenance(conn, :update, body_params, target_document_id: id) do
      {:ok, provenance} ->
        update_with_provenance(conn, tenant, actor, id, body_params, provenance)

      {:error, reason} ->
        credit_memo_mutation_error(reason)
    end
  end

  defp update_with_provenance(conn, tenant, actor, id, params, provenance) do
    with {:ok, record} <- authorized_credit_memo(id, tenant.id, actor),
         {:ok, update_params} <-
           Params.normalize_rest_update_params(record, params),
         {:ok, %{document_id: updated_id}} <-
           CreditMemoWorkflow.process(tenant, update_params,
             actor: actor,
             actor_provenance: provenance
           ) do
      render_credit_memo(conn, :ok, tenant.id, actor, updated_id)
    else
      {:error, {:not_found, _message} = not_found} ->
        authenticate_missing_update_target(tenant, actor, provenance, not_found)

      {:error, reason} ->
        credit_memo_mutation_error(reason)
    end
  end

  defp authenticate_missing_update_target(tenant, actor, provenance, not_found) do
    case CreditMemoAcceptedCommand.update_target(tenant, actor, provenance) do
      {:ok, nil} -> {:error, not_found}
      {:ok, _accepted_document_id} -> credit_memo_conflict_error()
      {:error, reason} -> credit_memo_mutation_error(reason)
    end
  end

  defp authorized_credit_memo(id, tenant_id, actor) do
    case CreditMemo
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Credit memo not found"}}

      {:ok, record} ->
        {:ok, record}

      {:error, _reason} ->
        {:error, {:server_error, "Failed to fetch credit memo"}}
    end
  end

  defp actor_provenance(conn, action, params, opts \\ []) do
    request_id = conn |> get_resp_header("x-request-id") |> List.first()

    with request_id when is_binary(request_id) <- request_id,
         {:ok, command_key} <-
           H.command_idempotency_key(request_id, get_req_header(conn, "idempotency-key")) do
      {:ok, build_actor_provenance(conn, action, params, opts, request_id, command_key)}
    else
      nil -> {:error, {:server_error, "Authenticated API request identity is required"}}
      {:error, message} -> {:error, {:invalid_idempotency_key, message}}
    end
  rescue
    ArgumentError ->
      {:error, {:invalid_payload, %{"request" => "is too large to authenticate"}}}
  end

  defp build_actor_provenance(conn, action, params, opts, request_id, command_key) do
    request_id_authority =
      if String.starts_with?(command_key, "request:"),
        do: request_id,
        else: "idempotency-key"

    correlation_id =
      Digest.component("credit-memo-rest-request", %{
        "action" => Atom.to_string(action),
        "method" => conn.method,
        "path" => conn.request_path,
        "path_target" => Keyword.get(opts, :target_document_id),
        "payload" => params,
        "request_id_authority" => request_id_authority
      })

    [
      surface: :api,
      action: action,
      idempotency_key: command_key,
      idempotency_scope: "credit_memo:api:command",
      correlation_id: correlation_id,
      executor_id: "BackfillWeb.Api.CreditMemos.Controller:#{action}"
    ]
    |> Keyword.merge(Keyword.take(opts, [:target_document_id]))
  end

  defp credit_memo_mutation_error({:invalid_idempotency_key, _message} = reason),
    do: {:error, reason}

  defp credit_memo_mutation_error({:invalid_payload, errors, _meta}),
    do: {:error, {:invalid_payload, errors}}

  defp credit_memo_mutation_error({:invalid_payload, _errors} = reason),
    do: {:error, reason}

  defp credit_memo_mutation_error({:not_found, _message} = reason),
    do: {:error, reason}

  defp credit_memo_mutation_error({:server_error, _message} = reason),
    do: {:error, reason}

  defp credit_memo_mutation_error(reason)
       when reason in @credit_memo_conflict_errors,
       do: credit_memo_conflict_error()

  defp credit_memo_mutation_error({:invalid_provenance, reason})
       when reason in @credit_memo_conflict_provenance_errors,
       do: credit_memo_conflict_error()

  defp credit_memo_mutation_error(reason)
       when reason in @credit_memo_input_errors,
       do: credit_memo_input_error()

  defp credit_memo_mutation_error({:invalid_provenance, reason})
       when reason in @credit_memo_input_provenance_errors,
       do: credit_memo_input_error()

  # Rejection validates the locked memo inside the writer transaction, which
  # can roll back with the invalid changeset instead of an Ash.Error.Invalid.
  defp credit_memo_mutation_error(%Ash.Changeset{
         resource: CreditMemo,
         action: %{name: :reject},
         errors: [%Ash.Error.Changes.InvalidAttribute{field: :approval_status}]
       }) do
    credit_memo_lifecycle_conflict()
  end

  defp credit_memo_mutation_error(%Ash.Error.Invalid{} = detail) do
    if Enum.any?(detail.errors, &(Map.get(&1, :field) == :approval_status)) do
      credit_memo_lifecycle_conflict()
    else
      {:error, {:invalid_payload, H.format_ash_error(detail)}}
    end
  end

  defp credit_memo_mutation_error(%{message: reason}) do
    cond do
      reason in @credit_memo_conflict_messages ->
        credit_memo_conflict_error()

      reason in @credit_memo_input_messages ->
        credit_memo_input_error()

      is_binary(reason) and
          String.contains?(reason, @credit_memo_lifecycle_conflict_messages) ->
        credit_memo_lifecycle_conflict()

      true ->
        credit_memo_server_error()
    end
  end

  defp credit_memo_mutation_error(reason)
       when reason in [
              :credit_memo_actor_provenance_required,
              :credit_memo_create_target_not_allowed,
              :credit_memo_update_target_required
            ],
       do: credit_memo_input_error()

  defp credit_memo_mutation_error({:processing_failed, %{detail: detail}}),
    do: credit_memo_mutation_error(detail)

  defp credit_memo_mutation_error(_reason), do: credit_memo_server_error()

  defp credit_memo_lifecycle_conflict do
    {:error, {:conflict, "Credit memo lifecycle action is not valid for its current state"}}
  end

  defp credit_memo_conflict_error,
    do:
      {:error,
       {:conflict, "Credit memo command conflicts with its accepted identity or current head"}}

  defp credit_memo_input_error,
    do:
      {:error,
       {:invalid_payload,
        %{
          base:
            "Credit memo references and line details must resolve exactly within the authenticated tenant"
        }}}

  defp credit_memo_server_error,
    do: {:error, {:server_error, "Failed to record Credit memo mutation atomically"}}

  def delete(conn, %{"id" => id} = params) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor

    with {:ok, provenance} <-
           actor_provenance(conn, :delete, params, target_document_id: id),
         {:ok, record} <- authorized_credit_memo(id, tenant.id, actor),
         {:ok, _deleted} <-
           CreditMemoWorkflow.perform_action(tenant, record, :delete,
             actor: actor,
             actor_provenance: provenance
           ) do
      conn
      |> put_status(:ok)
      |> json(H.serialize_deleted_object(id, @object_name, :voided))
    else
      {:error, reason} -> credit_memo_mutation_error(reason)
    end
  end

  def submit(conn, %{"id" => id} = params) do
    lifecycle_action(conn, id, :submit, params)
  end

  def approve(conn, %{"id" => id} = params) do
    lifecycle_action(conn, id, :approve, params)
  end

  def reject(conn, %{"id" => id} = params) do
    lifecycle_action(conn, id, :reject, params)
  end

  def void(conn, %{"id" => id} = params) do
    lifecycle_action(conn, id, :void, params)
  end

  defp lifecycle_action(conn, id, action, params) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor

    with {:ok, provenance} <-
           actor_provenance(conn, action, params, target_document_id: id),
         {:ok, record} <- authorized_credit_memo(id, tenant.id, actor),
         {:ok, updated} <-
           CreditMemoWorkflow.perform_action(tenant, record, action,
             actor: actor,
             actor_provenance: provenance
           ) do
      render_credit_memo(conn, :ok, tenant.id, actor, updated.id)
    else
      {:error, reason} -> credit_memo_mutation_error(reason)
    end
  end

  defp render_credit_memo(conn, status, tenant_id, actor, id) do
    case CreditMemo
         |> filter(id == ^id)
         |> CreditMemosControllerQuery.load_relationships()
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Credit memo not found"}}

      {:ok, record} ->
        payload = CreditMemosControllerPayloads.fetch_latest_payload(record.id, tenant_id, actor)

        conn
        |> put_status(status)
        |> json(
          H.serialize_projected_record(
            record,
            @object_name,
            CreditMemosControllerProjection.project_credit_memo(record, payload)
          )
        )

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch credit memo"}}
    end
  end
end

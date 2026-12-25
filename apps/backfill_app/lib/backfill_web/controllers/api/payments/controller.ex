# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Payments.Controller do
  @moduledoc """
  API controller for payment management.

  Provides listing and viewing of payments.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"] when action in [:confirm]
  )

  plug(BackfillWeb.Plugs.BookkeepingScope, :payment_create when action == :create)
  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Contracts.Surface.Payment, as: Contract
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Resources.Finance.Payment
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.Payments.Params, as: PaymentsControllerParams
  alias BackfillWeb.Api.Payments.Payloads, as: PaymentsControllerPayloads
  alias BackfillWeb.Api.Payments.Projection, as: PaymentsControllerProjection
  alias BackfillWeb.Api.Payments.Query, as: PaymentsControllerQuery
  alias BackfillWeb.SettlementErrors

  action_fallback(BackfillWeb.Api.FallbackController)
  @object_name "payment"
  @sort_fields %{
    "created_at" => :inserted_at,
    "occurred_at" => :occurred_at,
    "status" => :status,
    "updated_at" => :updated_at
  }
  @payment_input_errors [
    :payment_allocation_amount_mismatch,
    :payment_allocation_currency_mismatch,
    :payment_account_dependency_invalid,
    :payment_account_id_invalid,
    :payment_allocation_invalid,
    :payment_allocation_invoice_conflict,
    :payment_allocation_invoice_duplicate,
    :payment_connection_invalid,
    :payment_customer_dependency_ambiguous,
    :payment_customer_dependency_missing,
    :payment_customer_id_required,
    :payment_fx_dependency_invalid,
    :payment_fx_dependency_missing,
    :payment_invoice_dependency_ambiguous,
    :payment_invoice_dependency_missing,
    :payment_invoice_head_ambiguous,
    :payment_invoice_head_missing,
    :payment_occurred_at_missing
  ]
  @payment_input_provenance_errors ~w(
    payment_adjustment_account_id_invalid
    payment_adjustment_account_id_required
    payment_adjustment_schema_unsupported
    payment_allocation_id_duplicate
    payment_allocation_id_required
    payment_allocation_invoice_reference_conflict
    payment_allocation_invoice_reference_required
    payment_allocation_schema_unsupported
    payment_allocations_schema_unsupported
    payment_deposit_account_id_invalid
    payment_deposit_account_id_required
  )
  @payment_conflict_errors [
    :event_idempotency_conflict,
    :group_idempotency_conflict,
    :payment_account_dependency_changed,
    :payment_action_state_invalid,
    :payment_create_locator_conflict,
    :payment_customer_dependency_changed,
    :payment_invoice_dependency_changed,
    :payment_invoice_settlement_projection_unreconciled,
    :resource_head_integrity_invalid,
    :resource_head_missing,
    :resource_mutation_intent_conflict,
    :resource_update_locator_missing,
    :resource_update_target_ambiguous,
    :resource_update_target_mismatch,
    :resource_update_target_missing,
    :stale_expected_base
  ]
  @payment_conflict_provenance_errors ~w(
    payment_base_account_id_required
    payment_base_allocation_identity_required
    payment_base_allocation_invoice_reference_conflict
    payment_dependency_digest_invalid
    payment_entity_reads_invalid
    payment_hook_execution_evidence_invalid
  )
  @payment_input_error_messages Enum.flat_map(
                                  @payment_input_errors,
                                  &[Atom.to_string(&1), inspect(&1)]
                                )
  @payment_conflict_error_messages Enum.flat_map(
                                     @payment_conflict_errors,
                                     &[Atom.to_string(&1), inspect(&1)]
                                   )
  @payment_input_provenance_error_messages Enum.flat_map(
                                             @payment_input_provenance_errors,
                                             &[&1, ":#{&1}", inspect({:invalid_provenance, &1})]
                                           )
  @payment_conflict_provenance_error_messages Enum.flat_map(
                                                @payment_conflict_provenance_errors,
                                                &[
                                                  &1,
                                                  ":#{&1}",
                                                  inspect({:invalid_provenance, &1})
                                                ]
                                              )
  @payment_input_messages @payment_input_error_messages ++
                            @payment_input_provenance_error_messages
  @payment_conflict_messages @payment_conflict_error_messages ++
                               @payment_conflict_provenance_error_messages

  @doc """
  GET /v1/payments

  Returns payments with optional filtering.

  Query params:
    - status: Filter by status
    - invoice_id: Filter by invoice
    - start_date: Filter by occurred_at >= start_date
    - end_date: Filter by occurred_at <= end_date
    - limit: Max records (default: 50, max: 200)
    - page: Page number (default: 1)
  """
  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <- H.sort_param(params, @sort_fields, inserted_at: :desc),
         {:ok, query} <-
           PaymentsControllerQuery.build_index_query(params, %{limit: limit, offset: offset}) do
      query = H.apply_sort(query, sort)

      {payments, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      payloads = PaymentsControllerPayloads.fetch_latest_payloads(payments, tenant_id, actor)

      conn
      |> put_status(:ok)
      |> json(
        H.serialize_projected_list(
          payments,
          @object_name,
          fn payment ->
            PaymentsControllerProjection.project_payment(
              payment,
              Map.get(payloads, payment.id, %{})
            )
          end,
          pagination
        )
      )
    end
  end

  @doc """
  GET /v1/payments/:id

  Returns a single payment.
  """
  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Payment
         |> filter(id == ^id)
         |> load(:customer)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Payment not found"}}

      {:ok, payment} ->
        payload = PaymentsControllerPayloads.fetch_latest_payload(payment.id, tenant_id, actor)

        conn
        |> put_status(:ok)
        |> json(
          H.serialize_projected_record(
            payment,
            @object_name,
            PaymentsControllerProjection.project_payment(payment, payload)
          )
        )

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch payment"}}
    end
  end

  @doc """
  POST /v1/payments

  Creates a new payment via the canonical ingest pipeline.
  """
  def create(conn, params) do
    tenant = conn.assigns.current_tenant
    tenant_id = tenant.id
    actor = conn.assigns.actor

    with {:ok, provenance} <- actor_provenance(conn, :create),
         :ok <- check_receiving_account(tenant_id, params),
         params <-
           PaymentsControllerParams.put_command_identity(
             params,
             Keyword.fetch!(provenance, :idempotency_key)
           ),
         {:ok, ingest_params} <- H.build_ingest_params(params, Contract, tenant_id) do
      canonical =
        ingest_params
        |> PaymentsControllerParams.normalize_canonical_payload(params)

      case PaymentWorkflow.process(tenant, canonical,
             actor: actor,
             actor_provenance: provenance
           ) do
        {:ok, %{document_id: id}} ->
          payment = Finance.get_canonical_payment!(id, tenant: tenant_id, actor: actor)

          payload =
            PaymentsControllerPayloads.fetch_latest_payload(
              payment.id,
              tenant_id,
              actor
            )

          conn
          |> put_status(:created)
          |> json(
            H.serialize_projected_record(
              payment,
              @object_name,
              PaymentsControllerProjection.project_payment(payment, payload)
            )
          )

        {:error, {:invalid_payload, errors, _meta}} ->
          {:error, {:invalid_payload, errors}}

        {:error, reason} ->
          payment_mutation_error(reason)
      end
    end
  end

  @doc """
  POST /v1/payments/:id/confirm

  Marks a payment as confirmed/completed.
  """
  def confirm(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Payment
         |> filter(id == ^id)
         |> load(:customer)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Payment not found"}}

      {:ok, payment} ->
        with {:ok, provenance} <-
               actor_provenance(conn, :complete, target_document_id: payment.id),
             {:ok, updated} <-
               PaymentWorkflow.confirm(conn.assigns.current_tenant, payment,
                 actor: actor,
                 actor_provenance: provenance
               ) do
          payload = PaymentsControllerPayloads.fetch_latest_payload(updated.id, tenant_id, actor)

          conn
          |> put_status(:ok)
          |> json(
            H.serialize_projected_record(
              updated,
              @object_name,
              PaymentsControllerProjection.project_payment(updated, payload)
            )
          )
        else
          {:error, reason} -> payment_mutation_error(reason)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch payment"}}
    end
  end

  # Receiving into receivables would debit and credit the same account. Unknown
  # accounts are left for the workflow, and imports do not use this route.
  defp check_receiving_account(tenant_id, params) do
    receivable? =
      params
      |> Map.take(["deposit_to_account_id", "deposit_account_id"])
      |> Map.values()
      |> Enum.any?(fn id ->
        match?(
          {:ok, %{slot: "ar"}},
          Ledger.get_canonical_account(id, tenant: tenant_id, authorize?: false)
        )
      end)

    if receivable? do
      message = "Choose the account that received the money, not Accounts Receivable."
      {:error, {:invalid_payload, %{deposit_to_account_id: message}}}
    else
      :ok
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
            idempotency_key: command_key,
            correlation_id: request_id,
            executor_id: "BackfillWeb.Api.Payments.Controller:#{action}"
          ]

          {:ok, Keyword.merge(provenance, Keyword.take(opts, [:target_document_id]))}

        {:error, message} ->
          {:error, {:invalid_idempotency_key, message}}
      end
    else
      {:error, {:server_error, "Authenticated API request identity is required"}}
    end
  end

  defp payment_mutation_error(reason) do
    case SettlementErrors.fetch(reason) do
      {:ok, error} -> {:error, error}
      :error -> unclassified_payment_mutation_error(reason)
    end
  end

  defp unclassified_payment_mutation_error(%PeriodLock.PeriodClosedError{} = error),
    do: {:error, error}

  defp unclassified_payment_mutation_error(reason) when reason in @payment_conflict_errors do
    payment_conflict_error()
  end

  defp unclassified_payment_mutation_error(:payment_allocation_valuation_unsupported) do
    {:error,
     {:invalid_payload,
      %{
        allocations:
          "Automatic allocations support only the company currency without valuation snapshots."
      }}}
  end

  defp unclassified_payment_mutation_error(:payment_allocation_currency_mismatch) do
    {:error,
     {:invalid_payload,
      %{allocations: "Payment and invoice currencies must match the company currency."}}}
  end

  defp unclassified_payment_mutation_error({:invalid_provenance, reason})
       when reason in @payment_conflict_provenance_errors,
       do: payment_conflict_error()

  defp unclassified_payment_mutation_error(reason) when reason in @payment_input_errors,
    do: payment_input_error()

  defp unclassified_payment_mutation_error({:invalid_provenance, reason})
       when reason in @payment_input_provenance_errors,
       do: payment_input_error()

  defp unclassified_payment_mutation_error(%{message: reason})
       when reason in [
              :payment_allocation_currency_mismatch,
              "payment_allocation_currency_mismatch",
              ":payment_allocation_currency_mismatch"
            ],
       do: payment_mutation_error(:payment_allocation_currency_mismatch)

  defp unclassified_payment_mutation_error(%{message: reason})
       when reason in [
              :payment_allocation_valuation_unsupported,
              "payment_allocation_valuation_unsupported",
              ":payment_allocation_valuation_unsupported"
            ],
       do: payment_mutation_error(:payment_allocation_valuation_unsupported)

  defp unclassified_payment_mutation_error(%{message: reason}) do
    cond do
      reason in @payment_conflict_messages -> payment_conflict_error()
      reason in @payment_input_messages -> payment_input_error()
      true -> payment_server_error()
    end
  end

  defp unclassified_payment_mutation_error({:invalid_idempotency_key, _message} = reason),
    do: {:error, reason}

  defp unclassified_payment_mutation_error({:invalid_payload, errors, _meta}),
    do: {:error, {:invalid_payload, errors}}

  defp unclassified_payment_mutation_error(%Ash.Error.Invalid{} = detail),
    do: {:error, {:invalid_payload, H.format_ash_error(detail)}}

  defp unclassified_payment_mutation_error({:processing_failed, %{detail: detail}}),
    do: payment_mutation_error(detail)

  defp unclassified_payment_mutation_error(_reason), do: payment_server_error()

  defp payment_conflict_error,
    do:
      {:error,
       {:conflict, "Payment command conflicts with its accepted identity or current head"}}

  defp payment_input_error,
    do:
      {:error,
       {:invalid_payload,
        %{
          base:
            "Payment references and allocation details must resolve exactly within the authenticated tenant"
        }}}

  defp payment_server_error,
    do: {:error, {:server_error, "Failed to record Payment command atomically"}}
end

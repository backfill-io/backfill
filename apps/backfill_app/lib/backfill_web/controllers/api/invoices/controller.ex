# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Invoices.Controller do
  @moduledoc """
  API controller for invoice management.

  Provides CRUD operations for invoices with support for
  draft/confirm workflow.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"]
    when action in [
           :update,
           :delete,
           :reject,
           :void,
           :mark_paid,
           :confirm
         ]
  )

  plug(BackfillWeb.Plugs.RequireScope, [scope: "finance:read"] when action == :settlement)
  plug(BackfillWeb.Plugs.BookkeepingScope, :invoice_create when action == :create)
  plug(BackfillWeb.Plugs.BookkeepingScope, :invoice_post when action == :post_draft)
  plug(BackfillWeb.Plugs.BookkeepingScope, :invoice_submit when action == :submit)
  plug(:audit_reviewed_approval when action == :approve)
  plug(BackfillWeb.Plugs.BookkeepingScope, :invoice_approve when action == :approve)
  plug(:reviewed_approval when action == :approve)
  plug(:validate_invoice_id when action in [:settlement, :post_draft])
  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Audit
  alias Backfill.Finance.SalesList
  alias Backfill.Inbound.Finance.{InvoiceApproval, InvoiceWorkflow}
  alias Backfill.Inbound.Payloads.Invoice, as: InvoicePayload
  alias Backfill.Ledger.PeriodLock.PeriodClosedError
  alias Backfill.Platform.TransactionCalculator
  alias Backfill.Resources.Finance.Invoice
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.FallbackController
  alias BackfillWeb.Api.Invoices.Params, as: InvoicesControllerParams
  alias BackfillWeb.Api.Invoices.Payloads, as: InvoicesControllerPayloads
  alias BackfillWeb.Api.Invoices.Projection, as: InvoicesControllerProjection
  alias BackfillWeb.Api.Invoices.Query, as: InvoicesControllerQuery
  alias BackfillWeb.Api.ResponseHelpers
  alias BackfillWeb.SettlementErrors

  action_fallback(BackfillWeb.Api.FallbackController)

  @object_name "invoice"
  @sort_fields %{
    "created_at" => :inserted_at,
    "document_date" => :document_date,
    "due_date" => SalesList.invoice_due_date_sort(),
    "status" => :approval_status,
    "updated_at" => :updated_at
  }

  @doc """
  GET /v1/invoices

  Returns invoices with optional filtering.

  Query params:
    - status: Filter by status (draft, paid, partially_paid)
    - start_date: Filter by document_date >= start_date
    - end_date: Filter by document_date <= end_date
    - limit: Max records (default: 50, max: 200)
    - page: Page number (default: 1)
  """
  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <- H.sort_param(params, @sort_fields, inserted_at: :desc),
         {:ok, query} <-
           InvoicesControllerQuery.build_index_query(params, %{limit: limit, offset: offset}) do
      query = H.apply_sort(query, sort)

      {invoices, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      payloads = InvoicesControllerPayloads.fetch_latest_payloads(invoices, tenant_id, actor)

      conn
      |> put_status(:ok)
      |> json(
        H.serialize_projected_list(
          invoices,
          @object_name,
          fn invoice ->
            InvoicesControllerProjection.project_invoice(
              invoice,
              Map.get(payloads, invoice.id, %{})
            )
          end,
          pagination
        )
      )
    end
  end

  @doc """
  GET /v1/invoices/:id

  Returns a single invoice.
  """
  def show(conn, %{"id" => id}) do
    case InvoiceApproval.review(conn.assigns.actor, id) do
      {:ok, nil} ->
        {:error, {:not_found, "Invoice not found"}}

      {:ok, %{invoice: invoice, payload: payload, revision: revision}} ->
        projection =
          invoice
          |> InvoicesControllerProjection.project_invoice(payload)
          |> Map.put("approval_revision", revision)

        conn
        |> put_status(:ok)
        |> json(H.serialize_projected_record(invoice, @object_name, projection))

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch invoice"}}
    end
  end

  @doc """
  POST /v1/invoices

  Creates a new invoice via the canonical ingest pipeline.

  Body params:
    - currency: Currency code (required)
    - total_amount: Decimal amount (required)
    - document_number: Invoice number (optional)
    - customer_id: Customer UUID (optional)
    - issued_at: Issue date (optional)
    - due_at: Due date (optional)
  """
  def create(conn, params) do
    tenant = conn.assigns.current_tenant
    tenant_id = tenant.id
    actor = conn.assigns.actor

    with :ok <- check_new_invoice(actor, params, tenant_id),
         {:ok, provenance} <- actor_provenance(conn, :create),
         {:ok, validated} <-
           params |> Map.put_new("status", "approved") |> InvoicePayload.validate() do
      canonical =
        validated
        |> Map.from_struct()
        |> Map.drop([:__meta__])
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

      result =
        with {:ok, calculation} <-
               TransactionCalculator.calculate(
                 tenant_id: tenant_id,
                 entity_type: "Invoice",
                 operation: "create",
                 draft: canonical,
                 actor: actor,
                 mode: :save
               ),
             {:ok, canonical} <-
               TransactionCalculator.enrich_transaction_payload(canonical, calculation) do
          InvoiceWorkflow.process(tenant, canonical,
            actor: actor,
            actor_provenance: provenance,
            quarantine?: not Backfill.BookkeepingAccess.active?(actor, :invoice_create)
          )
        end

      case result do
        {:ok, %{document_id: id}} ->
          render_invoice(conn, :created, tenant_id, conn.assigns.actor, id)

        {:error, {:invalid_payload, errors, _meta}} ->
          {:error, {:invalid_payload, errors}}

        {:error, {:processing_failed, detail}} ->
          invoice_mutation_error({:processing_failed, detail})

        {:error, %{} = calculation} ->
          {:error,
           {:invalid_payload,
            Map.get(calculation, "errors", []) ++ Map.get(calculation, "conflicts", [])}}

        {:error, reason} ->
          invoice_mutation_error(reason)
      end
    end
  end

  # Keep this after idempotency replay so a successful retry can still be read.
  # The resource also guards the SQL conflict branch against a concurrent create.
  defp check_new_invoice(%{bookkeeping_operation: :invoice_create} = actor, params, tenant_id) do
    id = params["invoice_id"]
    number = params["document_number"] || id
    query = filter(Invoice, source_id == ^id or document_number == ^number)

    case Ash.exists(query, actor: actor, tenant: tenant_id) do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, {:conflict, "An invoice with this identity already exists"}}
      {:error, _} -> {:error, {:server_error, "Could not check the invoice identity"}}
    end
  end

  defp check_new_invoice(_, _, _), do: :ok

  @doc """
  PUT /v1/invoices/:id

  Updates an invoice.
  """
  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Invoice
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Invoice not found"}}

      {:ok, invoice} ->
        latest_payload =
          InvoicesControllerPayloads.fetch_latest_payload(invoice.id, tenant_id, actor)

        with {:ok, provenance} <-
               actor_provenance(conn, :update, target_document_id: invoice.id),
             {:ok, accepted_payload} <-
               InvoiceWorkflow.retry_update_payload(conn.assigns.current_tenant, invoice,
                 actor: actor,
                 actor_provenance: provenance
               ),
             payload =
               update_request_payload(invoice, accepted_payload, latest_payload, params),
             {:ok, %{document_id: updated_id}} <-
               InvoiceWorkflow.process(conn.assigns.current_tenant, payload,
                 actor: actor,
                 actor_provenance: provenance
               ) do
          render_invoice(conn, :ok, tenant_id, actor, updated_id)
        else
          {:error, {:invalid_idempotency_key, _message} = error} ->
            {:error, error}

          {:error, {:invalid_payload, errors, _meta}} ->
            {:error, {:invalid_payload, errors}}

          {:error, reason} ->
            invoice_mutation_error(reason)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch invoice"}}
    end
  end

  defp update_request_payload(invoice, nil, latest_payload, params),
    do: InvoicesControllerParams.normalize_update_payload(invoice, latest_payload, params)

  defp update_request_payload(invoice, accepted_payload, _latest_payload, params),
    do: InvoicesControllerParams.normalize_retry_payload(invoice, accepted_payload, params)

  defp validate_invoice_id(%{path_params: %{"id" => id}} = conn, _opts) do
    case Ecto.UUID.dump(id) do
      {:ok, _} -> conn
      :error -> conn |> ResponseHelpers.not_found("Invoice not found") |> halt()
    end
  end

  @doc "Read the persisted payment state separately from the approval status."
  def settlement(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id

    case Invoice
         |> filter(id == ^id)
         |> Ash.read_one(actor: conn.assigns.actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Invoice not found"}}

      {:ok, invoice} ->
        paid = invoice.amount_paid || Decimal.new(0)

        # Marking a draft paid closes its balance without recording a receipt.
        due =
          if invoice.payment_status == :paid,
            do: Decimal.new(0),
            else: invoice.balance_due || Decimal.sub(invoice.total_amount, paid)

        json(conn, %{
          "object" => "invoice_settlement",
          "id" => invoice.id,
          "data" => %{
            "document_number" => invoice.document_number,
            "customer_id" => invoice.customer_id,
            "approval_status" => invoice.approval_status,
            "payment_status" => invoice.payment_status,
            "currency" => invoice.currency,
            "total_amount" => Decimal.to_string(invoice.total_amount, :normal),
            "amount_paid" => Decimal.to_string(paid, :normal),
            "balance_due" => Decimal.to_string(due, :normal),
            "updated_at" => H.format_datetime(invoice.updated_at)
          }
        })

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch invoice settlement"}}
    end
  end

  @doc "Submit and approve an existing, reviewed draft as one authenticated command."
  def post_draft(conn, %{"id" => id, "expected_updated_at" => expected})
      when is_binary(expected) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor

    with {:ok, invoice} when not is_nil(invoice) <-
           Invoice |> filter(id == ^id) |> Ash.read_one(actor: actor, tenant: tenant.id),
         :ok <- check_post(tenant, invoice, expected),
         {:ok, provenance} <- actor_provenance(conn, :post, target_document_id: invoice.id),
         {:ok, approved} <-
           InvoiceWorkflow.post(tenant, invoice,
             actor: actor,
             actor_provenance: provenance,
             quarantine?: false
           ) do
      render_invoice(conn, :ok, tenant.id, actor, approved.id)
    else
      {:ok, nil} ->
        {:error, {:not_found, "Invoice not found"}}

      {:error, {:conflict, _} = error} ->
        {:error, error}

      {:error, {:invalid_idempotency_key, _} = error} ->
        {:error, error}

      {:error, {:invoice_post_command_terminal, :partial, _}} ->
        {:error,
         {:conflict,
          "Submission succeeded but approval failed. Inspect the invoice before continuing."}}

      {:error, {:invoice_post_command_terminal, _, reason}} ->
        semantic_action_error(reason, :post)

      {:error, reason} ->
        semantic_action_error(reason, :post)
    end
  end

  def post_draft(_conn, _params),
    do:
      {:error,
       {:invalid_payload, %{"expected_updated_at" => "Use the reviewed invoice timestamp"}}}

  defp check_post(tenant, invoice, expected) do
    cond do
      Backfill.ApprovalSettings.requires_approval?(tenant, "invoice") ->
        {:error, {:conflict, "This company requires separate submission and approval"}}

      invoice.approval_status != :draft or H.format_datetime(invoice.updated_at) != expected ->
        {:error, {:conflict, "The reviewed draft has changed. Fetch the current invoice."}}

      true ->
        :ok
    end
  end

  @doc """
  POST /v1/invoices/:id/submit

  Submits an invoice for approval.
  """
  def submit(conn, %{"id" => id}) do
    semantic_action(conn, id, :submit)
  end

  @doc """
  POST /v1/invoices/:id/approve

  Approves a pending invoice.
  """
  def approve(conn, %{"id" => id, "expected_revision" => revision}) do
    actor = conn.assigns.actor

    with {:ok, provenance} <- actor_provenance(conn, :approve, target_document_id: id),
         {:ok, updated} <- InvoiceApproval.approve(actor, id, revision, provenance) do
      render_invoice(conn, :ok, actor.tenant.id, actor, updated.id)
    else
      {:error, :missing_invoice} ->
        {:error, {:not_found, "Invoice not found"}}

      {:error, :approval_forbidden} ->
        ResponseHelpers.unauthorized(conn)

      {:error, :stale_review} ->
        {:error,
         {:conflict, "Review the current pending invoice and open period before approving."}}

      {:error, reason} ->
        semantic_action_error(reason, :approve)
    end
  end

  def approve(conn, %{"id" => id}) do
    semantic_action(conn, id, :approve)
  end

  # Include authorization failures and replays. Mint our own correlation ID
  # so neither a caller-provided ID nor any financial fields enter this event.
  defp audit_reviewed_approval(conn, _) do
    client = conn.assigns.api_client

    if client.profile == "operator" or Map.has_key?(conn.params, "expected_revision") do
      correlation = Plug.RequestId.generate()

      conn
      |> put_resp_header("x-request-id", correlation)
      |> register_before_send(fn response ->
        Audit.log(client.tenant_id, %{
          actor_type: "api_client",
          actor_id: client.id,
          action: "invoice.direct_approval",
          summary: "Direct invoice approval",
          metadata: %{outcome: approval_outcome(response), correlation_id: correlation}
        })

        response
      end)
    else
      conn
    end
  end

  defp approval_outcome(%{status: 200} = response) do
    if get_resp_header(response, "idempotency-replayed") == ["true"],
      do: "replayed",
      else: "approved"
  end

  defp approval_outcome(%{status: code}) when code in [401, 403], do: "denied"
  defp approval_outcome(%{status: 409}), do: "conflict"
  defp approval_outcome(_), do: "failed"

  defp reviewed_approval(conn, _) do
    restricted = conn.assigns.actor.bookkeeping_operation == :invoice_approve
    revision = Map.get(conn.body_params, "expected_revision")

    cond do
      restricted and get_req_header(conn, "idempotency-key") == [] ->
        approval_error(
          conn,
          {:invalid_idempotency_key, "An Idempotency-Key is required for approval"}
        )

      not restricted and not Map.has_key?(conn.params, "expected_revision") ->
        conn

      is_binary(revision) and revision == conn.params["expected_revision"] and
          Regex.match?(~r/\A[0-9a-f]{64}\z/, revision) ->
        conn

      true ->
        approval_error(
          conn,
          {:invalid_payload, %{"expected_revision" => "Use the reviewed invoice revision"}}
        )
    end
  end

  defp approval_error(conn, error),
    do: conn |> FallbackController.call({:error, error}) |> halt()

  @doc """
  POST /v1/invoices/:id/reject

  Rejects a pending invoice.
  """
  def reject(conn, %{"id" => id}) do
    semantic_action(conn, id, :reject)
  end

  @doc """
  POST /v1/invoices/:id/void

  Voids an invoice.
  """
  def void(conn, %{"id" => id}) do
    semantic_action(conn, id, :void)
  end

  @doc """
  POST /v1/invoices/:id/mark_paid

  Marks an invoice as paid.
  """
  def mark_paid(conn, %{"id" => id}) do
    semantic_action(conn, id, :mark_paid)
  end

  @doc """
  POST /v1/invoices/:id/confirm

  Deprecated alias for `POST /v1/invoices/:id/mark_paid`.
  """
  def confirm(conn, %{"id" => id}) do
    semantic_action(conn, id, :mark_paid, :confirm)
  end

  @doc """
  DELETE /v1/invoices/:id

  Tombstones an invoice without physically destroying canonical state.
  """
  def delete(conn, %{"id" => id}) do
    semantic_action(conn, id, :delete)
  end

  defp semantic_action(conn, id, action, route_action \\ nil) do
    tenant = conn.assigns.current_tenant
    actor = conn.assigns.actor
    route_action = route_action || action

    with {:invoice, {:ok, %Invoice{} = invoice}} <-
           {:invoice,
            Invoice
            |> filter(id == ^id)
            |> Ash.read_one(actor: actor, tenant: tenant.id)},
         {:ok, provenance} <-
           actor_provenance(conn, route_action, target_document_id: invoice.id),
         {:ok, updated} <-
           InvoiceWorkflow.perform_action(tenant, invoice, action,
             actor: actor,
             actor_provenance: provenance,
             quarantine?: false
           ) do
      case action do
        :delete ->
          conn
          |> put_status(:ok)
          |> json(H.serialize_deleted_object(updated.id, @object_name, :tombstoned))

        _lifecycle_action ->
          render_invoice(conn, :ok, tenant.id, actor, updated.id)
      end
    else
      {:invoice, {:ok, nil}} ->
        {:error, {:not_found, "Invoice not found"}}

      {:invoice, {:error, _reason}} ->
        {:error, {:server_error, "Failed to fetch invoice"}}

      {:error, {:invalid_idempotency_key, _message} = error} ->
        {:error, error}

      {:error, reason} ->
        semantic_action_error(reason, action)
    end
  end

  defp semantic_action_error(reason, action) do
    case SettlementErrors.fetch(reason) do
      {:ok, error} -> {:error, error}
      :error -> unclassified_semantic_action_error(reason, action)
    end
  end

  defp unclassified_semantic_action_error(%PeriodClosedError{} = error, _action),
    do: {:error, error}

  defp unclassified_semantic_action_error(:invoice_action_state_invalid, action),
    do: {:error, {:conflict, "Invoice cannot #{action} from its current lifecycle state"}}

  defp unclassified_semantic_action_error(:resource_head_missing, _action),
    do: {:error, {:conflict, "Invoice action requires an exact current canonical version head"}}

  defp unclassified_semantic_action_error(reason, _action)
       when reason in [
              :resource_update_target_missing,
              :resource_update_locator_missing,
              :resource_update_target_mismatch,
              :resource_update_target_ambiguous,
              :resource_head_integrity_invalid,
              :expected_base_reference_invalid,
              :expected_base_content_hash_mismatch,
              :stale_expected_base
            ],
       do: {:error, {:conflict, "Invoice action target no longer matches its canonical identity"}}

  defp unclassified_semantic_action_error(:invoice_action_identity_mismatch, _action),
    do: {:error, {:conflict, "Idempotency-Key was already used with a different Invoice command"}}

  defp unclassified_semantic_action_error(reason, _action)
       when reason in [:group_idempotency_conflict, :event_idempotency_conflict],
       do:
         {:error,
          {:conflict, "Idempotency-Key was already used with a different Invoice command"}}

  defp unclassified_semantic_action_error({:processing_failed, detail}, _action) do
    message = inspect(detail)

    cond do
      String.contains?(message, [
        "group_idempotency_conflict",
        "event_idempotency_conflict"
      ]) ->
        {:error, {:conflict, "Idempotency-Key was already used with a different Invoice command"}}

      String.contains?(message, [
        "stale_expected_base",
        "expected_base_reference_invalid",
        "expected_base_content_hash_mismatch"
      ]) ->
        {:error, {:conflict, "Invoice changed after the action's canonical base was accepted"}}

      String.contains?(message, [
        "approval_status",
        "already voided",
        "can only"
      ]) ->
        {:error, {:conflict, "Invoice action is not legal from its current lifecycle state"}}

      String.contains?(message, [
        "authenticated_after_save_hook_unsupported",
        "hook_execution_evidence_unavailable"
      ]) ->
        {:error, {:conflict, "Invoice action hook prerequisites are not supported"}}

      true ->
        {:error, {:server_error, "Failed to record Invoice action atomically"}}
    end
  end

  defp unclassified_semantic_action_error(_reason, _action),
    do: {:error, {:server_error, "Failed to record Invoice action atomically"}}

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
            executor_id: "BackfillWeb.Api.Invoices.Controller:#{action}"
          ]

          {:ok, Keyword.merge(provenance, Keyword.take(opts, [:target_document_id]))}

        {:error, message} ->
          {:error, {:invalid_idempotency_key, message}}
      end
    else
      {:error, {:server_error, "Authenticated API request identity is required"}}
    end
  end

  defp invoice_mutation_error(reason)
       when reason in [
              :resource_update_target_missing,
              :resource_update_locator_missing,
              :resource_update_target_mismatch,
              :resource_update_target_ambiguous,
              :expected_base_reference_invalid,
              :expected_base_content_hash_mismatch
            ],
       do: {:error, {:conflict, "Invoice update target no longer matches its canonical identity"}}

  defp invoice_mutation_error(reason)
       when reason in [:resource_head_missing, :resource_head_integrity_invalid],
       do:
         {:error, {:conflict, "Invoice update requires one exact current canonical version head"}}

  defp invoice_mutation_error(reason)
       when reason in [:group_idempotency_conflict, :event_idempotency_conflict],
       do:
         {:error,
          {:conflict, "Idempotency-Key was already used with a different Invoice command"}}

  defp invoice_mutation_error({:processing_failed, detail}) do
    message = inspect(detail)

    cond do
      String.contains?(message, [
        "group_idempotency_conflict",
        "event_idempotency_conflict"
      ]) ->
        {:error, {:conflict, "Idempotency-Key was already used with a different Invoice command"}}

      String.contains?(message, [
        "stale_expected_base",
        "expected_base_reference_invalid",
        "expected_base_content_hash_mismatch"
      ]) ->
        {:error, {:conflict, "Invoice changed after the command's exact base was accepted"}}

      String.contains?(message, [
        "invoice_line_key_missing",
        "invoice_line_key_unstable",
        "invoice_line_key_duplicate",
        "invoice_account_id_required"
      ]) ->
        {:error,
         {:conflict,
          "Invoice lines require unique stable line identity and authoritative account_id values"}}

      String.contains?(message, [
        "authenticated_after_save_hook_unsupported",
        "hook_execution_evidence_unavailable"
      ]) ->
        {:error, {:conflict, "Invoice hook prerequisites are not supported"}}

      true ->
        {:error, {:server_error, "Failed to record Invoice mutation atomically"}}
    end
  end

  defp invoice_mutation_error({:invalid_resource_provenance, :invoice, _message}),
    do: {:error, {:conflict, "Invoice command provenance is invalid"}}

  defp invoice_mutation_error(reason),
    do: {:error, {:invalid_payload, H.format_ash_error(reason)}}

  defp render_invoice(conn, status, tenant_id, actor, id) do
    case Invoice
         |> filter(id == ^id)
         |> InvoicesControllerQuery.load_relationships()
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Invoice not found"}}

      {:ok, invoice} ->
        payload = InvoicesControllerPayloads.fetch_latest_payload(invoice.id, tenant_id, actor)

        conn
        |> put_status(status)
        |> json(
          H.serialize_projected_record(
            invoice,
            @object_name,
            InvoicesControllerProjection.project_invoice(invoice, payload)
          )
        )

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch invoice"}}
    end
  end
end

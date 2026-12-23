# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.InvoiceWorkflow.Lifecycle do
  @moduledoc false

  import Ecto.Query
  alias Backfill.Provenance.Codecs.Invoice, as: InvoiceCodec
  alias Backfill.Provenance.Digest
  alias Backfill.Provenance.MutationContext
  alias Backfill.Provenance.StoredIntegrity
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalMutation
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Resources.LedgerMutationGroup
  alias Backfill.TenantContext

  def action_payload(
        %MutationContext{} = context,
        invoice,
        action,
        route_action,
        event_key
      ) do
    TenantContext.with(context.tenant_id, fn ->
      Repo.with_tenant(context.tenant_id, fn ->
        do_action_payload(context, invoice, action, route_action, event_key)
      end)
    end)
  end

  defp do_action_payload(context, invoice, action, route_action, event_key) do
    mutation = find_action_mutation(context, event_key)
    action_name = Atom.to_string(action)

    case mutation do
      %CanonicalMutation{
        document_id: document_id,
        command: %{
          "semantic_action" => stored_action,
          "input_payload" => payload
        }
      }
      when document_id == invoice.id and stored_action == action_name ->
        {:ok, Map.put(payload, "invoice_id", invoice.source_id),
         %{
           version_id: mutation.expected_base_version_id,
           content_hash: mutation.expected_base_content_hash,
           retry?: true
         }}

      %CanonicalMutation{document_id: document_id} when document_id != invoice.id ->
        {:error, :resource_update_target_mismatch}

      %CanonicalMutation{} ->
        {:error, :invoice_action_identity_mismatch}

      nil ->
        build_action_payload(context.tenant_id, invoice, action, route_action)
    end
  end

  def find_action_mutation(context, event_key) do
    event_scope = "#{context.idempotency_scope}:invoice"
    {_scope, event_key_hash} = Digest.idempotency(event_scope, event_key)
    group = find_actor_group(context)

    if group do
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant_id and
          mutation.mutation_group_id == ^group.id and
          mutation.event_idempotency_scope == ^event_scope and
          mutation.event_idempotency_key_hash == ^event_key_hash
      )
      |> Repo.one()
    end
  end

  defp find_actor_group(context) do
    group_attrs = MutationContext.to_group_attributes(context)

    LedgerMutationGroup
    |> where(
      [group],
      group.tenant_id == ^context.tenant_id and
        group.idempotency_scope == ^group_attrs.idempotency_scope and
        group.idempotency_key_hash == ^group_attrs.idempotency_key_hash
    )
    |> Repo.one()
  end

  defp build_action_payload(tenant_id, invoice, action, route_action) do
    locator = %{
      "connection_id" => invoice.connection_id,
      "source_id" => invoice.source_id,
      "source_system" => invoice.source_system
    }

    with {:ok, %{version: head}} <-
           StoredIntegrity.current_head(
             tenant_id,
             invoice.id,
             ["finance.invoice", "invoice"]
           ),
         {:ok, head_locator} <- invoice_target_locator(head.payload),
         ^locator <- head_locator,
         :ok <- validate_reviewed_invoice(tenant_id, invoice, route_action, head.id),
         :ok <- validate_action_state(head.payload, action, route_action) do
      payload =
        head.payload
        |> Map.put("invoice_id", invoice.source_id)
        |> Map.put("source_id", invoice.source_id)
        |> Map.put("source_system", invoice.source_system)
        |> Map.put("connection_id", invoice.connection_id)
        |> apply_action(action)

      {:ok, payload, base_reference(head)}
    else
      {:error, :stored_history_missing} -> {:error, :resource_head_missing}
      {:error, :invoice_action_state_invalid} = error -> error
      {:error, :stale_expected_base} = error -> error
      {:error, :resource_update_target_mismatch} = error -> error
      {:error, _integrity_reason} -> {:error, :resource_head_integrity_invalid}
      _locator_mismatch -> {:error, :resource_update_target_mismatch}
    end
  end

  # Check the reviewed record after choosing the head. A later edit fails the
  # writer's base check, and a replay uses the original mutation above.
  defp validate_reviewed_invoice(tenant_id, invoice, action, version_id)
       when action in [:post, :submit, :approve] do
    reviewed_id = Map.get(invoice.__metadata__, :reviewed_version_id, version_id)

    updated_at =
      Repo.one(
        from(i in Invoice,
          where: i.tenant_id == ^tenant_id and i.id == ^invoice.id,
          select: i.updated_at
        )
      )

    if reviewed_id == version_id and updated_at == invoice.updated_at,
      do: :ok,
      else: {:error, :stale_expected_base}
  end

  defp validate_reviewed_invoice(_tenant_id, _invoice, _action, _version_id), do: :ok

  defp invoice_target_locator(payload) do
    {:ok, payload |> InvoiceCodec.normalize_payload() |> InvoiceCodec.target_locator!()}
  rescue
    ArgumentError -> {:error, :resource_update_target_mismatch}
  end

  defp validate_action_state(payload, action, route_action) do
    status = Map.get(payload, "approval_status") || Map.get(payload, "status")
    validate_action_status(status, action, route_action)
  end

  # These preflight rules mirror the Invoice Ash action guards for
  # submit/approve/reject/void and preserve the REST API's draft-only
  # mark-paid contract. The Ash actions remain the final transactional
  # authority; update this gate with them whenever either contract changes.
  defp validate_action_status(status, :submit, _route_action)
       when status in ["draft", :draft],
       do: :ok

  defp validate_action_status(status, action, _route_action)
       when status in ["pending_approval", :pending_approval] and action in [:approve, :reject],
       do: :ok

  defp validate_action_status(status, action, _route_action)
       when not is_nil(status) and status not in ["void", :void] and
              action in [:void, :delete],
       do: :ok

  defp validate_action_status(status, :mark_paid, :bulk_mark_paid)
       when not is_nil(status) and status not in ["void", :void],
       do: :ok

  defp validate_action_status(status, :mark_paid, _route_action)
       when status in ["draft", :draft],
       do: :ok

  defp validate_action_status(_status, _action, _route_action),
    do: {:error, :invoice_action_state_invalid}

  defp apply_action(payload, :submit) do
    payload
    |> Map.put("approval_status", "pending_approval")
    |> Map.put("status", "pending_approval")
  end

  defp apply_action(payload, :approve) do
    payload
    |> Map.put("approval_status", "approved")
    |> Map.put("status", "approved")
  end

  defp apply_action(payload, :reject) do
    payload
    |> Map.put("approval_status", "rejected")
    |> Map.put("status", "rejected")
  end

  defp apply_action(payload, action) when action in [:void, :delete] do
    payload
    |> Map.put("approval_status", "void")
    |> Map.put("status", "void")
  end

  defp apply_action(payload, :mark_paid), do: Map.put(payload, "payment_status", "paid")

  def base_reference(version) do
    %{
      version_id: version.id,
      content_hash: InvoiceCodec.content_hash(version),
      retry?: false
    }
  end
end

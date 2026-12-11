# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.BankTransferWorkflow do
  @moduledoc """
  Canonical BankTransfer workflow.

  Authenticated ordinary commands bind one transfer root to its exact tenant,
  locator, current head, and authoritative account UUIDs. Bank-linked creation,
  repost, unpost, detector, and matcher hosts remain separate automation contracts;
  payload data cannot promote those hosts into trusted causation.
  """

  import Ecto.Query

  alias Backfill.Domains.Banking
  alias Backfill.Inbound.AccountRefs
  alias Backfill.Inbound.Finance.{BankTransferReactor, ReactorHelpers}
  alias Backfill.Money.Currency
  alias Backfill.Platform.ConnectionDefaults

  alias Backfill.Provenance.{
    Digest,
    DocumentTypeTransition,
    MutationContext,
    MutationEventContext,
    ResourcePropagation,
    StoredIntegrity
  }

  alias Backfill.Provenance.Codecs.BankTransfer, as: BankTransferCodec
  alias Backfill.Provenance.ResourceWriter
  alias Backfill.Provenance.Specs.BankTransfer, as: BankTransferSpec
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, LedgerMutationGroup}
  alias Backfill.Resources.Finance.BankTransfer
  alias Backfill.TenantContext

  @document_type BankTransferSpec.document_type()
  @semantic_actions [:approve, :void, :delete]
  @bulk_actions [:approve, :void]
  @untrusted_causal_fields [
    {"bank_transaction_id", :bank_transaction_id},
    {"posting_attempt_id", :posting_attempt_id},
    {"transfer_pair_id", :transfer_pair_id},
    {"causation_mutation_id", :causation_mutation_id},
    {"root_mutation_id", :root_mutation_id},
    {"mutation_group_id", :mutation_group_id}
  ]

  def process(tenant, params, opts \\ []) do
    params = BankTransferCodec.normalize_payload(params)

    with :ok <- validate_ordinary_payload(tenant, params) do
      case Keyword.pop(opts, :actor_provenance) do
        {nil, opts} ->
          ReactorHelpers.process_with_reactor(
            BankTransferReactor,
            tenant,
            params,
            "inbound.bank_transfer",
            opts
          )

        {actor_provenance, opts} ->
          process_actor_command(tenant, params, actor_provenance, opts)
      end
    end
  end

  def update(bank_transfer, attrs, opts \\ []) do
    with :ok <-
           validate_ordinary_payload(
             Keyword.get(opts, :tenant) || bank_transfer.tenant_id,
             attrs,
             bank_transfer
           ) do
      ReactorHelpers.update_document(bank_transfer, attrs, @document_type, opts)
    end
  end

  def approve(bank_transfer, opts \\ []) do
    attrs = %{approved_by: ReactorHelpers.approval_actor_label(opts)}
    ReactorHelpers.mutate_document(bank_transfer, attrs, :approve, opts)
  end

  def void(bank_transfer, opts \\ []) do
    ReactorHelpers.mutate_document(bank_transfer, %{}, :void, opts)
  end

  def delete(bank_transfer, opts \\ []) do
    ReactorHelpers.delete_or_void_document(bank_transfer, @document_type, opts)
  end

  @doc "Runs one authenticated BankTransfer lifecycle command through the atomic writer."
  def perform_action(tenant, bank_transfer, action, opts \\ [])

  def perform_action(tenant, %BankTransfer{} = bank_transfer, action, opts)
      when action in @semantic_actions and is_list(opts) do
    target_document_id = bank_transfer.id

    with {:context, false} <-
           {:context,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:tenant, true} <- {:tenant, bank_transfer.tenant_id == tenant.id},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         ^action <- Keyword.get(provenance, :action),
         ^target_document_id <- Keyword.get(provenance, :target_document_id),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, mutation_context} <- action_context(opts, provenance, action, command_key),
         event_key = Keyword.get(provenance, :event_idempotency_key, command_key),
         {:ok, payload, accepted_base} <-
           action_payload(mutation_context, bank_transfer, action, event_key, opts),
         actor_event = %{
           command_action: action,
           semantic_action: action,
           event_key: event_key,
           target_document_id: bank_transfer.id,
           mutation_context: mutation_context,
           accepted_base: accepted_base
         },
         {:ok, result} <- bind_and_run_actor_event(tenant, payload, actor_event, opts),
         {:ok, updated} <-
           Banking.get_bank_transfer(result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok, updated}
    else
      {:context, true} -> {:error, :bank_transfer_provenance_context_conflict}
      {:tenant, false} -> {:error, :tenant_mismatch}
      :error -> {:error, :bank_transfer_actor_provenance_required}
      {:error, _reason} = error -> error
      _identity_mismatch -> {:error, :bank_transfer_action_identity_mismatch}
    end
  end

  def perform_action(_tenant, _bank_transfer, _action, _opts),
    do: {:error, :bank_transfer_action_invalid}

  @doc "Runs one authenticated list bulk command in one deterministically ordered group."
  def perform_bulk_action(tenant, bank_transfers, action, opts \\ [])

  def perform_bulk_action(tenant, bank_transfers, action, opts)
      when is_list(bank_transfers) and action in @bulk_actions and is_list(opts) do
    route_action = if action == :approve, do: :bulk_approve, else: :bulk_void

    with {:selection, [_ | _] = sorted} <-
           {:selection, Enum.sort_by(bank_transfers, & &1.id)},
         {:duplicates, false} <-
           {:duplicates, length(sorted) != length(Enum.uniq_by(sorted, & &1.id))},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:surface, :ui} <- {:surface, Keyword.get(provenance, :surface)},
         {:route_action, ^route_action} <-
           {:route_action, Keyword.get(provenance, :action)},
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         target_ids = Enum.map(sorted, & &1.id),
         intent_digest =
           Digest.component("bank-transfer-bulk-command", %{
             "action" => Atom.to_string(action),
             "target_ids" => target_ids
           }),
         provenance =
           provenance
           |> Keyword.put(:correlation_id, intent_digest)
           |> Keyword.put(:idempotency_scope, "bank_transfer:ui:bulk"),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :bank_transfer,
             Keyword.get(opts, :actor),
             :ui,
             route_action,
             command_key,
             provenance
           ),
         {:ok, _group} <- BankTransferSpec.writer().begin_group(mutation_context),
         results <-
           run_bulk_targets(
             tenant,
             sorted,
             action,
             route_action,
             command_key,
             mutation_context,
             opts
           ),
         {:ok, group} <- finalize_bulk_group(mutation_context, results) do
      success_count = Enum.count(results, &match?(%{result: {:ok, _}}, &1))
      failure_count = length(results) - success_count

      {:ok,
       %{
         action: action,
         results: results,
         success_count: success_count,
         failure_count: failure_count,
         group_id: group.id,
         group_status: bulk_group_status(success_count, failure_count)
       }}
    else
      {:selection, []} -> {:error, :bank_transfer_bulk_selection_required}
      {:duplicates, true} -> {:error, :bank_transfer_bulk_selection_duplicate}
      {:surface, _surface} -> {:error, :bank_transfer_bulk_surface_invalid}
      {:route_action, _action} -> {:error, :bank_transfer_action_identity_mismatch}
      :error -> {:error, :bank_transfer_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  def perform_bulk_action(_tenant, _bank_transfers, _action, _opts),
    do: {:error, :bank_transfer_bulk_action_invalid}

  defp run_bulk_targets(
         tenant,
         bank_transfers,
         action,
         route_action,
         command_key,
         mutation_context,
         opts
       ) do
    bank_transfers
    |> Enum.with_index(1)
    |> Enum.map(fn {bank_transfer, ordinal} ->
      event_key = "#{command_key}:#{action}:#{bank_transfer.id}"

      result =
        with {:tenant, true} <- {:tenant, bank_transfer.tenant_id == tenant.id},
             {:ok, authorized} <-
               Banking.get_bank_transfer(bank_transfer.id,
                 tenant: tenant.id,
                 actor: Keyword.get(opts, :actor)
               ),
             {:ok, payload, accepted_base} <-
               action_payload(mutation_context, authorized, action, event_key, opts),
             actor_event = %{
               command_action: route_action,
               semantic_action: action,
               event_key: event_key,
               target_document_id: authorized.id,
               mutation_context: mutation_context,
               accepted_base: accepted_base
             },
             {:ok, effect} <-
               bind_and_run_actor_event(
                 tenant,
                 payload,
                 actor_event,
                 Keyword.put(opts, :finalize_mutation_group?, false)
               ) do
          {:ok, effect}
        else
          {:tenant, false} -> {:error, :tenant_mismatch}
          {:error, _reason} = error -> error
        end

      %{
        target_id: bank_transfer.id,
        target_ordinal: ordinal,
        event_key: event_key,
        result: result
      }
    end)
  end

  defp finalize_bulk_group(context, results) do
    success_count = Enum.count(results, &match?(%{result: {:ok, _}}, &1))
    failure_count = length(results) - success_count

    BankTransferSpec.writer().finalize_group(
      context,
      bulk_group_status(success_count, failure_count)
    )
  end

  defp bulk_group_status(_success_count, 0), do: :committed
  defp bulk_group_status(0, _failure_count), do: :failed
  defp bulk_group_status(_success_count, _failure_count), do: :partial

  defp process_actor_command(tenant, params, actor_provenance, opts)
       when is_list(actor_provenance) and is_map(params) do
    with false <-
           Keyword.has_key?(opts, :mutation_context) or
             Keyword.has_key?(opts, :mutation_event),
         {:ok, surface} <- Keyword.fetch(actor_provenance, :surface),
         {:ok, action} <- Keyword.fetch(actor_provenance, :action),
         {:ok, command_key} <- Keyword.fetch(actor_provenance, :idempotency_key),
         {:ok, target_document_id} <- update_target(action, actor_provenance),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :bank_transfer,
             Keyword.get(opts, :actor),
             surface,
             action,
             command_key,
             actor_provenance
           ) do
      payload =
        params
        |> put_source_identity(action, surface, command_key)
        |> force_create_lifecycle(action)
        |> put_connection_identity(action, surface, tenant)

      actor_event = %{
        command_action: action,
        semantic_action: nil,
        event_key: command_key,
        target_document_id: target_document_id,
        mutation_context: mutation_context,
        accepted_base: nil
      }

      case action do
        :create -> run_create_actor_event(tenant, payload, actor_event, opts)
        :update -> bind_and_run_actor_event(tenant, payload, actor_event, opts)
      end
    else
      true -> {:error, :bank_transfer_provenance_context_conflict}
      :error -> {:error, :bank_transfer_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  defp process_actor_command(_tenant, _params, _actor_provenance, _opts),
    do: {:error, :bank_transfer_actor_provenance_required}

  defp run_create_actor_event(tenant, payload, actor_event, opts) do
    case provenance_event_context(
           actor_event.mutation_context,
           payload,
           actor_event.event_key,
           nil
         ) do
      {:ok, %MutationEventContext{expected_base_version_id: nil} = mutation_event} ->
        run_actor_event_with_context(tenant, payload, actor_event, mutation_event, opts)

      {:ok, %MutationEventContext{}} ->
        {:error, :bank_transfer_create_locator_conflict}

      {:error, {:resource_document_type_transition_required, _legacy, @document_type}} ->
        {:error, :bank_transfer_create_locator_conflict}

      {:error, _reason} = error ->
        error
    end
  end

  defp bind_and_run_actor_event(tenant, payload, actor_event, opts) do
    case ResourcePropagation.bind_update_target(
           :bank_transfer,
           tenant.id,
           payload,
           actor_event.target_document_id
         ) do
      {:ok, %{base: base}} ->
        with :ok <- validate_binding_base(actor_event.accepted_base, base) do
          run_actor_event(tenant, payload, actor_event, opts)
        end

      {:transition_required, _binding} ->
        transition_and_run_actor_event(tenant, payload, actor_event, opts)

      {:error, _reason} = error ->
        error
    end
  end

  defp transition_and_run_actor_event(tenant, payload, actor_event, opts) do
    ResourceWriter.with_transition_transaction(opts, fn transaction_opts ->
      run_after_transition_binding(tenant, payload, actor_event, transaction_opts)
    end)
  end

  defp run_after_transition_binding(tenant, payload, actor_event, opts) do
    case ResourcePropagation.bind_update_target(
           :bank_transfer,
           tenant.id,
           payload,
           actor_event.target_document_id
         ) do
      {:ok, %{base: base}} ->
        with :ok <- validate_binding_base(actor_event.accepted_base, base) do
          run_actor_event(tenant, payload, actor_event, opts)
        end

      {:transition_required, %{from_document_type: legacy_type}} ->
        transition_legacy_head(tenant, payload, legacy_type, actor_event, opts)

      {:error, _reason} = error ->
        error
    end
  end

  defp transition_legacy_head(tenant, payload, legacy_type, actor_event, opts) do
    transition_key = "#{actor_event.event_key}:document-type-transition"

    with {:ok, transition_event} <-
           DocumentTypeTransition.event_context(
             actor_event.mutation_context,
             actor_event.target_document_id,
             legacy_type,
             transition_key
           ),
         :ok <- validate_event_base(actor_event.accepted_base, transition_event),
         {:ok, %{version: transition_version}} <-
           DocumentTypeTransition.transition(
             tenant,
             actor_event.target_document_id,
             legacy_type,
             actor_event.mutation_context,
             transition_event,
             actor: Keyword.get(opts, :actor),
             finalize_group?: false
           ) do
      run_actor_event(
        tenant,
        payload,
        %{actor_event | accepted_base: base_reference(transition_version)},
        opts
      )
    end
  end

  defp run_actor_event(tenant, payload, actor_event, opts) do
    with {:ok, mutation_event} <-
           provenance_event_context(
             actor_event.mutation_context,
             payload,
             actor_event.event_key,
             actor_event.target_document_id
           ),
         :ok <- validate_event_base(actor_event.accepted_base, mutation_event) do
      run_actor_event_with_context(tenant, payload, actor_event, mutation_event, opts)
    end
  end

  defp run_actor_event_with_context(tenant, payload, actor_event, mutation_event, opts) do
    ReactorHelpers.process_with_reactor(
      BankTransferReactor,
      tenant,
      payload,
      "inbound.bank_transfer",
      opts
      |> Keyword.merge(
        command_action: actor_event.command_action,
        default_connection?: false,
        mutation_context: actor_event.mutation_context,
        mutation_event: mutation_event,
        quarantine?: false
      )
      |> maybe_put_semantic_action(actor_event.semantic_action)
    )
  end

  defp provenance_event_context(context, payload, event_key, target_document_id) do
    ResourcePropagation.event_context(:bank_transfer, context, payload, event_key,
      target_document_id: target_document_id
    )
  rescue
    Ecto.MultipleResultsError -> {:error, :resource_update_target_ambiguous}
  end

  defp action_context(opts, provenance, action, command_key) do
    with {:ok, surface} <- Keyword.fetch(provenance, :surface),
         ^action <- Keyword.get(provenance, :action),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :bank_transfer,
             Keyword.get(opts, :actor),
             surface,
             action,
             command_key,
             provenance
           ) do
      {:ok, mutation_context}
    else
      :error -> {:error, :bank_transfer_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :bank_transfer_action_identity_mismatch}
    end
  end

  defp action_payload(context, bank_transfer, action, event_key, opts) do
    expected_action = Atom.to_string(action)

    TenantContext.with(context.tenant_id, fn ->
      Repo.with_tenant(context.tenant_id, fn ->
        resolve_action_payload(context, bank_transfer, action, event_key, expected_action, opts)
      end)
    end)
  end

  defp resolve_action_payload(context, bank_transfer, action, event_key, expected_action, opts) do
    case find_action_mutation(context, event_key) do
      %CanonicalMutation{
        document_id: document_id,
        command: %{"semantic_action" => stored_action, "input_payload" => payload}
      } = mutation
      when document_id == bank_transfer.id and stored_action == expected_action ->
        {:ok, payload,
         %{
           version_id: mutation.expected_base_version_id,
           content_hash: mutation.expected_base_content_hash,
           retry?: true
         }}

      %CanonicalMutation{document_id: document_id} when document_id != bank_transfer.id ->
        {:error, :resource_update_target_mismatch}

      %CanonicalMutation{} ->
        {:error, :bank_transfer_action_identity_mismatch}

      nil ->
        build_action_payload(context.tenant_id, bank_transfer, action, context, opts)
    end
  end

  defp find_action_mutation(context, event_key) do
    group_attrs = MutationContext.to_group_attributes(context)

    group =
      LedgerMutationGroup
      |> where(
        [group],
        group.tenant_id == ^context.tenant_id and
          group.idempotency_scope == ^group_attrs.idempotency_scope and
          group.idempotency_key_hash == ^group_attrs.idempotency_key_hash
      )
      |> Repo.one()

    if group do
      event_scope = "#{context.idempotency_scope}:#{BankTransferSpec.event_scope()}"
      {_scope, event_key_hash} = Digest.idempotency(event_scope, event_key)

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

  defp build_action_payload(tenant_id, bank_transfer, action, context, opts) do
    locator = %{
      "connection_id" => bank_transfer.connection_id,
      "source_id" => bank_transfer.source_id,
      "source_system" => bank_transfer.source_system
    }

    with {:ok, %{version: head}} <-
           StoredIntegrity.current_head(
             tenant_id,
             bank_transfer.id,
             [@document_type, "bank_transfer"]
           ),
         ^locator <- BankTransferCodec.target_locator!(head.payload),
         :ok <- validate_action_state(head.payload, action) do
      payload =
        head.payload
        |> Map.put("transfer_id", bank_transfer.source_id)
        |> Map.put("source_id", bank_transfer.source_id)
        |> Map.put("source_system", bank_transfer.source_system)
        |> Map.put("connection_id", bank_transfer.connection_id)
        |> apply_action(action, context, opts)

      {:ok, payload, base_reference(head)}
    else
      {:error, :stored_history_missing} -> {:error, :resource_head_missing}
      {:error, :bank_transfer_action_state_invalid} = error -> error
      {:error, _integrity_reason} -> {:error, :resource_head_integrity_invalid}
      _locator_mismatch -> {:error, :resource_update_target_mismatch}
    end
  rescue
    ArgumentError -> {:error, :resource_update_target_mismatch}
  end

  defp validate_action_state(payload, :approve) do
    if Map.get(payload, "status") in ["draft", :draft],
      do: :ok,
      else: {:error, :bank_transfer_action_state_invalid}
  end

  defp validate_action_state(payload, action) when action in [:void, :delete] do
    if Map.get(payload, "status") in ["draft", :draft, "approved", :approved],
      do: :ok,
      else: {:error, :bank_transfer_action_state_invalid}
  end

  defp apply_action(payload, :approve, context, opts) do
    payload
    |> Map.put("status", "approved")
    |> Map.put("approved_at", DateTime.to_iso8601(context.accepted_at))
    |> Map.put("approved_by", ReactorHelpers.approval_actor_label(opts))
  end

  defp apply_action(payload, action, _context, _opts) when action in [:void, :delete] do
    Map.put(payload, "status", "void")
  end

  defp base_reference(version) do
    %{
      version_id: version.id,
      content_hash: BankTransferCodec.content_hash(version),
      retry?: false
    }
  end

  defp validate_binding_base(nil, _base), do: :ok
  defp validate_binding_base(%{retry?: true}, _base), do: :ok

  defp validate_binding_base(expected, base) do
    if expected.version_id == base.id and
         expected.content_hash == BankTransferCodec.content_hash(base),
       do: :ok,
       else: {:error, :stale_expected_base}
  end

  defp validate_event_base(nil, _event), do: :ok
  defp validate_event_base(%{retry?: true}, _event), do: :ok

  defp validate_event_base(expected, event),
    do: MutationEventContext.validate_base(expected, event)

  defp update_target(:create, actor_provenance) do
    if Keyword.has_key?(actor_provenance, :target_document_id),
      do: {:error, :bank_transfer_create_target_not_allowed},
      else: {:ok, nil}
  end

  defp update_target(:update, actor_provenance) do
    case Keyword.fetch(actor_provenance, :target_document_id) do
      {:ok, id} when is_binary(id) and id != "" -> {:ok, id}
      _missing -> {:error, :bank_transfer_update_target_required}
    end
  end

  defp update_target(_action, _actor_provenance),
    do: {:error, :bank_transfer_actor_provenance_required}

  defp put_connection_identity(params, :create, surface, tenant)
       when surface in [:api, :mcp, :ui] do
    Map.put(params, "connection_id", ConnectionDefaults.ensure_api_connection_id!(tenant))
  end

  defp put_connection_identity(params, _action, _surface, _tenant), do: params

  defp put_source_identity(params, :create, surface, command_key) do
    {_scope, source_digest} =
      Digest.idempotency("bank-transfer-generated-source:#{surface}", command_key)

    source_id = "#{surface}-#{source_digest}"

    params
    |> Map.put("transfer_id", source_id)
    |> Map.put("source_id", source_id)
    |> Map.put("source_system", Atom.to_string(surface))
  end

  defp put_source_identity(params, :update, _surface, _command_key), do: params

  defp force_create_lifecycle(params, :create) do
    params
    |> Map.put("status", "draft")
    |> Map.drop(["approved_at", "approved_by"])
  end

  defp force_create_lifecycle(params, _action), do: params

  defp maybe_put_semantic_action(opts, nil), do: opts
  defp maybe_put_semantic_action(opts, action), do: Keyword.put(opts, :semantic_action, action)

  defp validate_ordinary_payload(tenant, params, fallback \\ %{}) do
    with :ok <- reject_untrusted_causation(params),
         :ok <- validate_distinct_accounts(params, fallback),
         :ok <- validate_account_refs(tenant, params, fallback),
         do: validate_currency_transfer(params, fallback)
  end

  defp reject_untrusted_causation(params) do
    metadata = Map.get(params, "metadata") || Map.get(params, :metadata) || %{}

    fields =
      Enum.filter(@untrusted_causal_fields, fn {field, atom_field} ->
        value(params, %{}, atom_field) not in [nil, ""] or
          Map.get(metadata, field) not in [nil, ""] or
          Map.get(metadata, atom_field) not in [nil, ""]
      end)

    if fields == [],
      do: :ok,
      else: {:error, :bank_transfer_bank_linked_shared_host_required}
  end

  defp validate_distinct_accounts(params, fallback) do
    from_id = value(params, fallback, :from_account_id)
    to_id = value(params, fallback, :to_account_id)

    if from_id not in [nil, ""] and from_id == to_id,
      do: {:error, {:invalid_account_refs, same_account_error(to_id)}},
      else: :ok
  end

  defp same_account_error(account_id) do
    [
      %{
        "code" => "accounts_must_be_distinct",
        "field" => "to_account_id",
        "message" => "to_account_id must differ from from_account_id: #{account_id}"
      }
    ]
  end

  defp validate_account_refs(tenant, params, fallback) do
    tenant_id = tenant_id(tenant)

    refs = [
      {"from_account_id", value(params, fallback, :from_account_id)},
      {"to_account_id", value(params, fallback, :to_account_id)},
      {"residual_account_id", value(params, fallback, :residual_account_id)}
    ]

    case AccountRefs.validate_existence(tenant_id, refs) do
      :ok -> :ok
      {:error, errors} -> {:error, {:invalid_account_refs, errors}}
    end
  end

  defp tenant_id(%{id: id}), do: id
  defp tenant_id(id), do: id

  defp validate_currency_transfer(params, fallback) do
    amount = value(params, fallback, :amount)
    destination_amount = value(params, fallback, :destination_amount)
    exchange_rate = value(params, fallback, :exchange_rate)
    source_currency = value(params, fallback, :currency)
    destination_currency = value(params, fallback, :destination_currency) || source_currency

    with :ok <- positive_decimal(amount, :amount),
         {:ok, source_currency} <- Currency.normalize_code(source_currency),
         {:ok, destination_currency} <- Currency.normalize_code(destination_currency),
         :ok <- optional_positive_decimal(exchange_rate, :exchange_rate),
         :ok <-
           validate_cross_currency_fields(
             params,
             fallback,
             source_currency,
             destination_currency,
             amount,
             destination_amount
           ) do
      :ok
    else
      {:error, {:currency_transfer, _errors}} = error -> error
      {:error, error} -> {:error, {:currency_transfer, %{currency: error.message}}}
    end
  end

  defp validate_cross_currency_fields(
         _params,
         _fallback,
         currency,
         currency,
         amount,
         destination_amount
       ) do
    cond do
      destination_amount in [nil, ""] ->
        :ok

      Decimal.equal?(decimal!(destination_amount), decimal!(amount)) ->
        :ok

      true ->
        {:error,
         {:currency_transfer,
          %{destination_amount: "must equal amount for a same-currency transfer"}}}
    end
  end

  defp validate_cross_currency_fields(
         params,
         fallback,
         _source_currency,
         _destination_currency,
         _amount,
         destination_amount
       ) do
    residual_account_id = value(params, fallback, :residual_account_id)
    residual_type = value(params, fallback, :residual_type)

    cond do
      destination_amount in [nil, ""] ->
        {:error, {:currency_transfer, %{missing_fields: ["destination_amount"]}}}

      value(params, fallback, :exchange_rate) in [nil, ""] ->
        {:error, {:currency_transfer, %{missing_fields: ["exchange_rate"]}}}

      positive_decimal(destination_amount, :destination_amount) != :ok ->
        positive_decimal(destination_amount, :destination_amount)

      residual_account_id in [nil, ""] ->
        {:error, {:currency_transfer, %{missing_fields: ["residual_account_id"]}}}

      residual_type not in ["fx", "fee", :fx, :fee] ->
        {:error, {:currency_transfer, %{invalid_residual_type: residual_type}}}

      true ->
        :ok
    end
  end

  defp positive_decimal(value, field) do
    case Decimal.cast(value) do
      {:ok, decimal} ->
        if Decimal.positive?(decimal),
          do: :ok,
          else: {:error, {:currency_transfer, %{field => "must be greater than zero"}}}

      :error ->
        {:error, {:currency_transfer, %{field => "must be a decimal"}}}
    end
  end

  defp optional_positive_decimal(value, _field) when value in [nil, ""], do: :ok
  defp optional_positive_decimal(value, field), do: positive_decimal(value, field)

  defp decimal!(value) do
    {:ok, decimal} = Decimal.cast(value)
    decimal
  end

  defp value(params, fallback, key) do
    Map.get(params, key) || Map.get(params, Atom.to_string(key)) || Map.get(fallback, key) ||
      Map.get(fallback, Atom.to_string(key))
  end
end

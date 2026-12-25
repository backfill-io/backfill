# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.BankTransactionMutationCompanion do
  @moduledoc """
  Atomic bank projection for one authenticated posting or unpost command.

  The selected registered resource remains the ResourceWriter root. This
  server-created companion validates that root against its accepted authority,
  locks the exact BankTransaction, BankAccount, Account UUID reads and selected
  resource heads, optionally composes the existing Payment/BillPayment
  application projection, and commits the bank state, edge, and immutable
  attempt in the writer's existing database transaction.

  It never selects a spec, action, target, or application from payload content.
  Unpost accepts only a persisted prior attempt and its exact edge; document
  type and chronology are deliberately not discovery authorities.
  """

  import Ecto.Query

  alias Backfill.Domains.Document

  alias Backfill.Provenance.{
    BankTransactionMutationAttempt,
    Digest,
    MutationContext,
    ResourceAtomicCompanion,
    StoredIntegrity
  }

  alias Backfill.Repo
  alias Backfill.Resources.DocumentEdge
  alias Backfill.Resources.Finance.{Account, BankAccount, BankTransaction}

  @behaviour ResourceAtomicCompanion

  @schema_version 1
  @group_kinds [:ui, :api, :mcp, :system]
  @actions [:post, :unpost]
  @inner_modules [
    Backfill.Provenance.PaymentApplication,
    Backfill.Provenance.BillPaymentApplication
  ]

  @bank_head_fields [
    :id,
    :tenant_id,
    :bank_account_id,
    :source_system,
    :source_id,
    :amount,
    :currency,
    :posted_at,
    :authorized_at,
    :description,
    :merchant_name,
    :merchant_category_code,
    :category,
    :transaction_type,
    :expense_account_id,
    :revenue_account_id,
    :transfer_account_id,
    :status,
    :reconciled_at,
    :excluded_reason,
    :canonical_document_version_id,
    :transfer_pair_id,
    :check_number,
    :reference_number,
    :running_balance,
    :raw_description,
    :metadata,
    :customer_id,
    :vendor_id,
    :inserted_at,
    :updated_at
  ]

  @bank_account_fields [
    :id,
    :tenant_id,
    :source_system,
    :source_id,
    :account_type,
    :currency,
    :gl_account_id,
    :status,
    :updated_at
  ]

  @account_fields [
    :id,
    :tenant_id,
    :connection_id,
    :source_system,
    :source_id,
    :type,
    :sub_type,
    :active,
    :slot,
    :subsidiary_id,
    :updated_at
  ]

  @enforce_keys [
    :id,
    :tenant_id,
    :group_kind,
    :action,
    :target_spec,
    :command_action,
    :item_key,
    :bank_transaction_id,
    :edge_identity,
    :source_evidence
  ]
  defstruct @enforce_keys ++
              [
                :semantic_action,
                :predecessor_attempt,
                :reverses_attempt,
                :inner_companion,
                :fault_stage
              ]

  @type t :: %__MODULE__{}

  @doc "Builds the server-owned wrapper from already authenticated reads."
  @spec new(MutationContext.t(), atom(), module(), map(), keyword()) :: t()
  def new(%MutationContext{} = context, action, target_spec, authority, opts)
      when action in @actions and is_atom(target_spec) and is_map(authority) and is_list(opts) do
    group_kind = context.group_kind
    true = group_kind in @group_kinds
    bank_head = Map.fetch!(authority, "bank_head")
    bank_transaction_id = Map.fetch!(bank_head, "id")
    item_key = Keyword.fetch!(opts, :item_key)
    command_action = Keyword.fetch!(opts, :command_action)
    semantic_action = Keyword.get(opts, :semantic_action)
    inner = Keyword.get(opts, :inner_companion)
    predecessor_attempt = Keyword.get(opts, :predecessor_attempt)
    reverses_attempt = Keyword.get(opts, :reverses_attempt)

    :ok = validate_inner(inner, context)

    application_authority = application_authority(inner)

    application_evidence =
      full_application_evidence(
        target_spec,
        application_authority,
        Keyword.get(opts, :application_payload)
      )

    state =
      authority
      |> Map.put("action", Atom.to_string(action))
      |> Map.put("attempt_id", Ecto.UUID.generate())
      |> Map.put("command_action", Atom.to_string(command_action))
      |> Map.put("group", group_authority(context))
      |> Map.put("item_key", item_key)
      |> Map.put("semantic_action", semantic_action && Atom.to_string(semantic_action))
      |> Map.put("target_document_type", target_spec.document_type())
      |> Map.put("target_locator", Keyword.fetch!(opts, :target_locator))
      |> Map.put("edge_identity", Keyword.fetch!(opts, :edge_identity))
      |> Map.put("application_authority", application_authority)
      |> Map.put("application_evidence", application_evidence)
      |> Map.put(
        "predecessor_attempt_id",
        predecessor_attempt && predecessor_attempt.id
      )
      |> Map.put("predecessor_attempt", prior_attempt_authority(predecessor_attempt))
      |> Map.put(
        "reverses_attempt_id",
        reverses_attempt && reverses_attempt.id
      )
      |> Map.put("reverses_attempt", prior_attempt_authority(reverses_attempt))

    source_evidence = %{
      "digest" => Digest.component("bank-transaction-mutation-authority", state),
      "kind" => "bank_transaction_mutation_authority",
      "schema_version" => @schema_version,
      "state" => state
    }

    %__MODULE__{
      id: state["attempt_id"],
      tenant_id: context.tenant_id,
      group_kind: group_kind,
      action: action,
      target_spec: target_spec,
      command_action: command_action,
      semantic_action: semantic_action,
      item_key: item_key,
      bank_transaction_id: bank_transaction_id,
      edge_identity: state["edge_identity"],
      predecessor_attempt: predecessor_attempt,
      reverses_attempt: reverses_attempt,
      inner_companion: inner,
      source_evidence: source_evidence,
      fault_stage: Keyword.get(opts, :fault_stage)
    }
  end

  @impl ResourceAtomicCompanion
  def source_evidence(%__MODULE__{source_evidence: evidence}), do: evidence

  @impl ResourceAtomicCompanion
  def group_kind(%__MODULE__{group_kind: group_kind}), do: group_kind

  @doc "Returns the persisted mutation group identity used when checking bank-command retries."
  def group_authority(context) do
    context
    |> MutationContext.to_group_attributes()
    |> Map.take([
      :id,
      :tenant_id,
      :group_kind,
      :initiator_kind,
      :initiator_id,
      :actor_id,
      :executor_kind,
      :executor_id,
      :executor_version,
      :executor_digest,
      :idempotency_scope,
      :idempotency_key_hash,
      :correlation_id,
      :accepted_at,
      :request_digest
    ])
    |> stringify_keys()
    |> normalize_value()
  end

  @doc "Returns an exact, canonical bank-row head suitable for accepted authority."
  def bank_head(%BankTransaction{} = transaction) do
    state = snapshot(transaction, @bank_head_fields)

    %{
      "id" => transaction.id,
      "digest" => Digest.component("bank-transaction-head", state),
      "state" => state
    }
  end

  @doc "Returns the exact bank-account read that owns a bank transaction."
  def bank_account_read(%BankAccount{} = account) do
    state = snapshot(account, @bank_account_fields)

    %{
      "id" => account.id,
      "digest" => Digest.component("bank-account-read", state),
      "state" => state
    }
  end

  @doc "Returns one UUID-addressed GL Account read; account codes are excluded."
  def account_read(%Account{} = account) do
    state = snapshot(account, @account_fields)

    %{
      "account_id" => account.id,
      "digest" => Digest.component("bank-posting-account-read", state),
      "state" => state
    }
  end

  @doc "Returns an exact selected resource head read."
  def resource_head(%{id: id, document_id: document_id, document_type: type} = version) do
    %{
      "document_id" => document_id,
      "document_type" => type,
      "version_id" => id,
      "content_hash" => StoredIntegrity.content_hash(version)
    }
  end

  @impl ResourceAtomicCompanion
  def prepare_atomic(
        %__MODULE__{} = companion,
        %MutationContext{} = context,
        %{
          event: event,
          input_payload: input_payload,
          opts: opts,
          spec: claim_spec,
          target_locator: claim_locator
        } = claim
      ) do
    state = companion.source_evidence["state"]

    with :ok <-
           validate_context(
             companion,
             context,
             claim_spec,
             claim_locator,
             input_payload,
             event,
             opts
           ),
         {:ok, transaction} <- lock_bank_transaction(companion),
         :ok <- validate_bank_head(transaction, state["bank_head"]),
         {:ok, bank_account} <-
           lock_bank_account(companion.tenant_id, transaction.bank_account_id),
         :ok <- validate_read(bank_account_read(bank_account), state["bank_account_read"]),
         :ok <- lock_and_validate_accounts(companion.tenant_id, state["account_reads"]),
         # Payment applications take invoice rows before their version locks,
         # matching direct receipts, deposit approvals and Workspace execution.
         {:ok, inner_state} <- prepare_inner(companion, context, claim),
         :ok <- lock_and_validate_resource_heads(companion.tenant_id, state["resource_heads"]),
         {:ok, edge} <- prepare_edge(companion, transaction) do
      {:ok,
       %{
         actor: Keyword.get(opts, :actor),
         bank_transaction: transaction,
         edge: edge,
         inner_state: inner_state
       }}
    end
  end

  def prepare_atomic(_companion, _context, _claim),
    do: {:error, :bank_transaction_mutation_companion_invalid}

  @impl ResourceAtomicCompanion
  def complete_atomic(
        %__MODULE__{} = companion,
        %{actor: actor, bank_transaction: transaction, edge: edge, inner_state: inner_state},
        %{mutation: mutation, version: version, document: document} = effect
      ) do
    with :ok <- validate_root_effect(companion, mutation, version, document),
         {:ok, effect} <- complete_inner(companion, inner_state, effect),
         :ok <- inject_fault(companion, :after_application),
         {:ok, edge, edge_notifications} <- project_edge(companion, edge, mutation, actor),
         :ok <- inject_fault(companion, :after_edge),
         {:ok, updated, bank_notifications} <-
           project_bank(companion, transaction, mutation, actor),
         :ok <- inject_fault(companion, :after_bank_transaction),
         {:ok, attempt} <- insert_attempt(companion, updated, edge, mutation, version),
         :ok <- inject_fault(companion, :after_attempt) do
      {:ok,
       effect
       |> Map.update(:notifications, edge_notifications ++ bank_notifications, fn notifications ->
         notifications ++ edge_notifications ++ bank_notifications
       end)
       |> Map.put(:bank_transaction, updated)
       |> Map.put(:bank_transaction_attempt, attempt)
       |> Map.put(:bank_transaction_edge, edge)}
    end
  end

  def complete_atomic(_companion, _state, _effect),
    do: {:error, :bank_transaction_mutation_companion_invalid}

  defp validate_context(
         companion,
         context,
         claim_spec,
         claim_locator,
         input_payload,
         event,
         opts
       ) do
    state = companion.source_evidence["state"]
    target = state["target"]

    expected_target_head =
      if event.expected_base_version_id do
        %{
          "document_id" => target["document_id"],
          "document_type" => get_in(target, ["head", "document_type"]),
          "version_id" => event.expected_base_version_id,
          "content_hash" => event.expected_base_content_hash
        }
      end

    expected_target_mode =
      if companion.action == :unpost,
        do: "reversal",
        else: Atom.to_string(companion.command_action)

    validation = %{
      claim_locator: claim_locator,
      claim_spec: claim_spec,
      companion: companion,
      context: context,
      expected_target_head: expected_target_head,
      expected_target_mode: expected_target_mode,
      input_payload: input_payload,
      opts: opts,
      state: state,
      target: target
    }

    with :ok <- validate_claim_context(validation),
         :ok <- validate_target_claim(validation),
         :ok <- validate_edge_and_application(validation),
         :ok <- validate_command_authority(validation),
         :ok <- validate_companion_state(validation) do
      validate_group_and_digest(validation)
    end
  end

  defp validate_claim_context(validation) do
    cond do
      validation.companion.tenant_id != validation.context.tenant_id ->
        {:error, :tenant_mismatch}

      validation.companion.group_kind != validation.context.group_kind ->
        {:error, :bank_transaction_mutation_group_kind_mismatch}

      validation.claim_spec != validation.companion.target_spec ->
        {:error, :bank_transaction_mutation_target_spec_mismatch}

      true ->
        :ok
    end
  end

  defp validate_target_claim(validation) do
    cond do
      validation.claim_locator != validation.state["target_locator"] ->
        {:error, :bank_transaction_mutation_target_locator_mismatch}

      validation.target["resource"] != Atom.to_string(validation.claim_spec.resource_id()) ->
        {:error, :bank_transaction_mutation_target_resource_mismatch}

      validation.target["mode"] != validation.expected_target_mode ->
        {:error, :bank_transaction_mutation_target_action_mismatch}

      validation.target["head"] != validation.expected_target_head ->
        {:error, :bank_transaction_mutation_target_head_mismatch}

      not valid_target_head_read?(
        validation.expected_target_head,
        validation.state["resource_heads"]
      ) ->
        {:error, :bank_transaction_mutation_target_head_read_missing}

      true ->
        :ok
    end
  end

  defp validate_edge_and_application(validation) do
    application_authority = application_authority(validation.companion.inner_companion)

    cond do
      not valid_edge_identity?(
        validation.companion,
        validation.state["edge_identity"],
        validation.claim_locator,
        validation.claim_spec,
        validation.target,
        validation.state["item"]
      ) ->
        {:error, :bank_transaction_mutation_edge_identity_mismatch}

      not valid_application_target?(
        validation.companion.inner_companion,
        validation.claim_spec
      ) ->
        {:error, :bank_transaction_application_target_mismatch}

      validation.state["application_authority"] != application_authority ->
        {:error, :bank_transaction_application_authority_mismatch}

      validation.state["application_evidence"] !=
          full_application_evidence(
            validation.claim_spec,
            application_authority,
            validation.input_payload
          ) ->
        {:error, :bank_transaction_application_evidence_mismatch}

      true ->
        :ok
    end
  end

  defp validate_command_authority(validation) do
    cond do
      not valid_attempt_chain?(validation.companion) ->
        {:error, :bank_transaction_attempt_chain_invalid}

      Keyword.get(validation.opts, :command_action) != validation.companion.command_action ->
        {:error, :bank_transaction_mutation_command_action_mismatch}

      Keyword.get(validation.opts, :semantic_action) != validation.companion.semantic_action ->
        {:error, :bank_transaction_mutation_semantic_action_mismatch}

      true ->
        :ok
    end
  end

  defp validate_companion_state(validation) do
    companion = validation.companion

    expected = %{
      "action" => Atom.to_string(companion.action),
      "attempt_id" => companion.id,
      "command_action" => Atom.to_string(companion.command_action),
      "item_key" => companion.item_key,
      "predecessor_attempt" => prior_attempt_authority(companion.predecessor_attempt),
      "predecessor_attempt_id" => attempt_id(companion.predecessor_attempt),
      "reverses_attempt" => prior_attempt_authority(companion.reverses_attempt),
      "reverses_attempt_id" => attempt_id(companion.reverses_attempt),
      "semantic_action" => optional_action(companion.semantic_action),
      "target_document_type" => validation.claim_spec.document_type()
    }

    if Enum.all?(expected, fn {field, value} -> validation.state[field] == value end),
      do: :ok,
      else: {:error, :bank_transaction_mutation_companion_state_mismatch}
  end

  defp validate_group_and_digest(validation) do
    cond do
      validation.state["group"] != group_authority(validation.context) ->
        {:error, :bank_transaction_mutation_group_authority_mismatch}

      validation.companion.source_evidence["digest"] !=
          Digest.component("bank-transaction-mutation-authority", validation.state) ->
        {:error, :bank_transaction_mutation_authority_tampered}

      true ->
        :ok
    end
  end

  defp attempt_id(nil), do: nil
  defp attempt_id(attempt), do: attempt.id

  defp optional_action(nil), do: nil
  defp optional_action(action), do: Atom.to_string(action)

  defp lock_bank_transaction(companion) do
    transaction =
      BankTransaction
      |> where(
        [transaction],
        transaction.tenant_id == ^companion.tenant_id and
          transaction.id == ^companion.bank_transaction_id
      )
      |> lock("FOR UPDATE")
      |> Repo.one()

    case {companion.action, transaction} do
      {_action, nil} ->
        {:error, :bank_transaction_dependency_missing}

      {:post, %{status: :pending, canonical_document_version_id: nil} = transaction} ->
        {:ok, transaction}

      {:unpost, %{status: status, canonical_document_version_id: version_id} = transaction}
      when status in [:posted, :reconciled] and not is_nil(version_id) ->
        {:ok, transaction}

      {:post, _transaction} ->
        {:error, :bank_transaction_not_pending}

      {:unpost, _transaction} ->
        {:error, :bank_transaction_not_posted}
    end
  end

  defp lock_bank_account(tenant_id, id) do
    BankAccount
    |> where([account], account.tenant_id == ^tenant_id and account.id == ^id)
    |> lock("FOR SHARE")
    |> Repo.one()
    |> case do
      nil -> {:error, :bank_account_dependency_missing}
      account -> {:ok, account}
    end
  end

  defp lock_and_validate_accounts(_tenant_id, []), do: :ok

  defp lock_and_validate_accounts(tenant_id, reads) when is_list(reads) do
    ids = Enum.map(reads, & &1["account_id"])

    if Enum.uniq(ids) != ids or Enum.any?(ids, &is_nil/1) do
      {:error, :bank_transaction_account_read_set_invalid}
    else
      accounts =
        Account
        |> where([account], account.tenant_id == ^tenant_id and account.id in ^ids)
        |> order_by([account], asc: account.id)
        |> lock("FOR SHARE")
        |> Repo.all()

      exact = Map.new(accounts, &{&1.id, account_read(&1)})

      if Enum.all?(reads, &(Map.get(exact, &1["account_id"]) == &1)),
        do: :ok,
        else: {:error, :bank_transaction_account_read_changed}
    end
  end

  defp lock_and_validate_accounts(_tenant_id, _reads),
    do: {:error, :bank_transaction_account_read_set_invalid}

  defp lock_and_validate_resource_heads(_tenant_id, []), do: :ok

  defp lock_and_validate_resource_heads(tenant_id, heads) when is_list(heads) do
    document_ids = Enum.map(heads, & &1["document_id"])

    with :ok <- validate_resource_document_ids(document_ids) do
      validate_resource_heads(tenant_id, heads)
    end
  end

  defp lock_and_validate_resource_heads(_tenant_id, _heads),
    do: {:error, :bank_transaction_resource_read_set_invalid}

  defp validate_resource_document_ids(document_ids) do
    if Enum.uniq(document_ids) == document_ids and Enum.all?(document_ids, &is_binary/1),
      do: :ok,
      else: {:error, :bank_transaction_resource_read_set_invalid}
  end

  defp validate_resource_heads(_tenant_id, []), do: :ok

  defp validate_resource_heads(tenant_id, [expected | rest]) do
    with :ok <- validate_resource_head(tenant_id, expected) do
      validate_resource_heads(tenant_id, rest)
    end
  end

  defp validate_resource_head(tenant_id, expected) do
    document_id = expected["document_id"]
    Repo.document_version_xact_lock(tenant_id, document_id)

    case StoredIntegrity.current_head(tenant_id, document_id, [expected["document_type"]]) do
      {:ok, %{version: version}} -> validate_exact_resource_head(version, expected)
      {:error, _reason} -> {:error, :bank_transaction_selected_head_invalid}
    end
  end

  defp validate_exact_resource_head(version, expected) do
    if resource_head(version) == expected,
      do: :ok,
      else: {:error, :bank_transaction_selected_head_changed}
  end

  defp prepare_edge(%{action: :post, predecessor_attempt: nil}, _transaction), do: {:ok, nil}

  defp prepare_edge(%{action: :post} = companion, transaction) do
    predecessor = companion.predecessor_attempt
    state = companion.source_evidence["state"]

    with :ok <- validate_predecessor_attempt(companion, predecessor, transaction),
         {:ok, edge} <- lock_predecessor_edge(companion, predecessor) do
      reuse_predecessor_edge(edge, state)
    end
  end

  defp prepare_edge(%{action: :unpost, reverses_attempt: nil}, _transaction),
    do: {:error, :bank_transaction_prior_attempt_required}

  defp prepare_edge(%{action: :unpost} = companion, _transaction) do
    prior = companion.reverses_attempt

    edge =
      DocumentEdge
      |> where(
        [edge],
        edge.tenant_id == ^companion.tenant_id and edge.id == ^prior.document_edge_id
      )
      |> lock("FOR UPDATE")
      |> Repo.one()

    case edge do
      %DocumentEdge{} -> validate_prior_edge(companion, prior, edge)
      nil -> {:error, :bank_transaction_prior_edge_missing}
    end
  end

  defp reuse_predecessor_edge(edge, state) do
    expected = %{
      edge_type: get_in(state, ["edge_identity", "edge_type"]),
      target_document_id: get_in(state, ["target", "document_id"]),
      target_document_type: get_in(state, ["edge_identity", "target_document_type"])
    }

    actual = %{
      edge_type: Atom.to_string(edge.edge_type),
      target_document_id: edge.target_document_id,
      target_document_type: edge.target_document_type
    }

    if actual == expected, do: {:ok, edge}, else: {:ok, nil}
  end

  defp validate_prior_edge(companion, prior, edge) do
    with :ok <- validate_prior_attempt_identity(companion, prior),
         :ok <- validate_prior_attempt_authority(companion, prior),
         :ok <- validate_prior_edge_identity(companion, prior, edge),
         :ok <- validate_prior_edge_authority(prior, edge),
         :ok <- validate_prior_edge_active(edge) do
      {:ok, edge}
    end
  end

  defp validate_prior_attempt_identity(companion, prior) do
    expected = %{
      action: :post,
      bank_transaction_id: companion.bank_transaction_id,
      tenant_id: companion.tenant_id
    }

    if Map.take(prior, Map.keys(expected)) == expected,
      do: :ok,
      else: {:error, :bank_transaction_prior_attempt_mismatch}
  end

  defp validate_prior_attempt_authority(companion, prior) do
    state = prior.authority["state"]
    digest = Digest.component("bank-transaction-mutation-authority", state)

    checks = [
      prior.authority_digest == prior.authority["digest"],
      prior.authority_digest == digest,
      companion.source_evidence["state"]["reverses_attempt"] == prior_attempt_authority(prior)
    ]

    if Enum.all?(checks),
      do: :ok,
      else: {:error, :bank_transaction_prior_attempt_tampered}
  end

  defp validate_prior_edge_identity(companion, prior, edge) do
    expected = %{
      edge_type: companion.edge_identity["edge_type"],
      source_document_id: companion.bank_transaction_id,
      source_document_type: "bank_transaction",
      source_ref: prior.id,
      target_document_id: prior.target_document_id,
      target_document_type: companion.edge_identity["target_document_type"]
    }

    actual = %{
      edge_type: Atom.to_string(edge.edge_type),
      source_document_id: edge.source_document_id,
      source_document_type: edge.source_document_type,
      source_ref: edge.source_ref,
      target_document_id: edge.target_document_id,
      target_document_type: edge.target_document_type
    }

    if actual == expected,
      do: :ok,
      else: {:error, :bank_transaction_prior_edge_mismatch}
  end

  defp validate_prior_edge_authority(prior, edge) do
    metadata = edge.metadata || %{}

    expected = %{
      "attempt_id" => prior.id,
      "authority_digest" => prior.authority_digest,
      "root_mutation_id" => prior.root_mutation_id,
      "target_version_id" => prior.target_version_id
    }

    if Map.take(metadata, Map.keys(expected)) == expected,
      do: :ok,
      else: {:error, :bank_transaction_prior_edge_authority_mismatch}
  end

  defp validate_prior_edge_active(edge) do
    if Map.get(edge.metadata || %{}, "application_status", "active") == "active",
      do: :ok,
      else: {:error, :bank_transaction_prior_edge_inactive}
  end

  defp validate_predecessor_attempt(companion, predecessor, transaction) do
    cond do
      predecessor.action != :unpost or predecessor.tenant_id != companion.tenant_id ->
        {:error, :bank_transaction_predecessor_attempt_mismatch}

      predecessor.bank_transaction_id != companion.bank_transaction_id ->
        {:error, :bank_transaction_predecessor_attempt_mismatch}

      predecessor.result_bank_head != bank_head(transaction) ->
        {:error, :bank_transaction_predecessor_bank_head_changed}

      companion.source_evidence["state"]["predecessor_attempt"] !=
          prior_attempt_authority(predecessor) ->
        {:error, :bank_transaction_predecessor_attempt_tampered}

      predecessor.authority_digest != predecessor.authority["digest"] or
          predecessor.authority_digest !=
            Digest.component(
              "bank-transaction-mutation-authority",
              predecessor.authority["state"]
            ) ->
        {:error, :bank_transaction_predecessor_attempt_tampered}

      true ->
        :ok
    end
  end

  defp lock_predecessor_edge(companion, predecessor) do
    edge =
      DocumentEdge
      |> where(
        [edge],
        edge.tenant_id == ^companion.tenant_id and edge.id == ^predecessor.document_edge_id
      )
      |> lock("FOR UPDATE")
      |> Repo.one()

    prior = predecessor.authority["state"]["reverses_attempt"] || %{}
    validate_predecessor_edge_lock(edge, companion, predecessor, prior)
  end

  defp validate_predecessor_edge_lock(%DocumentEdge{} = edge, companion, predecessor, prior) do
    metadata = edge.metadata || %{}

    expected = %{
      application_status: "withdrawn",
      attempt_id: prior["id"],
      authority_digest: prior["authority_digest"],
      source_document_id: companion.bank_transaction_id,
      source_ref: prior["id"],
      withdrawal_attempt_id: predecessor.id,
      withdrawal_mutation_id: predecessor.root_mutation_id
    }

    actual = %{
      application_status: metadata["application_status"],
      attempt_id: metadata["attempt_id"],
      authority_digest: metadata["authority_digest"],
      source_document_id: edge.source_document_id,
      source_ref: edge.source_ref,
      withdrawal_attempt_id: metadata["withdrawal_attempt_id"],
      withdrawal_mutation_id: metadata["withdrawal_mutation_id"]
    }

    if actual == expected,
      do: {:ok, edge},
      else: {:error, :bank_transaction_predecessor_edge_mismatch}
  end

  defp validate_predecessor_edge_lock(_edge, _companion, _predecessor, _prior),
    do: {:error, :bank_transaction_predecessor_edge_mismatch}

  defp prepare_inner(%{inner_companion: nil}, _context, _claim), do: {:ok, nil}

  defp prepare_inner(%{inner_companion: inner}, context, claim) do
    with :ok <- validate_inner(inner, context) do
      inner.__struct__.prepare_atomic(inner, context, claim)
    end
  end

  defp complete_inner(%{inner_companion: nil}, _state, effect), do: {:ok, effect}

  defp complete_inner(%{inner_companion: inner}, state, effect),
    do: inner.__struct__.complete_atomic(inner, state, effect)

  defp validate_inner(nil, _context), do: :ok

  defp validate_inner(%{__struct__: module} = inner, context) when module in @inner_modules do
    evidence = module.source_evidence(inner)

    with :ok <- ResourceAtomicCompanion.validate(inner, evidence, context),
         true <- module.group_kind(inner) == context.group_kind do
      :ok
    else
      false -> {:error, :bank_transaction_application_group_kind_mismatch}
      {:error, _reason} -> {:error, :bank_transaction_application_authority_invalid}
    end
  end

  defp validate_inner(_inner, _context),
    do: {:error, :bank_transaction_application_companion_invalid}

  defp validate_root_effect(companion, mutation, version, document) do
    state = companion.source_evidence["state"]
    selected_document_id = get_in(state, ["target", "document_id"])

    cond do
      mutation.document_type != companion.target_spec.document_type() ->
        {:error, :bank_transaction_root_document_type_mismatch}

      not root_document_matches?(mutation, version, document) ->
        {:error, :bank_transaction_root_document_mismatch}

      mutation.result_version_id != version.id ->
        {:error, :bank_transaction_root_version_mismatch}

      selected_target_mismatch?(selected_document_id, document.id) ->
        {:error, :bank_transaction_selected_target_mismatch}

      reversal_target_mismatch?(companion, document.id) ->
        {:error, :bank_transaction_reversal_target_mismatch}

      true ->
        :ok
    end
  end

  defp root_document_matches?(mutation, version, document),
    do: mutation.document_id == document.id and version.document_id == document.id

  defp selected_target_mismatch?(nil, _document_id), do: false
  defp selected_target_mismatch?(selected_id, document_id), do: selected_id != document_id

  defp reversal_target_mismatch?(%{action: :unpost} = companion, document_id),
    do: companion.reverses_attempt.target_document_id != document_id

  defp reversal_target_mismatch?(_companion, _document_id), do: false

  defp project_edge(%{action: :post} = companion, _prepared_edge, mutation, actor) do
    identity = companion.edge_identity

    attrs = %{
      tenant_id: companion.tenant_id,
      source_document_type: "bank_transaction",
      source_document_id: companion.bank_transaction_id,
      target_document_type: identity["target_document_type"],
      target_document_id: mutation.document_id,
      edge_type: String.to_existing_atom(identity["edge_type"]),
      source_system: "bank_transaction_mutation",
      source_ref: companion.id,
      metadata: %{
        "application_status" => "active",
        "authority_digest" => companion.source_evidence["digest"],
        "attempt_id" => companion.id,
        "root_mutation_id" => mutation.id,
        "target_version_id" => mutation.result_version_id
      }
    }

    case Document.create_document_edge(
           attrs,
           tenant: companion.tenant_id,
           actor: actor,
           return_notifications?: true
         ) do
      {:ok, edge, notifications} -> {:ok, edge, notifications}
      {:ok, edge} -> {:ok, edge, []}
      {:error, reason} -> {:error, {:bank_transaction_edge_failed, reason}}
    end
  end

  defp project_edge(%{action: :unpost} = companion, edge, mutation, actor) do
    metadata =
      (edge.metadata || %{})
      |> Map.put("application_status", "withdrawn")
      |> Map.put("withdrawal_attempt_id", companion.id)
      |> Map.put("withdrawal_mutation_id", mutation.id)

    case Document.update_document_edge_metadata(
           edge,
           %{metadata: metadata},
           tenant: companion.tenant_id,
           actor: actor,
           return_notifications?: true
         ) do
      {:ok, updated, notifications} -> {:ok, updated, notifications}
      {:ok, updated} -> {:ok, updated, []}
      {:error, reason} -> {:error, {:bank_transaction_edge_failed, reason}}
    end
  end

  defp project_bank(companion, transaction, mutation, _actor) do
    state = companion.source_evidence["state"]

    attrs =
      case companion.action do
        :post ->
          state["categorization"]
          |> atomize_categorization()
          |> Map.put(:status, :posted)
          |> Map.put(:canonical_document_version_id, mutation.result_version_id)
          |> Map.put(
            :metadata,
            (transaction.metadata || %{})
            |> Map.put("bank_mutation_attempt_id", companion.id)
            |> Map.put("bank_mutation_authority_digest", companion.source_evidence["digest"])
          )

        :unpost ->
          %{
            status: :pending,
            canonical_document_version_id: nil,
            metadata:
              (transaction.metadata || %{})
              |> Map.put("unposted_at", DateTime.to_iso8601(mutation.accepted_at))
              |> Map.put("bank_unpost_attempt_id", companion.id)
              |> Map.put(
                "bank_unpost_authority_digest",
                companion.source_evidence["digest"]
              )
          }
      end

    with {:ok, _result} <-
           Repo.query(
             "SELECT set_config('app.bank_transaction_mutation_projection', $1, true)",
             [companion.bank_transaction_id]
           ) do
      try do
        case transaction |> Ecto.Changeset.change(attrs) |> Repo.update() do
          {:ok, updated} -> {:ok, updated, []}
          {:error, reason} -> {:error, {:bank_transaction_projection_failed, reason}}
        end
      after
        Repo.query!(
          "SELECT set_config('app.bank_transaction_mutation_projection', '', true)",
          []
        )
      end
    end
  end

  defp insert_attempt(companion, updated, edge, mutation, version) do
    state = companion.source_evidence["state"]

    %BankTransactionMutationAttempt{
      id: companion.id,
      tenant_id: companion.tenant_id,
      bank_transaction_id: companion.bank_transaction_id,
      mutation_group_id: mutation.mutation_group_id,
      root_mutation_id: mutation.id,
      reverses_attempt_id: companion.reverses_attempt && companion.reverses_attempt.id,
      predecessor_attempt_id: companion.predecessor_attempt && companion.predecessor_attempt.id,
      action: companion.action,
      group_kind: companion.group_kind,
      item_key: companion.item_key,
      item_digest: Digest.component("bank-transaction-batch-item", state["item"]),
      authority: companion.source_evidence,
      authority_digest: companion.source_evidence["digest"],
      bank_head: state["bank_head"],
      result_bank_head: bank_head(updated),
      target_document_type: mutation.document_type,
      target_document_id: mutation.document_id,
      target_version_id: version.id,
      target_content_hash: mutation.result_content_hash,
      document_edge_id: edge.id,
      accepted_at: mutation.accepted_at
    }
    |> Repo.insert()
  end

  defp validate_bank_head(transaction, expected),
    do: validate_read(bank_head(transaction), expected)

  defp validate_read(read, read), do: :ok
  defp validate_read(_actual, _expected), do: {:error, :bank_transaction_dependency_changed}

  defp valid_edge_identity?(companion, identity, claim_locator, claim_spec, target, item)
       when is_map(identity) and is_map(target) and is_map(item) do
    target_document_type =
      claim_spec.document_type()
      |> String.replace_prefix("finance.", "")

    expected = %{
      "edge_type" => expected_edge_type(companion, claim_spec, item),
      "source_document_id" => companion.bank_transaction_id,
      "source_document_type" => "bank_transaction",
      "target_document_type" => target_document_type,
      "target_locator" => claim_locator
    }

    Map.take(identity, Map.keys(expected)) == expected
  end

  defp valid_edge_identity?(
         _companion,
         _identity,
         _claim_locator,
         _claim_spec,
         _target,
         _item
       ),
       do: false

  defp expected_edge_type(%{action: :unpost} = companion, _claim_spec, _item),
    do: get_in(companion.reverses_attempt.authority, ["state", "edge_identity", "edge_type"])

  defp expected_edge_type(_companion, claim_spec, item),
    do: created_edge_type(claim_spec.resource_id(), get_in(item, ["selection", "kind"]))

  defp created_edge_type(resource, _selection) when resource in [:payment, :bill_payment],
    do: "matches"

  defp created_edge_type(:expense, "standard"), do: "causes"
  defp created_edge_type(:expense, "expense_application"), do: "matches"

  defp created_edge_type(resource, _selection) when resource in [:deposit, :bank_transfer],
    do: "causes"

  defp created_edge_type(_resource, _selection), do: nil

  defp valid_target_head_read?(nil, _resource_heads), do: true

  defp valid_target_head_read?(target_head, resource_heads) when is_list(resource_heads),
    do: target_head in resource_heads

  defp valid_target_head_read?(_target_head, _resource_heads), do: false

  defp valid_application_target?(nil, claim_spec),
    do:
      claim_spec not in [
        Backfill.Provenance.Specs.Payment,
        Backfill.Provenance.Specs.BillPayment
      ]

  defp valid_application_target?(
         %Backfill.Provenance.PaymentApplication{},
         Backfill.Provenance.Specs.Payment
       ),
       do: true

  defp valid_application_target?(
         %Backfill.Provenance.BillPaymentApplication{},
         Backfill.Provenance.Specs.BillPayment
       ),
       do: true

  defp valid_application_target?(_inner, _claim_spec), do: false

  defp application_authority(nil), do: nil

  defp application_authority(%{__struct__: module} = inner),
    do: module.source_evidence(inner)

  defp full_application_evidence(_target_spec, nil, _payload), do: nil

  defp full_application_evidence(target_spec, authority, payload)
       when is_map(authority) and is_map(payload) do
    case target_spec.codec().application_evidence(authority, payload) do
      {:ok, evidence} -> evidence
      {:error, _reason} -> nil
    end
  end

  defp full_application_evidence(_target_spec, _authority, _payload), do: nil

  defp valid_attempt_chain?(%{
         action: :post,
         predecessor_attempt: predecessor,
         reverses_attempt: nil
       }),
       do: is_nil(predecessor) or predecessor.action == :unpost

  defp valid_attempt_chain?(%{
         action: :unpost,
         predecessor_attempt: nil,
         reverses_attempt: %BankTransactionMutationAttempt{action: :post}
       }),
       do: true

  defp valid_attempt_chain?(_companion), do: false

  defp prior_attempt_authority(nil), do: nil

  defp prior_attempt_authority(%BankTransactionMutationAttempt{} = attempt) do
    %{
      "accepted_at" => attempt.accepted_at,
      "action" => attempt.action,
      "authority_digest" => attempt.authority_digest,
      "bank_head" => attempt.bank_head,
      "bank_transaction_id" => attempt.bank_transaction_id,
      "document_edge_id" => attempt.document_edge_id,
      "group_kind" => attempt.group_kind,
      "id" => attempt.id,
      "inserted_at" => attempt.inserted_at,
      "item_digest" => attempt.item_digest,
      "item_key" => attempt.item_key,
      "mutation_group_id" => attempt.mutation_group_id,
      "predecessor_attempt_id" => attempt.predecessor_attempt_id,
      "result_bank_head" => attempt.result_bank_head,
      "reverses_attempt_id" => attempt.reverses_attempt_id,
      "root_mutation_id" => attempt.root_mutation_id,
      "target_content_hash" => attempt.target_content_hash,
      "target_document_id" => attempt.target_document_id,
      "target_document_type" => attempt.target_document_type,
      "target_version_id" => attempt.target_version_id,
      "tenant_id" => attempt.tenant_id
    }
    |> normalize_value()
  end

  defp snapshot(struct, fields) do
    struct
    |> Map.take(fields)
    |> stringify_keys()
    |> normalize_value()
  end

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp normalize_value(%Decimal{} = value),
    do: value |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp normalize_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp normalize_value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp normalize_value(%Date{} = value), do: Date.to_iso8601(value)
  defp normalize_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_value(value) when is_list(value), do: Enum.map(value, &normalize_value/1)

  defp normalize_value(value) when is_map(value) do
    Map.new(value, fn {key, nested} -> {to_string(key), normalize_value(nested)} end)
  end

  defp normalize_value(value), do: value

  defp atomize_categorization(categorization) do
    allowed = %{
      "category" => :category,
      "transaction_type" => :transaction_type,
      "expense_account_id" => :expense_account_id,
      "revenue_account_id" => :revenue_account_id,
      "transfer_account_id" => :transfer_account_id,
      "customer_id" => :customer_id,
      "vendor_id" => :vendor_id
    }

    categorization
    |> Enum.reduce(%{}, fn {key, value}, attrs ->
      case Map.get(allowed, key) do
        nil -> attrs
        field -> Map.put(attrs, field, value)
      end
    end)
  end

  defp inject_fault(
         %{bank_transaction_id: bank_transaction_id, fault_stage: {bank_transaction_id, stage}},
         stage
       ),
       do: {:error, {:bank_transaction_mutation_fault, stage}}

  defp inject_fault(%{fault_stage: stage}, stage),
    do: {:error, {:bank_transaction_mutation_fault, stage}}

  defp inject_fault(_companion, _stage), do: :ok
end

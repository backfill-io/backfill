# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.BankTransactionSuccessorService do
  @moduledoc """
  Actor-authenticated reconciliation and posted-row amendment authority.

  A companion-posted row chains from its immutable posting attempt. A legacy
  row first receives one exact, non-causal baseline. Every subsequent command
  locks the exact current head, persists one immutable root occurrence, and
  changes the bank row in the same transaction. Linked target, edge, and posting
  root identities are evidence only and never rediscovered from chronology.
  """

  import Ecto.Query

  alias Ash.Query, as: AshQuery
  alias Backfill.Actor
  alias Backfill.Domains.Banking
  require AshQuery

  alias Backfill.Provenance.{
    BankTransactionLegacyBaseline,
    BankTransactionMutationAttempt,
    BankTransactionMutationCompanion,
    BankTransactionSuccessorAttempt,
    Digest,
    MutationContext
  }

  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, LedgerMutationGroup}

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount,
    BankReconciliation,
    BankTransaction,
    Customer,
    Vendor
  }

  @actions [:reconcile, :unreconcile, :amend]
  @surfaces [:ui, :api, :mcp]
  @amendment_fields [
    :category,
    :transaction_type,
    :expense_account_id,
    :revenue_account_id,
    :transfer_account_id,
    :metadata,
    :customer_id,
    :vendor_id
  ]
  @reserved_metadata_keys ~w(
    bank_mutation_attempt_id bank_mutation_authority_digest bank_unpost_attempt_id
    bank_unpost_authority_digest bank_successor_attempt_id bank_successor_authority_digest
  )

  @doc "Marks an exact posted head reconciled through one authenticated root occurrence."
  def reconcile(%BankTransaction{} = transaction, tenant, opts),
    do: execute(transaction, :reconcile, %{}, tenant, opts)

  @doc "Returns an exact reconciled head to posted through one authenticated root occurrence."
  def unreconcile(%BankTransaction{} = transaction, tenant, opts),
    do: execute(transaction, :unreconcile, %{}, tenant, opts)

  @doc "Applies an explicit actor-selected posted-row correction without changing target linkage."
  def amend(%BankTransaction{} = transaction, attrs, tenant, opts)
      when is_map(attrs) and is_list(opts),
      do: execute(transaction, :amend, attrs, tenant, opts)

  @doc "Authenticates whether the current bank head is the latest valid successor of a post."
  def current_posting_successor?(
        %BankTransaction{} = transaction,
        %BankTransactionMutationAttempt{} = post
      ) do
    match?(
      {:ok, %BankTransactionSuccessorAttempt{}},
      current_posting_successor(transaction, post)
    )
  end

  @doc "Returns the exact authenticated successor authority followed by unpost."
  def current_posting_successor(
        %BankTransaction{} = transaction,
        %BankTransactionMutationAttempt{} = post
      ) do
    case get_in(transaction.metadata || %{}, ["bank_successor_attempt_id"]) do
      id when is_binary(id) ->
        Repo.with_tenant(
          transaction.tenant_id,
          fn -> validate_current_successor(transaction, post, id) end
        )

      _missing ->
        {:error, :bank_transaction_successor_chain_missing}
    end
  end

  defp validate_current_successor(transaction, post, id) do
    successor = successor_attempt(transaction.tenant_id, id)

    if current_successor_valid?(transaction, post, successor),
      do: {:ok, successor},
      else: {:error, :bank_transaction_successor_chain_invalid}
  end

  defp current_successor_valid?(
         transaction,
         post,
         %BankTransactionSuccessorAttempt{} = successor
       ) do
    successor.result_bank_head == BankTransactionMutationCompanion.bank_head(transaction) and
      valid_successor_chain?(transaction.tenant_id, successor, post, MapSet.new())
  end

  defp current_successor_valid?(_transaction, _post, _successor), do: false

  defp execute(transaction, action, attrs, tenant, opts) when action in @actions do
    with :ok <- validate_tenant(transaction, tenant),
         {:ok, actor} <- actor(opts),
         surface when surface in @surfaces <- Keyword.get(opts, :surface, :ui),
         {:ok, delta} <- normalize_delta(action, attrs),
         {:ok, context} <- command_context(transaction, action, delta, actor, surface, opts) do
      Repo.transaction(fn ->
        execute_transaction(transaction, action, delta, tenant, actor, context, opts)
      end)
      |> notify_transaction_result()
    else
      {:error, _reason} = error -> error
      _invalid_surface -> {:error, :bank_transaction_successor_surface_invalid}
    end
  end

  defp execute_transaction(transaction, action, delta, tenant, actor, context, opts) do
    Repo.put_tenant(tenant.id)

    result =
      with {:ok, locked} <- lock_transaction(transaction),
           {:ok, source} <- authority_source(locked, tenant.id),
           {:ok, reads} <- dependency_reads(locked, action, delta, tenant.id, opts),
           {:ok, group} <- claim_group(context),
           {:ok, retry} <- accepted_retry(group, locked, action, delta) do
        operation = %{
          action: action,
          actor: actor,
          context: context,
          delta: delta,
          group: group,
          locked: locked,
          opts: opts,
          reads: reads,
          source: source
        }

        persist_or_retry(retry, operation)
      end

    case result do
      {:ok, _updated, _notifications} = success -> success
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp persist_or_retry(%BankTransaction{} = retry, _operation), do: {:ok, retry, []}

  defp persist_or_retry(nil, operation) do
    with :ok <- validate_action_status(operation.locked, operation.action),
         :ok <- validate_linked_delta(operation.locked, operation.source, operation.delta) do
      persist_successor(operation)
    end
  end

  defp notify_transaction_result({:ok, {:ok, updated, notifications}}) do
    _ = Ash.Notifier.notify(notifications)
    {:ok, updated}
  end

  defp notify_transaction_result({:error, reason}), do: {:error, reason}

  defp persist_successor(operation) do
    attempt_id = Ecto.UUID.generate()
    effective_delta = effective_delta(operation, attempt_id)
    state = successor_state(operation, attempt_id)
    authority = successor_authority(state)

    effective_delta =
      Map.update!(effective_delta, :metadata, fn metadata ->
        Map.put(metadata, "bank_successor_authority_digest", authority["digest"])
      end)

    persist_successor_effects(operation, attempt_id, effective_delta, authority)
  end

  defp effective_delta(operation, attempt_id) do
    delta =
      case operation.action do
        :reconcile -> %{status: :reconciled, reconciled_at: operation.context.accepted_at}
        :unreconcile -> %{status: :posted, reconciled_at: nil}
        :amend -> operation.delta
      end

    metadata =
      case Map.fetch(delta, :metadata) do
        {:ok, requested} -> Map.merge(operation.locked.metadata || %{}, requested || %{})
        :error -> operation.locked.metadata || %{}
      end
      |> Map.put("bank_successor_attempt_id", attempt_id)

    Map.put(delta, :metadata, metadata)
  end

  defp successor_state(operation, attempt_id) do
    %{
      "accepted_at" => DateTime.to_iso8601(operation.context.accepted_at),
      "action" => Atom.to_string(operation.action),
      "attempt_id" => attempt_id,
      "bank_account_read" => operation.reads.bank_account_read,
      "bank_transaction_id" => operation.locked.id,
      "causation_mutation_id" => nil,
      "delta" => json_delta(operation.delta),
      "delta_reads" => operation.reads.delta_reads,
      "group" => group_evidence(operation.group),
      "linked_target" => operation.source.linked_target,
      "origin" => operation.source.origin,
      "predecessor_attempt_id" => optional_id(operation.source.predecessor),
      "prior_bank_head" => BankTransactionMutationCompanion.bank_head(operation.locked),
      "reconciliation" => operation.reads.reconciliation_read,
      "root_mutation_id" => nil
    }
  end

  defp successor_authority(state) do
    %{
      "digest" => Digest.component("bank-transaction-successor-authority", state),
      "kind" => "bank_transaction_successor_authority",
      "schema_version" => 1,
      "state" => state
    }
  end

  defp persist_successor_effects(operation, attempt_id, effective_delta, authority) do
    with {:ok, updated, bank_notifications} <- persist_bank_effect(operation, effective_delta),
         {:ok, reconciliation_notifications} <- persist_reconciliation_effect(operation),
         {:ok, _attempt} <- insert_attempt(operation, attempt_id, updated, authority),
         :ok <- inject_fault(operation.opts, :after_attempt),
         {:ok, _group} <- finalize_group(operation.group) do
      {:ok, updated, bank_notifications ++ reconciliation_notifications}
    end
  end

  defp persist_bank_effect(operation, effective_delta) do
    with :ok <- inject_fault(operation.opts, :before_bank_transaction),
         {:ok, updated, notifications} <-
           update_bank_with_projection(operation.locked, effective_delta, operation.actor),
         :ok <- inject_fault(operation.opts, :after_bank_transaction) do
      {:ok, updated, notifications}
    end
  end

  defp persist_reconciliation_effect(operation) do
    with {:ok, notifications} <-
           update_reconciliation(
             operation.reads.reconciliation,
             operation.action,
             operation.locked.id,
             operation.actor
           ),
         :ok <- inject_fault(operation.opts, :after_reconciliation) do
      {:ok, notifications}
    end
  end

  defp update_bank(transaction, attrs, actor) do
    transaction
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_context(%{private: %{bank_transaction_successor_authority?: true}})
    |> Ash.Changeset.for_update(:apply_authenticated_successor, attrs,
      actor: actor,
      tenant: transaction.tenant_id
    )
    |> Ash.update(
      actor: actor,
      tenant: transaction.tenant_id,
      return_notifications?: true
    )
    |> case do
      {:ok, updated, notifications} -> {:ok, updated, notifications}
      {:ok, updated} -> {:ok, updated, []}
      {:error, reason} -> {:error, {:bank_transaction_successor_update_failed, reason}}
    end
  end

  defp update_bank_with_projection(transaction, attrs, actor) do
    with {:ok, _result} <-
           Repo.query(
             "SELECT set_config('app.bank_transaction_mutation_projection', $1, true)",
             [transaction.id]
           ) do
      try do
        update_bank(transaction, attrs, actor)
      after
        Repo.query!(
          "SELECT set_config('app.bank_transaction_mutation_projection', '', true)",
          []
        )
      end
    end
  end

  defp insert_attempt(operation, id, updated, authority) do
    %BankTransactionSuccessorAttempt{
      id: id,
      tenant_id: operation.locked.tenant_id,
      bank_transaction_id: operation.locked.id,
      mutation_group_id: operation.group.id,
      legacy_baseline_id: optional_id(operation.source.baseline),
      posting_attempt_id: optional_id(operation.source.posting_attempt),
      predecessor_attempt_id: optional_id(operation.source.predecessor),
      action: operation.action,
      group_kind: operation.context.group_kind,
      authority: authority,
      authority_digest: authority["digest"],
      prior_bank_head: BankTransactionMutationCompanion.bank_head(operation.locked),
      result_bank_head: BankTransactionMutationCompanion.bank_head(updated),
      delta: json_delta(operation.delta),
      linked_target: operation.source.linked_target,
      accepted_at: operation.context.accepted_at
    }
    |> Repo.insert()
  end

  defp optional_id(nil), do: nil
  defp optional_id(record), do: record.id

  defp authority_source(transaction, tenant_id) do
    case get_in(transaction.metadata || %{}, ["bank_successor_attempt_id"]) do
      id when is_binary(id) ->
        with %BankTransactionSuccessorAttempt{} = predecessor <- successor_attempt(tenant_id, id),
             true <- predecessor.bank_transaction_id == transaction.id,
             true <-
               predecessor.result_bank_head ==
                 BankTransactionMutationCompanion.bank_head(transaction),
             {:ok, origin} <- successor_origin(tenant_id, predecessor),
             true <- valid_origin_successor_chain?(tenant_id, predecessor, origin, MapSet.new()) do
          {:ok,
           %{
             baseline: origin.baseline,
             linked_target: predecessor.linked_target,
             origin: origin_evidence(predecessor),
             posting_attempt: origin.posting_attempt,
             predecessor: predecessor
           }}
        else
          _invalid -> {:error, :bank_transaction_successor_chain_invalid}
        end

      _missing ->
        first_authority_source(transaction, tenant_id)
    end
  end

  defp first_authority_source(transaction, tenant_id) do
    case get_in(transaction.metadata || %{}, ["bank_mutation_attempt_id"]) do
      id when is_binary(id) ->
        with %BankTransactionMutationAttempt{} = attempt <- posting_attempt(tenant_id, id),
             true <- valid_posting_attempt?(attempt),
             true <- attempt.bank_transaction_id == transaction.id,
             true <-
               attempt.result_bank_head == BankTransactionMutationCompanion.bank_head(transaction) do
          {:ok,
           %{
             baseline: nil,
             linked_target: posting_target(attempt),
             origin: origin_evidence(attempt),
             posting_attempt: attempt,
             predecessor: nil
           }}
        else
          _invalid -> {:error, :bank_transaction_posting_authority_invalid}
        end

      _legacy ->
        with {:ok, baseline} <- legacy_baseline(transaction, tenant_id) do
          {:ok,
           %{
             baseline: baseline,
             linked_target: baseline.linked_target,
             origin: origin_evidence(baseline),
             posting_attempt: nil,
             predecessor: nil
           }}
        end
    end
  end

  defp legacy_baseline(transaction, tenant_id) do
    Repo.advisory_xact_lock(
      "bank-transaction-legacy-baseline:#{tenant_id}",
      transaction.id
    )

    existing =
      BankTransactionLegacyBaseline
      |> where(
        [baseline],
        baseline.tenant_id == ^tenant_id and baseline.bank_transaction_id == ^transaction.id
      )
      |> Repo.one()

    if existing do
      if BankTransactionLegacyBaseline.valid_authority?(existing) and
           existing.bank_head == BankTransactionMutationCompanion.bank_head(transaction),
         do: {:ok, existing},
         else: {:error, :bank_transaction_legacy_baseline_changed}
    else
      with {:ok, bank_account, account_reads} <- baseline_account_reads(transaction, tenant_id) do
        state = %{
          "account_reads" => account_reads,
          "bank_account_read" => BankTransactionMutationCompanion.bank_account_read(bank_account),
          "bank_head" => BankTransactionMutationCompanion.bank_head(transaction),
          "classification" => "legacy_unattributed",
          "linked_target" => legacy_linked_target(transaction, tenant_id),
          "tenant_id" => tenant_id
        }

        %BankTransactionLegacyBaseline{
          id: Ecto.UUID.generate(),
          tenant_id: tenant_id,
          bank_transaction_id: transaction.id,
          bank_head: state["bank_head"],
          bank_account_read: state["bank_account_read"],
          account_reads: account_reads,
          linked_target: state["linked_target"],
          classification: :legacy_unattributed,
          authority_digest: Digest.component("bank-transaction-legacy-baseline", state),
          recorded_at: DateTime.utc_now()
        }
        |> Repo.insert()
      end
    end
  end

  defp baseline_account_reads(transaction, tenant_id) do
    bank_account =
      BankAccount
      |> where(
        [account],
        account.tenant_id == ^tenant_id and account.id == ^transaction.bank_account_id
      )
      |> lock("FOR SHARE")
      |> Repo.one()

    if bank_account do
      ids = [bank_account.gl_account_id] |> Enum.reject(&is_nil/1)

      accounts =
        Account
        |> where([account], account.tenant_id == ^tenant_id and account.id in ^ids)
        |> order_by([account], asc: account.id)
        |> lock("FOR SHARE")
        |> Repo.all()

      if length(accounts) == length(ids) do
        {:ok, bank_account, Enum.map(accounts, &BankTransactionMutationCompanion.account_read/1)}
      else
        {:error, :bank_transaction_legacy_account_read_missing}
      end
    else
      {:error, :bank_transaction_legacy_bank_account_missing}
    end
  end

  defp dependency_reads(transaction, action, delta, tenant_id, opts) do
    with {:ok, bank_account, _base_reads} <- baseline_account_reads(transaction, tenant_id),
         {:ok, delta_reads} <- delta_reads(delta, tenant_id),
         {:ok, reconciliation, reconciliation_read} <-
           reconciliation_read(transaction, action, tenant_id, opts) do
      {:ok,
       %{
         bank_account_read: BankTransactionMutationCompanion.bank_account_read(bank_account),
         delta_reads: delta_reads,
         reconciliation: reconciliation,
         reconciliation_read: reconciliation_read
       }}
    end
  end

  defp reconciliation_read(_transaction, :amend, _tenant_id, opts) do
    if Keyword.has_key?(opts, :reconciliation),
      do: {:error, :bank_transaction_successor_reconciliation_forbidden},
      else: {:ok, nil, nil}
  end

  defp reconciliation_read(transaction, action, tenant_id, opts)
       when action in [:reconcile, :unreconcile] do
    case Keyword.get(opts, :reconciliation) do
      nil when action == :unreconcile ->
        open_selection_owner(transaction, tenant_id, opts[:actor])

      nil ->
        {:ok, nil, nil}

      %BankReconciliation{} = expected ->
        reconciliation =
          BankReconciliation
          |> where(
            [candidate],
            candidate.tenant_id == ^tenant_id and candidate.id == ^expected.id
          )
          |> lock("FOR UPDATE")
          |> Repo.one()

        with %BankReconciliation{} <- reconciliation,
             true <- BankReconciliation.eligible_feed_selection?(reconciliation, transaction),
             true <- reconciliation_head(reconciliation) == reconciliation_head(expected) do
          {:ok, reconciliation, reconciliation_head(reconciliation)}
        else
          _invalid -> {:error, :bank_transaction_successor_reconciliation_invalid}
        end

      _invalid ->
        {:error, :bank_transaction_successor_reconciliation_invalid}
    end
  end

  defp open_selection_owner(transaction, tenant_id, actor) do
    # An API undo has no statement argument. Remove the selection from its open
    # draft in the same transaction that returns this bank row to posted.
    query =
      BankReconciliation
      |> AshQuery.filter(
        status == "in_progress" and ^transaction.id in reconciled_transaction_ids
      )
      |> AshQuery.limit(2)
      |> AshQuery.lock(:for_update)

    case Banking.list_bank_reconciliations_for_account(transaction.bank_account_id,
           tenant: tenant_id,
           actor: actor,
           authorize?: true,
           query: query
         ) do
      {:ok, []} -> {:ok, nil, nil}
      {:ok, [statement]} -> {:ok, statement, reconciliation_head(statement)}
      {:ok, _ambiguous} -> {:error, :bank_transaction_successor_reconciliation_invalid}
      {:error, error} -> {:error, error}
    end
  end

  defp reconciliation_head(reconciliation) do
    state = %{
      "bank_account_id" => reconciliation.bank_account_id,
      "id" => reconciliation.id,
      "reconciled_transaction_ids" =>
        reconciliation.reconciled_transaction_ids |> List.wrap() |> Enum.sort(),
      "status" => reconciliation.status,
      "tenant_id" => reconciliation.tenant_id,
      "transaction_count" => reconciliation.transaction_count,
      "updated_at" => reconciliation.updated_at
    }

    %{
      "digest" => Digest.component("bank-reconciliation-head", state),
      "state" => normalize_value(state)
    }
  end

  defp update_reconciliation(nil, _action, _transaction_id, _actor), do: {:ok, []}

  defp update_reconciliation(reconciliation, action, transaction_id, actor) do
    resource_action =
      case action do
        :reconcile -> :add_reconciled_transaction
        :unreconcile -> :remove_reconciled_transaction
      end

    reconciliation
    |> Ash.Changeset.for_update(resource_action, %{transaction_id: transaction_id},
      actor: actor,
      tenant: reconciliation.tenant_id
    )
    |> Ash.update(
      actor: actor,
      tenant: reconciliation.tenant_id,
      return_notifications?: true
    )
    |> case do
      {:ok, _updated, notifications} -> {:ok, notifications}
      {:ok, _updated} -> {:ok, []}
      {:error, reason} -> {:error, {:bank_transaction_successor_reconciliation_failed, reason}}
    end
  end

  defp delta_reads(delta, tenant_id) do
    account_ids =
      [:expense_account_id, :revenue_account_id, :transfer_account_id]
      |> Enum.map(&Map.get(delta, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    accounts = tenant_records(Account, account_ids, tenant_id)
    customers = tenant_records(Customer, [Map.get(delta, :customer_id)], tenant_id)
    vendors = tenant_records(Vendor, [Map.get(delta, :vendor_id)], tenant_id)

    if length(accounts) == length(account_ids) and
         length(customers) == present_count(Map.get(delta, :customer_id)) and
         length(vendors) == present_count(Map.get(delta, :vendor_id)) do
      {:ok,
       %{
         "accounts" => Enum.map(accounts, &BankTransactionMutationCompanion.account_read/1),
         "customers" => Enum.map(customers, &resource_read(&1, "customer")),
         "vendors" => Enum.map(vendors, &resource_read(&1, "vendor"))
       }}
    else
      {:error, :bank_transaction_successor_cross_tenant_dependency}
    end
  end

  defp tenant_records(_resource, [], _tenant_id), do: []
  defp tenant_records(_resource, [nil], _tenant_id), do: []

  defp tenant_records(resource, ids, tenant_id) do
    ids = Enum.reject(ids, &is_nil/1)

    resource
    |> where([record], record.tenant_id == ^tenant_id and record.id in ^ids)
    |> order_by([record], asc: record.id)
    |> lock("FOR SHARE")
    |> Repo.all()
  end

  defp resource_read(record, kind) do
    state = %{
      "id" => record.id,
      "tenant_id" => record.tenant_id,
      "updated_at" => record.updated_at
    }

    %{
      "id" => record.id,
      "digest" => Digest.component("bank-#{kind}-read", state),
      "state" => state
    }
  end

  defp legacy_linked_target(%{canonical_document_version_id: nil}, _tenant_id), do: nil

  defp legacy_linked_target(transaction, tenant_id) do
    case Repo.get(CanonicalVersion, transaction.canonical_document_version_id) do
      %CanonicalVersion{tenant_id: ^tenant_id} = version ->
        %{
          "document_id" => version.document_id,
          "document_type" => version.document_type,
          "root_mutation_id" => nil,
          "target_content_hash" => version.canonical_content_hash || version.payload_hash,
          "target_version_id" => version.id
        }

      _missing ->
        Repo.rollback(:bank_transaction_legacy_linked_target_invalid)
    end
  end

  defp posting_target(attempt) do
    %{
      "document_edge_id" => attempt.document_edge_id,
      "document_id" => attempt.target_document_id,
      "document_type" => attempt.target_document_type,
      "mutation_group_id" => attempt.mutation_group_id,
      "root_mutation_id" => attempt.root_mutation_id,
      "target_content_hash" => attempt.target_content_hash,
      "target_version_id" => attempt.target_version_id
    }
  end

  defp lock_transaction(expected) do
    locked =
      BankTransaction
      |> where(
        [transaction],
        transaction.tenant_id == ^expected.tenant_id and transaction.id == ^expected.id
      )
      |> lock("FOR UPDATE")
      |> Repo.one()

    cond do
      is_nil(locked) ->
        {:error, :bank_transaction_successor_missing}

      BankTransactionMutationCompanion.bank_head(locked) !=
          BankTransactionMutationCompanion.bank_head(expected) ->
        {:error, :bank_transaction_successor_stale_head}

      true ->
        {:ok, locked}
    end
  end

  defp validate_linked_delta(_transaction, %{posting_attempt: nil}, _delta), do: :ok

  defp validate_linked_delta(
         transaction,
         %{posting_attempt: %BankTransactionMutationAttempt{}},
         delta
       ) do
    changed_linkage_field? =
      Enum.any?(
        [:transaction_type, :expense_account_id, :revenue_account_id, :transfer_account_id],
        fn field ->
          case Map.fetch(delta, field) do
            {:ok, value} -> normalize_value(value) != normalize_value(Map.get(transaction, field))
            :error -> false
          end
        end
      )

    if changed_linkage_field?,
      do: {:error, :bank_transaction_successor_linkage_delta_forbidden},
      else: :ok
  end

  defp validate_action_status(%BankTransaction{status: :posted}, :reconcile), do: :ok
  defp validate_action_status(%BankTransaction{status: :reconciled}, :unreconcile), do: :ok

  defp validate_action_status(%BankTransaction{status: status}, :amend)
       when status in [:posted, :reconciled],
       do: :ok

  defp validate_action_status(_transaction, :reconcile),
    do: {:error, :bank_transaction_successor_reconcile_requires_posted}

  defp validate_action_status(_transaction, :unreconcile),
    do: {:error, :bank_transaction_successor_unreconcile_requires_reconciled}

  defp validate_action_status(_transaction, :amend),
    do: {:error, :bank_transaction_successor_not_posted}

  defp accepted_retry(group, transaction, action, delta) do
    attempt =
      BankTransactionSuccessorAttempt
      |> where(
        [attempt],
        attempt.tenant_id == ^transaction.tenant_id and
          attempt.mutation_group_id == ^group.id
      )
      |> Repo.one()

    validate_retry(attempt, group, transaction, action, delta)
  end

  defp validate_retry(nil, %{status: :open}, _transaction, _action, _delta), do: {:ok, nil}

  defp validate_retry(nil, _group, _transaction, _action, _delta),
    do: {:error, :bank_transaction_successor_group_status_invalid}

  defp validate_retry(attempt, _group, transaction, action, delta) do
    cond do
      not BankTransactionSuccessorAttempt.valid_authority?(attempt) ->
        {:error, :bank_transaction_successor_attempt_tampered}

      not retry_identity_matches?(attempt, action, delta) ->
        {:error, :bank_transaction_successor_idempotency_conflict}

      attempt.result_bank_head != BankTransactionMutationCompanion.bank_head(transaction) ->
        {:error, :bank_transaction_successor_retry_head_changed}

      true ->
        {:ok, transaction}
    end
  end

  defp retry_identity_matches?(attempt, action, delta),
    do: attempt.action == action and attempt.delta == json_delta(delta)

  defp claim_group(context) do
    attrs = MutationContext.to_group_attributes(context)

    Repo.advisory_xact_lock(
      "bank-transaction-successor-group:#{context.tenant_id}",
      "#{attrs.idempotency_scope}:#{attrs.idempotency_key_hash}"
    )

    group =
      LedgerMutationGroup
      |> where(
        [group],
        group.tenant_id == ^context.tenant_id and
          group.idempotency_scope == ^attrs.idempotency_scope and
          group.idempotency_key_hash == ^attrs.idempotency_key_hash
      )
      |> Repo.one()

    cond do
      is_nil(group) ->
        now = DateTime.utc_now()

        attrs
        |> Map.merge(%{status: :open, inserted_at: now, updated_at: now})
        |> then(&struct(LedgerMutationGroup, &1))
        |> Repo.insert()

      group.request_digest == attrs.request_digest ->
        {:ok, group}

      true ->
        {:error, :bank_transaction_successor_idempotency_conflict}
    end
  end

  defp finalize_group(%LedgerMutationGroup{status: :open} = group) do
    now = DateTime.utc_now()

    LedgerMutationGroup
    |> where([candidate], candidate.id == ^group.id and candidate.tenant_id == ^group.tenant_id)
    |> Repo.update_all(set: [status: :committed, finalized_at: now, updated_at: now])
    |> case do
      {1, _records} -> {:ok, %{group | status: :committed, finalized_at: now, updated_at: now}}
      _other -> {:error, :bank_transaction_successor_group_finalization_failed}
    end
  end

  defp finalize_group(%LedgerMutationGroup{status: :committed} = group), do: {:ok, group}
  defp finalize_group(_group), do: {:error, :bank_transaction_successor_group_status_invalid}

  defp command_context(transaction, action, delta, actor, surface, opts) do
    command = %{
      "action" => Atom.to_string(action),
      "bank_transaction_id" => transaction.id,
      "delta" => json_delta(delta),
      "reconciliation_id" => reconciliation_id(Keyword.get(opts, :reconciliation)),
      "surface" => Atom.to_string(surface)
    }

    scope = Keyword.get(opts, :idempotency_scope, "bank-transaction:#{surface}:#{action}")
    key = Keyword.get(opts, :idempotency_key, Digest.component("bank-successor-command", command))
    accepted = accepted_group(transaction.tenant_id, scope, key)
    release = release_identity()

    context_opts =
      [
        executor_id:
          Keyword.get(opts, :executor_id, "Backfill.Finance.BankTransactionSuccessorService"),
        executor_version: accepted_value(accepted, :executor_version, release),
        executor_digest: accepted_value(accepted, :executor_digest, release),
        idempotency_scope: scope,
        idempotency_key: key,
        correlation_id:
          Keyword.get(opts, :correlation_id, Digest.component("bank-successor-intent", command)),
        accepted_at: accepted_value(accepted, :accepted_at, DateTime.utc_now())
      ]
      |> maybe_put(:id, accepted_value(accepted, :id, nil))

    {:ok, MutationContext.for_actor(actor, surface, context_opts)}
  rescue
    error in ArgumentError ->
      {:error, {:bank_transaction_successor_context_invalid, Exception.message(error)}}
  end

  defp reconciliation_id(%BankReconciliation{id: id}), do: id
  defp reconciliation_id(_reconciliation), do: nil

  defp accepted_value(nil, _field, fallback), do: fallback
  defp accepted_value(accepted, field, fallback), do: Map.get(accepted, field) || fallback

  defp accepted_group(tenant_id, scope, key) do
    {stored_scope, key_hash} = Digest.idempotency(scope, key)

    Repo.with_tenant(tenant_id, fn ->
      LedgerMutationGroup
      |> where(
        [group],
        group.tenant_id == ^tenant_id and group.idempotency_scope == ^stored_scope and
          group.idempotency_key_hash == ^key_hash
      )
      |> Repo.one()
    end)
  end

  defp normalize_delta(:reconcile, attrs) when attrs == %{}, do: {:ok, %{}}
  defp normalize_delta(:unreconcile, attrs) when attrs == %{}, do: {:ok, %{}}

  defp normalize_delta(:amend, attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {normalize_key(key), value} end)

    cond do
      map_size(attrs) == 0 ->
        {:error, :bank_transaction_successor_delta_required}

      Enum.any?(Map.keys(attrs), &(&1 not in @amendment_fields)) ->
        {:error, :bank_transaction_successor_field_forbidden}

      not valid_metadata?(Map.get(attrs, :metadata)) ->
        {:error, :bank_transaction_successor_metadata_reserved}

      true ->
        {:ok, attrs}
    end
  end

  defp normalize_delta(_action, _attrs), do: {:error, :bank_transaction_successor_delta_invalid}

  defp valid_metadata?(nil), do: true

  defp valid_metadata?(metadata) when is_map(metadata),
    do: Enum.all?(Map.keys(metadata), &(to_string(&1) not in @reserved_metadata_keys))

  defp valid_metadata?(_metadata), do: false

  defp valid_posting_attempt?(attempt) do
    is_map(attempt.authority) and attempt.authority_digest == attempt.authority["digest"] and
      attempt.authority_digest ==
        Digest.component("bank-transaction-mutation-authority", attempt.authority["state"])
  end

  defp valid_successor_chain?(tenant_id, attempt, post, seen) do
    valid_origin_successor_chain?(
      tenant_id,
      attempt,
      %{baseline: nil, posting_attempt: post},
      seen
    )
  end

  defp valid_origin_successor_chain?(tenant_id, attempt, origin, seen) do
    cond do
      MapSet.member?(seen, attempt.id) ->
        false

      not BankTransactionSuccessorAttempt.valid_authority?(attempt) ->
        false

      not origin_ids_match?(attempt, origin) ->
        false

      attempt.linked_target != origin_linked_target(origin) ->
        false

      is_nil(attempt.predecessor_attempt_id) ->
        first_successor_matches_origin?(attempt, origin)

      true ->
        valid_predecessor_chain?(tenant_id, attempt, origin, seen)
    end
  end

  defp origin_ids_match?(attempt, origin) do
    attempt.legacy_baseline_id == optional_id(origin.baseline) and
      attempt.posting_attempt_id == optional_id(origin.posting_attempt)
  end

  defp first_successor_matches_origin?(attempt, origin) do
    attempt.prior_bank_head == origin_bank_head(origin) and
      get_in(attempt.authority, ["state", "origin"]) == origin_evidence(origin)
  end

  defp valid_predecessor_chain?(tenant_id, attempt, origin, seen) do
    predecessor = successor_attempt(tenant_id, attempt.predecessor_attempt_id)

    if predecessor_link_matches?(attempt, predecessor) do
      valid_origin_successor_chain?(
        tenant_id,
        predecessor,
        origin,
        MapSet.put(seen, attempt.id)
      )
    else
      false
    end
  end

  defp predecessor_link_matches?(attempt, %BankTransactionSuccessorAttempt{} = predecessor) do
    predecessor.result_bank_head == attempt.prior_bank_head and
      get_in(attempt.authority, ["state", "origin"]) == origin_evidence(predecessor)
  end

  defp predecessor_link_matches?(_attempt, _predecessor), do: false

  defp origin_bank_head(%{baseline: %BankTransactionLegacyBaseline{} = baseline}),
    do: baseline.bank_head

  defp origin_bank_head(%{posting_attempt: %BankTransactionMutationAttempt{} = attempt}),
    do: attempt.result_bank_head

  defp origin_linked_target(%{baseline: %BankTransactionLegacyBaseline{} = baseline}),
    do: baseline.linked_target

  defp origin_linked_target(%{posting_attempt: %BankTransactionMutationAttempt{} = attempt}),
    do: posting_target(attempt)

  defp successor_attempt(_tenant_id, nil), do: nil

  defp successor_attempt(tenant_id, id) do
    BankTransactionSuccessorAttempt
    |> where([attempt], attempt.tenant_id == ^tenant_id and attempt.id == ^id)
    |> Repo.one()
  end

  defp posting_attempt(_tenant_id, nil), do: nil

  defp posting_attempt(tenant_id, id) do
    BankTransactionMutationAttempt
    |> where([attempt], attempt.tenant_id == ^tenant_id and attempt.id == ^id)
    |> Repo.one()
  end

  defp baseline(_tenant_id, nil), do: nil

  defp baseline(tenant_id, id) do
    BankTransactionLegacyBaseline
    |> where([baseline], baseline.tenant_id == ^tenant_id and baseline.id == ^id)
    |> Repo.one()
  end

  defp successor_origin(tenant_id, %BankTransactionSuccessorAttempt{
         legacy_baseline_id: baseline_id,
         posting_attempt_id: nil
       })
       when is_binary(baseline_id) do
    case baseline(tenant_id, baseline_id) do
      %BankTransactionLegacyBaseline{} = legacy ->
        if BankTransactionLegacyBaseline.valid_authority?(legacy),
          do: {:ok, %{baseline: legacy, posting_attempt: nil}},
          else: {:error, :bank_transaction_successor_origin_invalid}

      _invalid ->
        {:error, :bank_transaction_successor_origin_invalid}
    end
  end

  defp successor_origin(tenant_id, %BankTransactionSuccessorAttempt{
         legacy_baseline_id: nil,
         posting_attempt_id: posting_id
       })
       when is_binary(posting_id) do
    case posting_attempt(tenant_id, posting_id) do
      %BankTransactionMutationAttempt{} = posting ->
        if valid_posting_attempt?(posting),
          do: {:ok, %{baseline: nil, posting_attempt: posting}},
          else: {:error, :bank_transaction_successor_origin_invalid}

      _invalid ->
        {:error, :bank_transaction_successor_origin_invalid}
    end
  end

  defp successor_origin(_tenant_id, _attempt),
    do: {:error, :bank_transaction_successor_origin_invalid}

  defp origin_evidence(%BankTransactionMutationAttempt{} = attempt),
    do: %{
      "kind" => "posting_attempt",
      "id" => attempt.id,
      "authority_digest" => attempt.authority_digest
    }

  defp origin_evidence(%BankTransactionLegacyBaseline{} = baseline),
    do: %{
      "kind" => "legacy_baseline",
      "id" => baseline.id,
      "authority_digest" => baseline.authority_digest
    }

  defp origin_evidence(%BankTransactionSuccessorAttempt{} = attempt) do
    %{
      "kind" => "successor_attempt",
      "id" => attempt.id,
      "authority_digest" => attempt.authority_digest,
      "legacy_baseline_id" => attempt.legacy_baseline_id,
      "posting_attempt_id" => attempt.posting_attempt_id
    }
  end

  defp origin_evidence(%{baseline: %BankTransactionLegacyBaseline{} = baseline}),
    do: origin_evidence(baseline)

  defp origin_evidence(%{posting_attempt: %BankTransactionMutationAttempt{} = attempt}),
    do: origin_evidence(attempt)

  defp group_evidence(group) do
    %{
      "accepted_at" => DateTime.to_iso8601(group.accepted_at),
      "actor_id" => group.actor_id,
      "group_kind" => Atom.to_string(group.group_kind),
      "id" => group.id,
      "initiator_id" => group.initiator_id,
      "initiator_kind" => Atom.to_string(group.initiator_kind),
      "origin_digest" => group.origin_digest,
      "request_digest" => group.request_digest,
      "tenant_id" => group.tenant_id
    }
  end

  defp json_delta(delta) do
    Map.new(delta, fn {key, value} -> {to_string(key), normalize_value(value)} end)
  end

  defp normalize_value(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp normalize_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp normalize_value(value) when is_atom(value), do: Atom.to_string(value)

  defp normalize_value(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), normalize_value(item)} end)

  defp normalize_value(value) when is_list(value), do: Enum.map(value, &normalize_value/1)
  defp normalize_value(value), do: value

  defp normalize_key(key) when is_atom(key), do: key

  defp normalize_key(key) when is_binary(key) do
    Enum.find(@amendment_fields, key, &(Atom.to_string(&1) == key))
  end

  defp normalize_key(key), do: key

  defp present_count(nil), do: 0
  defp present_count(_id), do: 1

  defp release_identity do
    System.get_env("BACKFILL_RELEASE_DIGEST") ||
      Application.get_env(:backfill_core, :release_digest) ||
      "backfill_core:" <> to_string(Application.spec(:backfill_core, :vsn) || "unknown")
  end

  defp actor(opts) do
    case Keyword.get(opts, :actor) do
      %Actor{} = actor -> {:ok, actor}
      _missing -> {:error, :bank_transaction_successor_actor_required}
    end
  end

  defp validate_tenant(%{tenant_id: tenant_id}, %{id: tenant_id}), do: :ok
  defp validate_tenant(_transaction, _tenant), do: {:error, :tenant_mismatch}

  defp inject_fault(opts, stage) do
    if Keyword.get(opts, :fault_stage) == stage,
      do: {:error, {:bank_transaction_successor_fault, stage}},
      else: :ok
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end

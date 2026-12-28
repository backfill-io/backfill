# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.PolicyRun do
  @moduledoc """
  Ash resource for policy execution tracking with state machine support.

  Tracks policy runs against canonical document versions.

  ## State Transitions

  Execution lifecycle (decoupled from accounting):
  - `pending` → `running` → `completed` | `failed`

  Version handling:
  - `completed` → `reversed` (when new version posts reversal)
  - `completed` → `pending_reversal` (when approval workflow creates draft reversal)
  - `pending_reversal` → `reversed` (when approval set is approved)
  - `pending` | `running` | `completed` | `pending_reversal` → `superseded` (newer version arrived)

  ## Key Design

  - `canonical_document_id` enables document-level deduplication (not version-level)
  - `posting_mode` is captured at execution time for audit trail
  - Partial unique index ensures only one active run per document/policy
  """
  use Ash.Resource,
    domain: Backfill.Domains.Workflow,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshStateMachine]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  postgres do
    table("policy_runs")
    repo(Backfill.Repo)

    identity_wheres_to_sql(
      one_active_per_document_policy:
        "status NOT IN ('reversed', 'superseded', 'failed', 'pending_reversal')"
    )
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:policy_id, :uuid, allow_nil?: false)
    attribute(:canonical_document_version_id, :uuid, allow_nil?: false)
    attribute(:canonical_document_id, :uuid, allow_nil?: false)
    attribute(:manifest_hash, :string)

    attribute :posting_mode, :atom do
      constraints(one_of: [:auto_post, :require_approval])
    end

    attribute(:journal_entry_id, :uuid)
    attribute(:reversal_entry_id, :uuid)
    attribute(:error, :map)
    timestamps(type: :utc_datetime_usec)
  end

  state_machine do
    initial_states([:pending, :failed])
    default_initial_state(:pending)
    state_attribute(:status)

    transitions do
      # Execution lifecycle
      transition(:run, from: :pending, to: :running)
      transition(:complete, from: :running, to: :completed)
      transition(:fail, from: :running, to: :failed)

      # Version handling - auto_post mode
      transition(:reverse, from: :completed, to: :reversed)

      # Version handling - require_approval mode
      transition(:await_reversal, from: :completed, to: :pending_reversal)
      transition(:complete_reversal, from: :pending_reversal, to: :reversed)

      # Supersession (newer version arrived before completion/approval)
      transition(:supersede,
        from: [:pending, :running, :completed, :pending_reversal],
        to: :superseded
      )
    end
  end

  identities do
    # Document-level uniqueness: only one active run per document/policy
    # Partial index excludes terminal states and pending_reversal
    identity(:one_active_per_document_policy, [:canonical_document_id, :policy_id],
      where: expr(status not in [:reversed, :superseded, :failed, :pending_reversal])
    )
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    belongs_to(:canonical_document_version, Backfill.Resources.CanonicalVersion,
      attribute_type: :uuid,
      source_attribute: :canonical_document_version_id
    )

    belongs_to(:journal_entry, Backfill.Resources.Finance.JournalEntry,
      attribute_type: :uuid,
      source_attribute: :journal_entry_id
    )

    belongs_to(:reversal_entry, Backfill.Resources.Finance.JournalEntry,
      attribute_type: :uuid,
      source_attribute: :reversal_entry_id
    )
  end

  actions do
    defaults([:read, :update, :destroy])

    create :create do
      accept([
        :tenant_id,
        :policy_id,
        :canonical_document_version_id,
        :canonical_document_id,
        :manifest_hash,
        :posting_mode
      ])

      validate(present(:manifest_hash))
    end

    create :record_failure do
      description("Retains execution evidence after its ledger transition has rolled back")

      accept([
        :tenant_id,
        :policy_id,
        :canonical_document_version_id,
        :canonical_document_id,
        :manifest_hash,
        :posting_mode,
        :error
      ])

      change(set_attribute(:status, :failed))
      validate(present([:manifest_hash, :error]))
    end

    update :run do
      accept([])
      require_atomic?(false)
      change(get_and_lock_for_update())
      change(transition_state(:running, recheck?: true))
    end

    update :complete do
      accept([:journal_entry_id])
      require_atomic?(false)
      change(get_and_lock_for_update())
      change(transition_state(:completed, recheck?: true))
    end

    update :fail do
      accept([:error])
      require_atomic?(false)
      change(get_and_lock_for_update())
      change(transition_state(:failed, recheck?: true))
    end

    update :reverse do
      accept([:reversal_entry_id])
      require_atomic?(false)
      change(get_and_lock_for_update())
      change(transition_state(:reversed, recheck?: true))
    end

    update :await_reversal do
      description(
        "Transition to pending_reversal when draft reversal is created in require_approval mode"
      )

      accept([])
      require_atomic?(false)
      change(get_and_lock_for_update())
      change(transition_state(:pending_reversal, recheck?: true))
    end

    update :complete_reversal do
      description("Transition from pending_reversal to reversed when approval set is approved")
      accept([:reversal_entry_id])
      require_atomic?(false)
      change(get_and_lock_for_update())
      change(transition_state(:reversed, recheck?: true))
    end

    update :supersede do
      description("Mark as superseded when a newer version arrives before completion/approval")
      accept([])
      require_atomic?(false)
      change(get_and_lock_for_update())
      change(transition_state(:superseded, recheck?: true))
    end
  end
end

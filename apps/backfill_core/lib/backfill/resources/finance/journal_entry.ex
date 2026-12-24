# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.JournalEntry do
  @moduledoc """
  Ash resource for journal entries with debits and credits.

  ## Status Lifecycle

  - `draft` - Awaiting approval (only in require_approval mode)
  - `posted` - In the GL
  - `pending_reversal` - Posted but reversal is pending approval
  - `reversed` - Was posted, now reversed
  - `superseded` - Was draft, replaced by newer version (never hit GL)
  - `deleted` - Retained tombstone for an authenticated manual draft deletion

  ## Key Design

  - `canonical_document_id` enables document-level tracking (not just version-level)
  - `approval_set_id` links reversal + replacement entries for atomic approval
  - Partial unique index ensures only one active primary JE per document/policy
  """
  use Ash.Resource,
    domain: Backfill.Domains.Ledger,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy, read: "finance:read", write: "ledger:write"
  use Backfill.ResourceAttachment, record_type: "journal_entry"

  alias Ash.Changeset
  alias Ash.Error.Forbidden
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Webhooks
  alias Backfill.Webhooks.Events

  postgres do
    table("finance_journal_entries")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id, writable?: true)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:source_id, :string)
    attribute(:source_system, :string)
    attribute(:connection_id, :uuid)
    attribute(:entry_date, :date, allow_nil?: false)
    attribute(:entry_number, :string)
    attribute(:document_date, :date)
    attribute(:effective_date, :date)
    attribute(:posting_period, :string)

    attribute :status, :atom do
      constraints(one_of: [:draft, :posted, :pending_reversal, :reversed, :superseded, :deleted])
      default(:draft)
      allow_nil?(false)
    end

    attribute :approval_status, :atom do
      constraints(one_of: [:draft, :pending_approval, :approved, :rejected, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute(:posted_at, :utc_datetime_usec)
    attribute(:memo, :string)
    attribute(:reverses_entry_id, :uuid)

    # Deprecated compatibility alias for primary_transaction_currency. Never treat
    # this legacy field as the functional currency.
    attribute(:currency, :string)

    attribute(:functional_currency, :string)
    attribute(:primary_transaction_currency, :string)
    attribute(:rate_date, :date)
    attribute(:rate_provenance, :map)
    attribute(:currency_schema_version, :integer)

    attribute :currency_conversion_status, :atom do
      constraints(one_of: [:complete, :not_required, :missing_rate, :legacy_unresolved])
    end

    attribute(:policy_id, :uuid)

    attribute :lineage_kind, :atom do
      constraints(
        one_of: [:policy_run, :manual_workflow, :system_adjustment, :legacy_unclassified]
      )

      default(:legacy_unclassified)
      allow_nil?(false)
    end

    attribute(:lineage_key, :string)
    attribute(:canonical_document_version_id, :uuid)
    attribute(:canonical_document_id, :uuid)
    attribute(:superseded_at, :utc_datetime_usec)
    attribute(:superseded_by_version_id, :uuid)
    attribute(:approval_set_id, :uuid)
    attribute(:dimensions, :map, default: %{}, allow_nil?: false)
    attribute(:metadata, :map, default: %{})
    timestamps(type: :utc_datetime_usec)
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    # Or AccountingPolicy, but referencing PolicyRun is safer for now or just keep id
    belongs_to(:policy, Backfill.Resources.PolicyRun,
      attribute_type: :uuid,
      source_attribute: :policy_id
    )

    belongs_to(:canonical_document_version, Backfill.Resources.CanonicalVersion,
      attribute_type: :uuid,
      source_attribute: :canonical_document_version_id
    )

    belongs_to(:reverses_entry, __MODULE__,
      attribute_type: :uuid,
      source_attribute: :reverses_entry_id
    )

    has_many(:reversal_entries, __MODULE__, destination_attribute: :reverses_entry_id)

    has_many(:lines, Backfill.Resources.Finance.JournalEntryLine,
      destination_attribute: :journal_entry_id
    )
  end

  actions do
    defaults([:read])

    create :create do
      accept([
        :id,
        :tenant_id,
        :source_id,
        :source_system,
        :connection_id,
        :entry_date,
        :entry_number,
        :document_date,
        :effective_date,
        :posting_period,
        :status,
        :approval_status,
        :posted_at,
        :memo,
        :reverses_entry_id,
        :currency,
        :functional_currency,
        :primary_transaction_currency,
        :rate_date,
        :rate_provenance,
        :currency_schema_version,
        :currency_conversion_status,
        :policy_id,
        :lineage_kind,
        :lineage_key,
        :canonical_document_version_id,
        :canonical_document_id,
        :approval_set_id,
        :dimensions,
        :metadata
      ])

      argument(:lines, {:array, :map})

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:currency, :functional_currency, :primary_transaction_currency]}
      )

      change(Backfill.Ledger.Changes.DualWriteSingleCurrency)

      change(Backfill.Ledger.Changes.EnforcePostingPeriod)
      change(manage_relationship(:lines, type: :create))
    end

    update :update_memo do
      description("Update the memo on a journal outside the policy workflow")
      require_atomic?(false)
      accept([:memo])
      validate(attribute_does_not_equal(:lineage_kind, :policy_run))
    end

    update :manual_update_memo do
      description("Correct the memo on an authenticated manual journal entry")
      require_atomic?(false)
      accept([:memo])
      validate(attribute_equals(:lineage_kind, :manual_workflow))
    end

    update :update_draft do
      description("Update a draft journal entry")
      require_atomic?(false)
      validate(attribute_does_not_equal(:lineage_kind, :policy_run))

      accept([
        :source_id,
        :source_system,
        :connection_id,
        :entry_date,
        :entry_number,
        :document_date,
        :effective_date,
        :posting_period,
        :approval_status,
        :memo,
        :currency,
        :functional_currency,
        :primary_transaction_currency,
        :rate_date,
        :rate_provenance,
        :currency_schema_version,
        :currency_conversion_status,
        :dimensions,
        :metadata
      ])

      argument(:lines, {:array, :map})

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:currency, :functional_currency, :primary_transaction_currency]}
      )

      # Only allow updating draft entries
      validate(attribute_equals(:status, :draft))
      change(Backfill.Ledger.Changes.EnforcePostingPeriod)

      # A line-only edit must lock the draft row before replacing its lines.
      change(atomic_update(:updated_at, expr(now())),
        where: [argument_does_not_equal(:lines, nil)]
      )

      change(manage_relationship(:lines, type: :direct_control))
    end

    update :post do
      description("Mark as posted (in the GL)")
      accept([])
      require_atomic?(false)
      validate(attribute_does_not_equal(:lineage_kind, :policy_run))
      validate(attribute_equals(:status, :draft))
      change(Backfill.Ledger.Changes.EnforcePostingPeriod)
      change(set_attribute(:status, :posted))
      change(set_attribute(:posted_at, &DateTime.utc_now/0))
      change(&dispatch_posted_event/2)
    end

    update :approve_policy do
      description("Approve a locked policy journal without changing its generated lines")
      accept([])
      require_atomic?(false)
      argument(:review_digest, :string, allow_nil?: false, public?: false)
      validate(attribute_equals(:lineage_kind, :policy_run))
      validate(attribute_equals(:status, :draft))
      validate(attribute_in(:approval_status, [:draft, :pending_approval]))
      change(Backfill.Ledger.Changes.EnforcePostingPeriod)
      change(&record_policy_approval/2)
      change(set_attribute(:approval_status, :approved))
      change(set_attribute(:status, :posted))
      change(set_attribute(:posted_at, &DateTime.utc_now/0))
      change(&dispatch_posted_event/2)
    end

    update :manual_post do
      description("Post an authenticated manual draft journal entry")
      accept([])
      require_atomic?(false)
      validate(attribute_equals(:lineage_kind, :manual_workflow))
      validate(attribute_equals(:status, :draft))
      change(Backfill.Ledger.Changes.EnforcePostingPeriod)
      change(set_attribute(:status, :posted))
      change(set_attribute(:posted_at, &DateTime.utc_now/0))
      change(&dispatch_posted_event/2)
    end

    update :delete_manual_draft do
      description("Retain a tombstone for an authenticated manual draft deletion")
      require_atomic?(false)
      accept([:metadata])
      validate(attribute_equals(:lineage_kind, :manual_workflow))
      validate(attribute_equals(:status, :draft))
      change(set_attribute(:status, :deleted))
    end

    update :mark_manual_reversed do
      description("Atomically link an authenticated manual reversal to its original entry")
      require_atomic?(false)
      accept([:metadata])
      validate(attribute_equals(:lineage_kind, :manual_workflow))
      validate(attribute_equals(:status, :posted))
      change(set_attribute(:status, :reversed))
    end

    update :mark_pending_reversal do
      description("Mark as pending_reversal when draft reversal is created")
      accept([:approval_set_id])
      require_atomic?(false)
      validate(attribute_equals(:status, :posted))
      change(set_attribute(:status, :pending_reversal))
    end

    update :mark_reversed do
      description("Mark as reversed after reversal entry is posted")
      accept([])
      require_atomic?(false)

      validate(fn changeset, _ctx ->
        if changeset.data.status in [:posted, :pending_reversal] do
          :ok
        else
          {:error,
           field: :status, message: "can only reverse posted or pending reversal journal entries"}
        end
      end)

      change(set_attribute(:status, :reversed))
    end

    update :mark_superseded do
      description("Mark as superseded when newer version arrives")
      accept([:superseded_by_version_id])
      change(set_attribute(:status, :superseded))
      change(set_attribute(:superseded_at, &DateTime.utc_now/0))
    end

    update :update_approval_set do
      description("Update the approval_set_id (for carrying forward to new approval set)")
      accept([:approval_set_id])
    end

    destroy :destroy_draft do
      description("Delete a draft journal entry and its lines")
      require_atomic?(false)

      validate(attribute_does_not_equal(:lineage_kind, :policy_run))
      validate(attribute_equals(:status, :draft))

      change(fn changeset, _context ->
        Changeset.before_action(changeset, fn changeset ->
          entry = changeset.data
          lines = Ash.load!(entry, [:lines], tenant: entry.tenant_id).lines

          Enum.each(lines, fn line ->
            Ash.destroy!(line, tenant: entry.tenant_id)
          end)

          changeset
        end)
      end)
    end
  end

  defp record_policy_approval(changeset, %{actor: actor}) do
    if PolicyJournalApproval.reviewer?(actor) do
      approval = %{
        "user_id" => actor.user.id,
        "review_digest" => Changeset.get_argument(changeset, :review_digest)
      }

      metadata = Map.put(changeset.data.metadata || %{}, "policy_approval", approval)
      Changeset.force_change_attribute(changeset, :metadata, metadata)
    else
      Changeset.add_error(changeset, Forbidden.exception([]))
    end
  end

  defp dispatch_posted_event(changeset, _context) do
    Changeset.after_action(changeset, fn _changeset, entry ->
      payload = Events.journal_entry_payload(entry)

      Webhooks.dispatch_event(
        entry.tenant_id,
        "journal_entry.posted",
        payload,
        Events.idempotency_key("journal_entry.posted", entry)
      )

      {:ok, entry}
    end)
  end
end

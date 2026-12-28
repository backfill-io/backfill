# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.CanonicalVersion do
  @moduledoc """
  Ash resource for canonical document versions with state machine support.

  Tracks document versioning with payload hashing for deduplication. Supports state
  transitions: non_posting → pending → posted → reversed. Maintains latest flag per document.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Document,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshStateMachine]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Ash.Changeset
  alias Backfill.Domains.Document
  alias Backfill.Resources.Changes.AssignVersionSequence
  alias Backfill.Resources.Changes.ClearLatestFlag
  alias Backfill.Resources.Changes.ComputeVersionChanges
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Webhooks
  alias Backfill.Webhooks.Events

  import Backfill.Resources.CanonicalUtils

  @doc false
  def tombstone_hash(tenant_id, document_id, parent_version_hash) do
    ["tombstone:v1", tenant_id, document_id, parent_version_hash || "root"]
    |> Enum.join(":")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16()
  end

  postgres do
    table("canonical_versions")
    repo(Backfill.Repo)
    migration_types(version_sequence: :integer)

    identity_wheres_to_sql(
      version_hash: "mutation_id IS NULL AND legacy_event_claim_digest IS NULL"
    )

    references do
      reference(:mutation, ignore?: true)
    end

    custom_indexes do
      index([:tenant_id, :document_id, :id],
        name: "canonical_versions_tenant_document_id_index",
        unique: true
      )

      index([:tenant_id, :mutation_id],
        name: "canonical_versions_mutation_index",
        unique: true,
        where: "mutation_id IS NOT NULL"
      )

      index([:tenant_id, :legacy_event_claim_digest],
        name: "canonical_versions_legacy_event_claim_index",
        unique: true,
        where: "legacy_event_claim_digest IS NOT NULL"
      )
    end
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id, writable?: true)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:document_id, :uuid, allow_nil?: false)
    attribute(:document_type, :string, allow_nil?: false)
    attribute(:subtype, :string)
    attribute(:currency, :string, allow_nil?: false)
    attribute(:total_amount, :decimal, allow_nil?: false)
    attribute(:document_date, :date, allow_nil?: false)
    attribute(:effective_date, :date)
    attribute(:recorded_at, :utc_datetime_usec, allow_nil?: false)
    attribute(:payload_hash, :string, allow_nil?: false)
    attribute(:canonical_content_hash, :string)
    attribute(:canonical_content_hash_version, :integer)
    attribute(:mutation_id, :uuid, writable?: false)
    attribute(:legacy_event_claim_digest, :string, writable?: false)
    attribute(:legacy_intent_digest, :string, writable?: false)

    attribute(:provenance_coverage_state, :atom,
      allow_nil?: false,
      default: :unsupported,
      writable?: false,
      constraints: [one_of: [:legacy_unattributed, :unsupported, :covered]]
    )

    attribute(:provenance_coverage_reason, :string,
      default: "mutation_context_not_propagated",
      writable?: false
    )

    attribute(:payload, :map, allow_nil?: false)
    attribute(:latest, :boolean, default: true)
    attribute(:parent_version_id, :uuid)
    attribute(:version_sequence, :integer)

    # Document lifecycle attributes
    attribute :version_type, :atom do
      constraints(one_of: [:initial, :update, :correction, :tombstone])
      default(:initial)
      allow_nil?(false)
    end

    attribute :document_status, :atom do
      constraints(one_of: [:active, :amended, :voided, :archived])
      default(:active)
      allow_nil?(false)
    end

    attribute(:superseded_by, :uuid)
    attribute(:correction_reason, :string)

    # Version diff summary - computed at creation when parent exists
    attribute :changes, :map do
      allow_nil?(true)
      default(%{})
    end

    timestamps(type: :utc_datetime_usec)
  end

  identities do
    identity(:version_hash, [:tenant_id, :document_id, :payload_hash],
      where: expr(is_nil(mutation_id) and is_nil(legacy_event_claim_digest))
    )
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    # Note: document relationship removed - document_id is now polymorphic
    # Use document_type attribute to determine the document type
    # Invoice relationship kept as optional for backward compatibility with existing loads
    belongs_to(:invoice_document, Invoice,
      attribute_type: :uuid,
      source_attribute: :document_id,
      define_attribute?: false
    )

    belongs_to(:parent_version, __MODULE__,
      attribute_type: :uuid,
      source_attribute: :parent_version_id
    )

    belongs_to(:superseding_version, __MODULE__,
      attribute_type: :uuid,
      source_attribute: :superseded_by
    )

    belongs_to(:mutation, Backfill.Resources.CanonicalMutation,
      attribute_type: :uuid,
      source_attribute: :mutation_id,
      define_attribute?: false
    )

    has_many(:lines, Backfill.Resources.DocumentLine, destination_attribute: :version_id)

    has_one(:journal_entry, Backfill.Resources.Finance.JournalEntry,
      destination_attribute: :canonical_document_version_id
    )

    has_one(:source_payload, Backfill.Resources.SourcePayload, destination_attribute: :version_id)
  end

  state_machine do
    initial_states([:non_posting])
    default_initial_state(:non_posting)
    state_attribute(:status)

    transitions do
      transition(:*, from: :non_posting, to: :pending)
      transition(:*, from: :pending, to: :posted)
      transition(:*, from: :posted, to: :reversed)
    end
  end

  policies do
    policy action([:load_document_detail, :compare_versions]) do
      authorize_if({Backfill.Checks.HasPermission, permission: "finance:read"})
    end
  end

  actions do
    defaults([:read, :update, :destroy])

    read :list_for_document do
      description("List all versions for a specific document")
      argument(:document_id, :uuid, allow_nil?: false)
      filter(expr(document_id == ^arg(:document_id)))
      prepare(build(sort: [recorded_at: :desc]))
    end

    read :get_latest_for_document do
      description("Get the latest version of a document")
      argument(:document_id, :uuid, allow_nil?: false)
      filter(expr(document_id == ^arg(:document_id) and latest == true))
      get?(true)
    end

    read :get_at_time do
      description(
        "Get the last version accepted by the cutoff, using recorded_at for legacy versions"
      )

      argument(:document_id, :uuid, allow_nil?: false)
      argument(:as_of, :utc_datetime_usec, allow_nil?: false)

      # Edits can retain the original accounting date in recorded_at. Only versions
      # without a mutation use that timestamp as a proxy for acceptance.
      filter(
        expr(
          document_id == ^arg(:document_id) and
            ((is_nil(mutation_id) and recorded_at <= ^arg(:as_of)) or
               exists(mutation, accepted_at <= ^arg(:as_of)))
        )
      )

      prepare(
        build(
          sort: [
            version_sequence: :desc_nils_last,
            recorded_at: :desc,
            inserted_at: :desc,
            id: :desc
          ],
          limit: 1
        )
      )

      get?(true)
    end

    action :load_document_detail, :map do
      description("Load the current version, its exact lines and linked document summaries")
      argument(:document_id, :uuid, allow_nil?: false)
      argument(:include_related?, :boolean, allow_nil?: false, default: true)
      run(Backfill.Resources.CanonicalVersion.LoadDocumentDetail)
    end

    action :compare_versions, :map do
      description("Compare two versions and return detailed diff")

      argument :base_version_id, :uuid do
        allow_nil?(false)
        description("The earlier/base version to compare from")
      end

      argument :target_version_id, :uuid do
        allow_nil?(false)
        description("The later/target version to compare to")
      end

      run(Backfill.Resources.CanonicalVersion.CompareVersions)
    end

    create :create do
      primary?(true)

      accept([
        :id,
        :tenant_id,
        :document_id,
        :document_type,
        :currency,
        :total_amount,
        :document_date,
        :effective_date,
        :recorded_at,
        :payload_hash,
        :canonical_content_hash,
        :canonical_content_hash_version,
        :payload,
        :latest,
        :parent_version_id,
        :version_sequence,
        :status,
        :version_type,
        :document_status,
        :superseded_by,
        :correction_reason
      ])

      change(&dispatch_outbound_events/2)
    end

    create :create_from_canonical do
      description("Create a canonical document version from canonical payload")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:document_id, :uuid, allow_nil?: false)
      argument(:document_type, :string, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)
      argument(:payload_map, :map, allow_nil?: false)
      argument(:payload_hash, :string, allow_nil?: false)
      argument(:canonical_content_hash, :string)
      argument(:canonical_content_hash_version, :integer)
      argument(:parent_version_id, :uuid)
      argument(:version_type, :atom)
      argument(:document_status, :atom)

      upsert?(true)
      upsert_identity(:version_hash)
      # On hash conflict (same tenant_id, document_id, payload_hash),
      # update latest + updated_at so PostgreSQL returns the row via RETURNING.
      # DO NOTHING would return 0 rows, causing Ash.create to error.
      upsert_fields([:latest, :updated_at])

      change(&populate_from_canonical/2)

      change({ComputeVersionChanges, []})
      change({AssignVersionSequence, []})
      change({ClearLatestFlag, []})
      change(&dispatch_outbound_events/2)
      # Version supersession and reversal handling lives in the policy engine.
    end

    create :create_occurrence do
      description(
        "Create a provenance-backed canonical version occurrence without content upsert"
      )

      accept([])

      argument(:id, :uuid, allow_nil?: false)
      argument(:mutation_id, :uuid, allow_nil?: false)
      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:document_id, :uuid, allow_nil?: false)
      argument(:document_type, :string, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)
      argument(:payload_map, :map, allow_nil?: false)
      argument(:payload_hash, :string, allow_nil?: false)
      argument(:canonical_content_hash, :string, allow_nil?: false)
      argument(:canonical_content_hash_version, :integer, allow_nil?: false)
      argument(:parent_version_id, :uuid)
      argument(:version_type, :atom)
      argument(:document_status, :atom)

      change(&populate_from_canonical/2)

      change(fn changeset, _context ->
        changeset
        |> Changeset.force_change_attribute(:id, Changeset.get_argument(changeset, :id))
        |> Changeset.force_change_attribute(
          :mutation_id,
          Changeset.get_argument(changeset, :mutation_id)
        )
        |> Changeset.force_change_attribute(:provenance_coverage_state, :covered)
        |> Changeset.force_change_attribute(:provenance_coverage_reason, nil)
      end)

      change({ComputeVersionChanges, []})
      change({AssignVersionSequence, []})
      change({ClearLatestFlag, []})
      change(&dispatch_outbound_events/2)
    end

    create :create_transition_baseline do
      description("Append exact non-root transition evidence for a pre-provenance document")

      accept([])

      argument(:id, :uuid, allow_nil?: false)
      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:document_id, :uuid, allow_nil?: false)
      argument(:document_type, :string, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)
      argument(:payload_map, :map, allow_nil?: false)
      argument(:payload_hash, :string, allow_nil?: false)
      argument(:canonical_content_hash, :string, allow_nil?: false)
      argument(:canonical_content_hash_version, :integer, allow_nil?: false)
      argument(:parent_version_id, :uuid)
      argument(:version_type, :atom)
      argument(:document_status, :atom)

      change(&populate_from_canonical/2)

      change(fn changeset, _context ->
        changeset
        |> Changeset.force_change_attribute(:id, Changeset.get_argument(changeset, :id))
        |> Changeset.force_change_attribute(:provenance_coverage_state, :legacy_unattributed)
        |> Changeset.force_change_attribute(:provenance_coverage_reason, nil)
      end)

      change({ComputeVersionChanges, []})
      change({AssignVersionSequence, []})
      change({ClearLatestFlag, []})
    end

    create :create_legacy_unsupported do
      description(
        "Create a pre-enforcement legacy occurrence with durable event identity and no coverage claim"
      )

      accept([])

      argument(:id, :uuid, allow_nil?: false)
      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:document_id, :uuid, allow_nil?: false)
      argument(:document_type, :string, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)
      argument(:payload_map, :map, allow_nil?: false)
      argument(:payload_hash, :string, allow_nil?: false)
      argument(:canonical_content_hash, :string)
      argument(:canonical_content_hash_version, :integer)
      argument(:parent_version_id, :uuid)
      argument(:version_type, :atom)
      argument(:document_status, :atom)
      argument(:legacy_event_claim_digest, :string, allow_nil?: false)
      argument(:legacy_intent_digest, :string, allow_nil?: false)
      argument(:provenance_coverage_reason, :string, allow_nil?: false)

      change(&populate_from_canonical/2)

      change(fn changeset, _context ->
        changeset
        |> Changeset.force_change_attribute(:id, Changeset.get_argument(changeset, :id))
        |> Changeset.force_change_attribute(:provenance_coverage_state, :unsupported)
        |> Changeset.force_change_attribute(
          :provenance_coverage_reason,
          Changeset.get_argument(changeset, :provenance_coverage_reason)
        )
        |> Changeset.force_change_attribute(
          :legacy_event_claim_digest,
          Changeset.get_argument(changeset, :legacy_event_claim_digest)
        )
        |> Changeset.force_change_attribute(
          :legacy_intent_digest,
          Changeset.get_argument(changeset, :legacy_intent_digest)
        )
      end)

      change({ComputeVersionChanges, []})
      change({AssignVersionSequence, []})
      change({ClearLatestFlag, []})
      change(&dispatch_outbound_events/2)
    end

    create :create_tombstone do
      description("Create a tombstone version to mark a document as deleted from source")

      argument(:document_id, :uuid, allow_nil?: false)
      argument(:document_type, :string, allow_nil?: false)
      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:reason, :string)

      accept([])

      change(fn changeset, _ctx ->
        document_id = Changeset.get_argument(changeset, :document_id)
        document_type = Changeset.get_argument(changeset, :document_type)
        tenant_id = Changeset.get_argument(changeset, :tenant_id)
        reason = Changeset.get_argument(changeset, :reason) || "Deleted from source system"
        now = DateTime.utc_now()

        parent_version =
          case Document.get_latest_document_version(document_id,
                 tenant: tenant_id,
                 authorize?: false
               ) do
            {:ok, version} -> version
            _other -> nil
          end

        tombstone_hash =
          tombstone_hash(tenant_id, document_id, parent_version && parent_version.payload_hash)

        attrs = %{
          tenant_id: tenant_id,
          document_id: document_id,
          document_type: document_type,
          parent_version_id: parent_version && parent_version.id,
          currency: "USD",
          total_amount: Decimal.new(0),
          document_date: DateTime.to_date(now),
          effective_date: DateTime.to_date(now),
          recorded_at: now,
          payload_hash: tombstone_hash,
          payload: %{"tombstone" => true, "deleted_at" => DateTime.to_iso8601(now)},
          latest: true,
          version_type: :tombstone,
          document_status: :voided,
          correction_reason: reason,
          changes: %{}
        }

        Enum.reduce(attrs, changeset, fn {field, value}, acc ->
          Changeset.force_change_attribute(acc, field, value)
        end)
      end)

      change({AssignVersionSequence, []})
      change({ClearLatestFlag, []})
      change(&dispatch_outbound_events/2)
    end

    update :supersede do
      description("Mark this version as superseded by another version")
      require_atomic?(false)

      argument(:superseding_version_id, :uuid, allow_nil?: false)

      accept([])

      change(fn changeset, _ctx ->
        superseding_id = Changeset.get_argument(changeset, :superseding_version_id)

        changeset
        |> Changeset.force_change_attribute(:superseded_by, superseding_id)
        |> Changeset.force_change_attribute(:latest, false)
      end)
    end

    update :void do
      description("Void a document version")
      require_atomic?(false)

      argument(:reason, :string, allow_nil?: false)

      accept([])

      change(fn changeset, _ctx ->
        reason = Changeset.get_argument(changeset, :reason)

        changeset
        |> Changeset.force_change_attribute(:document_status, :voided)
        |> Changeset.force_change_attribute(:correction_reason, reason)
      end)
    end

    update :amend do
      description("Mark a document version as amended")
      require_atomic?(false)

      accept([])

      change(fn changeset, _ctx ->
        Changeset.force_change_attribute(changeset, :document_status, :amended)
      end)
    end

    update :archive do
      description("Archive a document version")
      require_atomic?(false)

      accept([])

      change(fn changeset, _ctx ->
        Changeset.force_change_attribute(changeset, :document_status, :archived)
      end)
    end
  end

  # This shared projection intentionally enumerates every supported canonical date fallback.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp populate_from_canonical(changeset, _context) do
    canonical = Changeset.get_argument(changeset, :canonical)
    parent_version_id = Changeset.get_argument(changeset, :parent_version_id)
    explicit_version_type = Changeset.get_argument(changeset, :version_type)
    explicit_document_status = Changeset.get_argument(changeset, :document_status)
    is_voided = match_void_status?(canonical)

    inferred_version_type =
      cond do
        not is_nil(explicit_version_type) -> explicit_version_type
        is_voided -> :tombstone
        not is_nil(parent_version_id) -> :update
        true -> :initial
      end

    inferred_document_status =
      cond do
        not is_nil(explicit_document_status) -> explicit_document_status
        is_voided -> :voided
        true -> :active
      end

    explicit_effective_date = to_date(get_field(canonical, :effective_date))

    document_date =
      to_date(get_field(canonical, :document_date)) ||
        to_date(get_field(canonical, :issued_at)) ||
        to_date(get_field(canonical, :occurred_at)) ||
        to_date(get_field(canonical, :expense_date)) ||
        to_date(get_field(canonical, :receipt_date)) ||
        to_date(get_field(canonical, :bill_date)) ||
        to_date(get_field(canonical, :credit_date)) ||
        to_date(get_field(canonical, :refund_date)) ||
        to_date(get_field(canonical, :transfer_date)) ||
        to_date(get_field(canonical, :payment_date)) ||
        to_date(get_field(canonical, :deposit_date)) ||
        explicit_effective_date

    effective_date = explicit_effective_date || document_date

    recorded_at =
      to_datetime(get_field(canonical, :recorded_at)) ||
        to_datetime(get_field(canonical, :issued_at)) ||
        to_datetime(get_field(canonical, :occurred_at)) ||
        to_datetime(document_date)

    attrs = %{
      tenant_id: Changeset.get_argument(changeset, :tenant_id),
      document_id: Changeset.get_argument(changeset, :document_id),
      document_type: Changeset.get_argument(changeset, :document_type),
      parent_version_id: parent_version_id,
      subtype:
        get_field(canonical, :status) || get_field(canonical, :name) ||
          get_field(canonical, :type),
      currency: get_field(canonical, :currency),
      total_amount:
        get_field(canonical, :total_amount) || get_field(canonical, :amount) || Decimal.new(0),
      document_date: document_date,
      effective_date: effective_date,
      recorded_at: recorded_at,
      payload_hash: Changeset.get_argument(changeset, :payload_hash),
      canonical_content_hash: Changeset.get_argument(changeset, :canonical_content_hash),
      canonical_content_hash_version:
        Changeset.get_argument(changeset, :canonical_content_hash_version),
      payload: Changeset.get_argument(changeset, :payload_map),
      latest: true,
      version_type: inferred_version_type,
      document_status: inferred_document_status
    }

    changeset =
      if document_date && effective_date && recorded_at do
        changeset
      else
        Changeset.add_error(changeset,
          field: :canonical,
          message:
            "must include a source accounting date (document_date, effective_date, issued_at, occurred_at, or a document-specific date)"
        )
      end

    Enum.reduce(attrs, changeset, fn {field, value}, acc ->
      Changeset.force_change_attribute(acc, field, value)
    end)
  end

  defp dispatch_outbound_events(changeset, _context) do
    Changeset.after_action(changeset, fn _changeset, version ->
      payload = Events.canonical_version_payload(version)

      Webhooks.dispatch_event(
        version.tenant_id,
        "canonical_version.created",
        payload,
        Events.idempotency_key("canonical_version.created", version)
      )

      if version.latest do
        Webhooks.dispatch_event(
          version.tenant_id,
          "canonical_version.latest_changed",
          payload,
          Events.idempotency_key("canonical_version.latest_changed", version)
        )
      end

      {:ok, version}
    end)
  end

  defp match_void_status?(canonical) when is_map(canonical) do
    raw_status =
      get_field(canonical, :status) ||
        Map.get(canonical, "status")

    status =
      case raw_status do
        nil -> nil
        value when is_binary(value) -> String.downcase(value)
        value -> value |> to_string() |> String.downcase()
      end

    status in ["void", "voided", "rejected", "cancelled", "canceled"]
  end

  defp match_void_status?(_), do: false
end

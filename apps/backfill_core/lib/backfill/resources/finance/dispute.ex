# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Dispute do
  @moduledoc """
  Ash resource for dispute/chargeback canonical documents.

  Represents payment disputes (chargebacks) initiated by customers
  through their card issuer.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Stripe,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Ash.Changeset
  alias Backfill.Canonical.Attributes

  @canonical_fields ~w(
    charge_id payment_intent_id status reason currency amount balance_transaction_id
    net_amount created_at evidence_due_by not_challengeable_reason outcome
  )a

  postgres do
    table("finance_disputes")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:connection_id, :uuid, allow_nil?: true)
    attribute(:source_system, :string, allow_nil?: false)
    attribute(:source_id, :string, allow_nil?: false)

    # Related transaction IDs
    attribute(:charge_id, :string)
    attribute(:payment_intent_id, :string)

    # Dispute details
    # warning_needs_response, warning_under_review, warning_closed,
    # needs_response, under_review, won, lost
    attribute :status, :atom do
      constraints(
        one_of: [
          :warning_needs_response,
          :warning_under_review,
          :warning_closed,
          :needs_response,
          :under_review,
          :charge_refunded,
          :won,
          :lost
        ]
      )

      allow_nil?(false)
    end

    attribute(:reason, :string)
    attribute(:currency, :string, allow_nil?: false)
    attribute(:amount, :decimal, allow_nil?: false)

    # Balance transaction for this dispute
    attribute(:balance_transaction_id, :string)
    # Net impact on balance (negative when disputed)
    attribute(:net_amount, :decimal)

    # Timestamps
    attribute(:created_at, :utc_datetime_usec)
    attribute(:evidence_due_by, :utc_datetime_usec)

    # Evidence status
    # true if evidence has been submitted
    attribute(:evidence_submitted, :boolean, default: false)
    # Reason if not challengeable
    attribute(:not_challengeable_reason, :string)

    # Outcome
    # charge_refunded, accepted, won, lost
    attribute(:outcome, :string)

    attribute(:metadata, :map, default: %{})
    timestamps(type: :utc_datetime_usec)
  end

  identities do
    # With attribute-based multitenancy, tenant_id must be in the identity
    # because AshPostgres adds it to the ON CONFLICT clause
    identity(:source_identity, [:tenant_id, :connection_id, :source_system, :source_id])
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )
  end

  actions do
    defaults([:read, :update, :destroy])

    create :ingest do
      description("Upsert canonical dispute data for a tenant")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)

      upsert?(true)
      upsert_identity(:source_identity)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_argument(changeset, :tenant_id)
        canonical = Changeset.get_argument(changeset, :canonical)

        attrs =
          Attributes.from_canonical(canonical, @canonical_fields, %{
            tenant_id: tenant_id,
            connection_id: Map.get(canonical, "connection_id"),
            source_system: Map.get(canonical, "source_system") || "api",
            source_id: Map.get(canonical, "source_id"),
            evidence_submitted: Map.get(canonical, "evidence_submitted") || false,
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)
    end
  end
end

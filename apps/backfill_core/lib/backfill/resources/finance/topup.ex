# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Topup do
  @moduledoc """
  Ash resource for topup documents.

  Represents funds added to a Stripe balance:
  - Bank transfers to Stripe balance
  - Card funding
  - Other balance funding sources

  Topups are used when merchants need to add funds to their Stripe balance
  before making payouts or to maintain a minimum balance.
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
    currency amount expected_availability_date description failure_code failure_message
    source_type balance_transaction_id payout_id source_currency settlement_currency
    exchange_rate
  )a

  postgres do
    table("finance_topups")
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
    attribute(:source_system, :string, allow_nil?: false, default: "stripe")
    attribute(:source_id, :string, allow_nil?: false)

    # Topup-specific fields
    attribute :status, :atom do
      constraints(one_of: [:pending, :succeeded, :failed, :reversed, :canceled])
      default(:pending)
      allow_nil?(false)
    end

    attribute(:currency, :string, allow_nil?: false)
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:expected_availability_date, :utc_datetime)
    attribute(:description, :string)
    attribute(:failure_code, :string)
    attribute(:failure_message, :string)
    attribute(:source_type, :string)

    # Balance transaction tracking
    attribute(:balance_transaction_id, :string)
    attribute(:payout_id, :string)

    # Multicurrency support
    attribute(:source_currency, :string)
    attribute(:settlement_currency, :string)
    attribute(:exchange_rate, :decimal)

    # Source metadata passthrough
    attribute(:source_metadata, :map, default: %{})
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
      description("Upsert canonical topup data for a tenant")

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
            source_system: Map.get(canonical, "source_system") || "stripe",
            source_id: Map.get(canonical, "source_id"),
            status: Map.get(canonical, "status") || :pending,
            source_metadata: Map.get(canonical, "source_metadata") || %{},
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)
    end
  end
end

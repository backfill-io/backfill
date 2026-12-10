# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.ReserveTransaction do
  @moduledoc """
  Ash resource for reserve transaction documents.

  Represents reserve holds and releases on Stripe balance:
  - Reserve holds (funds withheld for risk management)
  - Reserve releases (funds released from reserve)
  - Manual reserve adjustments

  Reserves are typically held when Stripe identifies elevated risk or
  during dispute periods. The amount is negative for holds (reducing
  available balance) and positive for releases.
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
    reserve_type currency amount description reason balance_transaction_id payout_id
    source_currency settlement_currency exchange_rate
  )a

  postgres do
    table("finance_reserve_transactions")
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

    # Reserve-specific fields
    attribute(:reserve_type, :string, allow_nil?: false)
    attribute(:status, :string, default: "completed")
    attribute(:currency, :string, allow_nil?: false)
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:description, :string)
    attribute(:reason, :string)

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
      description("Upsert canonical reserve transaction data for a tenant")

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
            status: Map.get(canonical, "status") || "completed",
            source_metadata: Map.get(canonical, "source_metadata") || %{},
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Transfer do
  @moduledoc """
  Ash resource for Stripe Connect transfer canonical documents.

  Represents transfers of funds to connected accounts on a Stripe Connect platform.
  Transfers move funds from the platform's Stripe balance to a connected account.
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
    destination_account_id currency amount description balance_transaction_id
    destination_payment_id amount_reversed source_transaction_id source_type source_currency
    settlement_currency exchange_rate created_at
  )a

  postgres do
    table("finance_transfers")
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

    # Destination connected account
    attribute(:destination_account_id, :string, allow_nil?: false)

    # Transfer details
    attribute(:currency, :string, allow_nil?: false)
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:description, :string)

    # Balance transaction for platform side
    attribute(:balance_transaction_id, :string)
    # Destination balance transaction on connected account
    attribute(:destination_payment_id, :string)

    # Reversal tracking
    attribute(:reversed, :boolean, default: false)
    attribute(:amount_reversed, :decimal)
    attribute(:reversal_ids, {:array, :string}, default: [])

    # Source charge/payment
    attribute(:source_transaction_id, :string)
    attribute(:source_type, :string)

    # Multicurrency support
    attribute(:source_currency, :string)
    attribute(:settlement_currency, :string)
    attribute(:exchange_rate, :decimal)

    # Timestamps
    attribute(:created_at, :utc_datetime_usec)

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
      description("Upsert canonical transfer data for a tenant")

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
            reversed: Map.get(canonical, "reversed") || false,
            reversal_ids: Map.get(canonical, "reversal_ids") || [],
            source_metadata: Map.get(canonical, "source_metadata") || %{},
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)
    end
  end
end

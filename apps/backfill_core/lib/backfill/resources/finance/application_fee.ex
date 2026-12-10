# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.ApplicationFee do
  @moduledoc """
  Ash resource for Stripe Connect application fee canonical documents.

  Represents platform fees collected on transactions processed through connected accounts.
  Application fees are automatically collected when using destination charges or
  Stripe Connect's `application_fee_amount` parameter.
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
    charge_id connected_account_id originating_transaction_id currency amount
    balance_transaction_id source_currency settlement_currency exchange_rate created_at
  )a

  postgres do
    table("finance_application_fees")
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

    # Related transactions
    attribute(:charge_id, :string)
    attribute(:connected_account_id, :string, allow_nil?: false)
    attribute(:originating_transaction_id, :string)

    # Fee details
    attribute(:currency, :string, allow_nil?: false)
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:amount_refunded, :decimal, default: Decimal.new(0))

    # Balance transaction (on platform account)
    attribute(:balance_transaction_id, :string)

    # Refund tracking
    attribute(:refunded, :boolean, default: false)
    attribute(:refund_ids, {:array, :string}, default: [])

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
      description("Upsert canonical application fee data for a tenant")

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
            amount_refunded: Map.get(canonical, "amount_refunded") || Decimal.new(0),
            refunded: Map.get(canonical, "refunded") || false,
            refund_ids: Map.get(canonical, "refund_ids") || [],
            source_metadata: Map.get(canonical, "source_metadata") || %{},
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.CapitalTransaction do
  @moduledoc """
  Ash resource for Stripe Capital financing transactions.

  Represents Stripe Capital financing activity:
  - Advances: Funds disbursed to the business
  - Repayments: Automatic withholdings from payouts
  - Reversals: Returned or refunded advances
  - Refunds: Partial or full refund of fees

  Stripe Capital provides financing to eligible businesses with repayment
  automatically deducted as a percentage of daily card sales.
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
    transaction_type currency amount financing_offer_id financing_transaction_id
    advance_amount fee_amount withhold_rate advance_paid_out_at linked_payment_id
    balance_transaction_id payout_id source_currency settlement_currency exchange_rate
  )a

  postgres do
    table("finance_capital_transactions")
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

    # Capital transaction type
    attribute(:transaction_type, :string, allow_nil?: false)

    # Transaction details
    attribute(:status, :string, default: "completed")
    attribute(:currency, :string, allow_nil?: false)
    attribute(:amount, :decimal, allow_nil?: false)

    # Financing offer reference
    attribute(:financing_offer_id, :string)
    attribute(:financing_transaction_id, :string)

    # Advance-specific fields
    attribute(:advance_amount, :decimal)
    attribute(:fee_amount, :decimal)
    attribute(:withhold_rate, :decimal)
    attribute(:advance_paid_out_at, :utc_datetime)

    # Repayment-specific fields
    attribute(:linked_payment_id, :string)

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
      description("Upsert canonical capital transaction data for a tenant")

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

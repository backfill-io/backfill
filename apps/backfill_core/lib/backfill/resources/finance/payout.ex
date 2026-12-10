# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Payout do
  @moduledoc """
  Ash resource for payout documents.

  Represents transfers from Stripe balance to external bank accounts.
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
    currency amount arrival_date method description destination failure_code failure_message
    balance_transaction_id gross_amount fees_amount refunds_amount adjustments_amount
    transaction_count reconciled_at unmapped_amount reconciliation_valid disputes_amount
    application_fees_amount source_currency settlement_currency exchange_rate
  )a

  postgres do
    table("finance_payouts")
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

    attribute :status, :atom do
      constraints(one_of: [:pending, :in_transit, :paid, :failed, :canceled])
      default(:pending)
      allow_nil?(false)
    end

    attribute(:currency, :string, allow_nil?: false)
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:arrival_date, :utc_datetime)
    attribute(:method, :string)
    attribute(:payout_type, :string)
    attribute(:description, :string)
    attribute(:destination, :string)
    attribute(:failure_code, :string)
    attribute(:failure_message, :string)

    # Payout reconciliation fields
    # The payout's own balance_transaction ID
    attribute(:balance_transaction_id, :string)
    # Aggregated amounts from constituent balance_transactions
    attribute(:gross_amount, :decimal)
    attribute(:fees_amount, :decimal)
    attribute(:refunds_amount, :decimal)
    attribute(:adjustments_amount, :decimal)
    # Number of transactions included in this payout
    attribute(:transaction_count, :integer)
    # List of balance_transaction IDs included in this payout
    attribute(:balance_transaction_ids, {:array, :string}, default: [])
    # Whether the payout has been reconciled
    attribute(:reconciled, :boolean, default: false)
    attribute(:reconciled_at, :utc_datetime_usec)

    # Reconciliation safety
    # Difference between payout amount and sum of known transaction categories
    attribute(:unmapped_amount, :decimal)
    # True when unmapped_amount is zero (reconciliation balances)
    attribute(:reconciliation_valid, :boolean)

    # Additional reconciliation aggregates
    # Amount from disputes in this payout period
    attribute(:disputes_amount, :decimal)
    # Application fees collected (for Connect platforms)
    attribute(:application_fees_amount, :decimal)
    # Direction: "to_bank" (normal), "from_bank" (instant payout reversal, returns)
    attribute(:direction, :string, default: "to_bank")

    # Multicurrency support
    attribute(:source_currency, :string)
    attribute(:settlement_currency, :string)
    attribute(:exchange_rate, :decimal)

    # Source metadata passthrough for conditional mapping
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

    create :create do
      accept([
        :tenant_id,
        :source_system,
        :source_id,
        :status,
        :currency,
        :amount,
        :arrival_date,
        :method,
        :payout_type,
        :description,
        :destination,
        :failure_code,
        :failure_message,
        :metadata
      ])
    end

    create :ingest_payout do
      description("Upsert canonical payout data for a tenant")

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
            status: Map.get(canonical, "status") || :pending,
            payout_type: Map.get(canonical, "type"),
            # Payout reconciliation fields
            balance_transaction_ids: Map.get(canonical, "balance_transaction_ids") || [],
            reconciled: Map.get(canonical, "reconciled") || false,
            # Reconciliation safety
            # Additional reconciliation aggregates
            direction: Map.get(canonical, "direction") || "to_bank",
            # Multicurrency support
            # Source metadata
            source_metadata: Map.get(canonical, "source_metadata") || %{},
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankTransfer do
  @moduledoc """
  Ash resource for bank-to-bank transfer documents.

  Represents transfers of funds between bank accounts within the business:
  - Moving money between checking and savings
  - Transferring to/from credit cards (payments)
  - Internal account transfers

  This creates balanced journal entries:
  - DR: To Account (receiving money)
  - CR: From Account (sending money)
  """
  use Ash.Resource,
    domain: Backfill.Domains.Banking,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "bank_transfer"

  require Ash.Query
  alias Ash.Changeset
  alias Backfill.Resources.Finance.DocumentTransition

  @statuses ~w(draft approved void)a

  postgres do
    table("finance_bank_transfers")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)

    # Source tracking
    attribute(:connection_id, :uuid, allow_nil?: true)
    attribute(:source_system, :string, allow_nil?: false)
    attribute(:source_id, :string, allow_nil?: false)
    attribute(:document_type, :string, allow_nil?: false, default: "finance.bank_transfer")
    attribute(:subsidiary_id, :string)

    # Transfer details
    attribute(:transfer_number, :string)
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:currency, :string, allow_nil?: false)
    attribute(:destination_amount, :decimal)
    attribute(:destination_currency, :string)
    attribute(:exchange_rate, :decimal)
    attribute(:residual_account_id, :uuid)
    attribute(:residual_type, :string)
    attribute(:transfer_date, :date, allow_nil?: false)
    attribute(:memo, :string)

    # From account (source of funds - will be credited)
    attribute(:from_account_id, :uuid, allow_nil?: false)

    # To account (destination of funds - will be debited)
    attribute(:to_account_id, :uuid, allow_nil?: false)

    # Status & workflow
    attribute :status, :atom do
      constraints(one_of: [:draft, :approved, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute(:approved_at, :utc_datetime_usec)
    attribute(:approved_by, :string)

    attribute(:metadata, :map, default: %{})

    timestamps(type: :utc_datetime_usec)
  end

  identities do
    identity(:source_identity, [:tenant_id, :connection_id, :source_system, :source_id],
      nils_distinct?: false
    )
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    belongs_to(:from_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :from_account_id
    )

    belongs_to(:to_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :to_account_id
    )
  end

  actions do
    defaults([:read, :destroy])

    create :ingest do
      description("Upsert bank transfer from reactor pipeline")

      upsert?(true)
      upsert_identity(:source_identity)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_type,
        :subsidiary_id,
        :transfer_number,
        :amount,
        :currency,
        :destination_amount,
        :destination_currency,
        :exchange_rate,
        :residual_account_id,
        :residual_type,
        :transfer_date,
        :memo,
        :from_account_id,
        :to_account_id,
        :status,
        :metadata
      ])

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:currency, :destination_currency], allow_nil_fields: [:destination_currency]}
      )

      # Validate that from_account and to_account are different
      validate(fn changeset, _ctx ->
        from_id = Changeset.get_attribute(changeset, :from_account_id)
        to_id = Changeset.get_attribute(changeset, :to_account_id)

        if from_id && to_id && from_id == to_id do
          {:error, field: :to_account_id, message: "cannot transfer to the same account"}
        else
          :ok
        end
      end)
    end

    create :create do
      description("Create a new bank transfer")
      primary?(true)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_type,
        :subsidiary_id,
        :transfer_number,
        :amount,
        :currency,
        :destination_amount,
        :destination_currency,
        :exchange_rate,
        :residual_account_id,
        :residual_type,
        :transfer_date,
        :memo,
        :from_account_id,
        :to_account_id,
        :status,
        :metadata
      ])

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:currency, :destination_currency], allow_nil_fields: [:destination_currency]}
      )

      change(fn changeset, _ctx ->
        # Generate source_id if not provided (for manual entries)
        case Changeset.get_attribute(changeset, :source_id) do
          nil -> Changeset.force_change_attribute(changeset, :source_id, Ash.UUID.generate())
          _ -> changeset
        end
      end)

      change(fn changeset, _ctx ->
        # Default source_system to manual if not provided
        case Changeset.get_attribute(changeset, :source_system) do
          nil -> Changeset.force_change_attribute(changeset, :source_system, "manual")
          _ -> changeset
        end
      end)

      # Validate that from_account and to_account are different
      validate(fn changeset, _ctx ->
        from_id = Changeset.get_attribute(changeset, :from_account_id)
        to_id = Changeset.get_attribute(changeset, :to_account_id)

        if from_id && to_id && from_id == to_id do
          {:error, field: :to_account_id, message: "cannot transfer to the same account"}
        else
          :ok
        end
      end)
    end

    update :update do
      description("Update bank transfer details")
      primary?(true)
      require_atomic?(false)

      accept([
        :transfer_number,
        :amount,
        :currency,
        :destination_amount,
        :destination_currency,
        :exchange_rate,
        :residual_account_id,
        :residual_type,
        :transfer_date,
        :memo,
        :from_account_id,
        :to_account_id,
        :metadata
      ])

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:currency, :destination_currency], allow_nil_fields: [:destination_currency]}
      )

      # Only allow updates if still in draft
      change(fn changeset, _ctx -> DocumentTransition.guard_status(changeset, [:status]) end)

      validate(fn changeset, _ctx ->
        case changeset.data.status do
          :draft ->
            :ok

          status ->
            {:error, field: :status, message: "cannot update transfer in status: #{status}"}
        end
      end)

      validate(fn changeset, _ctx ->
        from_id = Changeset.get_attribute(changeset, :from_account_id)
        to_id = Changeset.get_attribute(changeset, :to_account_id)

        if from_id && to_id && from_id == to_id do
          {:error, field: :to_account_id, message: "cannot transfer to the same account"}
        else
          :ok
        end
      end)

      change(
        {Backfill.Changes.VersionAfterMutation,
         document_type: "finance.bank_transfer",
         provenance_writer: :provenance_bank_transfer_writer?}
      )
    end

    update :approve do
      description("Approve a bank transfer")
      require_atomic?(false)

      argument(:approved_by, :string, allow_nil?: false)

      accept([])

      validate(fn changeset, _ctx ->
        case changeset.data.status do
          :draft ->
            :ok

          status ->
            {:error, field: :status, message: "can only approve draft transfers, got: #{status}"}
        end
      end)

      change(fn changeset, _ctx -> DocumentTransition.approve(changeset, :status) end)

      change(
        {Backfill.Changes.VersionAfterMutation,
         document_type: "finance.bank_transfer",
         provenance_writer: :provenance_bank_transfer_writer?}
      )
    end

    update :void do
      description("Void a bank transfer")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        status = changeset.data.status

        if status in [:draft, :approved] do
          :ok
        else
          {:error, field: :status, message: "cannot void transfer in status: #{status}"}
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> DocumentTransition.guard_status([:status])
        |> Changeset.force_change_attribute(:status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "finance.bank_transfer"})
    end

    read :by_status do
      description("List transfers by status")
      argument(:status, :atom, allow_nil?: false)

      filter(expr(status == ^arg(:status)))
    end

    read :in_date_range do
      description("List transfers in a date range")
      argument(:start_date, :date, allow_nil?: false)
      argument(:end_date, :date, allow_nil?: false)

      filter(expr(transfer_date >= ^arg(:start_date) and transfer_date <= ^arg(:end_date)))
    end

    read :for_account do
      description("List transfers involving a specific account")
      argument(:account_id, :uuid, allow_nil?: false)

      filter(expr(from_account_id == ^arg(:account_id) or to_account_id == ^arg(:account_id)))
    end

    read :by_source do
      description("Find transfers by source ID")
      argument(:source_id, :string, allow_nil?: false)

      filter(expr(source_id == ^arg(:source_id)))
    end

    read :for_bank_transactions do
      description("Find transfers linked to multiple bank transactions by source_id pattern")
      argument(:bank_transaction_ids, {:array, :uuid}, allow_nil?: false)

      # Source IDs are in format "bank_txn:{id}"
      prepare(fn query, context ->
        ids = Ash.Changeset.get_argument(query, :bank_transaction_ids)
        source_ids = Enum.map(ids, fn id -> "bank_txn:#{id}" end)

        Ash.Query.filter(query, source_id in ^source_ids)
      end)
    end
  end

  def statuses, do: @statuses
end

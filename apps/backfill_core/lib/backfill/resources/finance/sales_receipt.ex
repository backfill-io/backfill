# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.SalesReceipt do
  @moduledoc """
  Ash resource for sales receipt canonical documents.

  Sales receipts represent money coming into the business:
  - Manual sales receipts (consulting fees, services, deposits)
  - QBO-imported sales receipts (point-of-sale transactions)
  - Bank-imported deposits

  This is the unified resource for both manual income entries and
  QBO sales receipt imports.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Finance,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "sales_receipt"

  alias Ash.Changeset
  alias Backfill.Resources.Finance.CustomerResolver
  alias Backfill.Resources.Finance.DocumentRejection

  @statuses [:draft, :pending_approval, :approved, :rejected, :void]

  @source_systems ~w(manual bank_import api quickbooks)

  postgres do
    table("finance_sales_receipts")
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

    # Source tracking
    attribute(:source_system, :string, allow_nil?: false)
    attribute(:source_id, :string, allow_nil?: false)
    attribute(:document_type, :string, allow_nil?: false)
    attribute(:subsidiary_id, :string)

    # Receipt details
    attribute(:receipt_number, :string)
    attribute(:document_number, :string)
    attribute(:amount, :decimal)
    attribute(:total_amount, :decimal)
    attribute(:subtotal, :decimal)
    attribute(:tax_amount, :decimal)
    attribute(:discount_amount, :decimal)
    attribute(:currency, :string, allow_nil?: false)
    attribute(:document_date, :date)
    attribute(:effective_date, :date)
    attribute(:receipt_date, :date)
    attribute(:sales_rep_id, :string)
    attribute(:ship_method, :string)
    attribute(:description, :string)
    attribute(:category, :string)

    # Status & workflow
    attribute :approval_status, :atom do
      constraints(one_of: [:draft, :pending_approval, :approved, :rejected, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute(:submitted_at, :utc_datetime_usec)
    attribute(:approved_at, :utc_datetime_usec)
    attribute(:approved_by, :string)

    # Party & account
    attribute(:customer_id, :uuid)
    attribute(:customer_name, :string)
    attribute(:revenue_account_id, :uuid)
    attribute(:revenue_account_code, :string)

    # Deposit account - which bank account the money was deposited to
    # If nil, defaults to "cash" slot during journal entry creation
    attribute(:deposit_account_id, :uuid)

    # Source linking (if from bank transaction)
    attribute(:bank_transaction_id, :uuid)

    attribute(:metadata, :map, default: %{})

    # Address snapshots (immutable at transaction time)
    attribute(:billing_address, :map)
    attribute(:shipping_address, :map)
    attribute(:billing_state, :string)
    attribute(:billing_country_code, :string)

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

    belongs_to(:bank_transaction, Backfill.Resources.Finance.BankTransaction,
      attribute_type: :uuid,
      source_attribute: :bank_transaction_id,
      allow_nil?: true
    )

    belongs_to(:revenue_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :revenue_account_id,
      allow_nil?: true
    )

    belongs_to(:deposit_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :deposit_account_id,
      allow_nil?: true
    )

    belongs_to :customer, Backfill.Resources.Finance.Customer do
      attribute_type(:uuid)
      source_attribute(:customer_id)
      allow_nil?(true)
    end

    has_many(:versions, Backfill.Resources.CanonicalVersion, destination_attribute: :document_id)

    has_many :document_lines, Backfill.Resources.DocumentLine do
      destination_attribute(:document_id)
      filter(expr(version.latest == true))
    end
  end

  actions do
    defaults([:read])

    destroy :destroy do
      primary?(true)
      require_atomic?(false)
    end

    create :create do
      description("Create a new sales receipt")
      primary?(true)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_type,
        :subsidiary_id,
        :receipt_number,
        :document_number,
        :amount,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :currency,
        :document_date,
        :effective_date,
        :receipt_date,
        :sales_rep_id,
        :ship_method,
        :description,
        :category,
        :approval_status,
        :customer_id,
        :customer_name,
        :revenue_account_id,
        :revenue_account_code,
        :deposit_account_id,
        :bank_transaction_id,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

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

      change(fn changeset, _ctx ->
        # Default document_type
        case Changeset.get_attribute(changeset, :document_type) do
          nil ->
            Changeset.force_change_attribute(
              changeset,
              :document_type,
              "finance.sales_receipt.manual"
            )

          _ ->
            changeset
        end
      end)
    end

    update :update do
      description("Update sales receipt details")
      primary?(true)
      require_atomic?(false)

      accept([
        :receipt_number,
        :subsidiary_id,
        :amount,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :currency,
        :document_date,
        :effective_date,
        :receipt_date,
        :sales_rep_id,
        :ship_method,
        :description,
        :category,
        :customer_id,
        :customer_name,
        :revenue_account_id,
        :revenue_account_code,
        :deposit_account_id,
        :bank_transaction_id,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])
    end

    create :ingest do
      description("Upsert sales receipt from QBO or other source")
      upsert?(true)
      upsert_identity(:source_identity)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :receipt_number,
        :document_number,
        :subsidiary_id,
        :approval_status,
        :currency,
        :amount,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :document_date,
        :effective_date,
        :receipt_date,
        :sales_rep_id,
        :ship_method,
        :description,
        :category,
        :customer_name,
        :revenue_account_id,
        :revenue_account_code,
        :deposit_account_id,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      argument(:customer_id, :string)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_attribute(changeset, :tenant_id)
        raw_customer_id = Changeset.get_argument(changeset, :customer_id)
        resolved_id = CustomerResolver.resolve_customer_id(tenant_id, raw_customer_id)

        document_date =
          Changeset.get_attribute(changeset, :document_date) ||
            Changeset.get_attribute(changeset, :receipt_date)

        changeset
        |> Changeset.force_change_attribute(:customer_id, resolved_id)
        |> Changeset.force_change_attribute(:document_date, document_date)
        |> Changeset.force_change_attribute(
          :effective_date,
          Changeset.get_attribute(changeset, :effective_date) || document_date
        )
      end)

      change(fn changeset, _ctx ->
        # Default document_type for QBO imports
        case Changeset.get_attribute(changeset, :document_type) do
          nil ->
            Changeset.force_change_attribute(
              changeset,
              :document_type,
              "finance.sales_receipt"
            )

          _ ->
            changeset
        end
      end)

      change(fn changeset, _ctx ->
        Changeset.after_action(changeset, fn action_changeset, record ->
          unless action_changeset.context[:provenance_sales_receipt_writer?] do
            snapshot_address(record)
          end

          {:ok, record}
        end)
      end)
    end

    update :backfill_rollups do
      description("Backfill persisted sales receipt rollup fields from reconciled totals")
      require_atomic?(false)

      accept([
        :subtotal,
        :tax_amount,
        :discount_amount
      ])
    end

    update :submit_for_approval do
      description("Submit sales receipt for approval")
      require_atomic?(false)

      accept([])
      argument(:provenance_accepted_at, :utc_datetime_usec, public?: false)

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :draft do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "can only submit draft sales receipts, got: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        accepted_at =
          Changeset.get_argument(changeset, :provenance_accepted_at) || DateTime.utc_now()

        changeset
        |> Changeset.force_change_attribute(:approval_status, :pending_approval)
        |> Changeset.force_change_attribute(:submitted_at, accepted_at)
      end)
    end

    update :approve do
      description("Approve a sales receipt")
      require_atomic?(false)

      argument(:approved_by, :string, allow_nil?: false)
      argument(:provenance_accepted_at, :utc_datetime_usec, public?: false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status in [:draft, :pending_approval] do
          :ok
        else
          {:error,
           field: :approval_status,
           message:
             "can only approve draft/pending sales receipts, got: #{changeset.data.approval_status}"}
        end
      end)

      validate({Backfill.Validations.PostingReadiness, document_type: "sales_receipt"})

      change(fn changeset, _ctx ->
        approved_by = Changeset.get_argument(changeset, :approved_by)

        accepted_at =
          Changeset.get_argument(changeset, :provenance_accepted_at) || DateTime.utc_now()

        changeset
        |> Changeset.filter(approval_status: changeset.data.approval_status)
        |> Changeset.force_change_attribute(:approval_status, :approved)
        |> Changeset.force_change_attribute(:approved_at, accepted_at)
        |> Changeset.force_change_attribute(:approved_by, approved_by)
      end)
    end

    update :reject do
      description("Reject a pending sales receipt")
      require_atomic?(false)
      accept([])

      change(get_and_lock_for_update())
      validate({DocumentRejection, documents: "sales receipts"}, before_action?: true)
      change(before_action(&DocumentRejection.mark_rejected/2))
    end

    update :void do
      description("Void a sales receipt")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status in [:draft, :pending_approval] do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "cannot void sales receipt in status: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        Changeset.force_change_attribute(changeset, :approval_status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "finance.sales_receipt"})
    end

    read :by_status do
      description("List sales receipts by approval status")
      argument(:status, :atom, allow_nil?: false)

      filter(expr(approval_status == ^arg(:status)))
    end

    read :in_date_range do
      description("List sales receipts in a date range")
      argument(:start_date, :date, allow_nil?: false)
      argument(:end_date, :date, allow_nil?: false)

      filter(expr(receipt_date >= ^arg(:start_date) and receipt_date <= ^arg(:end_date)))
    end

    read :by_source do
      description("Find sales receipt by source ID")
      argument(:source_id, :string, allow_nil?: false)

      filter(expr(source_id == ^arg(:source_id)))
    end

    read :for_bank_transactions do
      description("Find sales receipts linked to multiple bank transactions")
      argument(:bank_transaction_ids, {:array, :uuid}, allow_nil?: false)

      filter(expr(bank_transaction_id in ^arg(:bank_transaction_ids)))
    end
  end

  calculations do
    calculate(:is_categorized, :boolean, expr(not is_nil(revenue_account_id)))
  end

  def statuses, do: @statuses
  def source_systems, do: @source_systems

  defp snapshot_address(%{customer_id: nil}), do: :ok

  defp snapshot_address(doc) do
    attrs =
      Backfill.Addresses.Snapshot.attrs_for(doc.tenant_id, "customer", doc.customer_id)

    if map_size(attrs) == 0 do
      :ok
    else
      doc
      |> Ash.Changeset.for_update(:update, attrs)
      |> Ash.update!(authorize?: false, tenant: doc.tenant_id)
    end
  end
end

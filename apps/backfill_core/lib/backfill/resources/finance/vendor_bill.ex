# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.VendorBill do
  @moduledoc """
  Ash resource for vendor bill canonical documents.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Procurement,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "vendor_bill"

  alias Ash.Changeset
  alias Backfill.Documents.Versioning
  alias Backfill.Resources.Finance.DocumentRejection

  postgres do
    table("finance_vendor_bills")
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
    attribute(:document_number, :string)
    attribute(:subsidiary_id, :string)
    # Reference to Finance.Vendor source_id
    attribute(:vendor_id, :string, allow_nil?: false)

    attribute :approval_status, :atom do
      constraints(one_of: [:draft, :pending_approval, :approved, :rejected, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute :payment_status, :atom do
      constraints(one_of: [:unpaid, :partially_paid, :paid, :uncollectible])
    end

    attribute(:submitted_at, :utc_datetime_usec)
    attribute(:approved_at, :utc_datetime_usec)
    attribute(:approved_by, :string)

    attribute(:currency, :string, allow_nil?: false)
    attribute(:total_amount, :decimal, allow_nil?: false)
    attribute(:subtotal, :decimal)
    attribute(:tax_amount, :decimal)
    attribute(:discount_amount, :decimal)
    attribute(:document_date, :date)
    attribute(:effective_date, :date)
    attribute(:bill_date, :date)
    attribute(:due_date, :date)
    attribute(:is_1099_eligible, :boolean, allow_nil?: false, default: false)
    attribute(:form_1099_type, :string)
    attribute(:metadata, :map, default: %{})

    # Balance tracking
    attribute(:amount_paid, :decimal, default: Decimal.new(0))
    attribute(:amount_remaining, :decimal)

    # Address snapshots (immutable at transaction time)
    attribute(:billing_address, :map)
    attribute(:shipping_address, :map)
    attribute(:billing_state, :string)
    attribute(:billing_country_code, :string)

    timestamps(type: :utc_datetime_usec)
  end

  identities do
    # With attribute-based multitenancy, tenant_id must be in the identity
    # because AshPostgres adds it to the ON CONFLICT clause
    identity(:source_identity, [:tenant_id, :connection_id, :source_system, :source_id],
      nils_distinct?: false
    )
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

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

    create :ingest do
      primary?(true)
      upsert?(true)
      upsert_identity(:source_identity)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_number,
        :subsidiary_id,
        :vendor_id,
        :approval_status,
        :payment_status,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :document_date,
        :effective_date,
        :bill_date,
        :due_date,
        :is_1099_eligible,
        :form_1099_type,
        :metadata,
        :amount_paid,
        :amount_remaining,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      change(fn changeset, _ctx ->
        document_date =
          Changeset.get_attribute(changeset, :document_date) ||
            Changeset.get_attribute(changeset, :bill_date)

        effective_date = Changeset.get_attribute(changeset, :effective_date) || document_date

        changeset
        |> Changeset.force_change_attribute(:document_date, document_date)
        |> Changeset.force_change_attribute(:effective_date, effective_date)
      end)

      change(fn changeset, _ctx ->
        Changeset.after_action(changeset, fn _changeset, record ->
          snapshot_address(record)
          {:ok, record}
        end)
      end)
    end

    update :update do
      primary?(true)
      require_atomic?(false)

      accept([
        :document_number,
        :subsidiary_id,
        :vendor_id,
        :approval_status,
        :payment_status,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :document_date,
        :effective_date,
        :bill_date,
        :due_date,
        :is_1099_eligible,
        :form_1099_type,
        :metadata,
        :amount_paid,
        :amount_remaining,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      change(fn changeset, _ctx ->
        document_date =
          Changeset.get_attribute(changeset, :document_date) ||
            Changeset.get_attribute(changeset, :bill_date)

        effective_date = Changeset.get_attribute(changeset, :effective_date) || document_date

        changeset
        |> Changeset.force_change_attribute(:document_date, document_date)
        |> Changeset.force_change_attribute(:effective_date, effective_date)
      end)
    end

    update :backfill_rollups do
      description("Backfill persisted vendor bill rollup fields from reconciled totals")
      require_atomic?(false)

      accept([
        :subtotal,
        :tax_amount,
        :discount_amount
      ])
    end

    update :submit_for_approval do
      description("Submit vendor bill for approval")
      require_atomic?(false)

      argument(:provenance_accepted_at, :utc_datetime_usec, public?: false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :draft do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "can only submit draft vendor bills, got: #{changeset.data.approval_status}"}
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
      description("Approve a pending vendor bill")
      require_atomic?(false)

      argument(:approved_by, :string, allow_nil?: false)
      argument(:provenance_accepted_at, :utc_datetime_usec, public?: false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :pending_approval do
          :ok
        else
          {:error,
           field: :approval_status,
           message:
             "can only approve pending vendor bills, got: #{changeset.data.approval_status}"}
        end
      end)

      validate({Backfill.Validations.PostingReadiness, document_type: "vendor_bill"})

      change(fn changeset, _ctx ->
        approved_by = Changeset.get_argument(changeset, :approved_by)

        accepted_at =
          Changeset.get_argument(changeset, :provenance_accepted_at) || DateTime.utc_now()

        changeset
        |> Changeset.filter(approval_status: changeset.data.approval_status)
        |> Changeset.force_change_attribute(:approval_status, :approved)
        |> Changeset.force_change_attribute(:approved_at, accepted_at)
        |> Changeset.force_change_attribute(:approved_by, approved_by)
        |> Changeset.after_action(fn changeset, bill ->
          unless changeset.context[:provenance_vendor_bill_writer?] do
            create_version_and_enqueue_policies(bill,
              actor: changeset.context[:private][:actor]
            )
          end

          {:ok, bill}
        end)
      end)
    end

    update :reject do
      description("Reject a pending vendor bill")
      require_atomic?(false)
      accept([])

      change(get_and_lock_for_update())
      validate({DocumentRejection, documents: "vendor bills"}, before_action?: true)
      change(before_action(&DocumentRejection.mark_rejected/2))
    end

    update :void do
      description("Void a vendor bill")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :void do
          {:error, field: :approval_status, message: "vendor bill is already voided"}
        else
          :ok
        end
      end)

      change(fn changeset, _ctx ->
        Changeset.force_change_attribute(changeset, :approval_status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "finance.vendor_bill"})
    end

    update :update_payment_balance do
      accept([])
      require_atomic?(false)

      argument(:amount_paid, :decimal, allow_nil?: false)

      change(fn changeset, _ctx ->
        amount_paid = Changeset.get_argument(changeset, :amount_paid)
        total = changeset.data.total_amount
        amount_remaining = Decimal.sub(total, amount_paid)

        payment_status =
          cond do
            Decimal.compare(amount_remaining, 0) in [:lt, :eq] -> :paid
            Decimal.compare(amount_paid, 0) == :gt -> :partially_paid
            true -> :unpaid
          end

        changeset
        |> Changeset.force_change_attribute(:amount_paid, amount_paid)
        |> Changeset.force_change_attribute(:amount_remaining, amount_remaining)
        |> Changeset.force_change_attribute(:payment_status, payment_status)
      end)
    end
  end

  defp create_version_and_enqueue_policies(bill, opts) do
    opts = Keyword.put_new(opts, :version_type, :correction)

    Versioning.create_correction_version_and_enqueue(
      bill,
      "finance.vendor_bill",
      bill.tenant_id,
      opts
    )
  end

  defp snapshot_address(_bill) do
    # vendor_id is a source-system string, not a UUID reference to Vendor.
    # Address snapshotting deferred until vendor_bill is normalized to UUID.
    :ok
  end
end

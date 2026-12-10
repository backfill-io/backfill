# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.CreditMemo do
  @moduledoc """
  Ash resource for customer credit memo canonical documents.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Procurement,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "credit_memo"

  alias Ash.Changeset
  alias Backfill.Documents.Versioning
  alias Backfill.Resources.Finance.CustomerResolver
  alias Backfill.Resources.Finance.DocumentRejection

  import Backfill.Resources.Finance.Lookups, only: [map_application_status: 1]

  postgres do
    table("finance_credit_memos")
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
    attribute(:customer_id, :uuid)

    attribute :approval_status, :atom do
      constraints(one_of: [:draft, :pending_approval, :approved, :rejected, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute :application_status, :atom do
      constraints(one_of: [:open, :partially_applied, :applied])
      default(:open)
      allow_nil?(false)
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
    attribute(:issued_at, :utc_datetime_usec)
    attribute(:metadata, :map, default: %{})

    # Balance tracking
    attribute(:amount_applied, :decimal, default: Decimal.new(0))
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

    update :update do
      require_atomic?(false)

      accept([
        :approval_status,
        :application_status,
        :metadata,
        :document_number,
        :subsidiary_id,
        :customer_id,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :document_date,
        :effective_date,
        :issued_at,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])
    end

    update :backfill_rollups do
      description("Backfill persisted credit memo rollup fields from reconciled totals")
      require_atomic?(false)

      accept([
        :subtotal,
        :tax_amount,
        :discount_amount
      ])
    end

    update :void do
      description("Void a credit memo")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :void do
          {:error, field: :approval_status, message: "credit memo is already voided"}
        else
          :ok
        end
      end)

      change(fn changeset, _ctx ->
        Changeset.force_change_attribute(changeset, :approval_status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "credit_memo"})
    end

    update :submit_for_approval do
      description("Submit credit memo for approval")
      require_atomic?(false)

      argument(:provenance_accepted_at, :utc_datetime_usec, public?: false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :draft do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "can only submit draft credit memos, got: #{changeset.data.approval_status}"}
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
      description("Approve a pending credit memo")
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
             "can only approve pending credit memos, got: #{changeset.data.approval_status}"}
        end
      end)

      validate({Backfill.Validations.PostingReadiness, document_type: "credit_memo"})

      change(fn changeset, _ctx ->
        approved_by = Changeset.get_argument(changeset, :approved_by)

        accepted_at =
          Changeset.get_argument(changeset, :provenance_accepted_at) || DateTime.utc_now()

        changeset
        |> Changeset.filter(approval_status: changeset.data.approval_status)
        |> Changeset.force_change_attribute(:approval_status, :approved)
        |> Changeset.force_change_attribute(:approved_at, accepted_at)
        |> Changeset.force_change_attribute(:approved_by, approved_by)
        |> Changeset.after_action(fn changeset, memo ->
          unless changeset.context[:provenance_credit_memo_writer?] do
            create_version_and_enqueue_policies(memo,
              actor: changeset.context[:private][:actor]
            )
          end

          {:ok, memo}
        end)
      end)
    end

    update :reject do
      description("Reject a pending credit memo")
      require_atomic?(false)
      accept([])

      change(get_and_lock_for_update())
      validate({DocumentRejection, documents: "credit memos"}, before_action?: true)
      change(before_action(&DocumentRejection.mark_rejected/2))
    end

    update :update_application_balance do
      accept([])
      require_atomic?(false)

      argument(:amount_applied, :decimal, allow_nil?: false)

      change(fn changeset, _ctx ->
        amount_applied = Changeset.get_argument(changeset, :amount_applied)
        total = changeset.data.total_amount
        amount_remaining = Decimal.sub(total, amount_applied)

        application_status =
          cond do
            Decimal.compare(amount_remaining, 0) in [:lt, :eq] -> :applied
            Decimal.compare(amount_applied, 0) == :gt -> :partially_applied
            true -> :open
          end

        changeset
        |> Changeset.force_change_attribute(:amount_applied, amount_applied)
        |> Changeset.force_change_attribute(:amount_remaining, amount_remaining)
        |> Changeset.force_change_attribute(:application_status, application_status)
      end)
    end

    update :refresh_ingest_application_balance do
      accept([])
      require_atomic?(false)

      argument(:amount_applied, :decimal, allow_nil?: false)

      change(fn changeset, _ctx ->
        amount_applied = Changeset.get_argument(changeset, :amount_applied)
        total = changeset.data.total_amount

        changeset
        |> Changeset.force_change_attribute(:amount_applied, amount_applied)
        |> Changeset.force_change_attribute(:amount_remaining, Decimal.sub(total, amount_applied))
      end)
    end

    create :ingest do
      primary?(true)
      upsert?(true)
      upsert_identity(:source_identity)

      upsert_fields([
        :connection_id,
        :document_number,
        :customer_id,
        :approval_status,
        :subsidiary_id,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :document_date,
        :effective_date,
        :issued_at,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_number,
        :subsidiary_id,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :document_date,
        :effective_date,
        :issued_at,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      # Accept customer_id as string argument so names/source_ids can be resolved
      argument(:customer_id, :string)
      # Accept status as string argument for backward compat — mapped to split fields
      argument(:status, :string)
      argument(:approval_status, :string)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_attribute(changeset, :tenant_id)
        raw_customer_id = Changeset.get_argument(changeset, :customer_id)
        raw_status = Changeset.get_argument(changeset, :status)
        raw_approval_status = Changeset.get_argument(changeset, :approval_status)

        resolved_id = CustomerResolver.resolve_customer_id(tenant_id, raw_customer_id)

        total = Changeset.get_attribute(changeset, :total_amount)
        amount_applied = Changeset.get_attribute(changeset, :amount_applied) || Decimal.new(0)

        document_date =
          Changeset.get_attribute(changeset, :document_date) ||
            case Changeset.get_attribute(changeset, :issued_at) do
              %DateTime{} = issued_at -> DateTime.to_date(issued_at)
              _ -> nil
            end

        changeset
        |> Changeset.force_change_attribute(:customer_id, resolved_id)
        |> Changeset.force_change_attribute(
          :approval_status,
          map_approval_status(raw_approval_status || raw_status)
        )
        |> Changeset.force_change_attribute(
          :application_status,
          map_application_status(raw_status)
        )
        |> Changeset.force_change_attribute(:document_date, document_date)
        |> Changeset.force_change_attribute(
          :effective_date,
          Changeset.get_attribute(changeset, :effective_date) || document_date
        )
        |> Changeset.force_change_attribute(:amount_applied, amount_applied)
        |> Changeset.force_change_attribute(
          :amount_remaining,
          if(total, do: Decimal.sub(total, amount_applied), else: nil)
        )
      end)

      change(fn changeset, _ctx ->
        Changeset.after_action(changeset, fn action_changeset, record ->
          if action_changeset.context[:provenance_credit_memo_writer?] do
            {:ok, record}
          else
            with {:ok, record} <- recalculate_application_balance(record) do
              snapshot_address(record)
              {:ok, record}
            end
          end
        end)
      end)
    end
  end

  defp recalculate_application_balance(%{total_amount: nil} = record), do: {:ok, record}

  defp recalculate_application_balance(record) do
    amount_applied = record.amount_applied || Decimal.new(0)

    action =
      if Decimal.equal?(amount_applied, Decimal.new(0)) do
        :refresh_ingest_application_balance
      else
        :update_application_balance
      end

    record
    |> Changeset.for_update(action, %{amount_applied: amount_applied})
    |> Ash.update(authorize?: false, tenant: record.tenant_id)
  end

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

  # Map incoming status strings to approval_status atoms
  defp map_approval_status(nil), do: :approved
  defp map_approval_status(:draft), do: :draft
  defp map_approval_status(:pending_approval), do: :pending_approval
  defp map_approval_status(:approved), do: :approved
  defp map_approval_status(:rejected), do: :rejected
  defp map_approval_status(:void), do: :void
  defp map_approval_status("draft"), do: :draft
  defp map_approval_status("pending_approval"), do: :pending_approval
  defp map_approval_status("approved"), do: :approved
  defp map_approval_status("rejected"), do: :rejected
  defp map_approval_status("void"), do: :void
  defp map_approval_status(_), do: :approved

  defp create_version_and_enqueue_policies(memo, opts) do
    opts = Keyword.put_new(opts, :version_type, :correction)

    Versioning.create_correction_version_and_enqueue(
      memo,
      "finance.credit_memo",
      memo.tenant_id,
      opts
    )
  end
end

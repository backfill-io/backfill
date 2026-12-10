# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.PurchaseOrder do
  @moduledoc """
  Ash resource for purchase order canonical documents.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Procurement,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "purchase_order"

  alias Ash.Changeset
  alias Backfill.Resources.Finance.DocumentRejection

  import Backfill.Resources.Finance.Lookups, only: [resolve_vendor_id: 2]

  postgres do
    table("finance_purchase_orders")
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
    attribute(:document_type, :string, allow_nil?: false, default: "finance.purchase_order")
    attribute(:subsidiary_id, :string)
    attribute(:description, :string)
    attribute(:vendor_name, :string)
    attribute(:vendor_id, :uuid)

    attribute :approval_status, :atom do
      constraints(one_of: [:draft, :pending_approval, :approved, :rejected, :void])
      default(:draft)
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
    attribute(:issued_at, :utc_datetime_usec)
    attribute(:expected_date, :date)
    attribute(:metadata, :map, default: %{})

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
    identity(:source_identity, [:tenant_id, :connection_id, :source_system, :source_id])
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    belongs_to :vendor, Backfill.Resources.Finance.Vendor do
      attribute_type(:uuid)
      source_attribute(:vendor_id)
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
      primary?(true)

      accept([
        :tenant_id,
        :document_number,
        :subsidiary_id,
        :description,
        :vendor_id,
        :vendor_name,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :issued_at,
        :expected_date,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(
          :source_id,
          Changeset.get_attribute(changeset, :source_id) ||
            "manual-#{System.system_time(:millisecond)}"
        )
        |> Changeset.force_change_attribute(
          :source_system,
          Changeset.get_attribute(changeset, :source_system) || "manual"
        )
        |> Changeset.force_change_attribute(:document_type, "finance.purchase_order")
      end)
    end

    update :update do
      require_atomic?(false)

      accept([
        :document_number,
        :subsidiary_id,
        :description,
        :vendor_id,
        :vendor_name,
        :approval_status,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :issued_at,
        :expected_date,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])
    end

    update :backfill_rollups do
      description("Backfill persisted purchase order rollup fields from reconciled totals")
      require_atomic?(false)

      accept([
        :subtotal,
        :tax_amount,
        :discount_amount
      ])
    end

    update :void do
      description("Void a purchase order")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :void do
          {:error, field: :approval_status, message: "purchase order is already voided"}
        else
          :ok
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:approval_status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "finance.purchase_order"})
    end

    update :submit_for_approval do
      description("Submit purchase order for approval")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :draft do
          :ok
        else
          {:error,
           field: :approval_status,
           message:
             "can only submit draft purchase orders, got: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:approval_status, :pending_approval)
        |> Changeset.force_change_attribute(:submitted_at, DateTime.utc_now())
      end)
    end

    update :approve do
      description("Approve a pending purchase order")
      require_atomic?(false)

      argument(:approved_by, :string, allow_nil?: false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status in [:pending_approval, :draft] do
          :ok
        else
          {:error,
           field: :approval_status,
           message:
             "can only approve pending/draft purchase orders, got: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        approved_by = Changeset.get_argument(changeset, :approved_by)

        changeset
        |> Changeset.filter(approval_status: changeset.data.approval_status)
        |> Changeset.force_change_attribute(:approval_status, :approved)
        |> Changeset.force_change_attribute(:approved_at, DateTime.utc_now())
        |> Changeset.force_change_attribute(:approved_by, approved_by)
        |> Changeset.after_action(fn _changeset, po ->
          create_version_and_enqueue_policies(po)
          {:ok, po}
        end)
      end)
    end

    update :reject do
      description("Reject a pending purchase order")
      require_atomic?(false)
      accept([])

      change(get_and_lock_for_update())
      validate({DocumentRejection, documents: "purchase orders"}, before_action?: true)
      change(before_action(&DocumentRejection.mark_rejected/2))
    end

    create :ingest do
      upsert?(true)
      upsert_identity(:source_identity)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_number,
        :subsidiary_id,
        :description,
        :vendor_name,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :issued_at,
        :expected_date,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      # Accept vendor_id as string argument so names/source_ids can be resolved
      argument(:vendor_id, :string)
      # Accept status as string argument for backward compat — mapped to approval_status
      argument(:status, :string)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_attribute(changeset, :tenant_id)
        raw_vendor_id = Changeset.get_argument(changeset, :vendor_id)
        raw_status = Changeset.get_argument(changeset, :status)
        resolved_id = resolve_vendor_id(tenant_id, raw_vendor_id)

        changeset
        |> Changeset.force_change_attribute(:vendor_id, resolved_id)
        |> Changeset.force_change_attribute(
          :approval_status,
          map_approval_status(raw_status)
        )
        |> Changeset.force_change_attribute(:document_type, "finance.purchase_order")
      end)

      change(fn changeset, _ctx ->
        Changeset.after_action(changeset, fn _changeset, record ->
          snapshot_address(record)
          {:ok, record}
        end)
      end)
    end
  end

  defp snapshot_address(%{vendor_id: nil}), do: :ok

  defp snapshot_address(doc) do
    attrs =
      Backfill.Addresses.Snapshot.attrs_for(doc.tenant_id, "vendor", doc.vendor_id)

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
  defp map_approval_status("open"), do: :approved
  defp map_approval_status("closed"), do: :approved
  defp map_approval_status(_), do: :approved

  defp create_version_and_enqueue_policies(po) do
    alias Backfill.Documents.{LinesPersistence, Versioning}

    payload_map = %{
      "id" => po.source_id,
      "source_id" => po.source_id,
      "source_system" => po.source_system,
      "connection_id" => po.connection_id,
      "document_number" => po.document_number,
      "vendor_id" => po.vendor_id && to_string(po.vendor_id),
      "status" => "approved",
      "currency" => po.currency,
      "total_amount" => po.total_amount && Decimal.to_string(po.total_amount),
      "issued_at" => po.issued_at && DateTime.to_iso8601(po.issued_at),
      "expected_date" => po.expected_date && Date.to_iso8601(po.expected_date),
      "metadata" => po.metadata || %{}
    }

    case Versioning.create_version_and_enqueue(po, "finance.purchase_order", po.tenant_id,
           payload_map: payload_map
         ) do
      {:ok, version} ->
        LinesPersistence.copy_lines_to_version(po.id, version.id, po.tenant_id)
        {:ok, version}

      error ->
        error
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Quote do
  @moduledoc """
  Ash resource for customer quote canonical documents.

  Quotes have a two-phase status workflow:
  - Internal `approval_status`: draft → pending_approval → approved/rejected/void
  - Customer-facing `status`: draft → open → accepted/expired/void
  """
  use Ash.Resource,
    domain: Backfill.Domains.Procurement,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "quote"

  alias Ash.Changeset
  alias Backfill.Resources.Finance.CustomerResolver
  alias Backfill.Resources.Finance.DocumentRejection

  postgres do
    table("finance_quotes")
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
    attribute(:document_type, :string, allow_nil?: false, default: "finance.quote")
    attribute(:subsidiary_id, :string)
    attribute(:description, :string)
    attribute(:customer_name, :string)
    attribute(:customer_id, :uuid)

    attribute :status, :atom do
      constraints(one_of: [:draft, :open, :accepted, :expired, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute :approval_status, :atom do
      constraints(one_of: [:draft, :pending_approval, :approved, :rejected, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute(:submitted_at, :utc_datetime_usec)
    attribute(:approved_at, :utc_datetime_usec)
    attribute(:approved_by, :string)
    attribute(:accepted_at, :utc_datetime_usec)

    attribute(:currency, :string, allow_nil?: false)
    attribute(:total_amount, :decimal, allow_nil?: false)
    attribute(:subtotal, :decimal)
    attribute(:tax_amount, :decimal)
    attribute(:discount_amount, :decimal)
    attribute(:issued_at, :utc_datetime_usec)
    attribute(:expires_at, :utc_datetime_usec)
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
    # because AshPostgres adds it to the ON CONFLICT clause.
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

    create :create do
      primary?(true)

      accept([
        :tenant_id,
        :document_number,
        :subsidiary_id,
        :description,
        :customer_id,
        :customer_name,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :issued_at,
        :expires_at,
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
            "manual-#{Ash.UUID.generate()}"
        )
        |> Changeset.force_change_attribute(
          :source_system,
          Changeset.get_attribute(changeset, :source_system) || "manual"
        )
        |> Changeset.force_change_attribute(:document_type, "finance.quote")
      end)
    end

    update :update do
      require_atomic?(false)

      accept([
        :document_number,
        :subsidiary_id,
        :description,
        :customer_id,
        :customer_name,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :issued_at,
        :expires_at,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])
    end

    update :backfill_rollups do
      description("Backfill persisted quote rollup fields from reconciled totals")
      require_atomic?(false)

      accept([
        :subtotal,
        :tax_amount,
        :discount_amount
      ])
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
        :customer_name,
        :currency,
        :total_amount,
        :subtotal,
        :tax_amount,
        :discount_amount,
        :issued_at,
        :expires_at,
        :metadata,
        :billing_address,
        :shipping_address,
        :billing_state,
        :billing_country_code
      ])

      # Accept customer_id as string argument so names/source_ids can be resolved
      argument(:customer_id, :string)
      # Accept status as string argument for backward compat
      argument(:status, :string)
      argument(:approval_status, :string)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_attribute(changeset, :tenant_id)
        raw_customer_id = Changeset.get_argument(changeset, :customer_id)
        raw_status = Changeset.get_argument(changeset, :status)
        raw_approval_status = Changeset.get_argument(changeset, :approval_status)
        resolved_id = CustomerResolver.resolve_customer_id(tenant_id, raw_customer_id)

        changeset
        |> Changeset.force_change_attribute(:customer_id, resolved_id)
        |> Changeset.force_change_attribute(:status, map_status(raw_status))
        |> Changeset.force_change_attribute(
          :approval_status,
          map_approval_status(raw_approval_status || raw_status)
        )
        |> Changeset.force_change_attribute(:document_type, "finance.quote")
      end)

      change(fn changeset, _ctx ->
        Changeset.after_action(changeset, fn _changeset, record ->
          snapshot_address(record)
          {:ok, record}
        end)
      end)
    end

    update :submit_for_approval do
      description("Submit quote for approval")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :draft do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "can only submit draft quotes, got: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:approval_status, :pending_approval)
        |> Changeset.force_change_attribute(:submitted_at, DateTime.utc_now())
      end)
    end

    update :approve do
      description("Approve a pending quote")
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
             "can only approve pending/draft quotes, got: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        approved_by = Changeset.get_argument(changeset, :approved_by)

        changeset
        |> Changeset.filter(approval_status: changeset.data.approval_status)
        |> Changeset.force_change_attribute(:approval_status, :approved)
        |> Changeset.force_change_attribute(:approved_at, DateTime.utc_now())
        |> Changeset.force_change_attribute(:approved_by, approved_by)
        |> Changeset.after_action(fn _changeset, quote ->
          create_version_and_enqueue_policies(quote)
          {:ok, quote}
        end)
      end)
    end

    update :reject do
      description("Reject a pending quote")
      require_atomic?(false)
      accept([])

      change(get_and_lock_for_update())
      validate({DocumentRejection, documents: "quotes"}, before_action?: true)
      change(before_action(&DocumentRejection.mark_rejected/2))
    end

    update :void do
      description("Void a quote")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :void do
          {:error, field: :approval_status, message: "quote is already voided"}
        else
          :ok
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:approval_status, :void)
        |> Changeset.force_change_attribute(:status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "quote"})
    end

    update :send_quote do
      description("Mark quote as sent to customer (draft/approved → open)")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status in [:draft, :approved] do
          :ok
        else
          {:error,
           field: :approval_status,
           message:
             "can only send draft or approved quotes, got: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:status, :open)
        |> then(fn cs ->
          if changeset.data.approval_status == :draft do
            Changeset.force_change_attribute(cs, :approval_status, :approved)
          else
            cs
          end
        end)
      end)
    end

    update :accept do
      description("Mark quote as accepted by customer")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.status == :open do
          :ok
        else
          {:error,
           field: :status, message: "can only accept open quotes, got: #{changeset.data.status}"}
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:status, :accepted)
        |> Changeset.force_change_attribute(:accepted_at, DateTime.utc_now())
      end)
    end

    update :expire do
      description("Mark quote as expired")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.status == :open do
          :ok
        else
          {:error,
           field: :status, message: "can only expire open quotes, got: #{changeset.data.status}"}
        end
      end)

      change(fn changeset, _ctx ->
        Changeset.force_change_attribute(changeset, :status, :expired)
      end)
    end
  end

  # Map incoming status strings to status atoms
  defp map_status(nil), do: :draft
  defp map_status("draft"), do: :draft
  defp map_status("open"), do: :open
  defp map_status("accepted"), do: :accepted
  defp map_status("expired"), do: :expired
  defp map_status("void"), do: :void
  defp map_status(_), do: :draft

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

  defp create_version_and_enqueue_policies(quote) do
    alias Backfill.Documents.{LinesPersistence, Versioning}

    payload_map = %{
      "id" => quote.source_id,
      "source_id" => quote.source_id,
      "source_system" => quote.source_system,
      "connection_id" => quote.connection_id,
      "document_number" => quote.document_number,
      "customer_id" => quote.customer_id && to_string(quote.customer_id),
      "status" => to_string(quote.status),
      "approval_status" => to_string(quote.approval_status),
      "currency" => quote.currency,
      "total_amount" => quote.total_amount && Decimal.to_string(quote.total_amount),
      "issued_at" => quote.issued_at && DateTime.to_iso8601(quote.issued_at),
      "expires_at" => quote.expires_at && DateTime.to_iso8601(quote.expires_at),
      "metadata" => quote.metadata || %{}
    }

    case Versioning.create_version_and_enqueue(quote, "finance.quote", quote.tenant_id,
           payload_map: payload_map
         ) do
      {:ok, version} ->
        LinesPersistence.copy_lines_to_version(quote.id, version.id, quote.tenant_id)
        {:ok, version}

      error ->
        error
    end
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
end

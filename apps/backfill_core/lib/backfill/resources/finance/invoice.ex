# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Invoice do
  @moduledoc """
  Ash resource for customer invoice canonical documents.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Finance,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "invoice"

  alias Ash.Changeset
  alias Backfill.Addresses.Snapshot
  alias Backfill.Canonical.Attributes
  alias Backfill.Changes.VersionAfterMutation
  alias Backfill.Resources.Finance.CustomerResolver
  alias Backfill.Resources.Finance.{DocumentRejection, DocumentTransition}
  import Backfill.Resources.CanonicalUtils

  @canonical_fields ~w(
    subsidiary_id currency total_amount subscription_id subtotal tax_amount tax_behavior
    discount_amount balance_transaction_id fee_amount net_amount shipping_amount
    source_currency settlement_currency exchange_rate connected_account_id
    application_fee_amount billing_address shipping_address ship_method
  )a

  postgres do
    # Renamed table
    table("finance_invoices")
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
    attribute(:document_type, :string, allow_nil?: false)
    attribute(:document_number, :string)
    attribute(:subsidiary_id, :string)
    attribute(:customer_id, :uuid)

    attribute :approval_status, :atom do
      constraints(one_of: [:draft, :pending_approval, :approved, :rejected, :void])
      default(:draft)
      allow_nil?(false)
    end

    attribute :payment_status, :atom do
      constraints(one_of: [:unpaid, :partially_paid, :paid, :uncollectible])
      default(:unpaid)
    end

    attribute(:submitted_at, :utc_datetime_usec)
    attribute(:approved_at, :utc_datetime_usec)
    attribute(:approved_by, :string)
    attribute(:currency, :string, allow_nil?: false)
    attribute(:total_amount, :decimal, allow_nil?: false)
    attribute(:recorded_at, :utc_datetime_usec)
    attribute(:document_date, :date)
    attribute(:effective_date, :date)
    attribute(:due_date, :date)
    attribute(:metadata, :map, default: %{})

    # Subscription & revenue recognition (9.6.4)
    attribute(:subscription_id, :string)
    attribute(:period_start, :utc_datetime_usec)
    attribute(:period_end, :utc_datetime_usec)

    # Tax details (9.6.4)
    attribute(:subtotal, :decimal)
    attribute(:tax_amount, :decimal)
    attribute(:tax_behavior, :string)
    attribute(:tax_details, {:array, :map}, default: [])

    # Discount information (9.6.4)
    attribute(:discount_amount, :decimal)
    attribute(:discount_details, {:array, :map}, default: [])

    # Fee & payout linkage (9.6.4)
    attribute(:balance_transaction_id, :string)
    attribute(:fee_amount, :decimal)
    attribute(:net_amount, :decimal)

    # Shipping costs (9.6.4)
    attribute(:shipping_amount, :decimal)
    attribute(:shipping_details, :map, default: %{})

    # Multicurrency support (9.6.4)
    attribute(:source_currency, :string)
    attribute(:settlement_currency, :string)
    attribute(:exchange_rate, :decimal)

    # Connect attribution (9.6.4)
    attribute(:connected_account_id, :string)
    attribute(:application_fee_amount, :decimal)

    # Address snapshots (immutable at transaction time)
    attribute(:billing_address, :map)
    attribute(:shipping_address, :map)
    attribute(:ship_method, :string)
    attribute(:billing_state, :string)
    attribute(:billing_country_code, :string)

    # Source metadata passthrough
    attribute(:source_metadata, :map, default: %{})

    # Balance tracking
    attribute(:amount_paid, :decimal, default: Decimal.new(0))
    attribute(:balance_due, :decimal)

    # Attachment fields
    attribute(:attachment_url, :string)
    attribute(:attachment_filename, :string)
    attribute(:attachment_content_type, :string)
    attribute(:attachment_storage_path, :string)

    # PDF URLs
    attribute(:invoice_pdf_url, :string)
    attribute(:generated_pdf_path, :string)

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

    read :eligible_for_payment do
      description("Open invoices for a customer, including the payment's existing applications")
      argument(:customer_id, :uuid, allow_nil?: false)
      argument(:functional_currency, :string, allow_nil?: false)
      argument(:allocated_ids, {:array, :uuid}, default: [])
      argument(:priority_ids, {:array, :uuid}, default: [])

      filter(
        expr(
          customer_id == ^arg(:customer_id) and currency == ^arg(:functional_currency) and
            (id in ^arg(:allocated_ids) or
               (approval_status in [:draft, :approved] and
                  (is_nil(payment_status) or payment_status in [:unpaid, :partially_paid]) and
                  (balance_due > 0 or (is_nil(balance_due) and total_amount > 0))))
        )
      )

      prepare(fn query, _context ->
        require Ash.Sort

        # Prioritize initial selections only for display. Auto-apply always uses date order.
        oldest = [document_date: :asc_nils_last, id: :asc]

        case Ash.Query.get_argument(query, :priority_ids) do
          [] ->
            Ash.Query.sort(query, oldest)

          ids ->
            Ash.Query.sort(query, [{Ash.Sort.expr_sort(id in ^ids, :boolean), :desc} | oldest])
        end
      end)

      prepare(
        build(
          select: [
            :id,
            :source_id,
            :document_number,
            :document_date,
            :currency,
            :balance_due,
            :approval_status,
            :payment_status,
            :total_amount
          ]
        )
      )

      pagination(offset?: true, keyset?: true, required?: false)
    end

    destroy :destroy do
      primary?(true)
      require_atomic?(false)
    end

    update :update do
      require_atomic?(false)

      accept([
        :approval_status,
        :payment_status,
        :metadata,
        :document_number,
        :subsidiary_id,
        :customer_id,
        :total_amount,
        :document_date,
        :effective_date,
        :due_date,
        :amount_paid,
        :balance_due,
        :tax_behavior,
        :discount_details,
        :shipping_details,
        :billing_address,
        :shipping_address,
        :ship_method,
        :billing_state,
        :billing_country_code
      ])

      change(&DocumentTransition.guard_approval_change/2)
    end

    update :ingest_invoice_update do
      description("Update canonical invoice metadata for an exact authenticated target")
      require_atomic?(false)

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)
      change(&ingest_canonical/2)
    end

    update :void do
      description("Void an invoice")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :void do
          {:error, field: :approval_status, message: "invoice is already voided"}
        else
          :ok
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> DocumentTransition.guard_status()
        |> Changeset.force_change_attribute(:approval_status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "finance.invoice"})
    end

    update :update_balance do
      accept([])
      require_atomic?(false)

      argument(:amount_paid, :decimal, allow_nil?: false)

      change(fn changeset, _ctx ->
        amount_paid = Changeset.get_argument(changeset, :amount_paid)
        total = changeset.data.total_amount
        balance_due = Decimal.sub(total, amount_paid)

        payment_status =
          cond do
            Decimal.compare(balance_due, 0) in [:lt, :eq] -> :paid
            Decimal.compare(amount_paid, 0) == :gt -> :partially_paid
            true -> :unpaid
          end

        changeset
        |> Changeset.force_change_attribute(:amount_paid, amount_paid)
        |> Changeset.force_change_attribute(:balance_due, balance_due)
        |> Changeset.force_change_attribute(:payment_status, payment_status)
      end)
    end

    update :backfill_rollups do
      description("Backfill persisted invoice rollup fields from reconciled totals")
      require_atomic?(false)

      accept([
        :subtotal,
        :tax_amount,
        :discount_amount
      ])
    end

    update :mark_paid do
      # Invoked on an already-loaded record (the API confirm path); the default
      # atomic update path fails to resolve a read action for this resource, so
      # use the standard read-modify-write path like the other update actions.
      require_atomic?(false)
      accept([])
      change(set_attribute(:payment_status, :paid))
    end

    update :mark_partially_paid do
      require_atomic?(false)
      accept([])
      change(set_attribute(:payment_status, :partially_paid))
    end

    update :attach_file do
      description("Attach a file to the invoice")
      require_atomic?(false)

      accept([
        :attachment_url,
        :attachment_filename,
        :attachment_content_type,
        :attachment_storage_path
      ])

      # A scoped upload may have read the draft before it was submitted.
      # Enforce eligibility in the UPDATE even for a stale Ash record.
      change(fn changeset, %{actor: actor} ->
        if Backfill.BookkeepingAccess.active?(actor, :invoice_pdf),
          do: Changeset.filter(changeset, approval_status: :draft),
          else: changeset
      end)
    end

    update :set_generated_pdf do
      description("Set the generated PDF path for the invoice")

      accept([:generated_pdf_path])
    end

    update :submit_for_approval do
      description("Submit invoice for approval")
      require_atomic?(false)

      accept([])

      change(fn changeset, _ctx -> DocumentTransition.submit(changeset, "invoices") end)
    end

    update :approve do
      description("Approve a pending invoice")
      require_atomic?(false)

      argument(:approved_by, :string, allow_nil?: false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :pending_approval do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "can only approve pending invoices, got: #{changeset.data.approval_status}"}
        end
      end)

      validate({Backfill.Validations.PostingReadiness, document_type: "invoice"})

      change(fn changeset, _ctx ->
        changeset
        |> DocumentTransition.approve()
        |> VersionAfterMutation.correction("finance.invoice", :provenance_invoice_writer?)
      end)
    end

    update :reject do
      description("Reject a pending invoice")
      require_atomic?(false)
      accept([])

      change(get_and_lock_for_update())
      validate({DocumentRejection, documents: "invoices"}, before_action?: true)
      change(before_action(&DocumentRejection.mark_rejected/2))
    end

    create :create do
      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_type,
        :document_number,
        :subsidiary_id,
        :customer_id,
        :document_date,
        :effective_date,
        :due_date,
        :ship_method,
        :approval_status,
        :payment_status,
        :currency,
        :total_amount,
        :recorded_at,
        :amount_paid,
        :balance_due
      ])
    end

    create :ingest_invoice do
      description("Upsert canonical invoice metadata for a tenant")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)

      upsert?(true)
      upsert_identity(:source_identity)

      change(&ingest_canonical/2)

      change(fn changeset, context ->
        # Restricted creates must never update an existing source identity.
        # The filter applies to the conflict branch of the SQL upsert.
        if Backfill.BookkeepingAccess.active?(context.actor, :invoice_create),
          do: Changeset.filter(changeset, expr(is_nil(id))),
          else: changeset
      end)

      change(fn changeset, _ctx ->
        Changeset.after_action(changeset, fn final_changeset, invoice ->
          snapshot_address(invoice, final_changeset.context[:provenance_invoice_writer?])
          {:ok, invoice}
        end)
      end)
    end
  end

  # Keep create and exact-target update on one field-for-field canonical mapping.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp ingest_canonical(changeset, _ctx) do
    tenant_id = Changeset.get_argument(changeset, :tenant_id)
    canonical = Changeset.get_argument(changeset, :canonical)
    customer_id = resolve_customer_id(tenant_id, canonical, CustomerResolver)

    attrs =
      Attributes.from_canonical(canonical, @canonical_fields, %{
        tenant_id: tenant_id,
        connection_id: Map.get(canonical, "connection_id"),
        source_system: Map.get(canonical, "source_system") || "api",
        source_id: Map.get(canonical, "source_id") || Map.get(canonical, "id"),
        document_type: "finance.invoice",
        document_number:
          case canonical do
            %{
              "source_system" => "ui",
              "metadata" => %{"document_number" => document_number}
            }
            when is_binary(document_number) and document_number != "" ->
              document_number

            _other_source ->
              Map.get(canonical, "document_number") || Map.get(canonical, "id")
          end,
        customer_id: customer_id,
        approval_status:
          map_approval_status(
            Map.get(canonical, "approval_status") || Map.get(canonical, "status")
          ),
        payment_status:
          map_payment_status(Map.get(canonical, "payment_status") || Map.get(canonical, "status")) ||
            changeset.data.payment_status,
        amount_paid: Map.get(canonical, "amount_paid") || changeset.data.amount_paid,
        balance_due: Map.get(canonical, "balance_due") || changeset.data.balance_due,
        recorded_at:
          Map.get(canonical, "issued_at") || changeset.data.recorded_at || DateTime.utc_now(),
        document_date:
          Map.get(canonical, "document_date") |> to_date() ||
            Map.get(canonical, "issued_at") |> to_date() || Date.utc_today(),
        effective_date:
          Map.get(canonical, "effective_date") |> to_date() ||
            Map.get(canonical, "document_date") |> to_date() ||
            Map.get(canonical, "issued_at") |> to_date() || Date.utc_today(),
        due_date:
          Map.get(canonical, "due_date") |> to_date() ||
            Map.get(canonical, "due_at") |> to_date(),
        period_start: Map.get(canonical, "billing_period_start"),
        period_end: Map.get(canonical, "billing_period_end"),
        tax_details: Map.get(canonical, "tax_details") || [],
        discount_details: Map.get(canonical, "discount_details") || [],
        shipping_details: Map.get(canonical, "shipping_details") || %{},
        source_metadata: Map.get(canonical, "source_metadata") || %{},
        metadata: build_metadata(canonical)
      })

    attrs =
      if changeset.action.type == :update do
        Map.drop(attrs, [
          :tenant_id,
          :connection_id,
          :source_system,
          :source_id,
          :document_type
        ])
      else
        attrs
      end

    Enum.reduce(attrs, changeset, fn {field, value}, acc ->
      if is_nil(value) and field in [:document_number] do
        acc
      else
        Changeset.force_change_attribute(acc, field, value)
      end
    end)
  end

  calculations do
    calculate(:has_attachment, :boolean, expr(not is_nil(attachment_storage_path)))

    calculate(
      :has_pdf,
      :boolean,
      expr(not is_nil(invoice_pdf_url) or not is_nil(generated_pdf_path))
    )
  end

  # Resolve customer_id from customer_id or customer_name in canonical map
  defp resolve_customer_id(tenant_id, canonical, resolver) do
    case Map.get(canonical, "customer_id") do
      nil ->
        # Try to resolve by customer_name
        case Map.get(canonical, "customer_name") do
          nil -> nil
          "" -> nil
          name -> resolver.resolve_customer_id(tenant_id, name)
        end

      customer_id ->
        resolver.resolve_customer_id(tenant_id, customer_id)
    end
  end

  defp build_metadata(canonical) do
    base = Map.get(canonical, "metadata") || %{}

    base
    |> maybe_put_metadata("terms", canonical)
    |> maybe_put_metadata("memo", canonical)
  end

  defp maybe_put_metadata(base, key, canonical) do
    case Map.get(canonical, key) do
      nil -> base
      "" -> base
      val -> Map.put(base, key, val)
    end
  end

  # Map incoming status strings to approval_status atoms
  defp map_approval_status(nil), do: :approved
  defp map_approval_status(:draft), do: :draft
  defp map_approval_status(:approved), do: :approved
  defp map_approval_status(:void), do: :void
  defp map_approval_status(:pending_approval), do: :pending_approval
  defp map_approval_status(:rejected), do: :rejected

  defp map_approval_status(status) when is_binary(status) do
    case status do
      "draft" -> :draft
      "void" -> :void
      "pending_approval" -> :pending_approval
      "rejected" -> :rejected
      # All payment-related statuses mean the invoice is approved
      _ -> :approved
    end
  end

  # Map incoming status strings to payment_status atoms
  defp map_payment_status(nil), do: nil
  defp map_payment_status(status) when is_atom(status), do: status

  defp map_payment_status(status) when is_binary(status) do
    case status do
      "paid" -> :paid
      "partially_paid" -> :partially_paid
      "open" -> :unpaid
      "received" -> :unpaid
      "uncollectible" -> :uncollectible
      "unpaid" -> :unpaid
      _ -> nil
    end
  end

  defp snapshot_address(invoice, provenance_writer?) do
    cond do
      is_nil(invoice.customer_id) ->
        :ok

      # The billing snapshot is immutable once captured: re-ingesting the same
      # document must not re-derive the address from the customer's *current*
      # default (which may have changed). Skip if a snapshot already exists.
      not is_nil(invoice.billing_address) or not is_nil(invoice.billing_state) ->
        :ok

      true ->
        attrs =
          Snapshot.attrs_for(
            invoice.tenant_id,
            "customer",
            invoice.customer_id
          )

        case {map_size(attrs), provenance_writer?} do
          {0, _provenance_writer?} ->
            :ok

          {_size, true} ->
            invoice
            |> Ash.Changeset.for_update(:update, attrs)
            |> Ash.Changeset.set_context(%{
              skip_hooks: true
            })
            |> Ash.update!(authorize?: false, tenant: invoice.tenant_id)

          {_size, _provenance_writer?} ->
            invoice
            |> Ash.Changeset.for_update(:update, attrs)
            |> Ash.update!(authorize?: false, tenant: invoice.tenant_id)
        end
    end
  end
end

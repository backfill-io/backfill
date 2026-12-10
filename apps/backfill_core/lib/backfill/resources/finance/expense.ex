# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Expense do
  @moduledoc """
  Ash resource for expense canonical documents.

  Expenses are first-class entities that can be:
  - Created manually by users
  - Generated from bank transaction imports
  - Created via receipt OCR processing

  Unlike bank transactions (which represent what the bank reported),
  expenses represent the business intent and categorization of spend.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Finance,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy
  use Backfill.ResourceAttachment, record_type: "expense"

  alias Ash.Changeset
  alias Backfill.Canonical.PaymentMethodType
  alias Backfill.Documents.Versioning
  alias Backfill.Resources.Finance.DocumentRejection
  alias Backfill.Resources.Finance.Validations.ExpenseReceiptOwnership

  @statuses [:draft, :pending_approval, :approved, :rejected, :void]

  @ocr_statuses ~w(none pending processing completed failed)

  @source_systems ~w(manual bank_import ocr api)

  postgres do
    table("finance_expenses")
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

    # Expense details
    attribute(:expense_number, :string)
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:currency, :string, allow_nil?: false)
    attribute(:tax_amount, :decimal)
    attribute(:subtotal, :decimal)
    attribute(:discount_amount, :decimal)
    attribute(:total_amount, :decimal)
    attribute(:document_date, :date)
    attribute(:effective_date, :date)
    attribute(:expense_date, :date, allow_nil?: false)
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
    attribute(:vendor_id, :string)
    attribute(:vendor_name, :string)
    attribute(:is_1099_eligible, :boolean, allow_nil?: false, default: false)
    attribute(:form_1099_type, :string)
    attribute(:expense_account_id, :uuid)
    attribute(:expense_account_code, :string)
    attribute(:payment_method, :string)
    attribute(:payment_method_type, :string)
    attribute(:payment_method_details, :map, default: %{}, allow_nil?: false)

    # Payment account - which bank/credit card account was used to pay
    # If nil, defaults to "cash" slot during journal entry creation
    attribute(:payment_account_id, :uuid)

    # Source linking
    attribute(:bank_transaction_id, :uuid)

    # Receipt data (embedded in expense for simplicity)
    attribute(:receipt_url, :string)
    attribute(:receipt_filename, :string)
    attribute(:receipt_content_type, :string)
    attribute(:receipt_storage_path, :string)
    attribute(:ocr_status, :string, default: "none")
    attribute(:ocr_result, :map, default: %{})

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

    has_many(:versions, Backfill.Resources.CanonicalVersion, destination_attribute: :document_id)

    has_many :document_lines, Backfill.Resources.DocumentLine do
      destination_attribute(:document_id)
      filter(expr(version.latest == true))
    end

    belongs_to(:bank_transaction, Backfill.Resources.Finance.BankTransaction,
      attribute_type: :uuid,
      source_attribute: :bank_transaction_id,
      allow_nil?: true
    )

    belongs_to(:expense_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :expense_account_id,
      allow_nil?: true
    )

    belongs_to(:payment_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :payment_account_id,
      allow_nil?: true
    )
  end

  actions do
    defaults([:read])

    destroy :destroy do
      primary?(true)
      require_atomic?(false)
    end

    create :create do
      description("Create a new expense")
      primary?(true)
      validate(ExpenseReceiptOwnership)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :document_type,
        :subsidiary_id,
        :expense_number,
        :amount,
        :currency,
        :tax_amount,
        :subtotal,
        :discount_amount,
        :total_amount,
        :document_date,
        :effective_date,
        :expense_date,
        :description,
        :category,
        :approval_status,
        :vendor_id,
        :vendor_name,
        :is_1099_eligible,
        :form_1099_type,
        :expense_account_id,
        :expense_account_code,
        :payment_method,
        :payment_method_type,
        :payment_method_details,
        :payment_account_id,
        :bank_transaction_id,
        :receipt_url,
        :receipt_filename,
        :receipt_content_type,
        :receipt_storage_path,
        :metadata
      ])

      change(fn changeset, _ctx ->
        # Generate source_id if not provided (for manual expenses)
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
          nil -> Changeset.force_change_attribute(changeset, :document_type, "finance.expense")
          _ -> changeset
        end
      end)

      change(fn changeset, _ctx ->
        document_date =
          Changeset.get_attribute(changeset, :document_date) ||
            Changeset.get_attribute(changeset, :expense_date)

        effective_date = Changeset.get_attribute(changeset, :effective_date) || document_date

        changeset
        |> Changeset.force_change_attribute(:document_date, document_date)
        |> Changeset.force_change_attribute(:effective_date, effective_date)
      end)

      change(fn changeset, _ctx ->
        # Default total_amount to amount when not supplied; expense treats :amount as
        # the authoritative gross value and :total_amount as the rollup-set parallel.
        case Changeset.get_attribute(changeset, :total_amount) do
          nil ->
            amount = Changeset.get_attribute(changeset, :amount)
            Changeset.force_change_attribute(changeset, :total_amount, amount)

          _ ->
            changeset
        end
      end)
    end

    create :ingest do
      description("Upsert canonical expense for a tenant")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)

      upsert?(true)
      upsert_identity(:source_identity)
      change(&ingest_canonical/2)
    end

    create :ingest_occurrence do
      description("Create a canonical expense without source-identity upsert semantics")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)
      change(&ingest_canonical/2)
    end

    update :update do
      description("Update expense details")
      primary?(true)
      require_atomic?(false)
      validate(ExpenseReceiptOwnership)

      accept([
        :expense_number,
        :amount,
        :currency,
        :tax_amount,
        :subtotal,
        :discount_amount,
        :total_amount,
        :document_date,
        :effective_date,
        :expense_date,
        :subsidiary_id,
        :description,
        :category,
        :vendor_id,
        :vendor_name,
        :is_1099_eligible,
        :form_1099_type,
        :expense_account_id,
        :expense_account_code,
        :payment_method,
        :payment_method_type,
        :payment_method_details,
        :payment_account_id,
        :bank_transaction_id,
        :receipt_url,
        :receipt_filename,
        :receipt_content_type,
        :receipt_storage_path,
        :metadata
      ])

      change(fn changeset, _ctx ->
        document_date =
          Changeset.get_attribute(changeset, :document_date) ||
            Changeset.get_attribute(changeset, :expense_date)

        effective_date = Changeset.get_attribute(changeset, :effective_date) || document_date

        changeset
        |> Changeset.force_change_attribute(:document_date, document_date)
        |> Changeset.force_change_attribute(:effective_date, effective_date)
      end)
    end

    update :backfill_rollups do
      description("Backfill persisted expense rollup fields from reconciled totals")
      require_atomic?(false)

      accept([
        :subtotal,
        :tax_amount,
        :discount_amount,
        :total_amount
      ])
    end

    update :submit do
      description("Submit expense for approval")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :draft do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "can only submit draft expenses, got: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:approval_status, :pending_approval)
        |> Changeset.force_change_attribute(:submitted_at, DateTime.utc_now())
      end)
    end

    update :approve do
      description("Approve a pending expense")
      require_atomic?(false)

      argument(:approved_by, :string, allow_nil?: false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status == :pending_approval do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "can only approve pending expenses, got: #{changeset.data.approval_status}"}
        end
      end)

      validate({Backfill.Validations.PostingReadiness, document_type: "expense"})

      change(fn changeset, _ctx ->
        approved_by = Changeset.get_argument(changeset, :approved_by)

        changeset
        |> Changeset.filter(approval_status: changeset.data.approval_status)
        |> Changeset.force_change_attribute(:approval_status, :approved)
        |> Changeset.force_change_attribute(:approved_at, DateTime.utc_now())
        |> Changeset.force_change_attribute(:approved_by, approved_by)
        |> Changeset.after_action(fn changeset, expense ->
          unless changeset.context[:provenance_expense_writer?] do
            Versioning.create_correction_version_and_enqueue(
              expense,
              "finance.expense",
              expense.tenant_id,
              actor: changeset.context[:private][:actor],
              version_type: :correction
            )
          end

          {:ok, expense}
        end)
      end)
    end

    update :reject do
      description("Reject a pending expense")
      require_atomic?(false)
      accept([])

      change(get_and_lock_for_update())
      validate({DocumentRejection, documents: "expenses"}, before_action?: true)
      change(before_action(&DocumentRejection.mark_rejected/2))
    end

    update :void do
      description("Void an expense")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        if changeset.data.approval_status in [:draft, :pending_approval, :approved, :rejected] do
          :ok
        else
          {:error,
           field: :approval_status,
           message: "cannot void expense in status: #{changeset.data.approval_status}"}
        end
      end)

      change(fn changeset, _ctx ->
        Changeset.force_change_attribute(changeset, :approval_status, :void)
      end)

      change({Backfill.Changes.TombstoneAfterVoid, document_type: "finance.expense"})
    end

    update :categorize do
      description("Categorize an expense with account and category")

      accept([
        :category,
        :expense_account_id,
        :expense_account_code,
        :payment_account_id,
        :vendor_id,
        :vendor_name
      ])
    end

    update :attach_receipt do
      description("Attach a receipt to the expense")
      require_atomic?(false)
      validate(ExpenseReceiptOwnership)

      accept([
        :receipt_url,
        :receipt_filename,
        :receipt_content_type,
        :receipt_storage_path
      ])
    end

    update :link_bank_transaction do
      description("Link expense to a bank transaction")
      require_atomic?(false)

      argument(:bank_transaction_id, :uuid, allow_nil?: false)

      accept([])

      change(fn changeset, _ctx ->
        bank_transaction_id = Changeset.get_argument(changeset, :bank_transaction_id)
        Changeset.force_change_attribute(changeset, :bank_transaction_id, bank_transaction_id)
      end)
    end

    read :by_status do
      description("List expenses by approval status")
      argument(:status, :atom, allow_nil?: false)

      filter(expr(approval_status == ^arg(:status)))
    end

    read :by_category do
      description("List expenses by category")
      argument(:category, :string, allow_nil?: false)

      filter(expr(category == ^arg(:category)))
    end

    read :in_date_range do
      description("List expenses in a date range")
      argument(:start_date, :date, allow_nil?: false)
      argument(:end_date, :date, allow_nil?: false)

      filter(expr(document_date >= ^arg(:start_date) and document_date <= ^arg(:end_date)))
    end

    read :pending_ocr do
      description("List expenses with pending OCR")

      filter(expr(ocr_status == "pending"))
    end

    read :for_bank_transaction do
      description("Find expense linked to a bank transaction")
      argument(:bank_transaction_id, :uuid, allow_nil?: false)

      filter(expr(bank_transaction_id == ^arg(:bank_transaction_id)))
    end

    read :for_bank_transactions do
      description("Find expenses linked to multiple bank transactions")
      argument(:bank_transaction_ids, {:array, :uuid}, allow_nil?: false)

      filter(expr(bank_transaction_id in ^arg(:bank_transaction_ids)))
    end
  end

  # This projection intentionally maps the complete canonical Expense contract.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp ingest_canonical(changeset, _context) do
    tenant_id = Changeset.get_argument(changeset, :tenant_id)
    canonical = Changeset.get_argument(changeset, :canonical)
    amount = Map.get(canonical, "amount")

    document_date =
      parse_date(Map.get(canonical, "document_date") || Map.get(canonical, "expense_date"))

    effective_date = parse_date(Map.get(canonical, "effective_date") || document_date)

    attrs = %{
      tenant_id: tenant_id,
      connection_id: Map.get(canonical, "connection_id"),
      source_system: Map.get(canonical, "source_system") || "api",
      source_id: Map.get(canonical, "source_id") || Map.get(canonical, "id"),
      document_type: "finance.expense",
      subsidiary_id: Map.get(canonical, "subsidiary_id"),
      expense_number: Map.get(canonical, "expense_number"),
      amount: amount,
      currency: Map.get(canonical, "currency"),
      tax_amount: Map.get(canonical, "tax_amount"),
      subtotal: Map.get(canonical, "subtotal"),
      discount_amount: Map.get(canonical, "discount_amount"),
      total_amount: Map.get(canonical, "total_amount") || amount,
      document_date: document_date,
      effective_date: effective_date,
      expense_date: parse_date(Map.get(canonical, "expense_date") || document_date),
      description: Map.get(canonical, "description"),
      category: Map.get(canonical, "category"),
      approval_status:
        map_approval_status(Map.get(canonical, "approval_status") || Map.get(canonical, "status")),
      vendor_id: Map.get(canonical, "vendor_id"),
      vendor_name: Map.get(canonical, "vendor_name"),
      is_1099_eligible: Map.get(canonical, "is_1099_eligible") || false,
      form_1099_type: Map.get(canonical, "form_1099_type"),
      expense_account_id: Map.get(canonical, "expense_account_id"),
      expense_account_code: Map.get(canonical, "expense_account_code"),
      payment_method: Map.get(canonical, "payment_method"),
      payment_method_type: PaymentMethodType.from_payload(canonical),
      payment_method_details: Map.get(canonical, "payment_method_details") || %{},
      payment_account_id: Map.get(canonical, "payment_account_id"),
      metadata: Map.get(canonical, "metadata") || %{}
    }

    Enum.reduce(attrs, changeset, fn {field, value}, acc ->
      Changeset.force_change_attribute(acc, field, value)
    end)
  end

  calculations do
    calculate(:is_categorized, :boolean, expr(not is_nil(expense_account_id)))
    calculate(:has_receipt, :boolean, expr(not is_nil(receipt_storage_path)))
    calculate(:is_from_bank, :boolean, expr(not is_nil(bank_transaction_id)))
    calculate(:ocr_completed, :boolean, expr(ocr_status == "completed"))
  end

  def statuses, do: @statuses
  def ocr_statuses, do: @ocr_statuses
  def source_systems, do: @source_systems

  @doc """
  Creates a canonical version from the expense and enqueues the policy engine
  to generate journal entries.

  Options:
    * `:line_items` - list of `%Canonical.Expense.LineItem{}` structs to include
      in the payload. When provided, skips loading from DocumentLines (avoids
      dependency on the `latest` version flag). The approve action omits this;
      the form passes them after persisting lines.
  """
  # Existing canonical snapshot construction intentionally handles persisted and fallback lines.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def create_version_and_enqueue_policies(expense, opts \\ []) do
    alias Backfill.Canonical.Expense, as: ExpenseStruct
    alias Backfill.Canonical.Expense.LineItem
    alias Backfill.Documents.LinesPersistence
    alias Backfill.Documents.Versioning

    line_items =
      case Keyword.get(opts, :line_items) do
        items when is_list(items) and items != [] ->
          items

        _ ->
          case LinesPersistence.load_lines_for_document(expense.id, expense.tenant_id) do
            {:ok, [_ | _] = doc_lines} ->
              # Legacy snapshot mapping remains local to the persisted-lines fallback.
              # credo:disable-for-next-line Credo.Check.Refactor.Nesting
              Enum.map(doc_lines, fn dl ->
                dims = dl.dimensions || %{}

                %LineItem{
                  line_number: dl.line_number,
                  line_type: dl.line_type || "line_item",
                  description: dl.description,
                  amount: dl.amount,
                  quantity: dl.quantity,
                  class_id: dims["class_id"],
                  location_id: dims["location_id"],
                  expense_account_id: dims["expense_account_id"],
                  expense_account_code: dims["expense_account_code"],
                  dimensions: dims
                }
              end)

            _ ->
              []
          end
      end

    canonical = %ExpenseStruct{
      id: expense.source_id,
      source_id: expense.source_id,
      source_system: expense.source_system,
      connection_id: expense.connection_id,
      amount: expense.amount,
      currency: expense.currency,
      tax_amount: expense.tax_amount,
      approval_status: Atom.to_string(expense.approval_status),
      document_date: expense.document_date || expense.expense_date,
      effective_date: expense.effective_date || expense.document_date || expense.expense_date,
      expense_date: expense.expense_date,
      status: "approved",
      category: expense.category,
      description: expense.description,
      expense_account_id: expense.expense_account_id && to_string(expense.expense_account_id),
      expense_account_code: expense.expense_account_code,
      vendor_id: expense.vendor_id,
      vendor_name: expense.vendor_name,
      is_1099_eligible: expense.is_1099_eligible,
      form_1099_type: expense.form_1099_type,
      payment_method: expense.payment_method,
      payment_method_type: expense.payment_method_type,
      payment_method_details: expense.payment_method_details || %{},
      payment_account_id: expense.payment_account_id && to_string(expense.payment_account_id),
      line_items: line_items,
      metadata: expense.metadata || %{}
    }

    payload_map = ExpenseStruct.to_map(canonical)

    Versioning.create_version_and_enqueue(expense, "finance.expense", expense.tenant_id,
      payload_map: payload_map
    )
  end

  # Map incoming status strings to approval_status atoms
  defp map_approval_status(nil), do: :approved
  defp map_approval_status(:draft), do: :draft
  defp map_approval_status(:approved), do: :approved
  defp map_approval_status(:pending_approval), do: :pending_approval
  defp map_approval_status(:rejected), do: :rejected
  defp map_approval_status(:void), do: :void

  defp map_approval_status(status) when is_binary(status) do
    case status do
      "draft" -> :draft
      "pending" -> :pending_approval
      "pending_approval" -> :pending_approval
      "approved" -> :approved
      "rejected" -> :rejected
      "void" -> :void
      _ -> :approved
    end
  end

  # Helper for parsing dates in ingest action
  defp parse_date(nil), do: Date.utc_today()
  defp parse_date(%Date{} = d), do: d
  defp parse_date(%DateTime{} = dt), do: DateTime.to_date(dt)

  defp parse_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      _ -> Date.utc_today()
    end
  end

  defp parse_date(_), do: Date.utc_today()
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankTransaction do
  @moduledoc """
  Ash resource for bank transactions from bank feeds.

  Represents individual transactions from a bank account or credit card.
  Each transaction can be matched to ledger entries and categorized.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Banking,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Ash.Changeset
  alias Backfill.Canonical.Attributes
  alias Backfill.Matching.RuleMatcher
  require Logger

  @valid_transaction_types ~w(deposit expense transfer_in transfer_out bank_fee refund credit_card_charge credit_card_payment credit_card_credit invoice_payment bill_payment other)
  @valid_statuses ~w(pending posted reconciled excluded)a

  @canonical_fields ~w(
    amount currency posted_at authorized_at description merchant_name merchant_category_code
    category expense_account_code revenue_account_code transfer_account_code check_number
    reference_number running_balance raw_description
  )a

  postgres do
    table("finance_bank_transactions")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:bank_account_id, :uuid, allow_nil?: false)
    # Provider identification
    attribute(:source_system, :string, allow_nil?: false)
    attribute(:source_id, :string, allow_nil?: false)

    # Transaction details
    attribute(:amount, :decimal, allow_nil?: false)
    attribute(:currency, :string, allow_nil?: false)
    attribute(:posted_at, :utc_datetime_usec, allow_nil?: false)
    attribute(:authorized_at, :utc_datetime_usec)

    # Description and categorization
    attribute(:description, :string)
    attribute(:merchant_name, :string)
    attribute(:merchant_category_code, :string)
    attribute(:category, :string)
    attribute(:transaction_type, :string, default: "other")

    # For posting to ledger - we store both UUID and code:
    # - account_id: FK for referential integrity
    # - account_code: Snapshot of the code at categorization time for audit trail
    attribute(:expense_account_id, :uuid)
    attribute(:expense_account_code, :string)
    attribute(:revenue_account_id, :uuid)
    attribute(:revenue_account_code, :string)
    attribute(:transfer_account_id, :uuid)
    attribute(:transfer_account_code, :string)

    # Status and reconciliation
    attribute :status, :atom do
      constraints(one_of: [:pending, :posted, :reconciled, :excluded])
      default(:pending)
      allow_nil?(false)
    end

    attribute(:reconciled_at, :utc_datetime_usec)
    attribute(:excluded_reason, :string)

    # Canonical version linkage (JE accessed via version)
    attribute(:canonical_document_version_id, :uuid)

    # Transfer detection - links two transactions as a transfer pair
    attribute(:transfer_pair_id, :uuid)

    # Check/reference info
    attribute(:check_number, :string)
    attribute(:reference_number, :string)

    # Running balance (from bank)
    attribute(:running_balance, :decimal)

    # Provider-specific data
    attribute(:raw_description, :string)
    attribute(:metadata, :map, default: %{})

    # Party association (customer or vendor, mutually exclusive)
    attribute(:customer_id, :uuid)
    attribute(:vendor_id, :uuid)

    timestamps(type: :utc_datetime_usec)
  end

  identities do
    identity(:source_identity, [:tenant_id, :bank_account_id, :source_system, :source_id])
  end

  def valid_transaction_types, do: @valid_transaction_types
  def valid_statuses, do: @valid_statuses

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    belongs_to(:bank_account, Backfill.Resources.Finance.BankAccount,
      attribute_type: :uuid,
      source_attribute: :bank_account_id
    )

    belongs_to(:canonical_document_version, Backfill.Resources.CanonicalVersion,
      attribute_type: :uuid,
      source_attribute: :canonical_document_version_id
    )

    belongs_to :customer, Backfill.Resources.Finance.Customer do
      attribute_type(:uuid)
      source_attribute(:customer_id)
      allow_nil?(true)
    end

    belongs_to :vendor, Backfill.Resources.Finance.Vendor do
      attribute_type(:uuid)
      source_attribute(:vendor_id)
      allow_nil?(true)
    end

    # Account relationships for categorization
    belongs_to :expense_account, Backfill.Resources.Finance.Account do
      attribute_type(:uuid)
      source_attribute(:expense_account_id)
      allow_nil?(true)
    end

    belongs_to :revenue_account, Backfill.Resources.Finance.Account do
      attribute_type(:uuid)
      source_attribute(:revenue_account_id)
      allow_nil?(true)
    end

    belongs_to :transfer_account, Backfill.Resources.Finance.Account do
      attribute_type(:uuid)
      source_attribute(:transfer_account_id)
      allow_nil?(true)
    end
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      primary?(true)

      accept([
        :tenant_id,
        :bank_account_id,
        :source_system,
        :source_id,
        :amount,
        :currency,
        :posted_at,
        :authorized_at,
        :description,
        :merchant_name,
        :merchant_category_code,
        :category,
        :transaction_type,
        :expense_account_code,
        :revenue_account_code,
        :transfer_account_code,
        :status,
        :check_number,
        :reference_number,
        :running_balance,
        :raw_description,
        :metadata
      ])

      change({Backfill.Money.Changes.NormalizeCurrencyFields, fields: [:currency]})

      validate(fn changeset, _ctx ->
        if Ash.Changeset.get_attribute(changeset, :status) == :pending do
          :ok
        else
          {:error,
           field: :status,
           message: "new bank transactions must start pending before authenticated posting"}
        end
      end)
    end

    update :update do
      primary?(true)
      require_atomic?(false)

      accept([
        :category,
        :transaction_type,
        :expense_account_id,
        :revenue_account_id,
        :transfer_account_id,
        :status,
        :excluded_reason,
        :metadata,
        :customer_id,
        :vendor_id
      ])

      validate(fn changeset, _ctx ->
        if Ash.Changeset.changing_attribute?(changeset, :status) do
          next_status = Ash.Changeset.get_attribute(changeset, :status)

          if {changeset.data.status, next_status} in [
               {:excluded, :pending},
               {:reconciled, :posted}
             ] do
            :ok
          else
            {:error,
             field: :status,
             message: "posting state changes require BankTransactionMutationCompanion"}
          end
        else
          :ok
        end
      end)
    end

    create :ingest do
      description("Upsert bank transaction from provider or CSV")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:bank_account_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)

      upsert?(true)
      upsert_identity(:source_identity)

      upsert_fields([
        :amount,
        :currency,
        :posted_at,
        :authorized_at,
        :description,
        :raw_description,
        :merchant_name,
        :merchant_category_code,
        :category,
        :transaction_type,
        :check_number,
        :reference_number,
        :running_balance,
        :metadata
      ])

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_argument(changeset, :tenant_id)
        bank_account_id = Changeset.get_argument(changeset, :bank_account_id)
        canonical = Changeset.get_argument(changeset, :canonical)

        attrs =
          Attributes.from_canonical(canonical, @canonical_fields, %{
            tenant_id: tenant_id,
            bank_account_id: bank_account_id,
            source_system: Map.get(canonical, "source_system") || "csv",
            source_id: Map.get(canonical, "source_id"),
            transaction_type: Map.get(canonical, "transaction_type") || "other",
            status: Map.get(canonical, "status") || :pending,
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)

      change({Backfill.Money.Changes.NormalizeCurrencyFields, fields: [:currency]})
      change(&evaluate_rules_after_ingest/2)
    end

    update :categorize do
      description("Update transaction category and type")
      require_atomic?(false)

      accept([
        :category,
        :transaction_type,
        :expense_account_id,
        :expense_account_code,
        :revenue_account_id,
        :revenue_account_code,
        :transfer_account_id,
        :transfer_account_code,
        :customer_id,
        :vendor_id,
        :metadata
      ])

      change(fn changeset, context ->
        if Backfill.BookkeepingAccess.active?(context.actor, :bank_expenses) do
          # Recheck eligibility in the UPDATE so concurrent posting or
          # categorization cannot be overwritten after the batch read.
          Changeset.filter(
            changeset,
            expr(
              status == :pending and amount < 0 and
                (is_nil(transaction_type) or transaction_type in ["", "other", "expense"]) and
                is_nil(expense_account_id) and is_nil(revenue_account_id) and
                is_nil(transfer_account_id) and is_nil(expense_account_code) and
                is_nil(revenue_account_code) and is_nil(transfer_account_code) and
                (is_nil(category) or category == "")
            )
          )
        else
          changeset
        end
      end)

      validate(fn changeset, _ctx ->
        if changeset.data.status in [:posted, :reconciled] do
          {:error,
           field: :status,
           message: "posted bank transactions require an authenticated atomic amendment"}
        else
          :ok
        end
      end)
    end

    update :apply_authenticated_successor do
      description("Apply an actor-authenticated successor to an exact posted bank head")
      require_atomic?(false)

      accept([
        :category,
        :transaction_type,
        :expense_account_id,
        :revenue_account_id,
        :transfer_account_id,
        :metadata,
        :customer_id,
        :vendor_id,
        :status,
        :reconciled_at
      ])

      validate(fn changeset, _ctx ->
        cond do
          get_in(changeset.context, [:private, :bank_transaction_successor_authority?]) != true ->
            {:error,
             field: :status,
             message: "posted bank transaction successors require authenticated authority"}

          changeset.data.status not in [:posted, :reconciled] ->
            {:error,
             field: :status,
             message: "only posted bank transactions accept authenticated successors"}

          Ash.Changeset.get_attribute(changeset, :status) not in [:posted, :reconciled] ->
            {:error,
             field: :status,
             message: "authenticated successors must preserve the posted lifecycle"}

          true ->
            :ok
        end
      end)
    end

    update :adopt_source do
      description("Adopt a new source_id (e.g. after FC re-link issues new fctxn_* IDs)")
      require_atomic?(false)
      accept([])

      argument(:source_system, :string, allow_nil?: false)
      argument(:source_id, :string, allow_nil?: false)
      argument(:fc_metadata, :map, default: %{})

      change(fn changeset, _ctx ->
        source_system = Changeset.get_argument(changeset, :source_system)
        source_id = Changeset.get_argument(changeset, :source_id)
        fc_metadata = Changeset.get_argument(changeset, :fc_metadata)

        existing_metadata = changeset.data.metadata || %{}

        merged_metadata =
          Map.merge(existing_metadata, fc_metadata)
          |> Map.put("original_source_system", changeset.data.source_system)
          |> Map.put("original_source_id", changeset.data.source_id)

        changeset
        |> Changeset.force_change_attribute(:source_system, source_system)
        |> Changeset.force_change_attribute(:source_id, source_id)
        |> Changeset.force_change_attribute(:metadata, merged_metadata)
      end)
    end

    update :link_version do
      description("Retired direct version-linking compatibility action")
      require_atomic?(false)

      accept([])
      argument(:version_id, :uuid, allow_nil?: false)

      validate(fn _changeset, _ctx ->
        {:error,
         field: :canonical_document_version_id,
         message: "direct version linking is retired; use an authenticated bank mutation command"}
      end)
    end

    update :reconcile do
      description("Mark transaction as reconciled")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        cond do
          is_binary(get_in(changeset.data.metadata || %{}, ["bank_mutation_attempt_id"])) ->
            {:error,
             field: :status,
             message: "companion-posted transactions must be unposted before reconciliation"}

          changeset.data.status not in [:posted, :reconciled] ->
            {:error,
             field: :status,
             message: "can only reconcile posted bank transactions, got: #{changeset.data.status}"}

          true ->
            :ok
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:status, :reconciled)
        |> Changeset.force_change_attribute(:reconciled_at, DateTime.utc_now())
      end)
    end

    update :unreconcile do
      description("Return a reconciled transaction to posted state")
      require_atomic?(false)

      accept([])

      validate(fn changeset, _ctx ->
        cond do
          is_binary(get_in(changeset.data.metadata || %{}, ["bank_mutation_attempt_id"])) ->
            {:error,
             field: :status,
             message: "companion-posted transactions do not support direct reconciliation changes"}

          changeset.data.status != :reconciled ->
            {:error,
             field: :status,
             message:
               "can only unreconcile reconciled bank transactions, got: #{changeset.data.status}"}

          true ->
            :ok
        end
      end)

      change(fn changeset, _ctx ->
        changeset
        |> Changeset.force_change_attribute(:status, :posted)
        |> Changeset.force_change_attribute(:reconciled_at, nil)
      end)
    end

    update :exclude do
      description("Exclude transaction from posting")
      require_atomic?(false)

      accept([])
      argument(:reason, :string)

      validate(fn changeset, _ctx ->
        if changeset.data.status == :pending,
          do: :ok,
          else: {:error, field: :status, message: "only pending transactions may be excluded"}
      end)

      change(fn changeset, _ctx ->
        reason = Changeset.get_argument(changeset, :reason)

        changeset
        |> Changeset.force_change_attribute(:status, :excluded)
        |> Changeset.force_change_attribute(:excluded_reason, reason)
      end)
    end

    update :unpost do
      description("Retired direct unpost; use authenticated bank mutation service")
      require_atomic?(false)

      accept([])

      validate(fn _changeset, _ctx ->
        {:error,
         field: :status,
         message:
           "direct unpost is retired; use BankTransactionMutationService with a persisted posting attempt"}
      end)
    end

    read :pending do
      filter(expr(status == :pending))
    end

    read :needs_attention do
      description("Pending transactions shown in the Finance Inbox until fully categorized")

      filter(
        expr(
          status == :pending and
            (is_nil(transaction_type) or transaction_type in ["", "other", "bill_payment"] or
               (transaction_type in [
                  "expense",
                  "credit_card_charge",
                  "bank_fee",
                  "refund",
                  "credit_card_credit"
                ] and
                  is_nil(expense_account_id)) or
               (transaction_type in ["deposit", "invoice_payment"] and
                  is_nil(revenue_account_id)) or
               (transaction_type in ["transfer_in", "transfer_out", "credit_card_payment"] and
                  is_nil(transfer_account_id)))
        )
      )
    end

    read :posted do
      filter(expr(status == :posted))
    end

    read :posted_expenses_without_linked_document do
      description("Find posted expense-type transactions that don't have a linked expense")

      filter(
        expr(
          status == :posted and
            transaction_type in ["expense", "credit_card_charge", "bank_fee"]
        )
      )
    end

    read :unmatched do
      filter(expr(status in [:pending, :posted] and is_nil(canonical_document_version_id)))
    end

    read :for_bank_account do
      argument(:bank_account_id, :uuid, allow_nil?: false)
      filter(expr(bank_account_id == ^arg(:bank_account_id)))
      pagination(keyset?: true, required?: false)
    end

    read :in_date_range do
      argument(:bank_account_id, :uuid, allow_nil?: false)
      argument(:start_date, :utc_datetime, allow_nil?: false)
      argument(:end_date, :utc_datetime, allow_nil?: false)

      filter(
        expr(
          bank_account_id == ^arg(:bank_account_id) and
            posted_at >= ^arg(:start_date) and
            posted_at <= ^arg(:end_date)
        )
      )
    end
  end

  defp evaluate_rules_after_ingest(changeset, context) do
    Changeset.after_action(changeset, fn _changeset, transaction ->
      tenant = %{id: transaction.tenant_id}

      case RuleMatcher.evaluate_transaction(transaction, tenant, Ash.Scope.to_opts(context)) do
        {:ok, _outcome, evaluated_transaction} ->
          {:ok, evaluated_transaction}

        {:error, %Ash.Error.Forbidden{}} ->
          # A caller can import without permission to read categorization rules.
          {:ok, transaction}

        {:error, reason} ->
          Logger.warning("Failed to evaluate bank transaction rules after ingest",
            bank_transaction_id: transaction.id,
            reason: inspect(reason)
          )

          {:ok, transaction}
      end
    end)
  end
end

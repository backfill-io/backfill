# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankReconciliation do
  @moduledoc """
  Ash resource for bank account reconciliations.

  Tracks the reconciliation of bank transactions against statement balances.
  Each reconciliation captures:
  - Statement period (start/end dates)
  - Statement ending balance (from bank statement)
  - Book balance (calculated from posted transactions)
  - Reconciled transaction IDs
  - Any adjusting entries created

  ## Reconciliation Flow

  1. User selects statement period and enters statement ending balance
  2. System calculates book balance from posted transactions
  3. User reviews unreconciled items and marks them as reconciled
  4. When statement balance = book balance, reconciliation is complete
  5. If there's a discrepancy, user can create an adjusting JE
  """
  use Ash.Resource,
    domain: Backfill.Domains.Banking,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Ash.Changeset
  alias Ash.Error.Changes.InvalidAttribute
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Banking.Validations.StatementAmount
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Ledger.Changes.EnsureGLStatementOrder
  alias Backfill.Ledger.Reports.Reconciliation

  @valid_statuses ~w(in_progress completed)
  @invalid_period_message "Statement end date must be on or after the start date"

  postgres do
    table("finance_bank_reconciliations")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:bank_account_id, :uuid, allow_nil?: true)
    attribute(:gl_account_id, :uuid, allow_nil?: true)

    attribute(:gl_account_type, :string,
      description: "Account type used to sign GL statement balances"
    )

    # Statement period
    attribute(:statement_start_date, :date, allow_nil?: false)
    attribute(:statement_end_date, :date, allow_nil?: false)
    attribute(:statement_ending_balance, :decimal, allow_nil?: false)
    attribute(:statement_currency, :string, allow_nil?: false)
    attribute(:functional_currency, :string, allow_nil?: false)
    attribute(:fx_rate, :decimal, allow_nil?: false)
    attribute(:functional_statement_ending_balance, :decimal, allow_nil?: false)
    attribute(:functional_ending_book_balance, :decimal, allow_nil?: false)
    attribute(:functional_difference, :decimal, allow_nil?: false, default: Decimal.new(0))
    attribute(:fee_amount, :decimal, allow_nil?: false, default: Decimal.new(0))
    attribute(:functional_fee_amount, :decimal, allow_nil?: false, default: Decimal.new(0))
    attribute(:fx_residual, :decimal, allow_nil?: false, default: Decimal.new(0))
    attribute(:statement_tolerance, :decimal, allow_nil?: false, default: Decimal.new(0))
    attribute(:functional_tolerance, :decimal, allow_nil?: false, default: Decimal.new(0))

    # Book balance at time of reconciliation
    attribute(:beginning_balance, :decimal, description: "Book balance at statement start")

    attribute(:ending_book_balance, :decimal,
      description: "Calculated book balance at statement end"
    )

    # Reconciliation status
    attribute(:status, :string, default: "in_progress")
    attribute(:completed_at, :utc_datetime_usec)

    # Difference tracking
    attribute(:difference, :decimal, default: Decimal.new(0))

    # Adjusting entry if created
    attribute(:adjustment_je_id, :uuid)

    # Transaction tracking - list of reconciled transaction IDs
    attribute(:reconciled_transaction_ids, {:array, :uuid}, default: [])
    attribute(:carried_forward_entry_ids, {:array, :uuid}, allow_nil?: false, default: [])
    attribute(:transaction_count, :integer, default: 0)

    # Audit
    attribute(:notes, :string)

    timestamps(type: :utc_datetime_usec)
  end

  def valid_statuses, do: @valid_statuses

  @doc "Whether a posted feed transaction can be cleared or an existing selection undone."
  def eligible_feed_selection?(
        %{status: "in_progress", bank_account_id: account_id} = statement,
        %{bank_account_id: account_id, status: status, id: id, posted_at: posted_at}
      )
      when is_binary(account_id) do
    selected? = id in (statement.reconciled_transaction_ids || [])

    case status do
      :posted ->
        date = DateTime.to_date(posted_at)

        not selected? and Date.compare(date, statement.statement_start_date) != :lt and
          Date.compare(date, statement.statement_end_date) != :gt

      :reconciled ->
        selected?

      _ ->
        false
    end
  end

  def eligible_feed_selection?(_statement, _transaction), do: false

  def validate_statement_period(%Date{} = start_date, %Date{} = end_date) do
    if Date.compare(end_date, start_date) == :lt do
      {:error,
       InvalidAttribute.exception(field: :statement_end_date, message: @invalid_period_message)}
    else
      :ok
    end
  end

  validations do
    validate(StatementAmount,
      where: [action_is([:create, :create_for_gl_account, :update, :complete])],
      only_when_valid?: true
    )

    validate(compare(:statement_end_date, greater_than_or_equal_to: :statement_start_date),
      where: [action_is([:create, :create_for_gl_account, :complete])],
      message: @invalid_period_message
    )

    validate(compare(:functional_statement_ending_balance, is_equal: :statement_ending_balance),
      where: [
        action_is([:create_for_gl_account, :update, :complete]),
        present(:gl_account_id),
        absent(:bank_account_id),
        compare(:statement_currency, is_equal: :functional_currency)
      ],
      only_when_valid?: true,
      message: "The functional ending must equal the statement ending in the same currency."
    )
  end

  changes do
    change(
      before_action(fn changeset, context ->
        CurrencyReconciliation.check_period_available(changeset, Ash.Scope.to_opts(context))
      end),
      where: [action_is([:create, :complete]), present(:bank_account_id)]
    )

    change(
      fn changeset, _context ->
        Changeset.change_new_attribute(
          changeset,
          :functional_statement_ending_balance,
          Changeset.get_attribute(changeset, :statement_ending_balance)
        )
      end,
      where: [
        action_is([:create_for_gl_account, :update, :complete]),
        present(:gl_account_id),
        absent(:bank_account_id),
        compare(:statement_currency, is_equal: :functional_currency)
      ]
    )

    change(Backfill.Ledger.Changes.CheckGLStatementCurrency,
      where: [
        action_is([:create_for_gl_account, :complete]),
        present(:gl_account_id),
        absent(:bank_account_id)
      ]
    )

    change(
      fn changeset, _context ->
        Changeset.filter(
          changeset,
          expr(status == "in_progress" and updated_at == ^changeset.data.updated_at)
        )
      end,
      on: [:update],
      where: [
        action_is([
          :update,
          :add_reconciled_transaction,
          :remove_reconciled_transaction,
          :complete
        ])
      ]
    )
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    belongs_to(:bank_account, Backfill.Resources.Finance.BankAccount,
      attribute_type: :uuid,
      source_attribute: :bank_account_id
    )

    belongs_to(:adjustment_je, Backfill.Resources.Finance.JournalEntry,
      attribute_type: :uuid,
      source_attribute: :adjustment_je_id
    )

    belongs_to(:gl_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :gl_account_id
    )
  end

  actions do
    defaults([:read])

    destroy :destroy do
      primary?(true)
      require_atomic?(false)

      change(fn changeset, _ ->
        Changeset.filter(
          changeset,
          expr(
            status == "in_progress" and updated_at == ^changeset.data.updated_at and
              (is_nil(bank_account_id) or reconciled_transaction_ids == [])
          )
        )
      end)
    end

    destroy :discard_gl_draft do
      change(
        filter(
          expr(not is_nil(gl_account_id) and is_nil(bank_account_id) and status == "in_progress")
        )
      )
    end

    create :create do
      primary?(true)

      accept([
        :tenant_id,
        :bank_account_id,
        :statement_start_date,
        :statement_end_date,
        :statement_ending_balance,
        :statement_currency,
        :functional_currency,
        :fx_rate,
        :functional_statement_ending_balance,
        :functional_ending_book_balance,
        :functional_difference,
        :fee_amount,
        :functional_fee_amount,
        :fx_residual,
        :statement_tolerance,
        :functional_tolerance,
        :beginning_balance,
        :ending_book_balance,
        :difference,
        :notes
      ])

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:statement_currency, :functional_currency]}
      )
    end

    update :update do
      primary?(true)
      require_atomic?(false)

      accept([
        :statement_ending_balance,
        :statement_currency,
        :functional_currency,
        :fx_rate,
        :functional_statement_ending_balance,
        :functional_ending_book_balance,
        :functional_difference,
        :fee_amount,
        :functional_fee_amount,
        :fx_residual,
        :statement_tolerance,
        :functional_tolerance,
        :beginning_balance,
        :ending_book_balance,
        :difference,
        :notes,
        :reconciled_transaction_ids,
        :transaction_count
      ])

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:statement_currency, :functional_currency]}
      )
    end

    update :add_reconciled_transaction do
      description("Add a transaction to the reconciled list")
      require_atomic?(false)

      accept([])
      argument(:transaction_id, :uuid, allow_nil?: false)

      change(fn changeset, _ctx ->
        txn_id = Changeset.get_argument(changeset, :transaction_id)
        current_ids = Changeset.get_data(changeset, :reconciled_transaction_ids) || []

        if txn_id in current_ids do
          changeset
        else
          new_ids = [txn_id | current_ids]

          changeset
          |> Changeset.force_change_attribute(:reconciled_transaction_ids, new_ids)
          |> Changeset.force_change_attribute(:transaction_count, length(new_ids))
        end
      end)
    end

    update :remove_reconciled_transaction do
      description("Remove a transaction from the reconciled list")
      require_atomic?(false)

      accept([])
      argument(:transaction_id, :uuid, allow_nil?: false)

      change(fn changeset, _ctx ->
        txn_id = Changeset.get_argument(changeset, :transaction_id)
        current_ids = Changeset.get_data(changeset, :reconciled_transaction_ids) || []
        new_ids = List.delete(current_ids, txn_id)

        changeset
        |> Changeset.force_change_attribute(:reconciled_transaction_ids, new_ids)
        |> Changeset.force_change_attribute(:transaction_count, length(new_ids))
      end)
    end

    update :complete do
      description("Mark reconciliation as completed")
      require_atomic?(false)

      accept([])
      argument(:adjustment_je_id, :uuid)

      change(EnsureGLStatementOrder, where: [present(:gl_account_id), absent(:bank_account_id)])

      change(fn changeset, _ctx ->
        adjustment_id = Changeset.get_argument(changeset, :adjustment_je_id)

        changeset
        |> Changeset.force_change_attribute(:status, :completed)
        |> Changeset.before_action(fn cs ->
          Changeset.force_change_attribute(cs, :completed_at, DateTime.utc_now())
        end)
        |> then(fn cs ->
          if adjustment_id do
            Changeset.force_change_attribute(cs, :adjustment_je_id, adjustment_id)
          else
            cs
          end
        end)
      end)

      change(
        after_action(fn _changeset, statement, context ->
          BalanceAdjustment.verify_completed_statement(statement, context.actor)
        end),
        where: [present(:gl_account_id), absent(:bank_account_id)]
      )

      change(
        after_action(fn _changeset, statement, context ->
          CurrencyReconciliation.verify_completed_statement(statement, context.actor)
        end),
        where: [present(:bank_account_id)]
      )
    end

    create :create_for_gl_account do
      require_attributes([:gl_account_id])

      argument(:previous_statement_id, :uuid,
        description: "Completed statement used to calculate the opening"
      )

      argument(:opening_read_at, :utc_datetime_usec)
      argument(:opening_account_type, :string)

      change(EnsureGLStatementOrder)

      change(
        after_action(fn changeset, statement, context ->
          Reconciliation.verify_opening(
            statement,
            Changeset.get_argument(changeset, :opening_read_at),
            Ash.Scope.to_opts(context)
          )
        end)
      )

      accept([
        :tenant_id,
        :gl_account_id,
        :carried_forward_entry_ids,
        :statement_start_date,
        :statement_end_date,
        :statement_ending_balance,
        :statement_currency,
        :functional_currency,
        :fx_rate,
        :functional_statement_ending_balance,
        :functional_ending_book_balance,
        :functional_difference,
        :fee_amount,
        :functional_fee_amount,
        :fx_residual,
        :statement_tolerance,
        :functional_tolerance,
        :beginning_balance,
        :ending_book_balance,
        :difference,
        :notes
      ])

      change(
        {Backfill.Money.Changes.NormalizeCurrencyFields,
         fields: [:statement_currency, :functional_currency]}
      )
    end

    read :for_bank_account do
      argument(:bank_account_id, :uuid, allow_nil?: false)
      filter(expr(bank_account_id == ^arg(:bank_account_id)))
      prepare(build(sort: [statement_end_date: :desc]))
    end

    read :for_gl_account do
      argument(:gl_account_id, :uuid, allow_nil?: false)
      filter(expr(gl_account_id == ^arg(:gl_account_id)))
      prepare(build(sort: [statement_end_date: :desc]))
    end

    read :open_for_bank_account do
      argument(:bank_account_id, :uuid, allow_nil?: false)
      filter(expr(bank_account_id == ^arg(:bank_account_id) and status == "in_progress"))
      prepare(build(sort: [:statement_start_date, :inserted_at, :id], limit: 1))
    end

    read :open_for_gl_account do
      argument(:gl_account_id, :uuid, allow_nil?: false)

      filter(
        expr(
          gl_account_id == ^arg(:gl_account_id) and is_nil(bank_account_id) and
            status == "in_progress"
        )
      )

      prepare(
        build(sort: [:statement_start_date, :statement_end_date, :inserted_at, :id], limit: 1)
      )
    end

    read :last_completed_for_gl_account do
      argument(:gl_account_id, :uuid, allow_nil?: false)

      filter(
        expr(
          gl_account_id == ^arg(:gl_account_id) and is_nil(bank_account_id) and
            status == "completed" and statement_start_date <= statement_end_date
        )
      )

      prepare(
        build(
          sort: [statement_end_date: :desc, completed_at: :desc_nils_last, id: :asc],
          limit: 1
        )
      )
    end

    read :in_progress do
      filter(expr(status == "in_progress"))
    end
  end
end

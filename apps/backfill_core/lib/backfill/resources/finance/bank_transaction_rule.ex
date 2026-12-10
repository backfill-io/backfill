# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankTransactionRule do
  @moduledoc """
  Ash resource for bank transaction matching rules.

  Rules are applied to incoming bank transactions to auto-categorize them
  based on merchant name patterns. Rules are evaluated in priority order.

  ## Rule Types

  - `merchant`: Match by merchant name pattern (case-insensitive contains)
  - `transfer`: Detect transfers between accounts (future)
  - `payment`: Detect credit card payments (future)

  ## Matching Flow

  1. New transaction arrives (via FC sync or CSV import)
  2. RuleMatcher checks for matching rules by merchant pattern
  3. If match found, apply transaction_type, account_code, and category
  4. Transaction proceeds to posting with pre-filled categorization
  """
  use Ash.Resource,
    domain: Backfill.Domains.Banking,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Backfill.Workers.BankTransactionRuleEvaluationWorker

  require Logger

  @valid_rule_types ~w(merchant transfer payment)

  postgres do
    table("finance_bank_transaction_rules")
    repo(Backfill.Repo)

    identity_index_names(unique_name: "finance_bank_transaction_rules_tenant_id_name_index")
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)

    # Rule identification
    attribute(:name, :string, allow_nil?: false)
    attribute(:rule_type, :string, default: "merchant")
    attribute(:priority, :integer, default: 0)
    attribute(:enabled, :boolean, default: true)

    # Matching criteria
    attribute(:merchant_pattern, :string,
      description: "Case-insensitive pattern to match merchant_name"
    )

    attribute(:description_pattern, :string, description: "Pattern to match description")
    attribute(:min_amount, :decimal, description: "Minimum amount (absolute value)")
    attribute(:max_amount, :decimal, description: "Maximum amount (absolute value)")
    attribute(:bank_account_id, :uuid, description: "Limit rule to specific bank account")

    # Actions to apply
    attribute(:transaction_type, :string)
    # Account references - we store both UUID and code:
    # - account_id: FK for referential integrity
    # - account_code: User-facing value for display and external systems
    attribute(:expense_account_id, :uuid)
    attribute(:expense_account_code, :string)
    attribute(:revenue_account_id, :uuid)
    attribute(:revenue_account_code, :string)
    attribute(:transfer_account_id, :uuid)
    attribute(:transfer_account_code, :string)
    attribute(:category, :string)

    # Audit
    attribute(:match_count, :integer, default: 0)
    attribute(:last_matched_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  identities do
    identity(:unique_name, [:tenant_id, :name])
  end

  def valid_rule_types, do: @valid_rule_types

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    belongs_to(:bank_account, Backfill.Resources.Finance.BankAccount,
      attribute_type: :uuid,
      source_attribute: :bank_account_id
    )

    # Account relationships for rule actions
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
        :name,
        :rule_type,
        :priority,
        :enabled,
        :merchant_pattern,
        :description_pattern,
        :min_amount,
        :max_amount,
        :bank_account_id,
        :transaction_type,
        :expense_account_id,
        :expense_account_code,
        :revenue_account_id,
        :revenue_account_code,
        :transfer_account_id,
        :transfer_account_code,
        :category
      ])

      change(&enqueue_pending_evaluation/2)
    end

    update :update do
      primary?(true)
      require_atomic?(false)

      accept([
        :name,
        :rule_type,
        :priority,
        :enabled,
        :merchant_pattern,
        :description_pattern,
        :min_amount,
        :max_amount,
        :bank_account_id,
        :transaction_type,
        :expense_account_id,
        :expense_account_code,
        :revenue_account_id,
        :revenue_account_code,
        :transfer_account_id,
        :transfer_account_code,
        :category
      ])

      change(&enqueue_pending_evaluation/2)
    end

    update :record_match do
      description("Record that this rule matched a transaction")
      accept([])

      change(atomic_update(:match_count, expr((match_count || 0) + 1)))

      change(
        atomic_update(:last_matched_at, expr(fragment("GREATEST(?, ?)", last_matched_at, now())))
      )
    end

    read :enabled_rules do
      filter(expr(enabled == true))
      prepare(build(sort: [priority: :desc, inserted_at: :asc]))
    end

    read :for_bank_account do
      argument(:bank_account_id, :uuid, allow_nil?: true)

      filter(
        expr(
          enabled == true and
            (is_nil(bank_account_id) or bank_account_id == ^arg(:bank_account_id))
        )
      )

      prepare(build(sort: [priority: :desc, inserted_at: :asc]))
    end
  end

  defp enqueue_pending_evaluation(changeset, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, rule ->
      job =
        BankTransactionRuleEvaluationWorker.new(
          %{tenant_id: rule.tenant_id, evaluate_pending: true},
          meta: %{tenant_id: rule.tenant_id}
        )

      case Oban.insert(job) do
        {:ok, _job} ->
          {:ok, rule}

        {:error, reason} ->
          Logger.warning("Failed to enqueue pending bank transaction rule evaluation",
            tenant_id: rule.tenant_id,
            rule_id: rule.id,
            reason: inspect(reason)
          )

          {:ok, rule}
      end
    end)
  end
end

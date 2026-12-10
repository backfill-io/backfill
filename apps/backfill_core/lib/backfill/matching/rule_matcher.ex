# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Matching.RuleMatcher do
  @moduledoc """
  Matches bank transactions against configured rules.

  Rules are evaluated in priority order (highest first). The first matching
  rule wins and its categorization is applied to the transaction.

  ## Supported Rule Types

  - `merchant`: Matches by merchant name and/or description patterns (case-insensitive contains)
  - `transfer`: Future - detect inter-account transfers
  - `payment`: Future - detect credit card payments

  ## Usage

      RuleMatcher.find_matching_rule(transaction, tenant, actor: actor)
      RuleMatcher.apply_rule(transaction, rule, tenant, actor: actor)
  """

  alias Ash.Error.{Changes.InvalidAttribute, Invalid}
  alias AshPostgres.DataLayer.Info
  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.{BankTransaction, BankTransactionRule}

  require Logger

  import Backfill.MapUtils, only: [maybe_put: 3]

  @doc """
  Finds the first matching rule for a bank transaction.

  Returns `{:ok, rule}` for a match, `{:ok, nil}` for no match, or the rule read error.
  """
  def find_matching_rule(%BankTransaction{} = txn, tenant, opts \\ []) do
    with {:ok, rules} <-
           Banking.list_bank_transaction_rules_for_account(
             txn.bank_account_id,
             Keyword.put(opts, :tenant, tenant.id)
           ) do
      {:ok, Enum.find(rules, &matches?(&1, txn))}
    end
  end

  @doc """
  Evaluates and applies the first matching rule without posting the transaction.

  Already-categorized transactions are returned unchanged so imports and replay
  jobs never overwrite a user's account selection.
  """
  def evaluate_transaction(%BankTransaction{} = txn, tenant, opts \\ []) do
    if categorized?(txn) do
      {:ok, :already_categorized, txn}
    else
      with {:ok, rule} <- find_matching_rule(txn, tenant, opts) do
        apply_evaluation(rule, txn, tenant, opts)
      end
    end
  end

  defp apply_evaluation(nil, txn, _tenant, _opts), do: {:ok, :no_match, txn}

  defp apply_evaluation(rule, txn, tenant, opts) do
    Logger.debug("Applying matching rule to transaction",
      rule_name: rule.name,
      transaction_id: txn.id
    )

    case apply_rule(txn, rule, tenant, opts) do
      {:ok, updated_txn} -> {:ok, {:matched, rule}, updated_txn}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Applies a rule's categorization to a transaction.

  Returns `{:ok, updated_transaction}` or `{:error, reason}`.
  """
  def apply_rule(%BankTransaction{} = txn, %BankTransactionRule{} = rule, tenant, opts \\ []) do
    # Build params from rule - include both account_id and account_code
    # The ID provides FK integrity, the code is for display/audit
    params =
      %{}
      |> maybe_put(:transaction_type, rule.transaction_type)
      |> maybe_put(:expense_account_id, rule.expense_account_id)
      |> maybe_put(:expense_account_code, rule.expense_account_code)
      |> maybe_put(:revenue_account_id, rule.revenue_account_id)
      |> maybe_put(:revenue_account_code, rule.revenue_account_code)
      |> maybe_put(:transfer_account_id, rule.transfer_account_id)
      |> maybe_put(:transfer_account_code, rule.transfer_account_code)
      |> maybe_put(:category, rule.category)

    if map_size(params) == 0 do
      # Rule has no actions to apply
      {:ok, txn}
    else
      # Merge rule match metadata into params for a single atomic update
      existing_metadata = txn.metadata || %{}

      rule_meta = %{
        "rule_id" => to_string(rule.id),
        "rule_name" => rule.name,
        "matched_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      updated_metadata = Map.put(existing_metadata, "matched_rule", rule_meta)
      params = Map.put(params, :metadata, updated_metadata)

      scope = Keyword.put(opts, :tenant, tenant.id)

      with {:ok, updated} <- Banking.categorize_bank_transaction(txn, params, scope) do
        record_match(rule, scope)
        {:ok, updated}
      end
    end
  end

  # Recording analytics is best effort once categorization succeeds.
  defp record_match(rule, scope) do
    case Banking.record_bank_transaction_rule_match(rule, scope) do
      {:ok, _rule} ->
        :ok

      {:error, error} ->
        Logger.warning("Failed to record bank rule match",
          rule_id: rule.id,
          reason: Exception.message(error)
        )
    end
  end

  @doc """
  Creates a rule from a categorized transaction.

  Used by "Save as rule" functionality in the UI.
  """
  def create_rule_from_transaction(%BankTransaction{} = txn, name, tenant, opts \\ []) do
    priority = Keyword.get(opts, :priority, 0)
    bank_account_id = Keyword.get(opts, :bank_account_id)

    description_pattern = normalize_pattern(txn.description)

    # Descriptions retain the bank-provided detail needed to distinguish purchases
    # from the same merchant. Only fall back to merchant matching when no description
    # is available.
    merchant_pattern =
      if description_pattern do
        nil
      else
        normalize_pattern(txn.merchant_name)
      end

    if is_nil(description_pattern) and is_nil(merchant_pattern) do
      {:error, :no_match_pattern}
    else
      params = %{
        tenant_id: tenant.id,
        name: name,
        rule_type: "merchant",
        priority: priority,
        enabled: true,
        merchant_pattern: merchant_pattern,
        description_pattern: description_pattern,
        bank_account_id: bank_account_id,
        transaction_type: txn.transaction_type,
        expense_account_id: txn.expense_account_id,
        expense_account_code: txn.expense_account_code,
        revenue_account_id: txn.revenue_account_id,
        revenue_account_code: txn.revenue_account_code,
        transfer_account_id: txn.transfer_account_id,
        transfer_account_code: txn.transfer_account_code,
        category: txn.category
      }

      create_opts = Keyword.take(opts, [:actor]) ++ [tenant: tenant.id]

      params
      |> Banking.create_bank_transaction_rule(create_opts)
      |> translate_duplicate_name()
    end
  end

  defp translate_duplicate_name({:error, %Invalid{errors: errors}} = result) do
    if Enum.any?(errors, &duplicate_rule_name?/1), do: {:error, :rule_exists}, else: result
  end

  defp translate_duplicate_name(result), do: result

  defp duplicate_rule_name?(%InvalidAttribute{private_vars: vars}) do
    index = Info.identity_index_names(BankTransactionRule)[:unique_name]
    vars[:constraint_type] == :unique and vars[:constraint] == index
  end

  defp duplicate_rule_name?(_error), do: false

  # Check if a rule matches a transaction
  defp matches?(%BankTransactionRule{rule_type: "merchant"} = rule, txn) do
    matches_merchant?(rule, txn) and
      matches_description?(rule, txn) and
      matches_amount?(rule, txn) and
      matches_bank_account?(rule, txn)
  end

  defp matches?(%BankTransactionRule{rule_type: _other}, _txn) do
    # Future rule types (transfer, payment) not yet implemented
    false
  end

  defp matches_merchant?(%{merchant_pattern: nil}, _txn), do: true
  defp matches_merchant?(%{merchant_pattern: ""}, _txn), do: true

  defp matches_merchant?(%{merchant_pattern: pattern}, txn) do
    merchant = txn.merchant_name || ""
    pattern_lower = String.downcase(pattern)
    merchant_lower = String.downcase(merchant)
    String.contains?(merchant_lower, pattern_lower)
  end

  defp matches_description?(%{description_pattern: nil}, _txn), do: true
  defp matches_description?(%{description_pattern: ""}, _txn), do: true

  defp matches_description?(%{description_pattern: pattern}, txn) do
    description = txn.description || ""
    pattern_lower = String.downcase(pattern)
    description_lower = String.downcase(description)
    String.contains?(description_lower, pattern_lower)
  end

  defp matches_amount?(rule, txn) do
    amount = txn.amount && Decimal.abs(txn.amount)

    min_ok =
      case rule.min_amount do
        nil -> true
        min -> amount && Decimal.compare(amount, min) != :lt
      end

    max_ok =
      case rule.max_amount do
        nil -> true
        max -> amount && Decimal.compare(amount, max) != :gt
      end

    min_ok and max_ok
  end

  defp matches_bank_account?(%{bank_account_id: nil}, _txn), do: true

  defp matches_bank_account?(%{bank_account_id: account_id}, txn) do
    txn.bank_account_id == account_id
  end

  defp categorized?(txn) do
    not is_nil(txn.expense_account_id) or
      not is_nil(txn.revenue_account_id) or
      not is_nil(txn.transfer_account_id)
  end

  defp normalize_pattern(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      pattern -> pattern
    end
  end

  defp normalize_pattern(_value), do: nil
end

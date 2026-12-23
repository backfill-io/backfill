# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.ExpensePack do
  @moduledoc """
  Policy Pack to transform expense canonical documents into journal entries.

  Creates balanced journal entries for expenses:
  - Expense account debit for the expense amount
  - Cash/Bank account credit for the payment

  Expenses are single-line documents representing business spend.

  ## Account Resolution Order

  The expense account is resolved in the following order:

  1. **Posting Rules** - Checks active `AccountingPolicy` rules for the tenant,
     ordered by priority. The first rule whose conditions match the expense
     payload wins.

  2. **Legacy Payload Fields** - Falls back to `expense_account_code` or
     `expense_account_id` in the canonical payload (for backwards compatibility).

  3. **Default Slot** - Uses the "expense" slot from the account code map.

  ## Posting Rule Types

  - `category_match` - Matches by expense category name
  - `vendor_match` - Matches by vendor name using regex patterns
  - `amount_threshold` - Matches by minimum/maximum amount thresholds
  """

  @behaviour Backfill.Policies.Registry

  import Backfill.Policies.PackHelpers, except: [validate_canonical: 1, get_total_amount: 1]

  alias Backfill.Policies
  alias Backfill.Policies.AccountResolver
  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.Error.{ConfigError, ValidationError}
  alias Backfill.Policies.JournalParty
  alias Backfill.Policies.RuleMatcher
  alias Decimal, as: D

  @impl true
  def execute(canonical_version, config) do
    with :ok <- validate_canonical(canonical_version),
         {:ok, account_codes} <- resolve_account_codes(config),
         {:ok, resolved_codes} <-
           resolve_expense_account(canonical_version, account_codes, config),
         :ok <- validate_expense_account(resolved_codes),
         :ok <- validate_payment_account(canonical_version, resolved_codes.account_map),
         {:ok, entry_attrs} <- build_journal_entry(canonical_version, config),
         {:ok, lines} <- build_journal_lines(canonical_version, resolved_codes, config),
         :ok <- validate_balance(lines) do
      {:ok,
       %{
         entry: entry_attrs,
         lines: declare_valuation_with_residual(lines, canonical_version, config)
       }}
    end
  end

  defp validate_canonical(%{total_amount: total, currency: currency})
       when not is_nil(total) and not is_nil(currency) do
    :ok
  end

  defp validate_canonical(canonical_version) do
    missing_fields =
      [:total_amount, :currency]
      |> Enum.filter(fn field ->
        is_nil(Map.get(canonical_version, field))
      end)

    raise ValidationError,
      message: "Missing required fields: #{inspect(missing_fields)}",
      context: %{
        missing_fields: missing_fields,
        canonical_version: Map.take(canonical_version, [:id, :total_amount, :currency])
      }
  end

  # Pass through the account_map without requiring specific slots upfront.
  # Account resolution happens via the fallback chain (posting rules → payload → slot).
  # Nil checks happen after resolution to give actionable errors.
  defp resolve_account_codes(config) do
    map = validate_account_map(config)
    {:ok, map}
  end

  # Validate that expense account resolution produced a non-nil account_id.
  defp validate_expense_account(%{expense_account_id: id}) when is_binary(id), do: :ok

  defp validate_expense_account(_) do
    raise ConfigError,
      message:
        "No expense account resolved. Set a line-level expense account or assign the 'expense' slot in Settings > Accounting.",
      context: %{slot: "expense"}
  end

  # Validate that payment account resolution will produce a non-nil account_id.
  defp validate_payment_account(canonical_version, account_map) do
    payment_account_id = resolve_payment_account(canonical_version, account_map)

    if is_binary(payment_account_id) do
      :ok
    else
      raise ConfigError,
        message:
          "No payment account resolved. Set a payment account on the expense or assign the 'cash' slot in Settings > Accounting.",
        context: %{slot: "cash"}
    end
  end

  # Resolve expense account using posting rules, then fall back to slot.
  # Returns {:ok, resolved_map} where resolved_map has:
  #   - expense_account_id: UUID (used directly in JE lines)
  #   - account_map: the slot map with both id and code
  defp resolve_expense_account(canonical_version, account_map, config) do
    tenant_id = config[:tenant_id] || Map.get(canonical_version, :tenant_id)
    payload = canonical_version.payload || %{}

    # 1. Check posting rules (AccountingPolicy) - returns account_id directly
    case resolve_from_posting_rules(tenant_id, payload, config) do
      {:ok, account_id} when is_binary(account_id) ->
        {:ok, %{expense_account_id: account_id, account_map: account_map}}

      _ ->
        # 2. Check for direct account_id in payload
        case get_in(canonical_version.payload, ["expense_account_id"]) do
          id when is_binary(id) and id != "" ->
            {:ok, %{expense_account_id: id, account_map: account_map}}

          _ ->
            # 3. Fall back to expense slot (use account_id from slot)
            expense_account_id = get_in(account_map, ["expense", :id])
            {:ok, %{expense_account_id: expense_account_id, account_map: account_map}}
        end
    end
  end

  defp resolve_from_posting_rules(tenant_id, payload, config) when is_binary(tenant_id) do
    tenant_id
    |> matching_posting_rule(payload, config)
    |> posting_rule_config()
    |> target_account_id()
  end

  defp resolve_from_posting_rules(_, _, _), do: :no_match

  defp matching_posting_rule(tenant_id, payload, config) do
    case Map.fetch(config, :posting_rules) do
      {:ok, rules} -> Policies.get_matching_rule_from_snapshot(rules, "expense", payload)
      :error -> Policies.get_matching_rule(tenant_id, "expense", payload)
    end
  end

  defp posting_rule_config(%{policy_config: config}) when is_map(config), do: config
  defp posting_rule_config(%{"policy_config" => config}) when is_map(config), do: config
  defp posting_rule_config(_rule), do: nil

  defp target_account_id(config) when is_map(config) do
    case RuleMatcher.get_target_account_id(config) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _invalid -> :no_match
    end
  end

  defp target_account_id(_config), do: :no_match

  defp build_journal_entry(canonical_version, config) do
    # Prefer expense_date from payload (the actual transaction date), then document_date
    entry_date =
      case parse_date(get_in(canonical_version.payload, ["expense_date"])) do
        %Date{} = date ->
          date

        _ ->
          entry_date(canonical_version)
      end

    vendor_name = JournalParty.vendor_name(canonical_version.payload, config)

    category = get_in(canonical_version.payload, ["category"]) || "Expense"
    description = get_in(canonical_version.payload, ["description"])

    memo =
      case description do
        nil -> "#{category} - #{vendor_name}"
        desc -> "#{category} - #{desc} (#{vendor_name})"
      end

    {:ok,
     %{
       entry_date: entry_date,
       memo: memo,
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, resolved, config) do
    account_map = resolved.account_map
    expense_lines = get_expense_lines(canonical_version)
    refund? = refund_type?(canonical_version)

    # Batch-load item cache for product catalog lookup (tier 2)
    tenant_id = Map.get(canonical_version, :tenant_id)

    item_cache = AccountResolver.cache_for_lines(config, tenant_id, expense_lines)

    # Build expense lines from line items
    # For refunds, debit/credit are flipped (CR expense, DR cash)
    expense_je_lines =
      expense_lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, idx} ->
        build_expense_line(line, idx, canonical_version, resolved, refund?, item_cache)
      end)

    # Payment account line - use payment_account_id if provided, otherwise fall back to cash slot
    payment_account_id = resolve_payment_account(canonical_version, account_map)
    total_amount = get_total_amount(canonical_version)

    payment_line =
      if refund? do
        # Refund: DR cash (money coming back in)
        %{
          account_id: payment_account_id,
          debit_amount: total_amount,
          credit_amount: nil,
          source_version_id: canonical_version.id,
          source_line_id: nil,
          dimensions: build_dimensions(canonical_version),
          memo: "Cash/Bank",
          line_number: length(expense_je_lines) + 1
        }
      else
        # Normal expense: CR cash (money going out)
        %{
          account_id: payment_account_id,
          debit_amount: nil,
          credit_amount: total_amount,
          source_version_id: canonical_version.id,
          source_line_id: nil,
          dimensions: build_dimensions(canonical_version),
          memo: "Cash/Bank",
          line_number: length(expense_je_lines) + 1
        }
      end

    {:ok, expense_je_lines ++ [payment_line]}
  end

  defp refund_type?(%{payload: %{"transaction_type" => type}})
       when type in ["refund", "credit_card_credit"],
       do: true

  defp refund_type?(_), do: false

  defp get_expense_lines(canonical_version) do
    payload = canonical_version.payload || %{}

    case Map.get(payload, "lines") do
      lines when is_list(lines) and lines != [] ->
        lines

      _ ->
        case Map.get(payload, "line_items") do
          lines when is_list(lines) and lines != [] ->
            lines

          _ ->
            # Fallback: single line from header-level data
            [
              %{
                "id" => nil,
                "amount" => get_total_amount(canonical_version),
                "description" => get_in(canonical_version.payload, ["description"]),
                "expense_account_id" => get_in(canonical_version.payload, ["expense_account_id"])
              }
            ]
        end
    end
  end

  # For normal expenses: DR expense. For refunds: CR expense.
  defp build_expense_line(line, line_number, canonical_version, resolved, refund?, item_cache) do
    account_id = resolve_expense_line_account(line, resolved, item_cache)
    amount = expense_line_amount(line)
    memo = Map.get(line, "description") || if(refund?, do: "Expense Refund", else: "Expense")
    source_line_id = source_line_id(line)

    %{
      account_id: account_id,
      debit_amount: if(refund?, do: nil, else: amount),
      credit_amount: if(refund?, do: amount, else: nil),
      source_version_id: canonical_version.id,
      source_line_id: source_line_id,
      dimensions: build_line_dimensions(canonical_version, line),
      memo: memo,
      line_number: line_number
    }
  end

  defp resolve_expense_line_account(line, resolved, item_cache) do
    case Map.get(line, "expense_account_id") do
      id when is_binary(id) and id != "" ->
        id

      _ ->
        AccountResolver.resolve(line, :expense, resolved.expense_account_id,
          item_cache: item_cache,
          account_id_key: "expense_account_id"
        )
    end
  end

  defp expense_line_amount(line) do
    case Map.get(line, "amount") do
      %Decimal{} = d -> d
      amount when is_binary(amount) -> to_decimal!(amount, "line amount")
      amount when is_number(amount) -> D.from_float(amount)
      _ -> D.new("0")
    end
  end

  defp source_line_id(line) do
    get_line_field(line, :source_line_id) ||
      get_line_field(line, :line_ref) ||
      get_line_field(line, :line_key) ||
      get_line_field(line, :source_line_ref) ||
      get_line_field(line, :id)
  end

  # Resolve the payment account to use for the credit side of the expense entry.
  # Priority: 1) explicit payment_account_id, 2) bank account's GL account, 3) cash slot
  defp resolve_payment_account(canonical_version, account_map) do
    payload = canonical_version.payload

    with nil <- non_empty(payload["payment_account_id"]),
         nil <- non_empty(payload["bank_account_gl_account_id"]) do
      get_in(account_map, ["cash", :id])
    end
  end

  defp non_empty(id) when is_binary(id) and id != "", do: id
  defp non_empty(_), do: nil

  defp build_dimensions(canonical_version) do
    base = DimensionExtractor.build_header_line_dimensions(canonical_version, %{})

    additional =
      canonical_version.payload
      |> Map.take([
        "expense_id",
        "vendor_id",
        "category",
        "payment_method"
      ])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    Map.merge(base, additional)
  end

  defp build_line_dimensions(canonical_version, line) do
    additional =
      (canonical_version.payload || %{})
      |> Map.take([
        "expense_id",
        "vendor_id",
        "category",
        "payment_method"
      ])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    DimensionExtractor.build_line_dimensions(canonical_version, line, additional)
  end

  # Expense uses the get_amount_only pattern: total_amount → payload "amount" → 0
  defp get_total_amount(cv), do: get_amount_only(cv)
end

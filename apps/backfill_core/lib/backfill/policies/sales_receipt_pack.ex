# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.SalesReceiptPack do
  @moduledoc """
  Policy Pack to transform sales receipt canonical documents into journal entries.

  Creates balanced journal entries for cash sales (no invoice):
  - Cash/Bank debit for total amount
  - Revenue credit for line items
  - Tax Payable credit for tax

  Sales receipts are point-of-sale transactions where payment is received
  immediately, bypassing the invoicing/AR workflow.

  ## 5.6 Line Normalization

  This pack consumes normalized lines from connectors. All connectors now emit
  explicit line types (`line_item`, `tax`, `discount`, `shipping`, etc.) so the
  pack can filter lines by type without connector-specific logic.
  """

  @behaviour Backfill.Policies.Registry

  import Backfill.Policies.PackHelpers

  alias Backfill.Connectors.Shared.LineNormalization
  alias Backfill.Policies.AccountResolver
  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.Error.ConfigError
  alias Backfill.Policies.JournalParty
  alias Decimal, as: D

  @impl true
  def execute(canonical_version, config) do
    with :ok <- validate_canonical(canonical_version),
         {:ok, account_map} <- resolve_account_codes(config, canonical_version),
         {:ok, entry_attrs} <- build_journal_entry(canonical_version, config),
         {:ok, lines} <- build_journal_lines(canonical_version, account_map, config),
         :ok <- validate_balance(lines) do
      {:ok,
       %{
         entry: entry_attrs,
         lines: declare_valuation_with_residual(lines, canonical_version, config)
       }}
    end
  end

  defp resolve_account_codes(config, canonical_version) do
    map = validate_account_map(config)

    required_slots =
      []
      |> require_slot_if_missing(cash_account_id(canonical_version), "cash")
      |> require_slot_if(tax_slot_required?(canonical_version), "tax")

    validate_required_slots(map, required_slots)
  end

  defp build_journal_entry(canonical_version, config) do
    customer_name = JournalParty.customer_name(canonical_version.payload, config, "Cash Customer")

    {:ok,
     %{
       entry_date: entry_date(canonical_version),
       memo: "Sales Receipt - #{customer_name}",
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, account_map, config) do
    lines = []

    # Cash/Bank debit line
    cash_line = build_cash_line(canonical_version, account_map)
    lines = [cash_line | lines]

    # Revenue credit lines from line items
    revenue_lines = build_revenue_lines(canonical_version, account_map, config)
    lines = lines ++ revenue_lines

    # Tax credit lines
    tax_lines = build_tax_lines(canonical_version, account_map)
    lines = lines ++ tax_lines

    # Discount debit lines
    discount_lines = build_discount_lines(canonical_version, account_map)
    lines = lines ++ discount_lines

    # Post-resolution nil check: ensure every line has an account_id
    validate_resolved_accounts(lines)

    # Add line numbers
    lines_with_numbers =
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, idx} -> Map.put(line, :line_number, idx) end)

    {:ok, lines_with_numbers}
  end

  defp build_cash_line(canonical_version, account_map) do
    total = get_total_amount(canonical_version)

    %{
      account_id: cash_account_id(canonical_version) || get_in(account_map, ["cash", :id]),
      debit_amount: total,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version),
      memo: "Cash Receipt"
    }
  end

  defp build_revenue_lines(canonical_version, account_map, config) do
    lines = get_all_lines(canonical_version)

    # Use 5.6 normalized line filtering
    revenue_lines = Enum.filter(lines, &revenue_line?/1)

    # Batch-load item cache for product catalog lookup (tier 2)
    tenant_id = config[:tenant_id] || Map.get(canonical_version, :tenant_id)

    item_cache = AccountResolver.cache_for_lines(config, tenant_id, revenue_lines)

    slot_revenue_id =
      non_empty(get_in(canonical_version.payload || %{}, ["revenue_account_id"])) ||
        get_in(account_map, ["revenue", :id])

    slot_shipping_income_id = get_in(account_map, ["shipping_income", :id]) || slot_revenue_id
    resolver_opts = [item_cache: item_cache]

    if Enum.empty?(revenue_lines) do
      # Fallback: if no line_item lines, calculate revenue from total minus tax
      total = get_total_amount(canonical_version)
      tax_amount = get_tax_amount(canonical_version)
      revenue_amount = D.sub(total, tax_amount)

      [
        build_revenue_line(
          canonical_version,
          revenue_amount,
          nil,
          "Revenue",
          %{},
          slot_revenue_id
        )
      ]
    else
      Enum.map(revenue_lines, fn line ->
        amount = get_line_amount(line)
        description = get_line_field(line, :description) || "Revenue"
        source_line_id = get_line_field(line, :line_ref) || get_line_field(line, :id)

        resolved_account_id =
          AccountResolver.resolve(
            line,
            :revenue,
            revenue_slot_for_line(line, slot_shipping_income_id, slot_revenue_id),
            resolver_opts
          )

        build_revenue_line(
          canonical_version,
          amount,
          source_line_id,
          description,
          line,
          resolved_account_id
        )
      end)
    end
  end

  defp build_revenue_line(
         canonical_version,
         amount,
         source_line_id,
         memo,
         line,
         resolved_account_id
       ) do
    %{
      account_id: resolved_account_id,
      debit_amount: nil,
      credit_amount: amount,
      source_version_id: canonical_version.id,
      source_line_id: source_line_id,
      dimensions: DimensionExtractor.build_line_dimensions(canonical_version, line),
      memo: memo
    }
  end

  defp revenue_line?(line) do
    line_type(line) in ["line_item", "product", "service", "shipping"]
  end

  defp revenue_slot_for_line(line, shipping_income_id, revenue_id) do
    if line_type(line) == "shipping", do: shipping_income_id, else: revenue_id
  end

  defp line_type(line) do
    case get_line_field(line, :line_type) do
      type when is_atom(type) -> Atom.to_string(type)
      type -> type
    end
  end

  defp cash_account_id(canonical_version) do
    payload = canonical_version.payload || %{}
    non_empty(payload["deposit_to_account_id"]) || non_empty(payload["deposit_account_id"])
  end

  defp require_slot_if_missing(slots, account_id, slot) do
    if account_id, do: slots, else: [slot | slots]
  end

  defp require_slot_if(slots, true, slot), do: [slot | slots]
  defp require_slot_if(slots, false, _slot), do: slots

  defp build_tax_lines(canonical_version, account_map) do
    lines = get_all_lines(canonical_version)

    # Use 5.6 normalized tax lines
    tax_lines =
      lines
      |> LineNormalization.filter_by_type("tax")
      |> Enum.reject(fn line -> line |> get_line_amount() |> zero_decimal?() end)

    if Enum.empty?(tax_lines) do
      # Fallback: check payload-level tax_amount for backward compatibility
      payload_tax = get_payload_tax(canonical_version)
      build_aggregate_tax_line(payload_tax, canonical_version, account_map)
    else
      # Build journal lines from normalized tax lines
      Enum.map(tax_lines, fn line ->
        amount = get_line_amount(line)
        description = get_line_field(line, :description) || "Tax Payable"
        source_line_id = get_line_field(line, :line_ref)

        account_id =
          get_in(account_map, ["tax", :id]) ||
            raise ConfigError, message: "Missing required slot assignment: tax"

        %{
          account_id: account_id,
          debit_amount: nil,
          credit_amount: amount,
          source_version_id: canonical_version.id,
          source_line_id: source_line_id,
          dimensions: DimensionExtractor.build_line_dimensions(canonical_version, line),
          metadata: tax_line_metadata(canonical_version, line),
          memo: description
        }
      end)
    end
  end

  defp build_aggregate_tax_line(nil, _canonical_version, _account_map), do: []

  defp build_aggregate_tax_line(amount, canonical_version, account_map) do
    # Skip zero amounts
    if zero_decimal?(amount) do
      []
    else
      account_id =
        get_in(account_map, ["tax", :id]) ||
          raise ConfigError, message: "Missing required slot assignment: tax"

      [
        %{
          account_id: account_id,
          debit_amount: nil,
          credit_amount: amount,
          source_version_id: canonical_version.id,
          source_line_id: nil,
          dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version),
          metadata: tax_line_metadata(canonical_version),
          memo: "Tax Payable"
        }
      ]
    end
  end

  defp build_discount_lines(canonical_version, account_map) do
    lines = get_all_lines(canonical_version)

    # Use 5.6 normalized discount lines
    discount_lines = LineNormalization.filter_by_type(lines, "discount")

    if Enum.empty?(discount_lines) do
      # Fallback: check payload-level discount_amount for backward compatibility
      payload_discount = get_payload_discount(canonical_version)
      build_aggregate_discount_line(payload_discount, canonical_version, account_map)
    else
      # Build journal lines from normalized discount lines
      Enum.map(discount_lines, fn line ->
        amount = get_line_amount(line)
        description = get_line_field(line, :description) || "Discount"
        source_line_id = get_line_field(line, :line_ref)

        account_id =
          get_in(account_map, ["discount", :id]) ||
            raise ConfigError, message: "Missing required slot assignment: discount"

        %{
          account_id: account_id,
          debit_amount: amount,
          credit_amount: nil,
          source_version_id: canonical_version.id,
          source_line_id: source_line_id,
          dimensions: DimensionExtractor.build_line_dimensions(canonical_version, line),
          memo: description
        }
      end)
    end
  end

  defp build_aggregate_discount_line(nil, _canonical_version, _account_map), do: []

  defp build_aggregate_discount_line(amount, canonical_version, account_map) do
    account_id =
      get_in(account_map, ["discount", :id]) ||
        raise ConfigError, message: "Missing required slot assignment: discount"

    [
      %{
        account_id: account_id,
        debit_amount: amount,
        credit_amount: nil,
        source_version_id: canonical_version.id,
        source_line_id: nil,
        dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version),
        memo: "Discount"
      }
    ]
  end

  defp get_tax_amount(%{payload: %{"tax_amount" => amount}}) when not is_nil(amount) do
    to_decimal!(amount, "tax_amount")
  end

  defp get_tax_amount(_), do: Decimal.new("0")

  defp non_empty(value) when is_binary(value) and value != "", do: value
  defp non_empty(_), do: nil
end

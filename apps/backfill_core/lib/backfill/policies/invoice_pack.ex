# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.InvoicePack do
  @moduledoc """
  Policy Pack to transform invoice canonical documents into journal entries.

  Creates balanced journal entries with:
  - AR debit for invoice total
  - Revenue credit for line items
  - Tax credit for tax lines
  - Discount debit for discount lines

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
    required_slots = if tax_slot_required?(canonical_version), do: ["ar", "tax"], else: ["ar"]
    validate_required_slots(map, required_slots)
  end

  defp build_journal_entry(canonical_version, config) do
    customer_name = JournalParty.customer_name(canonical_version.payload, config)

    {:ok,
     %{
       entry_date: entry_date(canonical_version),
       memo: "Invoice for #{customer_name}",
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, account_map, config) do
    lines = []

    # AR debit line
    ar_line = build_ar_line(canonical_version, account_map)
    lines = [ar_line | lines]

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

  defp build_ar_line(canonical_version, account_map) do
    total = get_total_amount(canonical_version)

    %{
      account_id: get_in(account_map, ["ar", :id]),
      account_code: account_code_or_source_id(account_map, "ar"),
      debit_amount: total,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version),
      memo: "Accounts Receivable"
    }
  end

  defp build_revenue_lines(canonical_version, account_map, config) do
    lines = get_all_lines(canonical_version)

    # Use 5.6 normalized line filtering
    revenue_lines =
      Enum.filter(lines, fn line ->
        line_type(line) in ["line_item", "product", "service", "shipping"]
      end)

    # Batch-load item cache for product catalog lookup (tier 2)
    tenant_id = config[:tenant_id] || Map.get(canonical_version, :tenant_id)

    item_cache = AccountResolver.cache_for_lines(config, tenant_id, revenue_lines)

    slot_revenue_id = get_in(account_map, ["revenue", :id])
    slot_shipping_income_id = get_in(account_map, ["shipping_income", :id]) || slot_revenue_id
    resolver_opts = [item_cache: item_cache]

    if Enum.empty?(revenue_lines) do
      # Fallback: if no line_item lines, use total as single revenue line
      total = get_total_amount(canonical_version)

      [
        build_revenue_line(
          canonical_version,
          account_map,
          total,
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
          account_map,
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
         account_map,
         amount,
         source_line_id,
         memo,
         line,
         resolved_account_id
       ) do
    %{
      account_id: resolved_account_id,
      account_code: account_code_or_source_id(account_map, "revenue"),
      debit_amount: nil,
      credit_amount: amount,
      source_version_id: canonical_version.id,
      source_line_id: source_line_id,
      dimensions: DimensionExtractor.build_line_dimensions(canonical_version, line),
      memo: memo
    }
  end

  defp line_type(line) do
    case get_line_field(line, :line_type) do
      type when is_atom(type) -> Atom.to_string(type)
      type -> type
    end
  end

  defp revenue_slot_for_line(line, shipping_income_id, revenue_id) do
    if line_type(line) == "shipping", do: shipping_income_id, else: revenue_id
  end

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
        description = get_line_field(line, :description) || "Tax"
        source_line_id = get_line_field(line, :line_ref)

        account_id =
          get_in(account_map, ["tax", :id]) ||
            raise ConfigError, message: "Missing required slot assignment: tax"

        %{
          account_id: account_id,
          account_code: account_code_or_source_id(account_map, "tax"),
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
          account_code: account_code_or_source_id(account_map, "tax"),
          debit_amount: nil,
          credit_amount: amount,
          source_version_id: canonical_version.id,
          source_line_id: nil,
          dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version),
          metadata: tax_line_metadata(canonical_version),
          memo: "Tax"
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
          account_code: account_code_or_source_id(account_map, "discount"),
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
        account_code: account_code_or_source_id(account_map, "discount"),
        debit_amount: amount,
        credit_amount: nil,
        source_version_id: canonical_version.id,
        source_line_id: nil,
        dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version),
        memo: "Discount"
      }
    ]
  end

  # Get account code or fall back to source_id for QBO mapping.
  # QBO accounts may not have codes, but source_id (QBO Account ID) is always available
  # and account_mappings includes source_id -> source_id as a fallback key.
  defp account_code_or_source_id(account_map, slot) do
    case get_in(account_map, [slot, :code]) do
      nil -> get_in(account_map, [slot, :source_id])
      "" -> get_in(account_map, [slot, :source_id])
      code -> code
    end
  end
end

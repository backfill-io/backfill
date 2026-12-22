# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.CreditMemoPack do
  @moduledoc """
  Policy Pack to transform credit memo canonical documents into journal entries.

  Creates balanced journal entries for credits issued to customers:
  - Revenue debit (contra) for credit amount
  - AR credit (reduces receivable)

  Credit memos are typically issued to correct invoices or provide refunds
  without an actual cash disbursement.

  ## 5.6 Line Normalization

  This pack consumes normalized lines from connectors. All connectors now emit
  explicit line types (`line_item`, `tax`, `discount`, `shipping`, etc.) so the
  pack can filter lines by type without connector-specific logic.
  """

  @behaviour Backfill.Policies.Registry

  import Backfill.Policies.PackHelpers

  alias Backfill.Connectors.Shared.LineNormalization
  alias Backfill.Policies.AccountResolver
  alias Backfill.Policies.CreditApplicationGuard
  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.Error.ConfigError
  alias Backfill.Policies.JournalParty
  alias Decimal, as: D

  @impl true
  def execute(canonical_version, config) do
    with :ok <- validate_canonical(canonical_version),
         :ok <-
           CreditApplicationGuard.validate(
             canonical_version,
             "invoice_id",
             "applied_document_currency"
           ),
         {:ok, account_map} <- resolve_account_codes(config),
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

  defp resolve_account_codes(config) do
    map = validate_account_map(config)
    validate_required_slots(map, ["ar"])
  end

  defp build_journal_entry(canonical_version, config) do
    customer_name = JournalParty.customer_name(canonical_version.payload, config)

    {:ok,
     %{
       entry_date: entry_date(canonical_version),
       memo: "Credit Memo for #{customer_name}",
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, account_map, config) do
    lines = []

    # Revenue debit lines (contra revenue)
    revenue_lines = build_revenue_lines(canonical_version, account_map, config)
    lines = lines ++ revenue_lines

    # Tax debit lines if present (reverse tax)
    tax_lines = build_tax_lines(canonical_version, account_map)
    lines = lines ++ tax_lines

    # AR credit line (reduces receivable)
    ar_line = build_ar_line(canonical_version, account_map)
    lines = [ar_line | lines]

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
    invoice_id = get_in(canonical_version.payload, ["invoice_id"])
    context = if invoice_id, do: %{"invoice_id" => invoice_id}, else: %{}

    %{
      account_id: get_in(account_map, ["ar", :id]),
      debit_amount: nil,
      credit_amount: total,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version, context),
      memo: "Accounts Receivable (Credit Memo)"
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
      # Fallback: use total minus any tax
      total = get_total_amount(canonical_version)
      tax_amount = get_tax_amount(canonical_version)
      revenue_amount = D.sub(total, tax_amount)

      [
        build_revenue_line(
          canonical_version,
          account_map,
          revenue_amount,
          nil,
          "Revenue (Credit)",
          nil,
          slot_revenue_id
        )
      ]
    else
      Enum.map(revenue_lines, fn line ->
        amount = get_line_amount(line)
        description = get_line_field(line, :description) || "Revenue (Credit)"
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

  defp build_revenue_line(
         canonical_version,
         account_map,
         amount,
         source_line_id,
         memo,
         line,
         resolved_account_id
       ) do
    dimensions =
      if line do
        DimensionExtractor.build_line_dimensions(canonical_version, line)
      else
        DimensionExtractor.build_header_line_dimensions(canonical_version)
      end

    %{
      account_id: resolved_account_id || get_in(account_map, ["revenue", :id]),
      debit_amount: amount,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: source_line_id,
      dimensions: dimensions,
      memo: memo
    }
  end

  defp build_tax_lines(canonical_version, account_map) do
    lines = get_all_lines(canonical_version)

    # Use 5.6 normalized tax lines
    tax_lines = LineNormalization.filter_by_type(lines, "tax")

    if Enum.empty?(tax_lines) do
      # Fallback: check payload-level tax_amount for backward compatibility
      payload_tax = get_tax_amount(canonical_version)
      build_aggregate_tax_line(payload_tax, canonical_version, account_map)
    else
      # Build journal lines from normalized tax lines
      Enum.map(tax_lines, fn line ->
        amount = get_line_amount(line)
        description = get_line_field(line, :description) || "Tax (Credit)"
        source_line_id = get_line_field(line, :line_ref)

        account_id =
          get_in(account_map, ["tax", :id]) ||
            raise ConfigError, message: "Missing required slot assignment: tax"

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

  defp build_aggregate_tax_line(tax_amount, _canonical_version, _account_map)
       when is_nil(tax_amount) or tax_amount == 0,
       do: []

  defp build_aggregate_tax_line(tax_amount, canonical_version, account_map) do
    if D.gt?(tax_amount, D.new("0")) do
      account_id =
        get_in(account_map, ["tax", :id]) ||
          raise ConfigError, message: "Missing required slot assignment: tax"

      [
        %{
          account_id: account_id,
          debit_amount: tax_amount,
          credit_amount: nil,
          source_version_id: canonical_version.id,
          source_line_id: nil,
          dimensions: DimensionExtractor.build_header_line_dimensions(canonical_version),
          memo: "Tax (Credit)"
        }
      ]
    else
      []
    end
  end

  defp get_tax_amount(%{payload: %{"tax_amount" => amount}}) when not is_nil(amount) do
    to_decimal!(amount, "tax_amount")
  end

  defp get_tax_amount(_), do: Decimal.new("0")

  defp non_empty(value) when is_binary(value) and value != "", do: value
  defp non_empty(_), do: nil
end

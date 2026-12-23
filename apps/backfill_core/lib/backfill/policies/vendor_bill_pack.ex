# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.VendorBillPack do
  @moduledoc """
  Policy Pack to transform vendor bill canonical documents into journal entries.

  Creates balanced journal entries for bills received from vendors:
  - Expense/Inventory debit for line items
  - Accounts Payable credit for total amount

  Vendor bills represent amounts owed to suppliers for goods or services.
  """

  @behaviour Backfill.Policies.Registry

  alias Backfill.Policies.AccountResolver
  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.JournalParty

  import Backfill.Policies.PackHelpers

  @impl true
  def execute(canonical_version, config) do
    with :ok <- validate_canonical(canonical_version),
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
    validate_required_slots(map, ["ap"])
  end

  defp build_journal_entry(canonical_version, config) do
    vendor_name = JournalParty.vendor_name(canonical_version.payload, config)

    {:ok,
     %{
       entry_date: entry_date(canonical_version),
       memo: "Bill from #{vendor_name}",
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, account_map, config) do
    lines = []

    # Expense/Inventory debit lines from line items
    expense_lines = build_expense_lines(canonical_version, account_map, config)
    lines = lines ++ expense_lines

    # AP credit line
    ap_line = build_ap_line(canonical_version, account_map)
    lines = [ap_line | lines]

    # Post-resolution nil check: ensure every line has an account_id
    validate_resolved_accounts(lines)

    # Add line numbers
    lines_with_numbers =
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, idx} -> Map.put(line, :line_number, idx) end)

    {:ok, lines_with_numbers}
  end

  defp build_ap_line(canonical_version, account_map) do
    total = get_total_amount(canonical_version)

    %{
      account_id: get_in(account_map, ["ap", :id]),
      debit_amount: nil,
      credit_amount: total,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Accounts Payable"
    }
  end

  defp build_expense_lines(canonical_version, account_map, config) do
    lines = Map.get(canonical_version, :lines)

    tenant_id = config[:tenant_id] || Map.get(canonical_version, :tenant_id)

    case lines do
      _ when lines == nil or is_struct(lines, Ash.NotLoaded) ->
        # Fallback to payload lines or single expense line
        payload_lines = get_in(canonical_version.payload, ["lines"]) || []

        if Enum.empty?(payload_lines) do
          total = get_total_amount(canonical_version)
          slot_id = get_in(account_map, ["expense", :id])
          [build_expense_line(canonical_version, account_map, total, nil, "Expense", slot_id)]
        else
          item_cache = AccountResolver.cache_for_lines(config, tenant_id, payload_lines)

          process_payload_lines(
            payload_lines,
            canonical_version,
            account_map,
            item_cache,
            tenant_id
          )
        end

      lines when is_list(lines) ->
        valid_lines = Enum.filter(lines, &valid_expense_line?/1)
        item_cache = AccountResolver.cache_for_lines(config, tenant_id, valid_lines)

        Enum.map(valid_lines, fn line ->
          build_line_from_struct(line, canonical_version, account_map, item_cache, tenant_id)
        end)
    end
  end

  defp valid_expense_line?(line) do
    Map.get(line, :line_type) in [
      "expense",
      "inventory",
      "item",
      "line_item",
      "product",
      "service",
      "shipping",
      nil
    ]
  end

  defp build_line_from_struct(line, canonical_version, account_map, item_cache, _tenant_id) do
    amount = get_line_amount(line)
    description = Map.get(line, :description, "Expense")
    account_key = account_key_for_line_type(Map.get(line, :line_type))
    account_role = if account_key == "inventory", do: :asset, else: :expense

    slot_id = get_in(account_map, [account_key, :id]) || get_in(account_map, ["expense", :id])

    resolved_account_id =
      AccountResolver.resolve(line, account_role, slot_id, item_cache: item_cache)

    build_expense_line(
      canonical_version,
      account_map,
      amount,
      Map.get(line, :id),
      description,
      resolved_account_id,
      line
    )
  end

  defp account_key_for_line_type("inventory"), do: "inventory"
  defp account_key_for_line_type("shipping"), do: "shipping_cost"
  defp account_key_for_line_type(_), do: "expense"

  defp process_payload_lines(lines, canonical_version, account_map, item_cache, _tenant_id) do
    lines
    |> Enum.filter(fn line ->
      Map.get(line, "line_type") in [
        "expense",
        "inventory",
        "item",
        "line_item",
        "product",
        "service",
        "shipping",
        nil
      ]
    end)
    |> Enum.map(fn line ->
      amount = get_line_amount(line)
      description = Map.get(line, "description", "Expense")
      line_type = Map.get(line, "line_type")

      account_key =
        case line_type do
          "inventory" -> "inventory"
          "shipping" -> "shipping_cost"
          _ -> "expense"
        end

      account_role = if account_key == "inventory", do: :asset, else: :expense

      slot_id =
        get_in(account_map, [account_key, :id]) ||
          get_in(account_map, ["expense", :id])

      resolved_account_id =
        AccountResolver.resolve(line, account_role, slot_id, item_cache: item_cache)

      build_expense_line(
        canonical_version,
        account_map,
        amount,
        nil,
        description,
        resolved_account_id,
        line
      )
    end)
  end

  defp build_expense_line(
         canonical_version,
         _account_map,
         amount,
         source_line_id,
         memo,
         resolved_account_id
       ) do
    %{
      account_id: resolved_account_id,
      debit_amount: amount,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: source_line_id,
      dimensions: build_line_dimensions(canonical_version, %{}),
      memo: memo
    }
  end

  defp build_expense_line(
         canonical_version,
         _account_map,
         amount,
         source_line_id,
         memo,
         resolved_account_id,
         line
       ) do
    %{
      account_id: resolved_account_id,
      debit_amount: amount,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: source_line_id,
      dimensions: build_line_dimensions(canonical_version, line),
      memo: memo
    }
  end

  defp build_dimensions(canonical_version) do
    vendor_id = get_in(canonical_version.payload, ["vendor_id"])
    additional = if vendor_id, do: %{"vendor_id" => vendor_id}, else: %{}

    DimensionExtractor.build_header_line_dimensions(canonical_version, additional)
  end

  defp build_line_dimensions(canonical_version, line) do
    vendor_id = get_in(canonical_version.payload, ["vendor_id"])
    additional = if vendor_id, do: %{"vendor_id" => vendor_id}, else: %{}

    DimensionExtractor.build_line_dimensions(canonical_version, line, additional)
  end
end

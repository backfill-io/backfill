# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.BillPaymentPack do
  @moduledoc """
  Policy Pack to transform bill payment canonical documents into journal entries.

  Creates balanced journal entries for payments made to vendors:
  - Accounts Payable debit (reduces liability)
  - Cash/Bank credit (reduces asset)

  Bill payments settle outstanding vendor bills.
  """

  @behaviour Backfill.Policies.Registry

  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.JournalParty
  alias Backfill.Policies.SettlementPolicyLines

  import Backfill.Policies.PackHelpers

  @impl true
  def execute(%{payload: %{"status" => status}}, _config)
      when status not in [nil, "completed", :completed],
      do: {:ok, :no_lines}

  def execute(canonical_version, config) do
    with :ok <- validate_canonical(canonical_version),
         {:ok, account_map} <- resolve_account_codes(config),
         {:ok, entry_attrs} <- build_journal_entry(canonical_version, config),
         {:ok, lines, mode} <- build_journal_lines(canonical_version, account_map, config),
         :ok <- validate_policy_balance(lines, mode) do
      {:ok, %{entry: entry_attrs, lines: declare_valuation_basis(lines)}}
    end
  end

  # Validate that required slots have accounts assigned.
  # Uses account_map which has both id and code for each slot.
  defp resolve_account_codes(config) do
    map = validate_account_map(config)
    validate_required_slots(map, ["ap", "cash"])
  end

  defp build_journal_entry(canonical_version, config) do
    entry_date = entry_date(canonical_version)

    vendor_name = JournalParty.vendor_name(canonical_version.payload, config)

    payment_method =
      get_in(canonical_version.payload, ["payment_method"]) ||
        "Payment"

    {:ok,
     %{
       entry_date: entry_date,
       memo: "#{payment_method} to #{vendor_name}",
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, account_map, config) do
    payment_account_id =
      case get_in(canonical_version.payload || %{}, ["payment_account_id"]) do
        id when is_binary(id) and id != "" -> id
        _missing -> get_in(account_map, ["cash", :id])
      end

    account_map = put_in(account_map, ["cash", :id], payment_account_id)

    case SettlementPolicyLines.build(
           :ap,
           canonical_version,
           account_map,
           config,
           build_dimensions(canonical_version)
         ) do
      :legacy -> build_legacy_journal_lines(canonical_version, account_map)
      {:ok, lines} -> {:ok, lines, :settlement}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_legacy_journal_lines(canonical_version, account_map) do
    total = get_total_amount_with_fallback(canonical_version)

    # AP debit line (reduces liability)
    ap_line = %{
      account_id: get_in(account_map, ["ap", :id]),
      debit_amount: total,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Accounts Payable",
      line_number: 1
    }

    # Cash/Bank credit line
    cash_line = %{
      account_id: get_in(account_map, ["cash", :id]),
      debit_amount: nil,
      credit_amount: total,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Cash Payment",
      line_number: 2
    }

    {:ok, [ap_line, cash_line], :legacy}
  end

  defp validate_policy_balance(lines, :legacy), do: validate_balance(lines)
  defp validate_policy_balance(_lines, :settlement), do: :ok

  defp build_dimensions(canonical_version) do
    context = %{}

    # Include vendor reference if available
    vendor_id = get_in(canonical_version.payload, ["vendor_id"])
    context = if vendor_id, do: Map.put(context, "vendor_id", vendor_id), else: context

    # Include bill reference if available
    bill_id = get_in(canonical_version.payload, ["bill_id"])
    context = if bill_id, do: Map.put(context, "bill_id", bill_id), else: context

    DimensionExtractor.build_header_line_dimensions(canonical_version, context)
  end
end

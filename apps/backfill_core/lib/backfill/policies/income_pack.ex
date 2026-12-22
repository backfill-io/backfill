# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.IncomePack do
  @moduledoc """
  Policy Pack to transform income canonical documents into journal entries.

  Creates balanced journal entries for income:
  - Bank/Cash account debit for the deposit
  - Income account credit for the revenue

  Income records are single-line documents representing business revenue.

  ## Account Resolution Order

  The income account is resolved in the following order:

  1. **Payload Fields** - Uses `income_account_id` in the canonical payload.

  2. **Default Slot** - Uses the "revenue" slot from the account code map.

  The deposit account (where the money goes) is resolved:

  1. **Payload Fields** - Uses `deposit_account_id` in the canonical payload.

  2. **Default Slot** - Uses the "cash" slot from the account code map.
  """

  @behaviour Backfill.Policies.Registry

  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.JournalParty

  import Backfill.Policies.PackHelpers, except: [get_total_amount: 1]

  @impl true
  def execute(canonical_version, config) do
    with :ok <- validate_canonical(canonical_version),
         {:ok, account_codes} <- resolve_account_codes(config),
         {:ok, resolved_codes} <- resolve_accounts(canonical_version, account_codes),
         {:ok, entry_attrs} <- build_journal_entry(canonical_version, config),
         {:ok, lines} <- build_journal_lines(canonical_version, resolved_codes),
         :ok <- validate_balance(lines) do
      {:ok, %{entry: entry_attrs, lines: declare_valuation_basis(lines)}}
    end
  end

  defp resolve_account_codes(config) do
    map = validate_account_map(config)
    validate_required_slots(map, ["revenue", "cash"])
  end

  # Resolve both income and deposit accounts
  defp resolve_accounts(canonical_version, account_map) do
    payload = canonical_version.payload || %{}

    # Resolve income account
    income_account_id =
      case get_in(payload, ["revenue_account_id"]) do
        id when is_binary(id) and id != "" -> id
        _ -> get_in(account_map, ["revenue", :id])
      end

    # Resolve deposit account
    deposit_account_id =
      case get_in(payload, ["deposit_account_id"]) do
        id when is_binary(id) and id != "" -> id
        _ -> get_in(account_map, ["cash", :id])
      end

    {:ok,
     %{
       income_account_id: income_account_id,
       deposit_account_id: deposit_account_id,
       account_map: account_map
     }}
  end

  defp build_journal_entry(canonical_version, config) do
    entry_date = entry_date(canonical_version)

    customer_name = JournalParty.customer_name(canonical_version.payload, config)

    category = get_in(canonical_version.payload, ["category"]) || "Income"
    description = get_in(canonical_version.payload, ["description"])

    memo =
      case description do
        nil -> "#{category} - #{customer_name}"
        desc -> "#{category} - #{desc} (#{customer_name})"
      end

    {:ok,
     %{
       entry_date: entry_date,
       memo: memo,
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, resolved) do
    amount = get_total_amount(canonical_version)

    # Deposit line (debit) - money coming into the bank account
    deposit_line = %{
      account_id: resolved.deposit_account_id,
      debit_amount: amount,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Cash/Bank",
      line_number: 1
    }

    # Income line (credit) - revenue recognition
    income_line = %{
      account_id: resolved.income_account_id,
      debit_amount: nil,
      credit_amount: amount,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Income",
      line_number: 2
    }

    {:ok, [deposit_line, income_line]}
  end

  defp build_dimensions(canonical_version) do
    base = DimensionExtractor.build_header_line_dimensions(canonical_version, %{})

    additional =
      canonical_version.payload
      |> Map.take([
        "sales_receipt_id",
        "customer_id",
        "category"
      ])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    Map.merge(base, additional)
  end

  defp get_total_amount(cv), do: get_amount_only(cv)
end

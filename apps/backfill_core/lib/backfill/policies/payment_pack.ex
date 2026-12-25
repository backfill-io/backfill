# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.PaymentPack do
  @moduledoc """
  Policy Pack to transform payment canonical documents into journal entries.

  Creates balanced journal entries for payments received against invoices:
  - Cash/Bank debit for payment amount
  - AR credit for payment amount

  Handles partial payments by applying against specific invoices.
  """

  @behaviour Backfill.Policies.Registry

  alias Backfill.LedgerCI.ExecutionManifests
  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.Execution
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
         {:ok, resolved} <- resolve_accounts(canonical_version, account_map),
         {:ok, entry_attrs} <- build_journal_entry(canonical_version, config),
         {:ok, lines, mode} <- build_journal_lines(canonical_version, resolved, config),
         :ok <- validate_policy_balance(lines, mode) do
      {:ok, %{entry: entry_attrs, lines: declare_valuation_basis(lines)}}
    end
  end

  # Validate that required slots have accounts assigned (uses account_map with IDs).
  defp resolve_account_codes(config) do
    map = validate_account_map(config)
    validate_required_slots(map, ["cash", "ar"])
  end

  # Resolve deposit account - check payload first, then fall back to cash slot
  defp resolve_accounts(canonical_version, account_map) do
    payload = canonical_version.payload || %{}

    # Check for deposit_account_id or deposit_to_account_id
    deposit_account_id =
      case get_in(payload, ["deposit_account_id"]) || get_in(payload, ["deposit_to_account_id"]) do
        id when is_binary(id) and id != "" -> id
        _ -> get_in(account_map, ["cash", :id])
      end

    {:ok,
     %{
       deposit_account_id: deposit_account_id,
       ar_account_id: get_in(account_map, ["ar", :id]),
       account_map: account_map
     }}
  end

  # Canonical payments keep the customer ID at the top level. A reviewed
  # customer label can travel with that version in metadata for replay.
  defp customer_label(%{"metadata" => %{"customer_name" => name}})
       when is_binary(name) and name != "", do: name

  defp customer_label(_), do: "Unknown Customer"

  defp build_journal_entry(canonical_version, config) do
    customer_name =
      JournalParty.customer_name(
        canonical_version.payload,
        config,
        customer_label(canonical_version.payload)
      )

    payment_method =
      get_in(canonical_version.payload, ["payment_method"]) ||
        "Payment"

    {:ok,
     %{
       entry_date: entry_date(canonical_version),
       memo: "#{payment_method} from #{customer_name}",
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, resolved, config) do
    account_map =
      put_in(resolved.account_map, ["cash", :id], resolved.deposit_account_id)

    case SettlementPolicyLines.build(
           :ar,
           canonical_version,
           account_map,
           config,
           build_dimensions(canonical_version)
         ) do
      :legacy -> build_legacy_journal_lines(canonical_version, resolved)
      {:ok, lines} -> {:ok, lines, :settlement}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_legacy_journal_lines(canonical_version, resolved) do
    total = get_total_amount_with_fallback(canonical_version)

    # Cash/Bank debit line - use resolved deposit account
    cash_line = %{
      account_id: resolved.deposit_account_id,
      debit_amount: total,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Cash Receipt",
      line_number: 1
    }

    # AR credit line
    ar_line = %{
      account_id: resolved.ar_account_id,
      debit_amount: nil,
      credit_amount: total,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Accounts Receivable",
      line_number: 2
    }

    {:ok, [cash_line, ar_line], :legacy}
  end

  defp validate_policy_balance(lines, :legacy), do: validate_balance(lines)
  defp validate_policy_balance(_lines, :settlement), do: :ok

  @doc "Check the common payment dimensions before accepting a receipt, even for draft journals."
  def validate_dimensions(tenant_id, payload) do
    config = %{dimension_definitions: ExecutionManifests.dimension_definitions(tenant_id)}
    line = %{dimensions: build_dimensions(%{payload: payload})}

    case Execution.validate_draft_dimensions([line], "finance.payment", config) do
      :ok -> :ok
      {:error, %{type: :dimension_validation}} -> {:error, :invalid_dimensions}
    end
  end

  defp build_dimensions(canonical_version) do
    # Include invoice reference if available for tracking
    invoice_id = get_in(canonical_version.payload, ["invoice_id"])
    additional = if invoice_id, do: %{"invoice_id" => invoice_id}, else: %{}

    DimensionExtractor.build_header_line_dimensions(canonical_version, additional)
  end
end

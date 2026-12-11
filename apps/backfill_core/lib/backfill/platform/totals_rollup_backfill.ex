# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.TotalsRollupBackfill do
  @moduledoc """
  Backfills persisted document rollup fields from reconciled totals sources.

  This is intentionally narrower than canonical-version payload migration.
  Rewriting latest canonical versions would move the `latest` pointer and can
  trigger policy dispatch/journal reprocessing. This module only fills
  first-class document row rollups and leaves canonical payload history alone.
  """

  alias Backfill.Platform.TotalsReconciliation

  alias Backfill.Resources.Finance.{
    CreditMemo,
    Expense,
    Invoice,
    PurchaseOrder,
    Quote,
    RefundReceipt,
    SalesOrder,
    SalesReceipt,
    VendorBill,
    VendorCredit
  }

  alias Decimal, as: D

  @doctype_resources %{
    invoice: Invoice,
    sales_receipt: SalesReceipt,
    vendor_bill: VendorBill,
    credit_memo: CreditMemo,
    vendor_credit: VendorCredit,
    quote: Quote,
    purchase_order: PurchaseOrder,
    sales_order: SalesOrder,
    refund_receipt: RefundReceipt,
    expense: Expense
  }

  @safe_classifications [:match, :within_tolerance]
  @default_document_types Map.keys(@doctype_resources)
  @legacy_keys [:subtotal, :tax, :discounts, :total]

  @doc "Document types supported by the rollup backfill."
  def supported_types, do: @default_document_types

  @type row_status :: :candidate | :applied | :noop | :blocked | :failed | :deferred

  @spec run(String.t(), keyword()) :: map()
  def run(tenant_id, opts \\ []) when is_binary(tenant_id) do
    scan = TotalsReconciliation.scan(tenant_id, opts)
    apply? = Keyword.get(opts, :apply, false)
    limit = Keyword.get(opts, :limit)
    rows = process_rows(scan, apply?, limit)

    result = %{
      tenant_id: tenant_id,
      classified_at: scan.classified_at,
      tolerance: D.to_string(scan.tolerance),
      requested_document_types: scan.document_types,
      apply?: apply?,
      counts: counts(rows),
      rows: rows
    }

    if apply?, do: emit_batch_audit_event(result)

    result
  end

  # Consume each page before fetching the next one. With a limit the report
  # lists candidates (including deferred ones) ahead of non-candidates.
  defp process_rows(scan, apply?, limit) do
    unless is_nil(limit) or (is_integer(limit) and limit >= 0) do
      raise ArgumentError, "limit must be a non-negative integer"
    end

    {_, candidates, others} =
      Enum.reduce(scan.rows, {limit, [], []}, fn entry, acc ->
        process_row(analyze_row(entry), acc, scan, apply?)
      end)

    Enum.reverse(candidates, Enum.reverse(others))
  end

  defp process_row(%{status: :candidate} = row, {0, candidates, others}, _scan, _apply?) do
    deferred = annotate(row, :deferred, reason: :limit_reached)
    {0, [deferred | candidates], others}
  end

  defp process_row(%{status: :candidate} = row, {remaining, candidates, others}, scan, apply?) do
    processed = if apply?, do: apply_candidate(row, scan.tenant_id), else: row

    if is_nil(remaining) do
      {nil, candidates, [processed | others]}
    else
      {remaining - 1, [processed | candidates], others}
    end
  end

  defp process_row(row, {remaining, candidates, others}, _scan, _apply?) do
    {remaining, candidates, [row | others]}
  end

  defp analyze_row(row) do
    cond do
      not needs_rollup_backfill?(row.document_type, row.persisted_rollups) ->
        annotate(row, :noop,
          reason: :rollups_already_populated,
          replacement_source: nil,
          backfill_totals: nil
        )

      row.classification not in @safe_classifications ->
        annotate(row, :blocked,
          reason: {:unsafe_classification, row.classification},
          replacement_source: nil,
          backfill_totals: nil
        )

      replacement = preferred_replacement(row) ->
        annotate(row, :candidate,
          reason: :ready,
          replacement_source: replacement.source,
          backfill_totals: replacement.totals
        )

      true ->
        annotate(row, :blocked,
          reason: :no_full_rollup_source,
          replacement_source: nil,
          backfill_totals: nil
        )
    end
  end

  defp annotate(row, status, attrs) do
    Map.merge(row, Map.merge(%{status: status}, Map.new(attrs)))
  end

  defp preferred_replacement(row) do
    cond do
      full_legacy_totals?(row.calculation_totals) ->
        %{source: :calculation, totals: legacy_rollups(row.calculation_totals)}

      full_legacy_totals?(row.compatibility_totals) ->
        %{source: :compatibility, totals: legacy_rollups(row.compatibility_totals)}

      row.document_type == :expense and full_legacy_totals?(row.resource_totals) ->
        %{source: :resource, totals: legacy_rollups(row.resource_totals)}

      true ->
        nil
    end
  end

  defp apply_candidate(%{status: :candidate, document_type: document_type} = row, tenant_id) do
    case Map.fetch(@doctype_resources, document_type) do
      {:ok, resource} -> apply_candidate_for_resource(row, tenant_id, resource)
      :error -> row
    end
  end

  defp apply_candidate_for_resource(row, tenant_id, resource) do
    case Ash.get(resource, row.document_id, tenant: tenant_id, authorize?: false) do
      {:ok, nil} ->
        annotate(row, :failed, reason: :document_not_found)

      {:ok, document} ->
        attrs = backfill_attrs(row.document_type, row.backfill_totals)

        if row_rollups_match?(row.document_type, document, row.backfill_totals) do
          annotate(row, :noop, reason: :rollups_already_populated)
        else
          document
          |> Ash.Changeset.for_update(:backfill_rollups, attrs)
          |> Ash.Changeset.set_context(%{skip_hooks: true})
          |> Ash.update(tenant: tenant_id, authorize?: false)
          |> case do
            {:ok, updated} ->
              row
              |> annotate(:applied, reason: :backfilled)
              |> Map.put(:updated_rollups, updated_rollups(row.document_type, updated))

            {:error, reason} ->
              annotate(row, :failed, reason: {:update_failed, inspect(reason)})
          end
        end

      {:error, reason} ->
        annotate(row, :failed, reason: {:document_lookup_failed, inspect(reason)})
    end
  end

  defp counts(rows) do
    processed =
      rows
      |> Enum.frequencies_by(&Atom.to_string(&1.status))

    by_document_type =
      rows
      |> Enum.frequencies_by(&Atom.to_string(&1.document_type))

    %{
      "scanned" => length(rows),
      "legacy_payload_rows" => Enum.count(rows, &(not is_nil(&1.compatibility_totals))),
      "by_document_type" => by_document_type,
      "candidates" => Map.get(processed, "candidate", 0),
      "applied" => Map.get(processed, "applied", 0),
      "noop" => Map.get(processed, "noop", 0),
      "blocked" => Map.get(processed, "blocked", 0),
      "failed" => Map.get(processed, "failed", 0),
      "deferred" => Map.get(processed, "deferred", 0)
    }
  end

  defp emit_batch_audit_event(result) do
    Backfill.Audit.log(result.tenant_id, %{
      actor_type: "system",
      actor_label: "Totals Rollup Backfill",
      action: "totals_rollup_backfill.run",
      resource_type: "totals_rollup_backfill",
      summary:
        "Totals rollup backfill applied: #{result.counts["applied"]} updated, " <>
          "#{result.counts["noop"]} noop, " <>
          "#{result.counts["blocked"]} blocked, " <>
          "#{result.counts["failed"]} failed, " <>
          "#{result.counts["deferred"]} deferred",
      metadata: %{
        classified_at: DateTime.to_iso8601(result.classified_at),
        tolerance: result.tolerance,
        requested_document_types: Enum.map(result.requested_document_types, &Atom.to_string/1),
        counts: result.counts
      }
    })
  end

  defp needs_rollup_backfill?(:expense, persisted_rollups) when is_map(persisted_rollups) do
    Enum.any?([:subtotal, :tax, :discounts, :total], fn key ->
      is_nil(Map.get(persisted_rollups, key))
    end)
  end

  defp needs_rollup_backfill?(_document_type, persisted_rollups) when is_map(persisted_rollups) do
    Enum.any?([:subtotal, :tax, :discounts], fn key ->
      is_nil(Map.get(persisted_rollups, key))
    end)
  end

  defp needs_rollup_backfill?(_document_type, _), do: true

  defp full_legacy_totals?(totals) when is_map(totals) do
    Enum.all?(@legacy_keys, fn key -> match?(%D{}, Map.get(totals, key)) end)
  end

  defp full_legacy_totals?(_), do: false

  defp legacy_rollups(totals) do
    Map.take(totals, @legacy_keys)
  end

  defp row_rollups_match?(:expense, row_like, rollups) do
    decimal_equal?(Map.get(row_like, :subtotal), rollups.subtotal) and
      decimal_equal?(Map.get(row_like, :tax_amount), rollups.tax) and
      decimal_equal?(Map.get(row_like, :discount_amount), rollups.discounts) and
      decimal_equal?(Map.get(row_like, :total_amount), rollups.total)
  end

  defp row_rollups_match?(_document_type, row_like, rollups) do
    decimal_equal?(Map.get(row_like, :subtotal), rollups.subtotal) and
      decimal_equal?(Map.get(row_like, :tax_amount), rollups.tax) and
      decimal_equal?(Map.get(row_like, :discount_amount), rollups.discounts)
  end

  defp backfill_attrs(:expense, rollups) do
    %{
      subtotal: rollups.subtotal,
      tax_amount: rollups.tax,
      discount_amount: rollups.discounts,
      total_amount: rollups.total
    }
  end

  defp backfill_attrs(_document_type, rollups) do
    %{
      subtotal: rollups.subtotal,
      tax_amount: rollups.tax,
      discount_amount: rollups.discounts
    }
  end

  defp updated_rollups(:expense, updated) do
    %{
      subtotal: updated.subtotal,
      tax: updated.tax_amount,
      discounts: updated.discount_amount,
      total: updated.total_amount
    }
  end

  defp updated_rollups(_document_type, updated) do
    %{
      subtotal: updated.subtotal,
      tax: updated.tax_amount,
      discounts: updated.discount_amount
    }
  end

  defp decimal_equal?(nil, nil), do: true
  defp decimal_equal?(%D{} = left, %D{} = right), do: D.equal?(left, right)
  defp decimal_equal?(_, _), do: false
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.TotalsRollupBackfill do
  @moduledoc """
  Backfills persisted document rollup fields from reconciled totals sources.

  This is intentionally narrower than canonical-version payload migration.
  Rewriting latest canonical versions would move the `latest` pointer and can
  trigger policy dispatch/journal reprocessing. This module only fills
  first-class document row rollups and leaves canonical payload history alone.

  Apply rechecks each candidate in a short tenant transaction. A busy row
  or a changed source is blocked until a new scan. A document whose rollups
  were filled by another writer is a noop. The limit counts candidates in
  scan order, including those skipped during the recheck.
  """

  import Ecto.Query

  alias Backfill.Audit
  alias Backfill.Platform.TotalsReconciliation
  alias Backfill.Repo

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
    opts = Keyword.put_new(opts, :document_types, @default_document_types)
    scan = TotalsReconciliation.scan(tenant_id, opts)
    apply? = Keyword.get(opts, :apply, false)
    limit = Keyword.get(opts, :limit)
    {rows, legacy_payload_rows} = process_rows(scan, apply?, limit)

    result = %{
      tenant_id: tenant_id,
      classified_at: scan.classified_at,
      tolerance: D.to_string(scan.tolerance),
      requested_document_types: scan.document_types,
      apply?: apply?,
      counts: counts(rows, legacy_payload_rows),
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

    initial = %{remaining: limit, candidates: [], others: [], legacy: 0}

    # Only writes re-read a document, under its own row and version locks.
    # credo:disable-for-lines:2 Backfill.Credo.Warning.AshQueryInEnum
    result =
      Enum.reduce(scan.entries, initial, fn {row, snapshot}, acc ->
        # Count legacy payloads as scanned, even if the latest version changes.
        acc = if row.compatibility_totals, do: %{acc | legacy: acc.legacy + 1}, else: acc
        process_row(analyze_row(row), snapshot, acc, scan, apply?)
      end)

    {Enum.reverse(result.candidates, Enum.reverse(result.others)), result.legacy}
  end

  defp process_row(%{status: :candidate} = row, _snapshot, %{remaining: 0} = acc, _scan, _apply?) do
    deferred = annotate(row, :deferred, reason: :limit_reached)
    %{acc | candidates: [deferred | acc.candidates]}
  end

  defp process_row(%{status: :candidate} = row, snapshot, acc, scan, apply?) do
    processed = if apply?, do: apply_candidate(row, snapshot, scan), else: row

    if is_nil(acc.remaining) do
      %{acc | others: [processed | acc.others]}
    else
      %{acc | remaining: acc.remaining - 1, candidates: [processed | acc.candidates]}
    end
  end

  defp process_row(row, _snapshot, acc, _scan, _apply?) do
    %{acc | others: [row | acc.others]}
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
        check_existing_rollups(row, replacement)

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

  # A partially populated row can have no comparable resource totals.
  # Reconcile its individual values before filling any of the gaps.
  defp check_existing_rollups(row, replacement) do
    conflict =
      Enum.find(@legacy_keys, fn key ->
        existing = row.persisted_rollups[key]
        not is_nil(existing) and not D.equal?(existing, replacement.totals[key])
      end)

    if conflict do
      annotate(row, :blocked,
        reason: {:conflicting_rollup, conflict},
        replacement_source: nil,
        backfill_totals: nil
      )
    else
      annotate(row, :candidate,
        reason: :ready,
        replacement_source: replacement.source,
        backfill_totals: replacement.totals
      )
    end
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

  defp apply_candidate(row, snapshot, scan) do
    Repo.with_tenant(scan.tenant_id, fn ->
      Repo.document_version_xact_lock(scan.tenant_id, row.document_id)
      apply_locked(row, snapshot, scan)
    end)
    |> case do
      {:ok, updated, notifications} ->
        Ash.Notifier.notify(notifications)

        row
        |> annotate(:applied, reason: :backfilled)
        |> Map.put(:updated_rollups, updated_rollups(row.document_type, updated))

      {:skipped, skipped} ->
        skipped

      {:error, reason} ->
        annotate(row, :failed, reason: {:update_failed, inspect(reason)})
    end
  end

  defp apply_locked(row, snapshot, scan) do
    resource = Map.fetch!(@doctype_resources, row.document_type)

    query =
      from(document in resource,
        where: document.tenant_id == ^scan.tenant_id and document.id == ^row.document_id
      )

    # Settlement writers may already hold the row while waiting for the
    # version lock. Never wait on the row with that lock held.
    case Repo.one(lock(query, "FOR UPDATE NOWAIT"), mode: :savepoint) do
      nil -> skip_changed(row, :document_not_found)
      document -> recheck_and_update(document, row, snapshot, scan)
    end
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :lock_not_available,
        do: skip_changed(row, :document_busy),
        else: reraise(error, __STACKTRACE__)
  end

  defp recheck_and_update(document, row, snapshot, scan) do
    {current, current_snapshot} = TotalsReconciliation.recheck(document, row.document_type, scan)
    current = analyze_row(current)

    cond do
      current.status == :noop ->
        {:skipped, current}

      current_snapshot.version != snapshot.version ->
        skip_changed(current, :canonical_version_changed)

      current_snapshot != snapshot or current != row ->
        skip_changed(current, :document_changed)

      true ->
        update_rollups(document, current, scan.tenant_id)
    end
  end

  defp skip_changed(row, reason) do
    {:skipped,
     annotate(row, :blocked, reason: reason, replacement_source: nil, backfill_totals: nil)}
  end

  defp update_rollups(document, row, tenant_id) do
    attrs =
      row.document_type
      |> backfill_attrs(row.backfill_totals)
      |> Map.filter(fn {field, _} -> is_nil(Map.fetch!(document, field)) end)

    document
    |> Ash.Changeset.for_update(:backfill_rollups, attrs, tenant: tenant_id, authorize?: false)
    |> Ash.Changeset.set_context(%{skip_hooks: true})
    |> Ash.update(return_notifications?: true)
  end

  defp counts(rows, legacy_payload_rows) do
    processed =
      rows
      |> Enum.frequencies_by(&Atom.to_string(&1.status))

    by_document_type =
      rows
      |> Enum.frequencies_by(&Atom.to_string(&1.document_type))

    %{
      "scanned" => length(rows),
      "legacy_payload_rows" => legacy_payload_rows,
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
    Audit.log(result.tenant_id, %{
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
end

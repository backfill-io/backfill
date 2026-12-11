# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.TotalsReconciliation do
  @moduledoc """
  Builds a reconciliation baseline for canonical document totals.

  The report compares three sources when available:

  - compatibility totals from the latest canonical payload
  - current resource rollups / derived document totals
  - persisted calculation metadata totals

  Covers every workflow-backed document doctype (invoice, sales_receipt,
  vendor_bill, credit_memo, vendor_credit, quote, sales_order,
  purchase_order, refund_receipt, expense) so totals migration work can
  measure drift uniformly across the read surface.
  """

  import Ecto.Query

  require Ash.Query

  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, DocumentLine}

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

  @supported_types Map.keys(@doctype_resources)

  @legacy_keys [:subtotal, :tax, :discounts, :total]
  @extra_calc_keys [:shipping, :fee, :duty, :withholding, :rounding]
  @default_tolerance D.new("0.01")
  @default_batch_size 500
  @document_fields ~w(id updated_at source_id currency subtotal tax_amount discount_amount total_amount)a

  @type classification ::
          :match | :within_tolerance | :mismatch | :needs_review | :identity_broken

  @doc "Document types supported by reconciliation and rollup backfills."
  def supported_types, do: @supported_types

  @doc "Collects the complete reconciliation report, including all rows and classification counts."
  @spec report(String.t(), keyword()) :: map()
  def report(tenant_id, opts \\ []) when is_binary(tenant_id) do
    scan = scan(tenant_id, opts)
    rows = Enum.map(scan.entries, fn {row, _snapshot} -> row end)

    %{
      classified_at: scan.classified_at,
      tolerance: D.to_string(scan.tolerance),
      rows: rows,
      counts: count_rows(rows)
    }
  end

  @doc """
  Prepares a lazy scan in document type and ID order. Each page is classified
  before the next is fetched. Entries pair a report row with the source
  snapshot needed to detect concurrent edits. Only the row belongs in reports.
  """
  @spec scan(String.t(), keyword()) :: map()
  def scan(tenant_id, opts) do
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)

    unless is_integer(batch_size) and batch_size > 0 do
      raise ArgumentError, "batch_size must be a positive integer"
    end

    scan = %{
      tenant_id: tenant_id,
      classified_at: Keyword.get(opts, :classified_at, DateTime.utc_now()),
      tolerance: Keyword.get(opts, :tolerance, @default_tolerance),
      document_types: Keyword.get(opts, :document_types, @supported_types),
      batch_size: batch_size
    }

    # Each supported document type owns a different table and a lazy page stream.
    # credo:disable-for-next-line Backfill.Credo.Warning.AshQueryInEnum
    Map.put(scan, :entries, Stream.flat_map(scan.document_types, &stream_rows(&1, scan)))
  end

  @doc """
  Reclassifies one locked document, locking its current version and any
  receipt lines through the caller's transaction. The caller must already
  hold the document version advisory lock, including for unversioned rows.
  """
  def recheck(document, document_type, scan) do
    [entry] = classify_batch([document], document_type, scan, :recheck)
    entry
  end

  @doc "Normalizes and compares the available totals for one document."
  @spec classify_entry(map(), keyword()) :: map()
  def classify_entry(entry, opts \\ []) when is_map(entry) do
    tolerance = Keyword.get(opts, :tolerance, @default_tolerance)
    compatibility = normalize_compatibility_totals(entry[:compatibility_totals])
    resource = normalize_compatibility_totals(entry[:resource_totals])
    calculation = normalize_calculation_totals(entry[:calculation_totals])
    doc_currency = entry[:currency]

    comparisons =
      [
        compare_totals(:compatibility, compatibility, :resource, resource, tolerance),
        compare_totals(:compatibility, compatibility, :calculation, calculation, tolerance),
        compare_totals(:resource, resource, :calculation, calculation, tolerance)
      ]
      |> Enum.reject(&is_nil/1)

    identity_broken? =
      identity_broken?(compatibility || resource, calculation, tolerance)

    classification =
      cond do
        currency_mismatch?(doc_currency, calculation) ->
          :needs_review

        identity_broken? ->
          :identity_broken

        comparisons == [] ->
          single_source_classification(
            entry[:document_type],
            compatibility,
            resource,
            calculation
          )

        Enum.any?(comparisons, &(&1.status == :mismatch)) ->
          :mismatch

        Enum.any?(comparisons, &(&1.status == :within_tolerance)) ->
          :within_tolerance

        true ->
          :match
      end

    Map.merge(entry, %{
      compatibility_totals: compatibility,
      resource_totals: resource,
      calculation_totals: calculation,
      classification: classification,
      comparisons: comparisons,
      identity_broken: identity_broken?
    })
  end

  defp stream_rows(document_type, scan) when is_map_key(@doctype_resources, document_type) do
    @doctype_resources
    |> Map.fetch!(document_type)
    |> stream_batches(scan.tenant_id, scan.batch_size)
    # The cursor yields whole pages. One version lookup serves every document in the page.
    # credo:disable-for-next-line Backfill.Credo.Warning.AshQueryInEnum
    |> Stream.flat_map(fn batch ->
      Repo.with_tenant(scan.tenant_id, fn ->
        classify_batch(batch, document_type, scan, :scan)
      end)
    end)
  end

  defp stream_rows(_document_type, _scan), do: []

  defp classify_batch(batch, document_type, scan, mode) do
    versions = latest_versions_by_document(scan.tenant_id, Enum.map(batch, & &1.id), mode)
    lines = receipt_lines(batch, versions, scan.tenant_id, mode)

    Enum.map(batch, fn document ->
      version = Map.get(versions, document.id)
      receipt_lines = Map.get(lines, {document.id, version && version.id}, [])
      row = classify_document(document_type, document, version, receipt_lines, scan)

      # The normalized report alone cannot distinguish two versions with
      # equal totals, or a change to amount masked by an expense's total_amount.
      snapshot = %{
        updated_at: document.updated_at,
        amount: Map.get(document, :amount),
        version: version
      }

      {row, snapshot}
    end)
  end

  defp classify_document(document_type, document, version, lines, scan) do
    payload = version && version.payload

    %{
      document_type: document_type,
      document_id: document.id,
      source_id: document.source_id,
      currency: document.currency,
      classified_at: scan.classified_at,
      compatibility_totals: payload && payload["totals"],
      persisted_rollups: %{
        subtotal: document.subtotal,
        tax: document.tax_amount,
        discounts: document.discount_amount,
        total: document.total_amount
      },
      resource_totals: trusted_resource_totals(document, lines),
      calculation_totals: get_in(payload || %{}, ["metadata", "calculation", "totals"])
    }
    |> classify_entry(tolerance: scan.tolerance)
  end

  # Only receipts missing persisted rollups use lines. Read the same version
  # that supplied each payload, even if a new version appears during the scan.
  defp receipt_lines([%SalesReceipt{} | _] = batch, versions, tenant_id, mode) do
    version_ids =
      for receipt <- batch,
          not sales_receipt_rollups_persisted?(receipt),
          version = versions[receipt.id],
          do: version.id

    if version_ids == [] do
      %{}
    else
      from(line in DocumentLine,
        where: line.tenant_id == ^tenant_id and line.version_id in ^version_ids,
        select: map(line, [:document_id, :version_id, :line_type, :amount])
      )
      |> read_sources(mode)
      |> Enum.group_by(&{&1.document_id, &1.version_id})
    end
  end

  defp receipt_lines(_batch, _versions, _tenant_id, _mode), do: %{}

  defp latest_versions_by_document(tenant_id, document_ids, mode) do
    from(version in CanonicalVersion,
      where:
        version.tenant_id == ^tenant_id and version.document_id in ^document_ids and
          version.latest,
      select: map(version, [:id, :document_id, :payload_hash, :updated_at, :payload])
    )
    |> read_sources(mode)
    |> Map.new(&{&1.document_id, &1})
  end

  defp read_sources(query, :scan), do: Repo.all(query)

  # Lock the version first so a new line's foreign key check waits for us.
  # A line replacement may hold a line and need the version. NOWAIT avoids
  # a deadlock and the savepoint keeps the caller's transaction usable.
  defp read_sources(query, :recheck) do
    query |> lock("FOR UPDATE NOWAIT") |> Repo.all(mode: :savepoint)
  end

  defp trusted_resource_totals(%SalesReceipt{} = receipt, [_ | _] = lines) do
    derive_sales_receipt_totals_from_lines(receipt, lines)
  end

  # Expense keeps amount as its legacy gross amount for pre-backfill rows.
  defp trusted_resource_totals(%Expense{} = document, _lines) do
    total = decimal_or_nil(document.total_amount || document.amount)
    tax = decimal_or_zero(Map.get(document, :tax_amount))
    discounts = decimal_or_zero(Map.get(document, :discount_amount))

    subtotal =
      case Map.get(document, :subtotal) do
        %D{} = persisted_subtotal ->
          persisted_subtotal

        nil when is_nil(total) ->
          nil

        nil ->
          total
          |> D.sub(tax)
          |> D.add(discounts)

        value ->
          decimal_or_nil(value)
      end

    case {subtotal, tax, discounts, total} do
      {%D{} = subtotal, %D{} = tax, %D{} = discounts, %D{} = total} ->
        %{
          "subtotal" => subtotal,
          "tax" => tax,
          "discounts" => discounts,
          "total" => total
        }

      _ ->
        nil
    end
  end

  defp trusted_resource_totals(document, _lines) do
    case {
      Map.get(document, :subtotal),
      Map.get(document, :tax_amount),
      Map.get(document, :discount_amount)
    } do
      {%D{} = subtotal, %D{} = tax, %D{} = discounts} ->
        %{
          "subtotal" => subtotal,
          "tax" => tax,
          "discounts" => discounts,
          "total" => document.total_amount
        }

      _ ->
        nil
    end
  end

  defp stream_batches(resource, tenant_id, batch_size) do
    fields =
      if resource in [Expense, SalesReceipt],
        do: [:amount | @document_fields],
        else: @document_fields

    Stream.unfold(:start, fn
      :done ->
        nil

      cursor ->
        query =
          resource
          |> Ash.Query.select(fields)
          |> Ash.Query.sort(id: :asc)
          |> Ash.Query.limit(batch_size)
          |> maybe_after_cursor(cursor)

        case Ash.read!(query, tenant: tenant_id, authorize?: false) do
          [] ->
            nil

          rows when length(rows) < batch_size ->
            {rows, :done}

          rows ->
            {rows, List.last(rows).id}
        end
    end)
  end

  defp maybe_after_cursor(query, :start), do: query

  defp maybe_after_cursor(query, last_id) do
    Ash.Query.filter(query, id > ^last_id)
  end

  defp derive_sales_receipt_totals_from_lines(sales_receipt, lines) do
    {subtotal, tax, discounts} =
      Enum.reduce(lines, {D.new("0"), D.new("0"), D.new("0")}, fn line,
                                                                  {subtotal, tax, discounts} ->
        amount = decimal_or_zero(Map.get(line, :amount))

        case Map.get(line, :line_type) do
          :tax -> {subtotal, D.add(tax, amount), discounts}
          "tax" -> {subtotal, D.add(tax, amount), discounts}
          :discount -> {subtotal, tax, D.add(discounts, amount)}
          "discount" -> {subtotal, tax, D.add(discounts, amount)}
          _ -> {D.add(subtotal, amount), tax, discounts}
        end
      end)

    total =
      Map.get(sales_receipt, :total_amount) ||
        subtotal |> D.sub(discounts) |> D.add(tax)

    %{
      "subtotal" => subtotal,
      "tax" => tax,
      "discounts" => discounts,
      "total" => total
    }
  end

  defp normalize_compatibility_totals(nil), do: nil

  defp normalize_compatibility_totals(totals) when is_map(totals) do
    normalized =
      Enum.reduce(@legacy_keys, %{}, fn key, acc ->
        value = map_get(totals, Atom.to_string(key)) || map_get(totals, key)

        if is_nil(value) do
          acc
        else
          Map.put(acc, key, decimal_or_nil(value))
        end
      end)

    if map_size(normalized) == 0, do: nil, else: normalized
  end

  defp normalize_compatibility_totals(_), do: nil

  defp normalize_calculation_totals(nil), do: nil

  defp normalize_calculation_totals(totals) when is_map(totals) do
    normalized =
      %{
        subtotal: decimal_or_nil(fetch_value(totals, :subtotal)),
        tax: decimal_or_nil(fetch_value(totals, :tax)),
        discounts: decimal_or_nil(fetch_value(totals, :discount)),
        total: decimal_or_nil(fetch_value(totals, :total)),
        currency: fetch_value(totals, :currency)
      }
      |> Map.merge(%{
        shipping: decimal_or_zero(fetch_value(totals, :shipping)),
        fee: decimal_or_zero(fetch_value(totals, :fee)),
        duty: decimal_or_zero(fetch_value(totals, :duty)),
        withholding: decimal_or_zero(fetch_value(totals, :withholding)),
        rounding: decimal_or_zero(fetch_value(totals, :rounding))
      })

    if Enum.all?(@legacy_keys, &is_nil(normalized[&1])) and is_nil(normalized.currency) do
      nil
    else
      normalized
    end
  end

  defp normalize_calculation_totals(_), do: nil

  defp compare_totals(_left_name, nil, _right_name, _right, _tolerance), do: nil
  defp compare_totals(_left_name, _left, _right_name, nil, _tolerance), do: nil

  defp compare_totals(left_name, left, right_name, right, tolerance) do
    diffs =
      @legacy_keys
      |> Enum.flat_map(fn key ->
        case {left[key], right[key]} do
          {%D{} = left_value, %D{} = right_value} ->
            exact? = D.equal?(left_value, right_value)
            diff = abs_diff(left_value, right_value)

            [
              %{
                key: key,
                left: left_value,
                right: right_value,
                exact: exact?,
                within_tolerance: D.compare(diff, tolerance) != :gt,
                diff: diff
              }
            ]

          _ ->
            []
        end
      end)

    if diffs == [] do
      nil
    else
      status =
        cond do
          Enum.all?(diffs, & &1.exact) -> :match
          Enum.all?(diffs, & &1.within_tolerance) -> :within_tolerance
          true -> :mismatch
        end

      %{
        left: left_name,
        right: right_name,
        status: status,
        diffs: diffs
      }
    end
  end

  defp identity_broken?(nil, _calculation, _tolerance), do: false
  defp identity_broken?(_legacy_like, nil, _tolerance), do: false

  defp identity_broken?(legacy_like, calculation, tolerance) do
    with %D{} = subtotal <- legacy_like[:subtotal],
         %D{} = tax <- legacy_like[:tax],
         %D{} = discounts <- legacy_like[:discounts],
         %D{} = total <- legacy_like[:total] do
      identity_total = subtotal |> D.add(tax) |> D.sub(discounts)
      diff = abs_diff(identity_total, total)

      D.compare(diff, tolerance) == :gt and
        Enum.any?(@extra_calc_keys, &(D.compare(calculation[&1], D.new(0)) != :eq))
    else
      _ -> false
    end
  end

  defp currency_mismatch?(_doc_currency, nil), do: false
  defp currency_mismatch?(nil, _calculation), do: false

  defp currency_mismatch?(doc_currency, calculation) do
    case calculation[:currency] do
      nil -> false
      calc_currency -> calc_currency != doc_currency
    end
  end

  defp single_source_classification(document_type, compatibility, resource, calculation) do
    case available_sources(compatibility, resource, calculation) do
      [{:compatibility, totals}] ->
        if trusted_compatibility_totals?(document_type, totals), do: :match, else: :needs_review

      [{:resource, totals}] ->
        if full_legacy_totals?(totals), do: :match, else: :needs_review

      _ ->
        :needs_review
    end
  end

  defp available_sources(compatibility, resource, calculation) do
    [
      compatibility && {:compatibility, compatibility},
      resource && {:resource, resource},
      calculation && {:calculation, calculation}
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp full_legacy_totals?(totals) when is_map(totals) do
    Enum.all?(@legacy_keys, &match?(%D{}, Map.get(totals, &1)))
  end

  defp full_legacy_totals?(_), do: false

  defp trusted_compatibility_totals?(document_type, totals) do
    full_legacy_totals?(totals) and not suspicious_compatibility_totals?(document_type, totals)
  end

  # Some legacy-only invoice cohorts carried `subtotal = 0, tax = total`, which
  # passes the legacy identity check but renders obviously wrong once promoted to
  # first-class rollups. Keep those blocked for manual review instead of trusting
  # them as a migration source.
  defp suspicious_compatibility_totals?(:invoice, totals) do
    case {Map.get(totals, :subtotal), Map.get(totals, :tax), Map.get(totals, :total)} do
      {%D{} = subtotal, %D{} = tax, %D{} = total} ->
        D.equal?(subtotal, D.new(0)) and D.compare(tax, D.new(0)) == :gt and D.equal?(tax, total)

      _ ->
        false
    end
  end

  defp suspicious_compatibility_totals?(_document_type, _totals), do: false

  defp count_rows(rows) do
    base =
      %{
        match: 0,
        within_tolerance: 0,
        mismatch: 0,
        needs_review: 0,
        identity_broken: 0
      }

    rows
    |> Enum.reduce(base, fn row, acc ->
      Map.update!(acc, row.classification, &(&1 + 1))
    end)
    |> Map.put(:total, length(rows))
  end

  defp map_get(map, key) when is_map(map), do: Map.get(map, key)

  defp fetch_value(map, key) when is_atom(key) do
    map_get(map, key) || map_get(map, Atom.to_string(key))
  end

  defp sales_receipt_rollups_persisted?(sales_receipt) do
    Enum.all?(
      [
        Map.get(sales_receipt, :subtotal),
        Map.get(sales_receipt, :tax_amount),
        Map.get(sales_receipt, :discount_amount)
      ],
      &match?(%D{}, &1)
    )
  end

  defp decimal_or_nil(nil), do: nil
  defp decimal_or_nil(%D{} = value), do: value
  defp decimal_or_nil(value) when is_binary(value), do: D.new(value)
  defp decimal_or_nil(value) when is_integer(value), do: D.new(value)

  defp decimal_or_nil(value) when is_float(value) do
    value
    |> :erlang.float_to_binary([:compact, decimals: 6])
    |> D.new()
  end

  defp decimal_or_nil(_), do: nil

  defp decimal_or_zero(nil), do: D.new(0)
  defp decimal_or_zero(value), do: decimal_or_nil(value) || D.new(0)

  defp abs_diff(%D{} = left, %D{} = right) do
    left
    |> D.sub(right)
    |> D.abs()
  end
end

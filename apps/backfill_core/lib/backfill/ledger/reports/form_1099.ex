# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Form1099 do
  @moduledoc """
  Cash-basis Form 1099 report generator.

  Aggregates completed bill payments and approved expenses by vendor for a
  calendar year. Refunds reduce payments in their own reporting category.
  Vendor bills are excluded because 1099 reporting follows cash paid in the tax year.
  """

  import Ecto.Query

  alias Backfill.Ledger.Queries.VendorBillIdentity
  alias Backfill.Ledger.Reports.{CurrencyGuard, FunctionalAmounts}
  alias Backfill.Ledger.Reports.Form1099.Rules
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Account, Address, BillPayment, Expense, Vendor}
  alias Backfill.TenantContext

  @default_form_type "1099-NEC"
  @misc_form_type "1099-MISC"
  @reporting_currency "USD"
  @zero Decimal.new("0")

  @doc """
  Generate a Form 1099 report for `tenant_id` and `year`.
  Report rows and exceptions contain only masked tax IDs.

  ## Options
    * `:sort_by` - `:vendor_name`, `:total`, `:nec_total`, or `:misc_total`
    * `:sort_dir` - `:asc` or `:desc`
    * `:threshold` - Decimal/string/number threshold override
    * `:include_below_threshold` - include informational below-threshold rows
  """
  def generate(tenant_id, year, opts \\ [])
      when is_binary(tenant_id) and is_integer(year) and year > 0 do
    sort_by = Keyword.get(opts, :sort_by, :vendor_name)
    sort_dir = Keyword.get(opts, :sort_dir, :asc)
    thresholds = Rules.thresholds(year, opts[:threshold])
    include_below_threshold = Keyword.get(opts, :include_below_threshold, true)

    TenantContext.with(tenant_id, fn ->
      functional_currency = CurrencyGuard.functional_currency!(tenant_id)

      CurrencyGuard.ensure_only!(
        @reporting_currency,
        [functional_currency],
        "Form 1099 Report"
      )

      eligible = eligible_payments(tenant_id, year)
      vendor_ids = for {vendor, _} <- eligible, vendor, uniq: true, do: vendor.id
      addresses = fetch_addresses(tenant_id, vendor_ids)

      all_rows =
        eligible
        |> build_vendor_rows(addresses, thresholds)
        |> sort_rows(sort_by, sort_dir)

      rows =
        if include_below_threshold do
          all_rows
        else
          Enum.filter(all_rows, & &1.meets_threshold?)
        end

      build_report(
        tenant_id,
        year,
        rows,
        all_rows,
        thresholds,
        sort_by,
        sort_dir,
        include_below_threshold
      )
    end)
  end

  defp eligible_payments(tenant_id, year) do
    cash_rows = fetch_cash_rows(tenant_id, year)
    lookup = vendor_lookup(tenant_id, cash_rows)

    Enum.flat_map(cash_rows, fn row ->
      vendor = lookup.(row)
      if Rules.eligible?(row, vendor), do: [{vendor, row}], else: []
    end)
  end

  defp fetch_cash_rows(tenant_id, year) do
    first = Date.new!(year, 1, 1)
    last = Date.new!(year, 12, 31)

    bill_payments =
      from(p in cash_query(BillPayment, tenant_id),
        where: p.status == ^:completed and p.payment_date >= ^first and p.payment_date <= ^last,
        select_merge: %{
          source: "bill_payment",
          vendor_name: nil,
          document_number: p.payment_number,
          date: p.payment_date,
          native_amount: p.amount
        }
      )

    expenses =
      from([e, version: cv] in cash_query(Expense, tenant_id),
        where:
          e.approval_status == ^:approved and e.expense_date >= ^first and e.expense_date <= ^last,
        select_merge: %{
          source: "expense",
          transaction_type: fragment("?->>'transaction_type'", cv.payload),
          vendor_name: e.vendor_name,
          document_number: e.expense_number,
          date: e.expense_date,
          native_amount: coalesce(e.total_amount, e.amount)
        }
      )

    Repo.all(bill_payments) ++ Repo.all(expenses)
  end

  defp cash_query(resource, tenant_id) do
    # Narrow the year to candidates before loading payment metadata and TINs.
    # A legacy source reference still needs a unique match in the same
    # connection and source system, checked by VendorBillIdentity.lookup/1.
    marked =
      from(v in Vendor,
        where: v.tenant_id == ^tenant_id and fragment("jsonb_exists(?, 'is_1099')", v.metadata)
      )

    marked_ids = select(marked, [v], fragment("?::text", v.id))
    marked_sources = select(marked, [v], v.source_id)

    from(p in resource,
      left_join: cv in CanonicalVersion,
      as: :version,
      on: cv.document_id == p.id and cv.tenant_id == ^tenant_id and cv.latest == true,
      left_join: fa in subquery(FunctionalAmounts.by_version_query(tenant_id)),
      on: fa.version_id == cv.id,
      where: p.tenant_id == ^tenant_id,
      where:
        p.is_1099_eligible or fragment("jsonb_exists(?, 'backup_withholding')", p.metadata) or
          fragment("lower(?)", p.vendor_id) in subquery(marked_ids) or
          p.vendor_id in subquery(marked_sources),
      where:
        is_nil(p.payment_account_id) or
          p.payment_account_id not in subquery(card_accounts(tenant_id)),
      select: %{
        id: p.id,
        source_id: p.source_id,
        source_system: p.source_system,
        connection_id: p.connection_id,
        vendor_id: p.vendor_id,
        eligible: p.is_1099_eligible,
        form_type: p.form_1099_type,
        payment_method: p.payment_method,
        payment_method_type: p.payment_method_type,
        metadata: p.metadata,
        currency: p.currency,
        functional_amount: fa.functional_amount
      }
    )
  end

  defp card_accounts(tenant_id) do
    from(a in Account,
      where:
        a.tenant_id == ^tenant_id and (a.slot == "credit_card" or a.sub_type == "credit_card"),
      select: a.id
    )
  end

  defp vendor_lookup(tenant_id, rows) do
    references = rows |> Enum.map(& &1.vendor_id) |> Enum.reject(&blank?/1) |> Enum.uniq()
    ids = for ref <- references, {:ok, id} <- [VendorBillIdentity.cast_reference(ref)], do: id

    from(v in Vendor,
      where: v.tenant_id == ^tenant_id,
      where: v.id in ^ids or v.source_id in ^references,
      select:
        map(v, [
          :id,
          :source_id,
          :connection_id,
          :source_system,
          :name,
          :company_name,
          :email,
          :tax_ids,
          :tax_id_number,
          :tax_id_type,
          :metadata
        ])
    )
    |> Repo.all()
    |> VendorBillIdentity.lookup()
  end

  defp fetch_addresses(_tenant_id, []), do: %{}

  defp fetch_addresses(tenant_id, vendor_record_ids) do
    from(a in Address,
      where: a.tenant_id == ^tenant_id,
      where: a.addressable_type == "vendor",
      where: a.addressable_id in ^vendor_record_ids,
      order_by: [desc: a.is_default_billing, desc: a.is_default_shipping, asc: a.inserted_at],
      select: %{
        addressable_id: a.addressable_id,
        addressee: a.addressee,
        attention: a.attention,
        line1: a.line1,
        line2: a.line2,
        line3: a.line3,
        city: a.city,
        state: a.state,
        postal_code: a.postal_code,
        country: a.country,
        country_code: a.country_code
      }
    )
    |> Repo.all()
    |> Enum.group_by(& &1.addressable_id)
    |> Map.new(fn {vendor_record_id, rows} -> {vendor_record_id, hd(rows)} end)
  end

  defp build_vendor_rows(eligible, addresses, thresholds) do
    eligible
    |> Enum.group_by(&vendor_key/1)
    |> Enum.map(fn {_key, [{vendor, first} | _] = payments} ->
      vendor_id = if vendor, do: vendor.id, else: unmatched_reference(first)
      address = Map.get(addresses, vendor_id)
      rows = Enum.map(payments, fn {_, row} -> normalize_cash_row(row, vendor_id) end)
      category_totals = category_totals(rows, thresholds)
      form_totals = sum_form_totals(rows)
      nec_total = Map.get(form_totals, @default_form_type, @zero)
      misc_total = Map.get(form_totals, @misc_form_type, @zero)
      total = Enum.reduce(Map.values(form_totals), @zero, &Decimal.add(&1, &2))

      meets_threshold? = Enum.any?(category_totals, & &1.meets_threshold?)

      tin = resolve_tin(vendor)
      recipient_name = recipient_name(vendor)
      has_w9? = w9_on_file?(vendor)

      exceptions =
        if meets_threshold? do
          exception_reasons(tin, recipient_name, address, has_w9?)
        else
          []
        end

      %{
        vendor_id: vendor_id,
        vendor_record_id: if(vendor, do: vendor.id),
        vendor_name: display_vendor_name(vendor, rows),
        vendor_email: if(vendor, do: vendor.email),
        recipient_name: recipient_name,
        recipient_address: address,
        tin: if(tin.last4, do: "**-***" <> tin.last4),
        tin_type: tin.type,
        tax_id_source: tin.source,
        has_w9?: has_w9?,
        form_totals: form_totals,
        category_totals: category_totals,
        backup_withholding?: Enum.any?(category_totals, & &1.backup_withholding?),
        nec_total: nec_total,
        misc_total: misc_total,
        total: total,
        transaction_totals_by_currency:
          FunctionalAmounts.totals_by_currency(rows, :native_amount),
        meets_threshold?: meets_threshold?,
        below_threshold?: not meets_threshold?,
        exceptions: exceptions,
        payments: Enum.sort_by(rows, & &1.date, Date)
      }
    end)
  end

  defp vendor_key({nil, row}),
    do: {row.connection_id, row.source_system, unmatched_reference(row)}

  defp vendor_key({vendor, _}), do: vendor.id

  defp unmatched_reference(row), do: if(blank?(row.vendor_id), do: row.id, else: row.vendor_id)

  defp normalize_cash_row(row, vendor_id) do
    category = Rules.category(row)
    amount = FunctionalAmounts.resolve!(row, @reporting_currency, "Form 1099 Report")

    %{
      source: source_atom(row.source),
      source_id: row.source_id,
      id: row.id,
      vendor_id: vendor_id,
      vendor_name: row.vendor_name,
      document_number: row.document_number,
      date: row.date,
      amount: signed_amount(row, amount),
      native_amount: signed_amount(row, row.native_amount),
      currency: row.currency,
      form_type: category.form,
      category: category,
      category_label: category.label,
      backup_withholding?: Rules.backup_withholding?(row)
    }
  end

  # ExpensePack reverses the journal sides for refunds. The debit total and
  # the expense itself are both magnitudes, so apply the direction to each.
  defp signed_amount(%{transaction_type: type}, amount)
       when type in ["refund", "credit_card_credit"],
       do: amount |> Decimal.abs() |> Decimal.negate()

  defp signed_amount(_row, amount), do: amount

  defp source_atom("bill_payment"), do: :bill_payment
  defp source_atom("expense"), do: :expense

  defp category_totals(rows, thresholds) do
    rows
    |> Enum.group_by(& &1.category)
    |> Enum.map(fn {category, payments} ->
      threshold = Map.fetch!(thresholds, category.rule)
      amount = Enum.reduce(payments, @zero, &Decimal.add(&1.amount, &2))
      withheld? = Enum.any?(payments, & &1.backup_withholding?)

      %{
        code: category.code,
        label: category.label,
        amount: amount,
        threshold: threshold,
        backup_withholding?: withheld?,
        meets_threshold?: withheld? or Decimal.compare(amount, threshold) != :lt
      }
    end)
    |> Enum.sort_by(& &1.code)
  end

  defp sum_form_totals(rows) do
    Enum.reduce(rows, %{}, fn row, acc ->
      Map.update(acc, row.form_type, row.amount, &Decimal.add(&1, row.amount))
    end)
  end

  defp resolve_tin(nil), do: %{last4: nil, type: nil, source: nil}

  defp resolve_tin(vendor) do
    type = normalize_tax_id_type(vendor.tax_id_type || vendor.metadata["tax_id_type"])

    case complete_tin_suffix(vendor.tax_id_number) do
      nil ->
        imported_tin(vendor.tax_ids) ||
          legacy_tin(vendor.metadata["tax_id_last4"], type)

      last4 ->
        %{last4: last4, type: type, source: :structured}
    end
  end

  # A suffix is useful for identifying a payee, but must never satisfy the
  # filing check or populate the full TIN column in an export.
  defp legacy_tin(last4, type) do
    if is_binary(last4) and Regex.match?(~r/\A[0-9]{4}\z/, last4) do
      %{last4: last4, type: type, source: :metadata}
    else
      %{last4: nil, type: type, source: nil}
    end
  end

  defp imported_tin(tax_ids) do
    candidates = tax_ids |> List.wrap() |> Enum.map(&tin_from_tax_id/1) |> Enum.reject(&is_nil/1)
    Enum.find(candidates, List.first(candidates), & &1.type)
  end

  defp tin_from_tax_id(tax_id) when is_map(tax_id) do
    value = tax_id["value"] || tax_id[:value] || tax_id["number"] || tax_id[:number]
    country = tax_id["country"] || tax_id[:country]
    kind = tax_id["type"] || tax_id[:type]
    type = normalize_tax_id_type(kind)

    # Imported arrays can include VAT, GST and other foreign identifiers.
    with true <- country in [nil, "", "US", "us"],
         true <- blank?(kind) or not is_nil(type),
         last4 when is_binary(last4) <- complete_tin_suffix(value) do
      %{
        last4: last4,
        type: type || infer_tax_id_type(value),
        source: :tax_ids
      }
    else
      _ -> nil
    end
  end

  defp tin_from_tax_id(_), do: nil

  defp complete_tin_suffix(value) when is_binary(value) do
    digits = String.replace(value, ~r/[\s-]/, "")
    if Regex.match?(~r/\A[0-9]{9}\z/, digits), do: String.slice(digits, -4, 4)
  end

  defp complete_tin_suffix(_), do: nil

  defp normalize_tax_id_type(type) when type in [:ssn, :ein], do: type

  defp normalize_tax_id_type(type) when is_binary(type) do
    case String.downcase(type) do
      kind when kind in ["ssn", "us_ssn"] -> :ssn
      kind when kind in ["ein", "us_ein"] -> :ein
      "itin" -> :itin
      _ -> nil
    end
  end

  defp normalize_tax_id_type(_), do: nil

  defp infer_tax_id_type(value) when is_binary(value) do
    cond do
      Regex.match?(~r/^\d{2}-\d{7}$/, value) -> :ein
      Regex.match?(~r/^\d{3}-\d{2}-\d{4}$/, value) -> :ssn
      true -> nil
    end
  end

  defp infer_tax_id_type(_), do: nil

  @doc "Only accept the report's masked TIN format for display, including for older report data."
  def masked_tin(%{tin: "**-***" <> last4 = masked}) do
    if Regex.match?(~r/\A[0-9]{4}\z/, last4), do: masked
  end

  def masked_tin(_), do: nil

  defp recipient_name(nil), do: nil

  defp recipient_name(vendor) do
    cond do
      present?(vendor.company_name) -> vendor.company_name
      present?(vendor.name) -> vendor.name
      true -> nil
    end
  end

  defp display_vendor_name(nil, rows) do
    rows
    |> Enum.map(& &1.vendor_name)
    |> Enum.find(&present?/1)
    |> case do
      nil -> "Unmatched vendor"
      name -> name
    end
  end

  defp display_vendor_name(vendor, _rows), do: recipient_name(vendor) || "Unnamed vendor"

  defp w9_on_file?(nil), do: false

  defp w9_on_file?(vendor) do
    metadata = vendor.metadata || %{}
    Rules.truthy?(Map.get(metadata, "w9_on_file", metadata["has_w9"]))
  end

  defp exception_reasons(tin, recipient_name, address, has_w9?) do
    complete_tin? = tin.source in [:structured, :tax_ids]

    []
    |> maybe_add_exception(:missing_recipient_name, not present?(recipient_name))
    |> maybe_add_exception(:missing_tin, not complete_tin?)
    |> maybe_add_exception(:ambiguous_tin_type, complete_tin? and is_nil(tin.type))
    |> maybe_add_exception(:missing_address, not address_present?(address))
    |> maybe_add_exception(:missing_w9, not has_w9?)
    |> Enum.reverse()
  end

  defp maybe_add_exception(reasons, reason, true), do: [reason | reasons]
  defp maybe_add_exception(reasons, _reason, false), do: reasons

  defp address_present?(nil), do: false

  defp address_present?(address) do
    present?(address.line1) and present?(address.city) and
      ((address.country_code || address.country) not in ["US", "us", nil] or
         (present?(address.state) and present?(address.postal_code)))
  end

  defp sort_rows(rows, sort_by, sort_dir) do
    Enum.sort_by(rows, &sort_key(&1, sort_by), sort_comparator(sort_dir))
  end

  defp sort_key(row, :total), do: Decimal.to_float(row.total)
  defp sort_key(row, :nec_total), do: Decimal.to_float(row.nec_total)
  defp sort_key(row, :misc_total), do: Decimal.to_float(row.misc_total)
  defp sort_key(row, _), do: row.vendor_name |> to_string() |> String.downcase()

  defp sort_comparator(:desc), do: :desc
  defp sort_comparator(_), do: :asc

  defp build_report(
         tenant_id,
         year,
         rows,
         all_rows,
         thresholds,
         sort_by,
         sort_dir,
         include_below_threshold
       ) do
    exceptions = Enum.filter(rows, &(&1.exceptions != []))

    %{
      tenant_id: tenant_id,
      reporting_currency: @reporting_currency,
      year: year,
      start_date: Date.new!(year, 1, 1),
      end_date: Date.new!(year, 12, 31),
      threshold: thresholds.general,
      thresholds: thresholds,
      threshold_summary: Rules.summary(thresholds),
      threshold_warning: thresholds.warning,
      include_below_threshold: include_below_threshold,
      rows: rows,
      totals: totals(rows, all_rows),
      transaction_totals_by_currency:
        rows
        |> Enum.flat_map(fn row ->
          Enum.map(row.transaction_totals_by_currency, fn {currency, amount} ->
            %{currency: currency, native_amount: amount}
          end)
        end)
        |> FunctionalAmounts.totals_by_currency(:native_amount),
      exceptions: exceptions,
      sort_by: sort_by,
      sort_dir: sort_dir
    }
  end

  defp totals(rows, all_rows) do
    nec_total = Enum.reduce(rows, @zero, &Decimal.add(&1.nec_total, &2))
    misc_total = Enum.reduce(rows, @zero, &Decimal.add(&1.misc_total, &2))
    grand_total = Enum.reduce(rows, @zero, &Decimal.add(&1.total, &2))
    filable_vendor_count = Enum.count(all_rows, & &1.meets_threshold?)
    below_threshold_count = Enum.count(all_rows, & &1.below_threshold?)

    %{
      nec: nec_total,
      misc: misc_total,
      grand: grand_total,
      filable_vendor_count: filable_vendor_count,
      below_threshold_count: below_threshold_count,
      exception_count: Enum.count(all_rows, &(&1.exceptions != [])),
      vendor_count: length(rows)
    }
  end

  defp present?(value), do: not blank?(value)
  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false
end

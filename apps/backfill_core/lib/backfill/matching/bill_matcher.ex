# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Matching.BillMatcher do
  @moduledoc """
  Matches bank outflows to existing payables documents.

  Suggestions are intentionally advisory. User-facing surfaces confirm a match
  before this module creates a bill payment or links an existing expense.
  """

  alias Backfill.Finance.BankTransactionMutationService
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.Resources.Finance.Expense
  alias Backfill.Resources.Finance.Vendor
  alias Backfill.Resources.Finance.VendorBill

  require Ash.Query

  @default_amount_tolerance_percent 0.02
  @default_date_window_days 30

  @doc """
  Returns scored open VendorBill and unlinked Expense matches for a bank outflow.
  Pass the current actor in `:actor` for payable and vendor reads.
  """
  def suggest_matches(%BankTransaction{} = txn, tenant, opts \\ []) do
    if match_candidate?(txn) do
      find_matches(txn, tenant, opts)
    else
      {:ok, []}
    end
  end

  @doc """
  Finds potential payable matches within amount and date tolerances.
  """
  def find_matches(%BankTransaction{} = txn, tenant, opts \\ []) do
    tolerance = Keyword.get(opts, :amount_tolerance, @default_amount_tolerance_percent)
    date_window = Keyword.get(opts, :date_window_days, @default_date_window_days)
    limit = Keyword.get(opts, :limit, 5)

    txn_amount = Decimal.abs(txn.amount)
    txn_date = DateTime.to_date(txn.posted_at)
    start_date = Date.add(txn_date, -date_window)
    end_date = Date.add(txn_date, date_window)
    {lower_bound, upper_bound} = amount_bounds(txn_amount, tolerance)

    read_opts = [actor: opts[:actor], tenant: tenant.id, authorize?: true]

    with {:ok, bills} <- get_open_vendor_bills(read_opts, start_date, end_date),
         {:ok, expenses} <-
           get_unlinked_expenses(read_opts, start_date, end_date, lower_bound, upper_bound),
         {:ok, vendor_names} <- vendor_names_by_reference(read_opts, bills, expenses) do
      matches =
        bills
        |> Enum.filter(&amount_in_range?(payable_amount(&1), lower_bound, upper_bound))
        |> Enum.map(&score_match(txn, &1, :vendor_bill, tolerance, vendor_names))
        |> Kernel.++(Enum.map(expenses, &score_match(txn, &1, :expense, tolerance, vendor_names)))
        |> Enum.sort_by(& &1.confidence, :desc)
        |> Enum.take(limit)

      {:ok, matches}
    end
  end

  @doc """
  Links a bank outflow to a selected payable match.

  Vendor bills are settled by creating a BillPayment through the workflow, then
  writing `:settles` and `:matches` graph edges. Existing expenses are not
  re-created; they are linked to the bank transaction and matched directly.
  """
  def link_to_bill(%BankTransaction{} = txn, tenant, match, amount, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:surface, :ui)
      |> Keyword.put_new(:executor_id, "Backfill.Matching.BillMatcher/link_to_bill")

    case Map.fetch(match, :document_type) do
      {:ok, :vendor_bill} ->
        with {:ok, result} <-
               BankTransactionMutationService.apply_to_vendor_bill(
                 txn,
                 match.document.id,
                 amount,
                 tenant,
                 opts
               ) do
          {:ok,
           %{
             bank_transaction: result.bank_transaction,
             document: result.linked_document,
             document_type: :bill_payment,
             vendor_id: match.document.vendor_id,
             vendor_uuid: cast_uuid(match.document.vendor_id),
             version_id: result.version_id
           }}
        end

      {:ok, :expense} ->
        with {:ok, result} <-
               BankTransactionMutationService.apply_to_expense(
                 txn,
                 match.document.id,
                 tenant,
                 opts
               ) do
          {:ok,
           %{
             bank_transaction: result.bank_transaction,
             document: result.linked_document,
             document_type: :expense,
             vendor_id: result.linked_document.vendor_id,
             vendor_uuid: cast_uuid(result.linked_document.vendor_id),
             version_id: result.version_id
           }}
        end

      _ ->
        {:error, :unsupported_match}
    end
  end

  def match_candidate?(txn) do
    Decimal.negative?(txn.amount) and
      txn.status != :excluded and
      txn.transaction_type in [nil, "other", "expense", "bank_fee", "credit_card_charge"] and
      not looks_like_transfer?(txn)
  end

  def score_match(txn, document, document_type, tolerance, vendor_names \\ %{}) do
    reasons = []
    confidence = 0.0

    txn_amount = Decimal.abs(txn.amount)
    document_amount = payable_amount(document)
    amount_diff = Decimal.abs(Decimal.sub(txn_amount, document_amount))
    amount_diff_pct = amount_difference_pct(amount_diff, document_amount)

    {confidence, reasons} =
      cond do
        Decimal.equal?(amount_diff, Decimal.new(0)) ->
          {confidence + 0.5, [:exact_amount | reasons]}

        amount_diff_pct <= tolerance / 2 ->
          {confidence + 0.4, [:close_amount | reasons]}

        true ->
          {confidence + 0.2, [:amount_in_range | reasons]}
      end

    txn_date = DateTime.to_date(txn.posted_at)
    document_date = payable_date(document)
    days_apart = Date.diff(txn_date, document_date)
    absolute_days_apart = abs(days_apart)

    {confidence, reasons} =
      cond do
        absolute_days_apart <= 7 ->
          {confidence + 0.3, [:recent_bill | reasons]}

        absolute_days_apart <= 14 ->
          {confidence + 0.2, [:within_two_weeks | reasons]}

        true ->
          {confidence + 0.1, reasons}
      end

    vendor_name = vendor_name(document, vendor_names)
    vendor_uuid = vendor_uuid(document, vendor_names)

    {confidence, reasons} =
      if vendor_matches?(txn, document, vendor_name) do
        {confidence + 0.2, [:vendor_match | reasons]}
      else
        {confidence, reasons}
      end

    %{
      document: document,
      document_type: document_type,
      match_key: "#{document_type}:#{document.id}",
      confidence: min(confidence, 1.0),
      match_reasons: reasons,
      amount_difference: amount_diff,
      days_apart: days_apart,
      payable_amount: document_amount,
      payable_date: document_date,
      vendor_name: vendor_name,
      vendor_uuid: vendor_uuid
    }
  end

  defp get_open_vendor_bills(read_opts, start_date, end_date) do
    query =
      VendorBill
      |> Ash.Query.filter(
        approval_status == :approved and
          payment_status in [nil, :unpaid, :partially_paid] and
          ((not is_nil(due_date) and due_date >= ^start_date and due_date <= ^end_date) or
             (is_nil(due_date) and bill_date >= ^start_date and bill_date <= ^end_date))
      )
      |> Ash.Query.sort(bill_date: :desc)

    Ash.read(query, read_opts)
  end

  defp get_unlinked_expenses(read_opts, start_date, end_date, lower_bound, upper_bound) do
    query =
      Expense
      |> Ash.Query.filter(
        approval_status == :approved and
          is_nil(bank_transaction_id) and
          expense_date >= ^start_date and
          expense_date <= ^end_date and
          amount >= ^lower_bound and
          amount <= ^upper_bound
      )
      |> Ash.Query.sort(expense_date: :desc)

    Ash.read(query, read_opts)
  end

  defp vendor_names_by_reference(read_opts, bills, expenses) do
    refs =
      (Enum.map(bills, & &1.vendor_id) ++ Enum.map(expenses, & &1.vendor_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    with {:ok, vendors} <- read_vendors(refs, read_opts) do
      by_reference =
        Enum.reduce(vendors, %{}, fn vendor, acc ->
          acc
          |> Map.put({:source_id, vendor.source_id}, vendor)
          |> Map.put({:id, vendor.id}, vendor)
        end)

      {:ok, by_reference}
    end
  end

  defp read_vendors([], _read_opts), do: {:ok, []}

  defp read_vendors(refs, read_opts) do
    uuid_refs = Enum.flat_map(refs, &List.wrap(cast_uuid(&1)))

    Vendor
    |> Ash.Query.filter(source_id in ^refs or id in ^uuid_refs)
    |> Ash.read(read_opts)
  end

  defp vendor_name(%VendorBill{vendor_id: vendor_id}, vendors) do
    case vendor_for(vendor_id, vendors) do
      nil -> vendor_id
      vendor -> vendor.name
    end
  end

  defp vendor_name(%Expense{vendor_name: name}, _vendors) when is_binary(name) and name != "",
    do: name

  defp vendor_name(%Expense{vendor_id: vendor_id}, vendors) do
    case vendor_for(vendor_id, vendors) do
      nil -> vendor_id
      vendor -> vendor.name
    end
  end

  defp vendor_uuid(document, vendors) do
    document
    |> Map.get(:vendor_id)
    |> vendor_for(vendors)
    |> case do
      nil -> cast_uuid(Map.get(document, :vendor_id))
      vendor -> vendor.id
    end
  end

  defp vendor_for(nil, _vendors), do: nil

  defp vendor_for(vendor_id, vendors) do
    Map.get(vendors, {:source_id, vendor_id}) || Map.get(vendors, {:id, vendor_id})
  end

  defp vendor_matches?(txn, document, vendor_name) do
    direct_vendor_id_match?(txn.vendor_id, Map.get(document, :vendor_id)) or
      vendor_name_match?(txn, vendor_name)
  end

  defp direct_vendor_id_match?(nil, _document_vendor_id), do: false
  defp direct_vendor_id_match?(_txn_vendor_id, nil), do: false

  defp direct_vendor_id_match?(txn_vendor_id, document_vendor_id) do
    txn_vendor_id = to_string(txn_vendor_id)
    document_vendor_id = to_string(document_vendor_id)

    txn_vendor_id != "" and txn_vendor_id == document_vendor_id
  end

  defp vendor_name_match?(_txn, nil), do: false
  defp vendor_name_match?(_txn, ""), do: false

  defp vendor_name_match?(txn, vendor_name) do
    vendor_name = String.downcase(vendor_name)
    desc = String.downcase(txn.description || "")
    merchant = String.downcase(txn.merchant_name || "")

    String.contains?(desc, vendor_name) or String.contains?(merchant, vendor_name)
  end

  defp payable_amount(%VendorBill{amount_remaining: %Decimal{} = remaining}) do
    if Decimal.compare(remaining, Decimal.new(0)) == :gt do
      remaining
    else
      Decimal.new(0)
    end
  end

  defp payable_amount(%VendorBill{total_amount: total}), do: total || Decimal.new(0)
  defp payable_amount(%Expense{amount: amount}), do: amount || Decimal.new(0)

  defp payable_date(%VendorBill{due_date: %Date{} = due_date}), do: due_date
  defp payable_date(%VendorBill{bill_date: %Date{} = bill_date}), do: bill_date
  defp payable_date(%VendorBill{document_date: %Date{} = document_date}), do: document_date
  defp payable_date(%Expense{expense_date: %Date{} = expense_date}), do: expense_date
  defp payable_date(%Expense{document_date: %Date{} = document_date}), do: document_date
  defp payable_date(_), do: Date.utc_today()

  defp amount_bounds(amount, tolerance) do
    tolerance_decimal = Decimal.from_float(tolerance)

    {
      Decimal.mult(amount, Decimal.sub(Decimal.new(1), tolerance_decimal)),
      Decimal.mult(amount, Decimal.add(Decimal.new(1), tolerance_decimal))
    }
  end

  defp amount_in_range?(amount, lower_bound, upper_bound) do
    Decimal.compare(amount, lower_bound) != :lt and Decimal.compare(amount, upper_bound) != :gt
  end

  defp amount_difference_pct(_amount_diff, nil), do: 1.0

  defp amount_difference_pct(amount_diff, document_amount) do
    if Decimal.equal?(document_amount, Decimal.new(0)) do
      1.0
    else
      amount_diff
      |> Decimal.div(document_amount)
      |> Decimal.to_float()
    end
  end

  defp looks_like_transfer?(txn) do
    desc = String.downcase(txn.description || "")
    merchant = String.downcase(txn.merchant_name || "")

    String.contains?(desc, ["transfer", "xfer"]) or
      String.contains?(merchant, ["transfer", "xfer"])
  end

  defp cast_uuid(nil), do: nil

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end
end

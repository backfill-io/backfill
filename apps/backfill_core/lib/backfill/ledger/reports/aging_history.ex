# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.AgingHistory do
  @moduledoc """
  Builds aging snapshots from immutable document versions and causal settlements.

  Initial documents take effect on their accounting date, including late imports.
  Subsequent edits and voids ordinarily take effect when accepted. Customer
  and vendor credits use the approved terms on their accounting date. A posted
  reversal cancels the credit and its applications on its own entry date.
  Initial payment allocations take effect on their allocation/payment date.
  Later payment corrections and withdrawals take effect when accepted.

  Version `recorded_at` is deliberately not a change timestamp: writers populate
  it with the original document date even for later versions. Settlement balance
  snapshots are replayed as deltas so backdated payments do not include payments
  from after the requested date. Mutable `latest`/`document_status` and current
  edges are not historical evidence.

  Legacy documents without a complete version chain retain their current open
  balance, explicitly marked as a fallback in both details and report metadata.
  """
  import Ecto.Query

  alias Backfill.Documents.RecordDisplay
  alias Backfill.Ledger.Queries.VendorBillIdentity
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion}

  alias Backfill.Resources.Finance.{
    CreditMemo,
    Customer,
    Invoice,
    JournalEntry,
    VendorBill,
    VendorCredit
  }

  @types %{
    invoice: ["invoice", "finance.invoice"],
    credit_memo: ["credit_memo", "finance.credit_memo"],
    vendor_bill: ["vendor_bill", "finance.vendor_bill"],
    vendor_credit: ["vendor_credit", "finance.vendor_credit"]
  }
  @credit_types @types.vendor_credit ++ @types.credit_memo
  @resources %{
    invoice: Invoice,
    credit_memo: CreditMemo,
    vendor_bill: VendorBill,
    vendor_credit: VendorCredit
  }
  @settlements [
    "payment",
    "finance.payment",
    "bill_payment",
    "finance.bill_payment",
    "credit_memo",
    "finance.credit_memo",
    "vendor_credit",
    "finance.vendor_credit"
  ]

  @doc "Returns open document snapshots and explicit historical coverage metadata."
  def open_documents(tenant_id, kind, as_of_date) do
    resource = Map.fetch!(@resources, kind)

    current =
      Repo.all(from(d in resource, where: d.tenant_id == ^tenant_id)) |> Map.new(&{&1.id, &1})

    histories = histories(tenant_id, kind)
    ids = (Map.keys(current) ++ Map.keys(histories)) |> Enum.uniq()

    {documents, legacy_count} =
      Enum.reduce(ids, {[], 0}, fn id, {documents, count} ->
        {snapshot, complete?} =
          snapshot(Map.get(histories, id, []), Map.get(current, id), kind, as_of_date)

        relevant? = not is_nil(snapshot) and on_or_before?(snapshot.document_date, as_of_date)
        count = if relevant? and not complete?, do: count + 1, else: count
        documents = if relevant? and open?(snapshot), do: [snapshot | documents], else: documents
        {documents, count}
      end)

    documents = attach_counterparties(documents, tenant_id, kind)
    {documents, %{historical_complete?: legacy_count == 0, legacy_document_count: legacy_count}}
  end

  defp histories(tenant_id, kind) do
    types = Map.fetch!(@types, kind)

    from(v in CanonicalVersion,
      left_join: m in CanonicalMutation,
      on: m.tenant_id == ^tenant_id and m.id == v.mutation_id,
      left_join: root in CanonicalMutation,
      on: root.tenant_id == ^tenant_id and root.id == m.root_mutation_id and root.id != m.id,
      where: v.tenant_id == ^tenant_id and v.document_type in ^types,
      order_by: [asc: v.version_sequence, asc: v.inserted_at, asc: v.id],
      select: %{version: v, accepted_at: m.accepted_at, root: root}
    )
    |> Repo.all()
    |> credit_reversal_dates(tenant_id)
    |> Enum.group_by(& &1.version.document_id)
  end

  # A closed period can move the reversal forward. Identify the posted
  # tombstone for each credit version that affected a bill or invoice, as
  # well as for the tombstone itself when reading the unused credit.
  defp credit_reversal_dates(entries, tenant_id) do
    ids = for entry <- entries, id = credit_version_id(entry), uniq: true, do: id

    case reversal_dates(ids, tenant_id) do
      dates when map_size(dates) == 0 -> entries
      dates -> Enum.map(entries, &Map.put(&1, :reversal_date, dates[credit_version_id(&1)]))
    end
  end

  defp credit_version_id(%{version: %{document_type: type, version_type: :tombstone, id: id}})
       when type in @credit_types, do: id

  defp credit_version_id(%{root: %{document_type: type, result_version_id: id}})
       when type in @credit_types, do: id

  defp credit_version_id(_), do: nil

  defp reversal_dates([], _tenant_id), do: %{}

  defp reversal_dates(ids, tenant_id) do
    from(v in CanonicalVersion,
      join: tombstone in CanonicalVersion,
      on: tombstone.tenant_id == ^tenant_id and tombstone.document_id == v.document_id,
      on:
        tombstone.version_type == :tombstone and tombstone.version_sequence >= v.version_sequence,
      join: j in JournalEntry,
      on: j.tenant_id == ^tenant_id and j.canonical_document_version_id == tombstone.id,
      where:
        v.tenant_id == ^tenant_id and v.id in ^ids and tombstone.document_type in @credit_types,
      where: v.version_type != :tombstone or v.id == tombstone.id,
      where:
        not is_nil(j.reverses_entry_id) and j.status in [:posted, :pending_reversal, :reversed],
      distinct: v.id,
      order_by: [v.id, tombstone.version_sequence, j.entry_date],
      select: {v.id, j.entry_date}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp snapshot([first | rest] = history, current, kind, as_of_date) do
    if complete_chain?(history) and initial_balance_known?(first, kind, as_of_date) do
      initial = from_version(first.version, kind) |> Map.put(:historical_complete?, true)

      result =
        rest
        |> Enum.reduce({initial, initial}, &replay_entry(&1, &2, kind, as_of_date))
        |> elem(0)
        |> with_balance()

      if result.historical_complete?,
        do: {result, true},
        else: legacy_snapshot(current, kind, history)
    else
      legacy_snapshot(current, kind, history)
    end
  end

  defp snapshot([], current, kind, _as_of_date), do: legacy_snapshot(current, kind, [])

  defp replay_entry(entry, {state, previous}, kind, as_of_date) do
    next = from_version(entry.version, kind)

    state =
      cond do
        entry[:reversal_date] && kind in [:credit_memo, :vendor_credit] ->
          if Date.after?(entry.reversal_date, as_of_date),
            do: state,
            else: %{state | approval_status: "void"}

        reversed_application?(entry, as_of_date) ->
          state

        true ->
          state
          |> replay_fields(previous, next, entry, as_of_date)
          |> replay_payment(previous, next, entry, as_of_date)
      end

    {state, next}
  end

  # A reversal may predate the first application. Exclude the credit's
  # entire contribution instead of subtracting a future allocation.
  defp reversed_application?(%{reversal_date: %Date{} = reversal, root: root}, as_of) do
    root.operation in [:void, :tombstone] or on_or_before?(reversal, as_of)
  end

  defp reversed_application?(_entry, _as_of), do: false

  # A late approval posts the full approved document, including edits made
  # after the cutoff. Settlement amounts still have their own timeline.
  defp replay_fields(state, previous, next, entry, as_of_date) do
    cond do
      entry.version.document_type in @credit_types and previous.approval_status != "approved" and
        next.approval_status == "approved" and on_or_before?(next.document_date, as_of_date) ->
        Map.merge(state, Map.delete(next, :amount_paid))

      on_or_before?(date(entry.accepted_at || entry.version.inserted_at), as_of_date) ->
        apply_edit(state, previous, next)

      true ->
        state
    end
  end

  defp replay_payment(state, previous, next, entry, as_of_date) do
    paid_delta = Decimal.sub(next.amount_paid, previous.amount_paid)

    cond do
      not on_or_before?(change_date(entry), as_of_date) -> state
      Decimal.eq?(paid_delta, 0) -> state
      next.currency != state.currency -> Map.put(state, :historical_complete?, false)
      true -> Map.put(state, :amount_paid, Decimal.add(state.amount_paid, paid_delta))
    end
  end

  defp apply_edit(state, previous, next) do
    changed =
      Map.reject(next, fn {key, value} ->
        key in [:amount_paid, :balance_due, :total_amount] or Map.get(previous, key) == value
      end)

    state
    |> Map.merge(changed)
    |> Map.put(
      :total_amount,
      Decimal.add(state.total_amount, Decimal.sub(next.total_amount, previous.total_amount))
    )
  end

  # An imported opening paid amount has no known settlement date. Before that
  # observation, retaining its current balance requires an explicit coverage gap.
  defp initial_balance_known?(entry, kind, as_of_date) do
    initial = from_version(entry.version, kind)

    (Decimal.eq?(initial.amount_paid, 0) and not initial.closed_as_paid?) or
      on_or_before?(date(entry.accepted_at || entry.version.inserted_at), as_of_date)
  end

  defp complete_chain?([first | rest]) do
    initial? = is_nil(first.version.parent_version_id) and first.version.version_type == :initial
    entries = Enum.zip([first | rest], rest)

    linked? =
      Enum.all?(entries, fn {previous, next} ->
        next.version.parent_version_id == previous.version.id
      end)

    initial? and linked? and Enum.all?([first | rest], &usable_version?/1) and
      Enum.all?([first | rest], &consistent_balance?/1)
  end

  # Older VendorBill normalization turned an omitted remaining amount into
  # zero. Its canonical payload cannot distinguish omission from explicit zero;
  # inconsistent retained balances must never be presented as complete history.
  defp consistent_balance?(%{version: %{document_type: type, payload: payload}})
       when type in ["vendor_bill", "finance.vendor_bill"] do
    case {payload["amount_paid"], payload["amount_remaining"]} do
      {paid, remaining} when not is_nil(paid) and not is_nil(remaining) ->
        Decimal.eq?(
          Decimal.add(decimal(paid), decimal(remaining)),
          decimal(payload["total_amount"])
        )

      _missing_balance_component ->
        true
    end
  end

  # Credit applications change the unused balance just as bill settlements
  # change the open balance. Require both sides of the retained projection.
  defp consistent_balance?(%{version: %{document_type: type, payload: payload}})
       when type in @credit_types do
    with {:ok, applied} <- Decimal.cast(payload["amount_applied"]),
         {:ok, remaining} <- Decimal.cast(payload["amount_remaining"]) do
      not Decimal.negative?(applied) and not Decimal.negative?(remaining) and
        Decimal.eq?(Decimal.add(applied, remaining), decimal(payload["total_amount"]))
    else
      :error -> false
    end
  end

  defp consistent_balance?(_other_document), do: true

  defp usable_version?(%{version: version}) do
    payload = version.payload || %{}

    is_binary(payload["currency"]) and not is_nil(payload["total_amount"]) and
      not is_nil(payload["approval_status"] || payload["status"]) and
      not is_nil(version.document_date) and
      Enum.all?(["total_amount", "amount_paid", "balance_due", "amount_remaining"], fn key ->
        is_nil(payload[key]) or match?({:ok, _}, Decimal.cast(payload[key]))
      end)
  end

  defp from_version(version, kind) do
    payload = version.payload
    payment_status = payment_status(payload, kind)
    remaining = if kind == :invoice, do: payload["balance_due"], else: payload["amount_remaining"]
    total = decimal(payload["total_amount"])

    paid =
      if is_nil(remaining),
        do: decimal(payload["amount_paid"]),
        else: Decimal.sub(total, decimal(remaining))

    document_date =
      payload_date(payload, ["document_date", "bill_date", "issued_at"]) || version.document_date

    %{
      id: version.document_id,
      document_number: document_number(payload, kind),
      document_date: document_date,
      bill_date: date(payload["bill_date"]) || document_date,
      effective_date: payload_date(payload, ["due_at", "due_date"]) || version.effective_date,
      due_date: date(payload["due_date"]),
      total_amount: total,
      amount_paid: paid,
      closed_as_paid?: payment_status == "paid" and Decimal.compare(total, paid) == :gt,
      currency: payload["currency"],
      approval_status:
        if(version.version_type == :tombstone, do: "void", else: approval(payload, kind)),
      payment_status: payment_status,
      customer_id: payload["customer_id"] || get_in(payload, ["customer", "id"]),
      vendor_id: payload["vendor_id"],
      connection_id: payload["connection_id"],
      source_system: payload["source_system"]
    }
  end

  # Legacy invoice ingestion stores the external invoice number in the
  # version's id. Use that historical reference, never a later invoice edit.
  defp document_number(payload, :invoice) do
    payload["document_number"] || RecordDisplay.identifier(payload["id"]) ||
      RecordDisplay.identifier(payload["source_id"])
  end

  defp document_number(payload, _kind), do: payload["document_number"]

  # Legacy Invoice versions retain provider status (including the canonical
  # default "received"), while the resource projects these as approved/unpaid.
  defp approval(payload, :invoice) do
    case payload["approval_status"] || payload["status"] do
      status when status in ["draft", "void", "pending_approval", "rejected"] -> status
      _approved_or_provider_status -> "approved"
    end
  end

  # Older credits can carry only application status. Explicit approval wins.
  defp approval(payload, kind) when kind in [:vendor_credit, :credit_memo] do
    case payload["approval_status"] || payload["status"] do
      status when status in ["open", "partially_applied", "applied"] -> "approved"
      status -> status
    end
  end

  defp approval(payload, :vendor_bill) do
    case payload["approval_status"] || payload["status"] do
      status when status in ["approved", "closed", "paid"] -> "approved"
      "pending" -> "pending_approval"
      status -> status
    end
  end

  defp payment_status(payload, kind) do
    status = payload["payment_status"] || if(kind == :invoice, do: payload["status"])
    if status in ["paid", "partially_paid", "uncollectible"], do: status, else: "unpaid"
  end

  @doc "Effective date of an initial settlement allocation in aging and reconciliation."
  def initial_allocation_date(allocation, payload, fallback) do
    payload_date(allocation, ["allocated_at", "allocated_on"]) ||
      payload_date(payload, [
        "payment_date",
        "settled_at",
        "occurred_at",
        "applied_at",
        "effective_date",
        "document_date"
      ]) || fallback
  end

  defp change_date(%{root: %{document_type: type} = root} = entry) when type in @settlements do
    if is_nil(root.expected_base_version_id) and root.operation not in [:void, :tombstone] do
      payload = root.command["payload"] || %{}
      allocations = payload["allocations"] || []

      allocation =
        Enum.find(allocations, %{}, fn allocation ->
          (allocation["invoice_id"] || allocation["bill_id"]) == entry.version.document_id
        end)

      initial_allocation_date(allocation, payload, date(root.accepted_at))
    else
      date(root.accepted_at)
    end
  end

  defp change_date(entry), do: date(entry.accepted_at || entry.version.inserted_at)

  defp legacy_snapshot(nil, kind, history) do
    snapshot =
      case Enum.find(Enum.reverse(history), &usable_version?/1) do
        nil ->
          # Even unreadable/orphaned evidence must prevent a completeness claim.
          %{
            document_date: nil,
            approval_status: nil,
            payment_status: nil,
            closed_as_paid?: false,
            balance_due: Decimal.new(0)
          }

        entry ->
          entry.version
          |> from_version(kind)
          |> with_balance()
          |> Map.put(:historical_complete?, false)
      end

    {snapshot, false}
  end

  # Unapproved credits with no posting history do not affect control accounts.
  # Never substitute a current balance for missing historical evidence.
  defp legacy_snapshot(%{approval_status: status}, kind, [])
       when kind in [:vendor_credit, :credit_memo] and
              status in [:draft, :pending_approval, :rejected],
       do: {nil, true}

  defp legacy_snapshot(%CreditMemo{} = memo, :credit_memo, _history) do
    {%{document_date: memo.document_date || date(memo.issued_at), approval_status: nil}, false}
  end

  defp legacy_snapshot(%VendorCredit{} = credit, :vendor_credit, _history) do
    {%{document_date: credit.document_date || credit.credit_date, approval_status: nil}, false}
  end

  defp legacy_snapshot(current, kind, _history) do
    total = current.total_amount
    remaining = if kind == :invoice, do: current.balance_due, else: current.amount_remaining

    paid =
      if is_nil(remaining), do: decimal(current.amount_paid), else: Decimal.sub(total, remaining)

    snapshot = %{
      id: current.id,
      document_number: current.document_number,
      document_date: current.document_date || Map.get(current, :bill_date),
      bill_date: Map.get(current, :bill_date),
      effective_date: Map.get(current, :due_date) || current.effective_date,
      due_date: Map.get(current, :due_date),
      total_amount: total,
      amount_paid: paid,
      closed_as_paid?: false,
      currency: current.currency,
      approval_status: to_string(current.approval_status),
      payment_status: if(current.payment_status, do: to_string(current.payment_status)),
      customer_id: Map.get(current, :customer_id),
      vendor_id: Map.get(current, :vendor_id),
      connection_id: current.connection_id,
      source_system: current.source_system,
      historical_complete?: false
    }

    # Legacy paid flags can exist without populated amount-paid fields.
    snapshot =
      if snapshot.payment_status == "paid",
        do: Map.put(snapshot, :amount_paid, total),
        else: snapshot

    {with_balance(snapshot), false}
  end

  defp with_balance(snapshot) do
    Map.put(
      snapshot,
      :balance_due,
      Decimal.max(Decimal.sub(snapshot.total_amount, snapshot.amount_paid), Decimal.new(0))
    )
  end

  defp open?(snapshot),
    do:
      snapshot.approval_status == "approved" and not snapshot.closed_as_paid? and
        snapshot.payment_status != "uncollectible" and
        Decimal.positive?(snapshot.balance_due)

  defp attach_counterparties(documents, _tenant_id, kind)
       when kind in [:credit_memo, :vendor_credit], do: documents

  defp attach_counterparties(documents, tenant_id, :vendor_bill),
    do: VendorBillIdentity.resolve(tenant_id, documents)

  defp attach_counterparties(documents, tenant_id, :invoice) do
    references = documents |> Enum.map(& &1.customer_id) |> Enum.uniq()
    customers = customers_by_reference(tenant_id, references)

    Enum.map(documents, fn document ->
      customer = Map.get(customers, document.customer_id)

      Map.merge(document, %{
        customer_id: if(customer, do: customer.id, else: document.customer_id),
        customer_name: customer && customer.name,
        customer_email: customer && customer.email
      })
    end)
  end

  defp customers_by_reference(tenant_id, references) do
    references = Enum.filter(references, &(is_binary(&1) and &1 != ""))
    # dump/1 validates textual UUIDs; cast/1 also accepts any 16-byte customer name.
    {ids, legacy_refs} = Enum.split_with(references, &match?({:ok, _}, Ecto.UUID.dump(&1)))

    # Retained payloads may predate UUID resolution. Match the customer ingestion
    # rules: UUIDs identify records; other strings match a unique source ID or name.
    customers =
      Repo.all(
        from(c in Customer,
          where: c.tenant_id == ^tenant_id,
          where: c.id in ^ids or c.source_id in ^legacy_refs or c.name in ^legacy_refs
        )
      )

    by_id = Map.new(customers, &{&1.id, &1})

    by_legacy_ref =
      customers
      |> Enum.flat_map(fn customer ->
        Enum.map(Enum.uniq([customer.source_id, customer.name]), &{&1, customer})
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.flat_map(fn
        {reference, [customer]} -> [{reference, customer}]
        {_reference, _ambiguous} -> []
      end)
      |> Map.new()

    Map.new(references, fn reference ->
      customer =
        case Ecto.UUID.dump(reference) do
          {:ok, _uuid} -> Map.get(by_id, String.downcase(reference))
          :error -> Map.get(by_legacy_ref, reference)
        end

      {reference, customer}
    end)
  end

  defp on_or_before?(nil, _as_of_date), do: true
  defp on_or_before?(date, as_of_date), do: Date.compare(date, as_of_date) != :gt
  defp decimal(nil), do: Decimal.new(0)
  defp decimal(%Decimal{} = value), do: value

  defp decimal(value) do
    {:ok, decimal} = Decimal.cast(value)
    decimal
  end

  defp payload_date(payload, keys), do: Enum.find_value(keys, &date(Map.get(payload, &1)))
  defp date(nil), do: nil
  defp date(%Date{} = value), do: value
  defp date(%DateTime{} = value), do: DateTime.to_date(value)
  defp date(%NaiveDateTime{} = value), do: NaiveDateTime.to_date(value)

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(String.slice(value, 0, 10)) do
      {:ok, value} -> value
      {:error, _reason} -> nil
    end
  end

  defp date(_invalid_legacy_value), do: nil
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Posting do
  @moduledoc """
  Compare the signed-off accounts and amounts with current posted entries.
  Document approval, policy processing and journal approval are distinct
  stages. Only posted lines count towards the comparison.
  """

  import Ecto.Query
  alias Backfill.{FinancialProposals, Repo}
  alias Backfill.Resources.{CanonicalVersion, PolicyRun}
  alias Backfill.Resources.Finance.{Invoice, JournalEntry, JournalEntryLine}

  def expected(impact) do
    rows =
      Enum.map(impact.lines, fn line ->
        {line.account_id, impact.currency, Decimal.new(line.debit), Decimal.new(line.credit)}
      end)

    signature(rows)
  end

  defp signature(rows) do
    rows
    |> Enum.map(fn {id, currency, debit, credit} ->
      {id, currency, Decimal.normalize(debit || Decimal.new(0)),
       Decimal.normalize(credit || Decimal.new(0))}
    end)
    |> Enum.sort()
    |> FinancialProposals.digest()
  end

  def annotate(tenant_id, items, outcomes) do
    ids =
      for %{status: "applied", document_id: id, action: action} <- items,
          action != "categorize" and is_binary(id),
          do: id

    if ids == [] do
      items
    else
      invoices =
        Repo.all(
          from(i in Invoice,
            where: i.tenant_id == ^tenant_id and i.id in ^ids,
            select: {i.id, {i.approval_status, i.payment_status}}
          )
        )
        |> Map.new()

      entries = %{posted: posted_lines(tenant_id, ids), heads: current_versions(tenant_id, ids)}
      Enum.map(items, &annotate_item(&1, outcomes, invoices, entries))
    end
  end

  # Only the current version can require action. Earlier failures and drafts
  # must not survive a correction. Do not return raw policy errors to clients.
  defp current_versions(tenant_id, ids) do
    Repo.all(
      from(v in CanonicalVersion,
        where: v.tenant_id == ^tenant_id and v.document_id in ^ids,
        where: v.latest,
        left_join: r in PolicyRun,
        on: r.tenant_id == v.tenant_id and r.canonical_document_id == v.document_id,
        on: r.canonical_document_version_id == v.id and r.status == :failed,
        left_join: j in JournalEntry,
        on: j.tenant_id == v.tenant_id and j.canonical_document_id == v.document_id,
        on: j.canonical_document_version_id == v.id and j.lineage_kind == :policy_run,
        on: j.status == :draft and j.approval_status in [:draft, :pending_approval],
        on: is_nil(j.superseded_at) and is_nil(j.reverses_entry_id) and is_nil(j.posted_at),
        select:
          {v.document_id, %{id: v.id, failed?: not is_nil(r.id), awaiting?: not is_nil(j.id)}}
      )
    )
    |> Map.new()
  end

  defp posted_lines(tenant_id, ids) do
    Repo.all(
      from(j in JournalEntry,
        join: l in JournalEntryLine,
        on: l.journal_entry_id == j.id and l.tenant_id == ^tenant_id,
        where: j.tenant_id == ^tenant_id and (j.canonical_document_id in ^ids or j.id in ^ids),
        where: j.status == :posted and is_nil(j.reverses_entry_id),
        select:
          {j.id, j.canonical_document_id, j.canonical_document_version_id,
           {l.account_id, j.currency, l.debit_amount, l.credit_amount}}
      )
    )
    |> Enum.group_by(
      fn {id, doc, _, _} -> if id in ids, do: id, else: doc end,
      fn {_, _, version, line} -> {version, line} end
    )
  end

  # A prior posting remains in the ledger until its replacement succeeds.
  # It cannot prove that the current version matches the approved preview.
  defp posting_state(%{failed?: true, id: id}, rows),
    do: {:failed, Enum.any?(rows, fn {version, _} -> version != id end)}

  defp posting_state(%{awaiting?: true}, _rows), do: :awaiting_approval
  defp posting_state(_head, []), do: nil

  defp posting_state(head, rows) do
    if head && Enum.all?(rows, fn {version, _} -> version != head.id end),
      do: :earlier_version,
      else: Enum.map(rows, &elem(&1, 1))
  end

  defp annotate_item(
         %{status: "applied", document_id: id, action: action} = item,
         outcomes,
         invoices,
         entries
       )
       when action != "categorize" do
    prefix = if action == "import_invoice", do: invoice_status(invoices[id]), else: ""
    # A manual journal receipt identifies the posted entry directly.
    head = if action != "create_journal", do: entries.heads[id]
    state = posting_state(head, Map.get(entries.posted, id, []))
    expected = get_in(outcomes, [item.id, "line_signature"])
    %{item | message: prefix <> posting_message(invoices[id], state, expected)}
  end

  defp annotate_item(item, _, _, _), do: item

  defp posting_message({:pending_approval, _}, _, _),
    do: "Company approval required before posting."

  defp posting_message(_, {:failed, earlier?}, _) do
    previous = if earlier?, do: "An earlier version remains posted. ", else: ""
    previous <> "Posting failed for the latest version. Check the Backfill Inbox."
  end

  defp posting_message(_, :awaiting_approval, _),
    do: "Awaiting journal approval in Ledger Explorer."

  defp posting_message(_, :earlier_version, _),
    do: "An earlier version remains posted. Reload after the latest version is processed."

  defp posting_message(_, nil, _), do: "No current posted entry. Reload after processing."
  defp posting_message(_, _, nil), do: "Posted. Preview comparison unavailable."

  defp posting_message(_, lines, expected) do
    if signature(lines) == expected,
      do: "Posted entries match the preview.",
      else: "Review required. Current posted entries differ from the preview."
  end

  defp invoice_status({:approved, :paid}), do: "Approved and paid. "
  defp invoice_status({:approved, :unpaid}), do: "Approved and unpaid. "
  defp invoice_status({:approved, :partially_paid}), do: "Approved and partially paid. "
  defp invoice_status(_), do: ""
end

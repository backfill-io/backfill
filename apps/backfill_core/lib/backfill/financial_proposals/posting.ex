# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Posting do
  @moduledoc """
  Compare the signed-off accounts and amounts with current posted entries.
  Document approval, policy processing and journal approval are distinct
  stages. Only posted lines count towards the comparison.
  """

  import Ecto.Query
  alias Backfill.{FinancialProposals, Repo}
  alias Backfill.Resources.CanonicalVersion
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

      entries = Map.merge(pending_journals(tenant_id, ids), posted_lines(tenant_id, ids))
      Enum.map(items, &annotate_item(&1, outcomes, invoices, entries))
    end
  end

  # Processing is asynchronous. Report a draft only once the policy has
  # created it for the current document version, regardless of today's mode.
  defp pending_journals(tenant_id, ids) do
    Repo.all(
      from(j in JournalEntry,
        join: v in CanonicalVersion,
        on:
          v.tenant_id == ^tenant_id and v.id == j.canonical_document_version_id and
            v.document_id == j.canonical_document_id and v.latest,
        where: j.tenant_id == ^tenant_id and j.canonical_document_id in ^ids,
        where: j.lineage_kind == :policy_run and j.status == :draft,
        where: j.approval_status in [:draft, :pending_approval] and is_nil(j.superseded_at),
        where: is_nil(j.reverses_entry_id) and is_nil(j.posted_at),
        select: j.canonical_document_id
      )
    )
    |> Map.new(&{&1, :awaiting_approval})
  end

  defp posted_lines(tenant_id, ids) do
    Repo.all(
      from(j in JournalEntry,
        join: l in JournalEntryLine,
        on: l.journal_entry_id == j.id and l.tenant_id == ^tenant_id,
        where: j.tenant_id == ^tenant_id and (j.canonical_document_id in ^ids or j.id in ^ids),
        where: j.status == :posted and is_nil(j.reverses_entry_id),
        select:
          {j.id, j.canonical_document_id, l.account_id, j.currency, l.debit_amount,
           l.credit_amount}
      )
    )
    |> Enum.group_by(
      fn {id, doc, _, _, _, _} -> if id in ids, do: id, else: doc end,
      fn {_, _, account, currency, debit, credit} -> {account, currency, debit, credit} end
    )
  end

  defp annotate_item(
         %{status: "applied", document_id: id, action: action} = item,
         outcomes,
         invoices,
         entries
       )
       when action != "categorize" do
    prefix = if action == "import_invoice", do: invoice_status(invoices[id]), else: ""

    message =
      case {invoices[id], entries[id], get_in(outcomes, [item.id, "line_signature"])} do
        {{:pending_approval, _}, _, _} ->
          "Company approval required before posting."

        {_, :awaiting_approval, _} ->
          "Awaiting journal approval in Ledger Explorer."

        {_, nil, _} ->
          "No current posted entry. Reload after processing."

        {_, _, nil} ->
          "Posted. Preview comparison unavailable."

        {_, lines, expected} ->
          if signature(lines) == expected,
            do: "Posted entries match the preview.",
            else: "Review required. Current posted entries differ from the preview."
      end

    %{item | message: prefix <> message}
  end

  defp annotate_item(item, _, _, _), do: item

  defp invoice_status({:approved, :paid}), do: "Approved and paid. "
  defp invoice_status({:approved, :unpaid}), do: "Approved and unpaid. "
  defp invoice_status({:approved, :partially_paid}), do: "Approved and partially paid. "
  defp invoice_status(_), do: ""
end

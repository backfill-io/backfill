# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.PaymentReceipts do
  @moduledoc "Shared receipt checks for proposal approval, manual payments and bank matches."

  import Ecto.Query

  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine, Payment, Proposal}

  # Lock before reading competing payments. Neither an invoice ID nor a label
  # identifies the deposit, and an omitted account may post to the cash slot.
  def lock(tenant_id, customer_id, date, currency, amount) do
    Repo.advisory_xact_lock(
      tenant_id,
      {:receipt, customer_id, date, currency, Decimal.normalize(amount)}
    )
  end

  # PaymentPack uses the cash slot when the account is omitted. The slot may
  # have moved since an older payment was posted or prepared for approval.
  def for_account([], _, _), do: []

  def for_account(payments, tenant_id, account_id) do
    implicit = for p <- payments, is_nil(p.deposit_account_id), do: p.id
    accounts = journal_accounts(tenant_id, implicit)
    cash = if is_nil(account_id) or implicit != [], do: cash_slot(tenant_id)
    account_id = account_id || cash

    Enum.filter(payments, fn
      %{deposit_account_id: nil, id: id} -> account_id in Map.get(accounts, id, [cash])
      payment -> payment.deposit_account_id == account_id
    end)
  end

  defp cash_slot(tenant_id) do
    Repo.one(
      from(a in Account,
        where: a.tenant_id == ^tenant_id and a.active and a.slot == "cash",
        select: a.id
      )
    )
  end

  defp journal_accounts(_, []), do: %{}

  # Both payment policy formats put the cash debit first, before AR and FX.
  defp journal_accounts(tenant_id, ids) do
    Repo.all(
      from(j in JournalEntry,
        join: line in JournalEntryLine,
        on: line.journal_entry_id == j.id and line.tenant_id == j.tenant_id,
        where: j.tenant_id == ^tenant_id and j.canonical_document_id in ^ids,
        where: j.lineage_kind == :policy_run and is_nil(j.reverses_entry_id),
        where:
          j.status in [:posted, :pending_reversal] or
            (j.status == :draft and j.approval_status in [:draft, :pending_approval] and
               is_nil(j.superseded_at)),
        where: line.line_number == 1 and line.debit_amount > 0,
        select: {j.canonical_document_id, line.account_id}
      )
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  def check(%Payment{source_system: "bank_transaction", customer_id: nil}, _reference),
    do: {:error, :payment_customer_id_required}

  def check(%Payment{customer_id: nil}, _reference), do: :ok

  def check(%Payment{} = payment, reference) do
    date = DateTime.to_date(payment.occurred_at)
    :ok = lock(payment.tenant_id, payment.customer_id, date, payment.currency, payment.amount)
    matches = matching_payments(payment, date)

    if reviewed_receipt?(payment, matches) or
         cross_channel_duplicate?(payment, reference, matches),
       do: {:error, :duplicate_payment},
       else: :ok
  end

  defp matching_payments(payment, date) do
    start = DateTime.new!(date, ~T[00:00:00])
    cutoff = DateTime.add(start, 1, :day)

    Repo.all(
      from(other in Payment,
        left_join: head in CanonicalVersion,
        on:
          head.tenant_id == other.tenant_id and head.document_id == other.id and head.latest and
            head.document_type in ["payment", "finance.payment"],
        where: is_nil(head.id) or head.version_type != :tombstone,
        where: other.tenant_id == ^payment.tenant_id and other.id != ^payment.id,
        where: other.status == :completed and other.customer_id == ^payment.customer_id,
        where: other.occurred_at >= ^start and other.occurred_at < ^cutoff,
        where: other.currency == ^payment.currency and other.amount == ^payment.amount,
        select: %{
          id: other.id,
          deposit_account_id: other.deposit_account_id,
          source: other.source_system,
          reference: head.payload["reference_number"]
        }
      )
    )
    |> for_account(payment.tenant_id, payment.deposit_account_id)
  end

  # A reviewed screenshot and a bank feed may describe the same deposit
  # differently. Use the durable approval result even after metadata edits.
  defp reviewed_receipt?(_payment, []), do: false

  defp reviewed_receipt?(payment, matches) do
    ids = [payment.id | Enum.map(matches, & &1.id)]

    Repo.exists?(
      from(p in Proposal,
        where: p.tenant_id == ^payment.tenant_id and p.kind == :payment and p.status == :complete,
        where: fragment("?->>'document_id'", p.result) in ^ids
      )
    )
  end

  defp cross_channel_duplicate?(payment, reference, matches) do
    bank? = payment.source_system == "bank_transaction"
    reference = receipt_reference(reference)

    Enum.any?(matches, fn other ->
      bank? != (other.source == "bank_transaction") and
        (is_nil(reference) or receipt_reference(other.reference) in [nil, reference])
    end)
  end

  defp receipt_reference(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      reference -> String.downcase(reference)
    end
  end

  defp receipt_reference(_value), do: nil
end

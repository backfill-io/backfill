# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Preview.References do
  @moduledoc false

  import Ecto.Query

  alias Backfill.{ApprovalSettings, FinancialProposals, Repo}
  alias Backfill.Domains.Finance
  alias Backfill.FinancialProposals.{Deposit, InvoiceImport, InvoicePDF, Payment}
  alias Backfill.Policies.Config

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount,
    BankTransaction,
    Customer,
    Invoice,
    Proposal
  }

  @fields [:id, :name, :slot, :type, :updated_at]

  def accounts(tenant_id) do
    Repo.all(
      from(a in Account,
        where: a.tenant_id == ^tenant_id and a.active,
        select: map(a, ^@fields)
      )
    )
    |> Map.new(&{&1.id, &1})
  end

  def check(ctx, %{kind: :invoice_import} = p, _date) do
    tenant_id = ctx.actor.tenant.id
    input = p.payload

    customer =
      Repo.one(
        from(c in Customer,
          where: c.tenant_id == ^tenant_id and c.id == ^input["customer_id"],
          select: map(c, [:id, :name, :currency, :updated_at])
        )
      )

    with %{currency: currency} <- customer,
         true <- currency in [nil, input["currency"]],
         ids = Enum.map(input["lines"], & &1["account_id"]),
         {:ok, accounts} <- posting_accounts(ctx.accounts, "invoice", ids, "revenue"),
         {:ok, items} <- InvoiceImport.sold_items(tenant_id, input["lines"]),
         true <-
           InvoiceImport.references_digest(customer, accounts, items) ==
             p.result["references_digest"],
         false <- duplicate_invoice?(tenant_id, input["document_number"], p.id),
         :ok <- InvoicePDF.check(p, :preview) do
      {:ok, %{customer: customer, accounts: accounts}, []}
    else
      true -> {:error, :duplicate_invoice}
      {:error, :duplicate_invoice} = duplicate -> duplicate
      _ -> {:error, :stale_invoice_references}
    end
  end

  def check(ctx, %{kind: :bank_category} = p, _date) do
    with %{type: "expense"} = expense <- ctx.accounts[p.payload["expense_account_id"]],
         {:ok, bank} <- bank(ctx, p) do
      {:ok, %{bank: bank, expense: expense}, []}
    else
      nil -> {:error, :invalid_account}
      {:error, _} = error -> error
      _ -> {:error, :invalid_account}
    end
  end

  def check(ctx, %{kind: :journal_entry} = p, _date) do
    references = Enum.map(p.payload["lines"], &ctx.accounts[&1["account_id"]])
    if Enum.all?(references), do: {:ok, references, []}, else: {:error, :invalid_account}
  end

  def check(ctx, %{kind: kind} = p, date) when kind in [:payment, :bank_deposit] do
    input = p.payload
    account_id = input["deposit_account_id"] || input["deposit_to_account_id"]

    with {:ok, bank} <- bank(ctx, p),
         %{slot: slot} when slot != "ar" <- ctx.accounts[account_id],
         {:ok, accounts} <- posting_accounts(ctx.accounts, "payment", [account_id], "asset"),
         true <-
           is_nil(p.result["account_digest"]) or
             p.result["account_digest"] == FinancialProposals.digest(accounts),
         {:ok, invoice, blockers} <- target(ctx, p),
         :ok <- verify_payment(p, invoice, date),
         :ok <- Payment.check_bank_credit(ctx.actor, invoice.customer_id, input),
         :ok <-
           Payment.check_duplicate(
             ctx.actor,
             invoice.customer_id,
             Map.put(input, "payment_date", Date.to_iso8601(date))
           ) do
      {:ok, %{bank: bank, invoice: invoice, accounts: accounts}, blockers}
    else
      {:error, code} when is_atom(code) -> {:error, code}
      _ -> {:error, :stale_payment}
    end
  end

  defp posting_accounts(chart, type, ids, expected) do
    slots = Config.required_slots_for_document_type(type)
    ids = MapSet.new(ids)

    accounts =
      chart
      |> Map.values()
      |> Enum.filter(&(&1.slot in slots or &1.id in ids))
      |> Enum.sort_by(& &1.id)

    if slots -- Enum.map(accounts, & &1.slot) == [] and
         Enum.all?(ids, &match?(%{type: ^expected}, chart[&1])) do
      {:ok, accounts}
    else
      {:error, :invalid_account}
    end
  end

  defp duplicate_invoice?(tenant_id, number, id) do
    source = "invoice-import:" <> id

    Repo.exists?(
      from(i in Invoice,
        where: i.tenant_id == ^tenant_id,
        where:
          (is_nil(i.connection_id) and i.source_system == "ui" and i.source_id == ^source) or
            fragment("lower(btrim(?)) = lower(?)", i.document_number, ^number) or
            fragment("lower(btrim(?->>'document_number')) = lower(?)", i.metadata, ^number)
      )
    )
  end

  defp bank(_, %{kind: :payment}), do: {:ok, nil}

  defp bank(ctx, p) do
    tenant_id = ctx.actor.tenant.id
    input = p.payload

    pair =
      Repo.one(
        from(tx in BankTransaction,
          join: bank in BankAccount,
          on: tx.bank_account_id == bank.id and bank.tenant_id == ^tenant_id,
          where: tx.tenant_id == ^tenant_id and tx.id == ^input["bank_transaction_id"],
          select: {tx, map(bank, [:id, :status, :gl_account_id, :currency, :updated_at])}
        )
      )

    with {%{status: :pending} = tx, %{status: :active} = bank} <- pair,
         true <-
           tx.currency == "USD" and bank.currency == tx.currency and
             bank.id == input["bank_account_id"],
         true <- Decimal.equal?(tx.amount, input["amount"]),
         {:ok, posted, _} <- DateTime.from_iso8601(input["posted_at"]),
         true <- DateTime.compare(tx.posted_at, posted) == :eq,
         true <- unassigned?(tx) and eligible?(p, tx, bank) do
      {:ok,
       %{transaction: Map.take(tx, [:id, :updated_at, :amount, :posted_at, :status]), bank: bank}}
    else
      _ -> {:error, :bank_transaction_changed}
    end
  end

  defp unassigned?(tx) do
    missing = ~w(expense_account_id expense_account_code revenue_account_id revenue_account_code
      transfer_account_id transfer_account_code transfer_pair_id canonical_document_version_id
      reconciled_at excluded_reason)a

    tx.category in [nil, ""] and Enum.all?(missing, &is_nil(Map.fetch!(tx, &1)))
  end

  defp eligible?(%{kind: :bank_category}, tx, _bank) do
    tx.transaction_type in [nil, "", "other", "expense"] and Decimal.negative?(tx.amount)
  end

  defp eligible?(%{kind: :bank_deposit, payload: input}, tx, bank) do
    tx.transaction_type in [nil, "other", "deposit"] and is_nil(tx.vendor_id) and
      is_nil(tx.category) and tx.customer_id in [nil, input["customer_id"]] and
      bank.gl_account_id == input["deposit_to_account_id"] and Decimal.positive?(tx.amount)
  end

  defp target(ctx, %{payload: %{"invoice_id" => id}} = p) do
    with false <- Map.has_key?(p.payload, "invoice_proposal_id"),
         {:ok, invoice} <- current_invoice(ctx.actor, id),
         true <-
           is_nil(p.result["invoice_digest"]) or
             FinancialProposals.digest(invoice) == p.result["invoice_digest"] do
      {:ok, invoice, []}
    else
      _ -> {:error, :invoice_not_ready}
    end
  end

  defp target(ctx, %{payload: %{"invoice_proposal_id" => id}} = p) do
    parent = Deposit.parent(ctx.actor.tenant.id, p.api_client_id, id)

    with %Proposal{} <- parent,
         true <- parent.digest == FinancialProposals.digest(parent.payload),
         true <- p.kind == :bank_deposit or Deposit.linked?(p, parent) do
      input = parent.payload
      # Bind the invoice facts the reviewer saw across import, never an arbitrary
      # newly created invoice with the same total.
      invoice = %{
        parent: id,
        digest: parent.digest,
        customer_id: input["customer_id"],
        customer_name: parent.result["customer_name"],
        document_number: input["document_number"],
        document_date: Date.from_iso8601!(input["document_date"]),
        currency: input["currency"],
        total_amount: Decimal.new(input["total_amount"]),
        balance_due: Decimal.new(input["total_amount"]),
        payment_status: :unpaid
      }

      parent_state(ctx, parent, invoice)
    else
      _ -> {:error, :stale_invoice_dependency}
    end
  end

  defp target(_, _), do: {:error, :missing_invoice}

  defp parent_state(ctx, %{status: :draft} = parent, invoice) do
    cond do
      not MapSet.member?(ctx.selected, parent.id) ->
        {:ok, invoice, [:invoice_not_selected]}

      ApprovalSettings.requires_approval?(ctx.actor.tenant, "invoice") ->
        {:ok, invoice, [:invoice_approval_required]}

      true ->
        {:ok, invoice, []}
    end
  end

  defp parent_state(ctx, %{status: :complete} = parent, invoice) do
    keys = [
      :customer_id,
      :customer_name,
      :currency,
      :document_number,
      :document_date,
      :payment_status
    ]

    with {:ok, current} <- current_invoice(ctx.actor, parent.result["document_id"]),
         true <- Map.take(invoice, keys) == Map.take(current, keys),
         true <-
           Decimal.equal?(current.total_amount, invoice.total_amount) and
             Decimal.equal?(current.balance_due, invoice.balance_due) do
      {:ok, Map.put(invoice, :resolved_id, current.id), []}
    else
      _ -> {:error, :invoice_not_ready}
    end
  end

  defp parent_state(_, _, _), do: {:error, :invoice_not_ready}

  defp current_invoice(actor, id) do
    case Finance.get_canonical_invoice(id, FinancialProposals.opts(actor) ++ [load: [:customer]]) do
      {:ok, %{approval_status: :approved} = invoice} -> {:ok, Payment.invoice_summary(invoice)}
      _ -> {:error, :invoice_not_ready}
    end
  end

  defp verify_payment(p, invoice, date) do
    amount = Decimal.new(p.payload["amount"])
    customer_id = p.payload["customer_id"] || p.result["customer_id"]

    if invoice.customer_id == customer_id and invoice.currency == p.payload["currency"] and
         Payment.valid_date?(date, invoice.document_date) and
         covers?(p.kind, amount, invoice) do
      :ok
    else
      {:error, :invalid_payment}
    end
  end

  defp covers?(:payment, amount, invoice),
    do: Decimal.compare(amount, invoice.balance_due) in [:lt, :eq]

  defp covers?(:bank_deposit, amount, invoice) do
    invoice.payment_status == :unpaid and Decimal.equal?(amount, invoice.total_amount) and
      Decimal.equal?(amount, invoice.balance_due)
  end
end

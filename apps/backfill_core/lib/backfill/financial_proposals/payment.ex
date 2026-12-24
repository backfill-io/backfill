# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Payment do
  @moduledoc "Previews a receipt against an invoice and applies it only after review."

  import Backfill.FinancialProposals, only: [opts: 1, digest: 1, workflow_opts: 3]

  import Ecto.Query

  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.FinancialProposals.{Preview, Submitter}
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{BankAccount, BankTransaction, Payment, Proposal}

  def prepare(actor, input) do
    with {:ok, invoice} <- valid_payment(actor, input, :preview) do
      summary = invoice_summary(invoice)

      {:ok, input,
       %{
         "invoice_digest" => digest(summary),
         "balance_due" => to_string(summary.balance_due),
         "invoice_number" => summary.document_number,
         "customer_id" => invoice.customer_id,
         "customer_name" => summary.customer_name
       }}
    end
  end

  def commit(proposal, actor) do
    input = proposal.payload

    with {:ok, invoice} <- valid_payment(actor, input, :commit),
         :ok <- check_evidence_credit(proposal, actor, invoice.customer_id),
         true <- digest(invoice_summary(invoice)) == proposal.result["invoice_digest"],
         :ok <- Preview.Ledger.check_payment(actor.tenant, proposal) do
      occurred_at = input["payment_date"] <> "T00:00:00Z"

      payload = %{
        "amount" => input["amount"],
        "currency" => input["currency"],
        "status" => "completed",
        "occurred_at" => occurred_at,
        "customer_id" => invoice.customer_id,
        "deposit_to_account_id" => input["deposit_account_id"],
        "reference_number" => input["reference"],
        "invoice_id" => invoice.id,
        "allocations" => [
          %{
            "invoice_id" => invoice.id,
            "amount" => input["amount"],
            "allocated_at" => occurred_at
          }
        ],
        "metadata" => %{
          "allocations" => %{invoice.id => input["amount"]},
          "financial_proposal_id" => proposal.id,
          "customer_name" => proposal.result["customer_name"]
        }
      }

      opts =
        workflow_opts(actor, :apply, proposal.command_key <> ":record")
        |> Keyword.put(:atomic_payment_application?, true)

      with {:ok, %{document_id: id}} <- PaymentWorkflow.process(actor.tenant, payload, opts) do
        {:ok,
         %{
           "document_id" => id,
           "invoice_id" => invoice.id,
           "state" => "recorded",
           "posting" => "processing"
         }}
      end
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  defp check_evidence_credit(%{origin: origin, payload: input}, actor, customer_id)
       when origin in [:api, :operator],
       do: check_bank_credit(actor, customer_id, input)

  defp check_evidence_credit(_, _, _), do: :ok

  # A screenshot is evidence, never permission to duplicate an imported credit.
  # Recheck the same UTC payment day at review and at approval.
  def check_bank_credit(actor, customer_id, %{"deposit_account_id" => gl_account_id} = input) do
    tenant_id = actor.tenant.id
    start = DateTime.new!(Date.from_iso8601!(input["payment_date"]), ~T[00:00:00], "Etc/UTC")
    cutoff = DateTime.add(start, 1, :day)
    amount = Decimal.new(input["amount"])

    match =
      from(tx in BankTransaction,
        join: bank in BankAccount,
        on: tx.bank_account_id == bank.id and bank.tenant_id == ^tenant_id,
        where: tx.tenant_id == ^tenant_id and bank.gl_account_id == ^gl_account_id,
        where: tx.posted_at >= ^start and tx.posted_at < ^cutoff,
        where: tx.amount == ^amount and tx.currency == ^input["currency"],
        where: tx.status in [:pending, :posted, :reconciled],
        where: is_nil(tx.customer_id) or tx.customer_id == ^customer_id
      )

    if Repo.exists?(match), do: {:error, :matching_bank_credit}, else: :ok
  end

  def check_bank_credit(_, _, %{"bank_transaction_id" => _}), do: :ok

  @required ~w(invoice_id deposit_account_id amount currency payment_date)
  @allowed @required ++ ["reference"]

  defp valid_input?(input) when is_map(input) do
    Enum.all?(@required, &is_binary(input[&1])) and
      Enum.all?(input, fn {key, value} -> key in @allowed and is_binary(value) end)
  end

  defp valid_input?(_), do: false

  # A proposed receipt settles an issued invoice. Applying an advance requires
  # a different workflow from recording a payment against receivables.
  def valid_date?(%Date{} = received, %Date{} = issued), do: Date.compare(received, issued) != :lt
  def valid_date?(_, _), do: false

  defp valid_payment(actor, input, mode) do
    query = if mode == :commit, do: [lock: :for_update], else: []

    with true <- valid_input?(input),
         {:ok, invoice} <-
           Finance.get_canonical_invoice(
             input["invoice_id"],
             read_opts(actor) ++ [load: [:customer], query: query]
           ),
         # Settling into receivables would debit and credit the same account.
         {:ok, %{active: true, type: "asset", slot: slot}} when slot != "ar" <-
           Ledger.get_canonical_account(input["deposit_account_id"], read_opts(actor)),
         {:ok, date} <- Date.from_iso8601(input["payment_date"]),
         true <- valid_date?(date, invoice.document_date),
         {amount, ""} <- Decimal.parse(input["amount"]),
         true <- Decimal.positive?(amount),
         true <- input["currency"] == invoice.currency,
         %Decimal{} = balance <- invoice_balance(invoice),
         true <- Decimal.compare(amount, balance) in [:lt, :eq],
         true <- invoice.approval_status == :approved,
         :ok <- check_duplicate(actor, invoice.customer_id, input, mode) do
      {:ok, invoice}
    else
      {:error, :duplicate_payment} = duplicate -> duplicate
      _ -> {:error, :invalid_payment}
    end
  end

  # Proposal-only clients can validate the supplied IDs in their tenant. The
  # enriched preview stays inside the review boundary, never in the API receipt.
  defp read_opts(actor) do
    if Submitter.authorized?(actor),
      do: Keyword.put(opts(actor), :authorize?, false),
      else: opts(actor)
  end

  def identity(customer_id, input) do
    amount = input["amount"] |> Decimal.new() |> Decimal.normalize()
    digest({:payment, customer_id, input["payment_date"], input["currency"], amount})
  end

  def check_duplicate(actor, customer_id, input, mode \\ :preview)
      when mode in [:preview, :commit] do
    # Different invoice locks can protect proposals for the same receipt.
    # Take the staging lock after the invoice lock, then read committed payments
    # in a new statement so an approval that waited sees the winner's payment.
    if mode == :commit do
      :ok = Repo.advisory_xact_lock(actor.tenant.id, identity(customer_id, input))
    end

    amount = Decimal.new(input["amount"])
    date = Date.from_iso8601!(input["payment_date"])
    start = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    finish = DateTime.new!(date, ~T[23:59:59.999999], "Etc/UTC")

    filter = [
      customer_id: customer_id,
      currency: input["currency"],
      amount: amount,
      occurred_at: [greater_than_or_equal: start, less_than_or_equal: finish]
    ]

    with {:ok, payments} <-
           Finance.list_canonical_payments(Keyword.put(read_opts(actor), :query, filter: filter)) do
      if Enum.any?(payments, &(&1.status not in [:void, :voided, "void", "voided"])),
        do: {:error, :duplicate_payment},
        else: :ok
    end
  end

  @doc "Serialize a bank application with proposal approval after locking its invoices."
  def check_bank_application(%Payment{} = payment) do
    date = DateTime.to_date(payment.occurred_at)
    start = DateTime.new!(date, ~T[00:00:00])
    cutoff = DateTime.add(start, 1, :day)

    receipt = %{
      "amount" => Decimal.to_string(payment.amount),
      "currency" => payment.currency,
      "payment_date" => Date.to_iso8601(date)
    }

    :ok = Repo.advisory_xact_lock(payment.tenant_id, identity(payment.customer_id, receipt))

    # A normal payment edit may replace metadata. The completed proposal retains
    # the approved document ID even if the reviewer and bank used different labels.
    prior =
      from(other in Payment,
        join: proposal in Proposal,
        on:
          proposal.tenant_id == ^payment.tenant_id and
            fragment("?->>'document_id' = ?::text", proposal.result, other.id),
        where: proposal.kind == :payment and proposal.status == :complete,
        where: other.tenant_id == ^payment.tenant_id and other.status == :completed,
        where: other.customer_id == ^payment.customer_id and other.id != ^payment.id,
        where: other.currency == ^payment.currency and other.amount == ^payment.amount,
        where: other.occurred_at >= ^start and other.occurred_at < ^cutoff
      )

    if Repo.exists?(prior), do: {:error, :duplicate_payment}, else: :ok
  end

  def invoice_summary(invoice) do
    Map.take(invoice, [
      :id,
      :document_number,
      :customer_id,
      :customer_name,
      :document_date,
      :due_date,
      :currency,
      :total_amount,
      :balance_due,
      :approval_status,
      :payment_status,
      :updated_at
    ])
    |> Map.put(:balance_due, invoice_balance(invoice))
    |> Map.put(
      :customer_name,
      case invoice.customer do
        %{name: name} -> name
        _ -> nil
      end
    )
  end

  def invoice_balance(invoice),
    do: invoice.balance_due || Decimal.sub(invoice.total_amount, invoice.amount_paid || 0)
end

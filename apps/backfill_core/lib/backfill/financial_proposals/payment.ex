# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Payment do
  @moduledoc "Previews a receipt against an invoice and applies it only after review."

  import Backfill.FinancialProposals, only: [opts: 1, digest: 1, workflow_opts: 3]

  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.PaymentWorkflow

  def prepare(actor, input) do
    with {:ok, invoice} <- valid_payment(actor, input) do
      summary = invoice_summary(invoice)

      {:ok, input,
       %{
         "invoice_digest" => digest(summary),
         "balance_due" => to_string(summary.balance_due),
         "invoice_number" => summary.document_number,
         "customer_name" => summary.customer_name
       }}
    end
  end

  def commit(proposal, actor) do
    input = proposal.payload

    with {:ok, invoice} <- valid_payment(actor, input, lock: :for_update),
         true <- digest(invoice_summary(invoice)) == proposal.result["invoice_digest"] do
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
        "metadata" => %{"allocations" => %{invoice.id => input["amount"]}}
      }

      opts =
        workflow_opts(actor, :apply, proposal.command_key <> ":record")
        |> Keyword.put(:atomic_payment_application?, true)

      with {:ok, %{document_id: id}} <- PaymentWorkflow.process(actor.tenant, payload, opts) do
        {:ok, %{"document_id" => id, "state" => "recorded", "posting" => "processing"}}
      end
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  @required ~w(invoice_id deposit_account_id amount currency payment_date)
  @allowed @required ++ ["reference"]

  defp valid_input?(input) when is_map(input) do
    Enum.all?(@required, &is_binary(input[&1])) and
      Enum.all?(input, fn {key, value} -> key in @allowed and is_binary(value) end)
  end

  defp valid_input?(_), do: false

  defp valid_payment(actor, input, query \\ []) do
    with true <- valid_input?(input),
         {:ok, invoice} <-
           Finance.get_canonical_invoice(
             input["invoice_id"],
             opts(actor) ++ [load: [:customer], query: query]
           ),
         {:ok, %{active: true, type: "asset"}} <-
           Ledger.get_canonical_account(input["deposit_account_id"], opts(actor)),
         {:ok, _} <- Date.from_iso8601(input["payment_date"]),
         {amount, ""} <- Decimal.parse(input["amount"]),
         true <- Decimal.positive?(amount),
         true <- input["currency"] == invoice.currency,
         %Decimal{} = balance <- invoice_balance(invoice),
         true <- Decimal.compare(amount, balance) in [:lt, :eq],
         true <- invoice.approval_status == :approved,
         {:ok, payments} <-
           Finance.list_canonical_payments(
             Keyword.put(opts(actor), :query, filter: [customer_id: invoice.customer_id])
           ) do
      duplicate? =
        Enum.any?(payments, fn payment ->
          (payment.status not in [:void, :voided, "void", "voided"] and
             payment.currency == invoice.currency and
             Decimal.equal?(payment.amount, amount) and payment.occurred_at) &&
            Date.to_iso8601(DateTime.to_date(payment.occurred_at)) == input["payment_date"]
        end)

      if duplicate?, do: {:error, :duplicate_payment}, else: {:ok, invoice}
    else
      _ -> {:error, :invalid_payment}
    end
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

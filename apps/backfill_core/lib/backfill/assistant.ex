# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant do
  @moduledoc "Authenticated entry points for the in-app assistant."
  alias Backfill.{Actor, FinancialProposals}
  alias Backfill.Assistant.RecordContext
  alias Backfill.Domains.{Assistant, Banking, Finance, Ledger}

  defdelegate refresh_actor(actor), to: FinancialProposals

  def enabled_actor(actor) do
    with {:ok, actor} <- refresh_actor(actor),
         true <- actor.tenant.assistant_enabled do
      {:ok, actor}
    else
      false -> {:error, :assistant_disabled}
      error -> error
    end
  end

  def opts(actor), do: [actor: actor, tenant: Actor.tenant_id(actor)]

  def history(actor) do
    Assistant.list_conversations(
      Keyword.put(opts(actor), :query, sort: [updated_at: :desc], limit: 30)
    )
  end

  def messages(actor, conversation_id) do
    with {:ok, _} <- Assistant.get_conversation(conversation_id, opts(actor)) do
      Assistant.list_messages(
        Keyword.put(opts(actor), :query,
          filter: [conversation_id: conversation_id],
          sort: [inserted_at: :desc, id: :desc],
          limit: 100
        )
      )
      |> case do
        {:ok, messages} -> {:ok, Enum.reverse(messages)}
        error -> error
      end
    end
  end

  def context(actor, selection) do
    with {:ok, accounts} <- Ledger.list_canonical_accounts(opts(actor)),
         {:ok, record} <- selected_record(actor, selection) do
      compact =
        Enum.map(
          accounts,
          &Map.take(&1, [
            :id,
            :name,
            :code,
            :type,
            :sub_type,
            :active,
            :parent_account_id,
            :currency
          ])
        )

      {:ok,
       %{
         company: actor.tenant.name,
         functional_currency: actor.tenant.functional_currency,
         today: DateTime.now!(actor.tenant.timezone || "Etc/UTC") |> DateTime.to_date(),
         accounts: compact,
         selected_record: record
       }}
    end
  end

  def selected_record(actor, %{"type" => "bank_transaction", "id" => id}) do
    with {:ok, record} <- Banking.get_bank_transaction(id, opts(actor)) do
      {:ok,
       Map.take(record, [
         :id,
         :amount,
         :currency,
         :posted_at,
         :description,
         :merchant_name,
         :bank_account_id,
         :transaction_type,
         :status,
         :expense_account_id,
         :revenue_account_id,
         :transfer_account_id,
         :updated_at
       ])}
    end
  end

  def selected_record(actor, %{"type" => "invoice", "id" => id}) do
    with {:ok, invoice} <-
           Finance.get_canonical_invoice(id, Keyword.put(opts(actor), :load, [:customer])) do
      {:ok, invoice_summary(invoice)}
    end
  end

  def selected_record(actor, %{"type" => "payment", "id" => id}) do
    with {:ok, payment} <-
           Finance.get_canonical_payment(id, Keyword.put(opts(actor), :load, [:customer])) do
      deposit_account =
        case payment.deposit_account_id &&
               Ledger.get_canonical_account(payment.deposit_account_id, opts(actor)) do
          {:ok, account} -> %{id: account.id, name: account.name}
          _ -> nil
        end

      {:ok,
       payment
       |> Map.take([
         :id,
         :source_id,
         :source_system,
         :amount,
         :currency,
         :occurred_at,
         :status,
         :payment_method,
         :payment_method_type,
         :customer_id,
         :invoice_id,
         :deposit_account_id,
         :fee_amount,
         :net_amount,
         :updated_at
       ])
       |> Map.put(:type, "payment")
       |> Map.put(:deposit_account, deposit_account)
       |> Map.put(:customer_name, if(payment.customer, do: payment.customer.name))}
    end
  end

  def selected_record(actor, selection),
    do: RecordContext.selected_record(actor, selection)

  @doc "Validates an assistant category against the account types supported by categorization."
  def category_account_field(actor, %{"account_id" => id, "transaction_type" => type}) do
    case Ledger.get_canonical_account(id, opts(actor)) do
      {:ok, %{active: true} = account} ->
        category_field_for_account(type, account)

      _ ->
        {:error, "Choose an active account available in this company."}
    end
  end

  def category_account_field(_actor, _params),
    do: {:error, "Choose an account and transaction type."}

  @doc "Resolves a category's account field for a chart account already read with the actor."
  def category_field_for_account(type, account) do
    case {type, account.type, account.sub_type, account.slot} do
      {"expense", "expense", _, _} ->
        {:ok, "expense_account_id"}

      {"deposit", "revenue", _, _} ->
        {:ok, "revenue_account_id"}

      {transfer, _, _, slot}
      when transfer in ["transfer_out", "transfer_in"] and slot in ["bank", "credit_card"] ->
        {:ok, "transfer_account_id"}

      {transfer, "asset", "bank", _} when transfer in ["transfer_out", "transfer_in"] ->
        {:ok, "transfer_account_id"}

      {transfer, "liability", "credit_card", _}
      when transfer in ["transfer_out", "transfer_in"] ->
        {:ok, "transfer_account_id"}

      {transfer, _, _, _} when transfer in ["transfer_out", "transfer_in"] ->
        {:error, "Transfer suggestions must use a bank or credit-card account."}

      _ ->
        {:error,
         "Expense suggestions must use an expense account; deposits must use an income account. Ask for a new category suggestion."}
    end
  end

  defdelegate invoice_summary(invoice), to: FinancialProposals.Payment
  defdelegate invoice_balance(invoice), to: FinancialProposals.Payment

  def error_message(:assistant_disabled), do: "An administrator can enable chat in Settings → AI."
  def error_message(:interrupted_stream), do: "The response was interrupted. You can retry."
  def error_message(reason), do: FinancialProposals.error_message(reason)
end

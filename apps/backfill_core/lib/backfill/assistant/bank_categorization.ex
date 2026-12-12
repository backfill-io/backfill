# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.BankCategorization do
  @moduledoc """
  Categorizes pending register transactions without posting them to the ledger.
  Commands runs the scoped reads, updates and receipt in the same transaction.
  """
  alias Backfill.Assistant
  alias Backfill.Domains.{Banking, Ledger}

  @transfers ~w(transfer_in transfer_out)
  @expense_subtypes ~w(credit_card_charge bank_fee refund credit_card_credit)
  @assigned_fields ~w(expense_account_id revenue_account_id transfer_account_id
                      expense_account_code revenue_account_code transfer_account_code)a

  def assigned?(transaction),
    do: Enum.any?(@assigned_fields, &(Map.get(transaction, &1) not in [nil, ""]))

  def apply(actor, %{"bank_account_id" => id, "transactions" => rows} = input)
      when is_list(rows) and length(rows) in 1..25 do
    opts = Assistant.opts(actor)
    transaction_ids = Enum.map(rows, & &1["transaction_id"])

    with :ok <- distinct_ids(transaction_ids),
         {:ok, bank} <- fetch_bank(id, opts),
         {:ok, transactions} <-
           Banking.list_bank_transactions_for_account(
             bank.id,
             Keyword.put(opts, :query, locked_ids(transaction_ids, :for_update))
           ),
         {:ok, accounts} <-
           Ledger.list_canonical_accounts(
             Keyword.put(
               opts,
               :query,
               locked_ids(Enum.map(rows, & &1["account_id"]), "FOR SHARE")
             )
           ),
         {:ok, outcomes} <-
           categorize_rows(rows, by_id(transactions), by_id(accounts), bank, opts) do
      categorized = Enum.count(outcomes, &(&1["status"] == "categorized"))

      {:ok, input,
       %{
         "state" => if(categorized > 0, do: "saved", else: "unchanged"),
         "bank_account_id" => bank.id,
         "bank_account_name" => bank.name,
         "categorized_count" => categorized,
         "skipped_count" => length(outcomes) - categorized,
         "transactions" => outcomes
       }}
    end
  end

  def apply(_, _), do: {:error, "Choose between 1 and 25 transactions from one bank account."}

  defp fetch_bank(id, opts) do
    case Banking.get_bank_account(id, Keyword.put(opts, :query, lock: "FOR SHARE")) do
      {:ok, %{} = bank} -> {:ok, bank}
      _ -> {:error, "Choose a bank account you can access in this company."}
    end
  end

  defp distinct_ids(ids) do
    if length(Enum.uniq(ids)) == length(ids),
      do: :ok,
      else: {:error, "Include each transaction only once per batch."}
  end

  defp locked_ids(ids, lock) do
    # Malformed ids behave like unknown ids without aborting the other rows.
    ids = Enum.filter(ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))
    [filter: [id: [in: ids]], sort: [id: :asc], lock: lock]
  end

  defp by_id(records), do: Map.new(records, &{&1.id, &1})

  defp categorize_rows(rows, transactions, accounts, bank, opts) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, results} ->
      transaction = transactions[row["transaction_id"]]
      account = accounts[row["account_id"]]

      case categorize(transaction, account, row, bank, opts) do
        {:ok, result} ->
          {:cont, {:ok, [result | results]}}

        {:skip, reason} ->
          result = skipped(transaction, row["transaction_id"], reason)
          {:cont, {:ok, [result | results]}}

        # On persistence failure Commands rolls back the entire batch and its receipt.
        {:error, _reason} ->
          {:halt, {:error, "Could not save this batch. No categories in this batch were saved."}}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp skipped(nil, id, reason),
    do: %{"transaction_id" => id, "status" => "skipped", "reason" => reason}

  defp skipped(transaction, id, reason),
    do: Map.put(skipped(nil, id, reason), "description", description(transaction))

  defp categorize(nil, _, _, _, _), do: {:skip, "Transaction not found in this bank account."}

  defp categorize(transaction, account, row, bank, opts) do
    with :ok <- eligible(transaction, row["updated_at"]),
         {:ok, field} <- category_field(account, row["transaction_type"], bank),
         {:ok, type} <-
           transaction_type(transaction.transaction_type, row["transaction_type"], bank),
         :ok <- check_direction(type, transaction.amount, bank),
         attrs = %{
           "transaction_type" => type,
           field => account.id,
           String.replace_suffix(field, "_id", "_code") => account.code
         },
         {:ok, updated} <- Banking.categorize_bank_transaction(transaction, attrs, opts) do
      {:ok,
       %{
         "transaction_id" => updated.id,
         "status" => "categorized",
         "description" => description(updated),
         "account_name" => account.name,
         "account_id" => account.id,
         "transaction_type" => updated.transaction_type
       }}
    end
  end

  defp description(transaction) do
    transaction.raw_description || transaction.description || transaction.merchant_name ||
      "Bank transaction"
  end

  defp eligible(transaction, timestamp) do
    cond do
      transaction.status != :pending || transaction.canonical_document_version_id ->
        {:skip, "Only pending, unposted transactions can be categorized."}

      transaction.transfer_pair_id ||
          transaction.transaction_type in ~w(bill_payment invoice_payment) ->
        {:skip, "This transaction is associated with a transfer or payment workflow."}

      assigned?(transaction) ->
        {:skip, "A category or transfer account is already assigned."}

      timestamp != DateTime.to_iso8601(transaction.updated_at) ->
        {:skip, "This transaction changed. Read it again before categorizing."}

      true ->
        :ok
    end
  end

  defp category_field(%{active: true, id: id}, _, %{gl_account_id: id}),
    do: {:skip, "Choose a category other than the funding account."}

  defp category_field(%{active: true} = account, type, _) do
    case Assistant.category_field_for_account(type, account) do
      {:error, reason} -> {:skip, reason}
      result -> result
    end
  end

  defp category_field(_, _, _), do: {:skip, "Choose an active chart account in this company."}

  # Preserve the bank-feed subtype where it determines how a future posting is made.
  defp transaction_type("credit_card_payment", requested, bank) do
    direction = if bank.account_type == "credit_card", do: "transfer_in", else: "transfer_out"

    if requested == direction,
      do: {:ok, "credit_card_payment"},
      else: {:skip, "Keep the direction and transfer account type of this card payment."}
  end

  defp transaction_type(current, requested, _)
       when current in @transfers and requested != current,
       do: {:skip, "Keep the direction and transfer account type of this transaction."}

  defp transaction_type(current, "deposit", _) when current in ["refund", "credit_card_credit"],
    do: {:skip, "A refund requires an expense category."}

  defp transaction_type(current, "expense", _) when current in @expense_subtypes,
    do: {:ok, current}

  defp transaction_type(_, requested, _), do: {:ok, requested}

  defp check_direction(type, amount, bank) do
    inflow? =
      type in ["deposit", "transfer_in", "refund", "credit_card_credit"] or
        (type == "credit_card_payment" and bank.account_type == "credit_card")

    case {inflow?, Decimal.compare(amount, 0)} do
      {true, :gt} -> :ok
      {false, :lt} -> :ok
      {true, _} -> {:skip, "This categorization requires an incoming amount."}
      {false, _} -> {:skip, "This categorization requires an outgoing amount."}
    end
  end
end

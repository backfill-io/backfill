# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.BankFeed do
  @moduledoc "Actor-scoped bank account lookup and paginated reads of an account's register."

  alias Ash.Query
  alias Backfill.Assistant
  alias Backfill.Assistant.BankCategorization
  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.BankAccount
  require Query

  @page_size 25
  @account_fields ~w(id institution_name name mask account_type currency status)a
  @transaction_fields ~w(id bank_account_id posted_at amount currency merchant_name description
    category transaction_type status expense_account_id expense_account_code revenue_account_id
    revenue_account_code transfer_account_id transfer_account_code transfer_pair_id
    canonical_document_version_id updated_at)a

  def find_accounts(actor, input) do
    term = String.trim(input["query"] || "")

    query =
      BankAccount
      |> Query.filter(
        fragment(
          "strpos(lower(concat_ws(' ', ?, ?, ?)), lower(?::text))",
          institution_name,
          name,
          mask,
          ^term
        ) > 0
      )
      |> Query.sort(name: :asc, id: :asc)
      |> Query.select(@account_fields)
      |> Query.limit(@page_size + 1)

    with {:ok, accounts} <-
           Banking.list_bank_accounts(Keyword.put(Assistant.opts(actor), :query, query)) do
      if length(accounts) > @page_size do
        {:error,
         "Too many bank accounts match. Narrow the search by name, institution or last four digits."}
      else
        {:ok, %{bank_accounts: Enum.map(accounts, &Map.take(&1, @account_fields))}}
      end
    end
  end

  def list_transactions(actor, %{"bank_account_id" => id} = input) do
    opts = Assistant.opts(actor)
    status = input["status"] || "pending"
    filter = if status == "all", do: [], else: [status: status]

    query = [
      filter: filter,
      sort: [posted_at: :desc, id: :asc],
      select: [:raw_description | @transaction_fields]
    ]

    page = [limit: @page_size, count: true]
    page = if cursor = input["cursor"], do: Keyword.put(page, :after, cursor), else: page

    with {:ok, account} <- Banking.get_bank_account(id, opts),
         {:ok, page} <-
           Banking.list_bank_transactions_for_account(
             account.id,
             Keyword.merge(opts, query: query, page: page)
           ) do
      {:ok,
       %{
         bank_account_id: account.id,
         total: page.count,
         transactions: Enum.map(page.results, &transaction_summary/1),
         next_cursor: if(page.more?, do: List.last(page.results).__metadata__.keyset)
       }}
    end
  end

  defp transaction_summary(transaction) do
    description =
      if transaction.description in [nil, "", transaction.merchant_name],
        do: transaction.raw_description || transaction.description,
        else: transaction.description

    transaction
    |> Map.take(@transaction_fields)
    |> Map.delete(:category)
    |> Map.put(:category_label, transaction.category)
    |> Map.put(:category_assigned, BankCategorization.assigned?(transaction))
    |> Map.put(:description, description)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Banking.ReconciliationReport do
  @moduledoc "Reads a reconciliation and its statement details for the screen and PDF."

  alias Ash.Query
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.Banking
  alias Backfill.Ledger.Reports.Reconciliation, as: LedgerReport
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.BankReconciliation

  require Query

  def list_completed(tenant_id, actor) do
    query =
      visible_reports(tenant_id, actor)
      |> Query.filter(status == "completed")
      |> Query.sort(completed_at: :desc, id: :asc)

    Banking.list_bank_reconciliations(
      tenant: tenant_id,
      actor: actor,
      authorize?: true,
      query: query
    )
  end

  def read(tenant_id, actor, id) do
    opts = [
      tenant: tenant_id,
      actor: actor,
      authorize?: true,
      query: visible_reports(tenant_id, actor)
    ]

    with {:ok, reconciliation} <- Banking.get_bank_reconciliation(id, opts),
         {:ok, data} <- statement_data(tenant_id, actor, reconciliation) do
      {:ok,
       %{
         id: reconciliation.id,
         account_name: data.account.name,
         statement_start_date: reconciliation.statement_start_date,
         statement_end_date: reconciliation.statement_end_date,
         statement_currency: reconciliation.statement_currency,
         statement_balance: data.statement_balance,
         cleared_transactions: data.cleared,
         outstanding_transactions: data.outstanding,
         cleared_total: data.cleared_total,
         missing_count: Map.get(data, :missing_count, 0),
         summary: summary(reconciliation, data),
         difference: data.difference,
         balanced?: balanced?(reconciliation, data.difference),
         adjustment_je_id: reconciliation.adjustment_je_id,
         completed_at: reconciliation.completed_at
       }}
    end
  rescue
    UnresolvedCurrencyError -> {:error, :unresolved_currency}
  end

  defp visible_reports(tenant_id, actor) do
    if Permissions.permitted_in_tenant?(actor, tenant_id, "banking:read") do
      Query.load(BankReconciliation, [:gl_account, :bank_account])
    else
      BankReconciliation
      |> Query.filter(is_nil(bank_account_id))
      |> Query.load(:gl_account)
    end
  end

  defp statement_data(tenant_id, actor, %{bank_account_id: id} = reconciliation)
       when is_binary(id) do
    case reconciliation.bank_account do
      %{id: ^id} = account -> feed_statement(tenant_id, actor, reconciliation, account)
      _ -> {:error, :missing_account}
    end
  end

  defp statement_data(tenant_id, actor, %{gl_account: %{id: _} = account} = reconciliation) do
    with {:ok, data} <- LedgerReport.generate(tenant_id, actor, reconciliation) do
      {:ok, Map.put(data, :account, account)}
    end
  end

  defp statement_data(_tenant_id, _actor, _reconciliation), do: {:error, :missing_account}

  defp summary(%{bank_account_id: nil}, data) do
    [
      {"Opening Balance", data.opening},
      {"+ Cleared Items", data.cleared_total},
      {"= Cleared Balance", data.cleared_balance},
      {"Statement Balance", data.statement_balance}
    ]
  end

  defp summary(reconciliation, data) do
    [
      {"Statement Balance", data.statement_balance},
      {"Book Balance", reconciliation.ending_book_balance},
      {"Fees", reconciliation.fee_amount}
    ]
  end

  defp balanced?(_reconciliation, nil), do: nil
  defp balanced?(%{bank_account_id: nil}, difference), do: Decimal.eq?(difference, 0)

  defp balanced?(reconciliation, _difference),
    do: CurrencyReconciliation.balanced?(reconciliation)

  # Feed reconciliations persist the IDs of selected bank transactions. The
  # amount and memo on each row come from the current transaction record.
  defp feed_statement(tenant_id, actor, reconciliation, account) do
    opts = [actor: actor, authorize?: true, tenant: tenant_id]
    ids = Enum.uniq(reconciliation.reconciled_transaction_ids || [])

    with {:ok, transactions} <- cleared_transactions(account.id, ids, opts) do
      cleared = Enum.map(transactions, &report_row/1)
      missing_count = length(ids) - length(cleared)

      {:ok,
       %{
         account: account,
         cleared: cleared,
         outstanding: nil,
         missing_count: missing_count,
         cleared_total: cleared_total(cleared, missing_count, reconciliation.statement_currency),
         statement_balance: reconciliation.statement_ending_balance,
         difference: reconciliation.difference
       }}
    end
  end

  defp cleared_transactions(_account_id, [], _opts), do: {:ok, []}

  defp cleared_transactions(account_id, ids, opts) do
    query = [
      filter: [id: [in: ids]],
      select: [:id, :source_id, :posted_at, :description, :merchant_name, :amount, :currency],
      sort: [posted_at: :asc, id: :asc]
    ]

    Banking.list_bank_transactions_for_account(account_id, Keyword.put(opts, :query, query))
  end

  defp report_row(transaction) do
    memo =
      Enum.find(
        [transaction.description, transaction.merchant_name, transaction.source_id],
        &(&1 not in [nil, ""])
      )

    %{
      entry_id: transaction.id,
      source_id: transaction.source_id,
      entry_date: DateTime.to_date(transaction.posted_at),
      entry_memo: memo,
      line_memo: nil,
      amount: transaction.amount,
      currency: transaction.currency
    }
  end

  defp cleared_total(_cleared, missing_count, _currency) when missing_count > 0, do: nil

  defp cleared_total(cleared, _missing_count, currency) do
    Enum.reduce_while(cleared, Decimal.new(0), fn
      %{currency: ^currency, amount: amount}, total -> {:cont, Decimal.add(total, amount)}
      _, _total -> {:halt, nil}
    end)
  end
end

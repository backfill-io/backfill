# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Accounts.Data do
  @moduledoc """
  Data loading and serialization helpers for the accounts API controller.
  """

  import Ash.Query

  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Resources.Finance.Account

  def account_query(type_filter, active_filter, sort, pagination) do
    Account
    |> filter(active == ^active_filter)
    |> filter_type(type_filter)
    |> select([:id, :code, :name, :type, :active])
    |> sort(stable_sort(sort))
    |> offset(pagination.offset)
    |> limit(pagination.limit)
  end

  defp filter_type(query, nil), do: query
  defp filter_type(query, type), do: filter(query, type == ^type)

  defp stable_sort(sort) do
    # The API sorts missing values like empty strings. Break remaining ties
    # by the original code order and then by UUID for accounts without codes.
    sort
    |> Enum.map(fn
      {field, :asc} -> {field, :asc_nils_first}
      {field, :desc} -> {field, :desc_nils_last}
    end)
    |> Enum.concat(code: :asc, id: :asc)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  def serialize_accounts(accounts, tenant_id, as_of_date) do
    balances = AccountBalance.balances_as_of(tenant_id, accounts, as_of_date)
    Enum.map(accounts, &serialize_account(&1, balances))
  end

  def serialize_show(account, tenant_id) do
    [record] = serialize_accounts([account], tenant_id, Date.utc_today())
    put_in(record, ["data", "description"], account.description)
  end

  defp serialize_account(account, balances) do
    balance = Map.get(balances, account.id, Decimal.new(0))

    %{
      "id" => account.id,
      "object" => "account",
      "data" => %{
        "code" => account.code,
        "name" => account.name,
        "account_type" => to_string(account.type),
        "is_active" => account.active,
        "normal_balance" => normal_balance(account.type),
        "balance" => balance && Decimal.to_string(balance)
      }
    }
  end

  def parse_date(nil), do: {:ok, Date.utc_today()}

  def parse_date(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, {:invalid_payload, %{as_of_date: "invalid date format, expected YYYY-MM-DD"}}}
    end
  end

  def parse_date(_date), do: {:error, {:invalid_payload, %{as_of_date: "must be a string"}}}

  def parse_boolean(nil, default), do: {:ok, default}
  def parse_boolean("true", _default), do: {:ok, true}
  def parse_boolean("false", _default), do: {:ok, false}

  def parse_boolean(_, _default),
    do: {:error, {:invalid_payload, %{active: "must be true or false"}}}

  defp normal_balance(type) do
    if AccountBalance.debit_normal?(type), do: "debit", else: "credit"
  end
end

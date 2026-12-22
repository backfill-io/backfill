# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.TransactionTransformer do
  @moduledoc """
  Transforms Stripe Financial Connections accounts and transactions.
  """

  alias Backfill.Money.Currency

  @doc """
  Transforms a Stripe Financial Connections transaction into a bank transaction
  payload.
  """
  def to_bank_transaction(fc_transaction, bank_account_id, opts \\ []) do
    currency =
      (fc_transaction["currency"] || Keyword.fetch!(opts, :currency))
      |> Currency.normalize_code!()

    amount = normalize_amount(fc_transaction, currency)
    description = fc_transaction["description"] || ""
    account_type = Keyword.get(opts, :account_type, "checking")
    transaction_type = detect_transaction_type(amount, description, account_type)

    %{
      "source_id" => fc_transaction["id"],
      "source_system" => "stripe_financial_connections",
      "bank_account_id" => bank_account_id,
      "amount" => amount,
      "currency" => currency,
      "posted_at" => parse_timestamp(fc_transaction, "transacted_at"),
      "description" => description,
      "raw_description" => description,
      "merchant_name" => extract_merchant(description),
      "category" => fc_transaction["category"],
      "transaction_type" => transaction_type,
      "status" => map_status(fc_transaction["status"]),
      "metadata" => build_metadata(fc_transaction, transaction_type)
    }
    |> reject_nil_values()
  end

  @doc """
  Transforms a batch of Stripe Financial Connections transactions.
  """
  def to_bank_transactions(fc_transactions, bank_account_id, opts \\ [])
      when is_list(fc_transactions) do
    Enum.map(fc_transactions, &to_bank_transaction(&1, bank_account_id, opts))
  end

  @doc """
  Transforms a Stripe Financial Connections account into a bank account payload.
  """
  def to_bank_account(fc_account, opts \\ []) do
    {:ok, currency} = account_currency(fc_account)

    %{
      "source_id" => fc_account["id"],
      "source_system" => "stripe_financial_connections",
      "tenant_id" => Keyword.fetch!(opts, :tenant_id),
      "institution_name" =>
        fc_account["institution_name"] || get_in(fc_account, ["institution", "name"]),
      "institution_id" =>
        fc_account["institution_id"] || get_in(fc_account, ["institution", "id"]),
      "name" => fc_account["display_name"] || fc_account["last4"],
      "mask" => fc_account["last4"],
      "account_type" => map_account_type(fc_account["subcategory"]),
      "currency" => currency,
      "current_balance" => normalize_balance(fc_account, "current", currency),
      "available_balance" => normalize_balance(fc_account, "available", currency),
      "balance_as_of" => parse_balance_timestamp(fc_account),
      "gl_account_id" => Keyword.get(opts, :gl_account_id),
      "status" => map_account_status(fc_account["status"]),
      "metadata" => %{
        "fc_account_id" => fc_account["id"],
        "category" => fc_account["category"],
        "subcategory" => fc_account["subcategory"],
        "permissions" => fc_account["permissions"],
        "ownership_refresh" => fc_account["ownership_refresh"],
        "balance_refresh" => fc_account["balance_refresh"],
        "transaction_refresh" => fc_account["transaction_refresh"]
      }
    }
    |> reject_nil_values()
  end

  defp normalize_amount(%{"amount" => amount}, currency) when is_integer(amount),
    do: Currency.minor_units_to_major!(amount, currency)

  defp normalize_amount(_, _currency), do: Decimal.new(0)

  defp normalize_balance(fc_account, balance_type, currency) do
    case get_in(fc_account, ["balance", balance_type]) do
      amounts when is_map(amounts) ->
        amount = Map.get(amounts, String.downcase(currency)) || Map.get(amounts, currency)

        if is_integer(amount) do
          Currency.minor_units_to_major!(amount, currency)
        end

      _ ->
        nil
    end
  end

  @doc "Returns the account currency when Stripe has supplied balance data."
  def account_currency(fc_account) do
    case get_in(fc_account, ["balance", "current"]) do
      amounts when is_map(amounts) and map_size(amounts) == 1 ->
        Currency.normalize_code(amounts |> Map.keys() |> List.first())

      amounts when is_map(amounts) ->
        if map_size(amounts) == 0,
          do: {:error, :currency_unavailable},
          else: {:error, :multiple_account_currencies}

      _ ->
        {:error, :currency_unavailable}
    end
  end

  defp parse_timestamp(data, field) do
    case Map.get(data, field) do
      ts when is_integer(ts) -> DateTime.from_unix!(ts)
      _ -> nil
    end
  end

  defp parse_balance_timestamp(fc_account) do
    case get_in(fc_account, ["balance_refresh", "last_attempted_at"]) do
      ts when is_integer(ts) -> DateTime.from_unix!(ts)
      _ -> nil
    end
  end

  # Stripe FC "posted" means bank-cleared; in Backfill, imported transactions
  # start pending review/categorization.
  defp map_status("void"), do: "excluded"
  defp map_status(_), do: "pending"

  defp map_account_status("active"), do: "active"
  defp map_account_status("inactive"), do: "inactive"
  defp map_account_status("disconnected"), do: "inactive"
  defp map_account_status(_), do: "active"

  def map_account_type("checking"), do: "checking"
  def map_account_type("savings"), do: "savings"
  def map_account_type("credit_card"), do: "credit_card"
  def map_account_type("line_of_credit"), do: "line_of_credit"
  def map_account_type("mortgage"), do: "loan"
  def map_account_type("other"), do: "other"
  def map_account_type(_), do: "other"

  defp detect_transaction_type(amount, description, account_type) do
    desc_lower = String.downcase(description || "")
    amount_direction = Decimal.compare(amount, 0)

    cond do
      transfer_description?(desc_lower) ->
        transfer_transaction_type(amount_direction)

      fee_description?(desc_lower) ->
        "bank_fee"

      positive_refund_description?(desc_lower, amount_direction) ->
        "refund"

      card_payment_description?(desc_lower) ->
        "credit_card_payment"

      true ->
        fallback_transaction_type(account_type, amount_direction)
    end
  end

  defp transfer_description?(description),
    do: String.contains?(description, ["transfer", "xfer", "ach"])

  defp transfer_transaction_type(:gt), do: "transfer_in"
  defp transfer_transaction_type(_direction), do: "transfer_out"

  defp fee_description?(description) do
    String.contains?(description, ["fee", "service charge", "monthly maintenance", "overdraft"])
  end

  defp positive_refund_description?(description, :gt) do
    String.contains?(description, ["refund", "rebate", "credit adjustment"])
  end

  defp positive_refund_description?(_description, _direction), do: false

  defp card_payment_description?(description) do
    String.contains?(description, ["payment", "autopay"]) and
      String.contains?(description, ["card", "amex", "visa", "mastercard", "discover"])
  end

  defp fallback_transaction_type("credit_card", :lt), do: "credit_card_charge"
  defp fallback_transaction_type("credit_card", _direction), do: "refund"
  defp fallback_transaction_type(_account_type, :gt), do: "deposit"
  defp fallback_transaction_type(_account_type, _direction), do: "expense"

  defp extract_merchant(nil), do: nil

  defp extract_merchant(description) do
    description
    |> String.split(~r/[\s]{2,}|\*|#/)
    |> List.first()
    |> case do
      nil -> nil
      s -> String.trim(s)
    end
  end

  defp build_metadata(fc_transaction, transaction_type) do
    %{
      "fc_transaction_id" => fc_transaction["id"],
      "fc_account_id" => fc_transaction["account"],
      "fc_transaction_type" => transaction_type,
      "fc_category" => fc_transaction["category"],
      "status_transitions" => fc_transaction["status_transitions"],
      "transaction_refresh" => fc_transaction["transaction_refresh"]
    }
  end

  defp reject_nil_values(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end
end

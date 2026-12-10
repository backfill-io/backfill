# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Banking.Validations.StatementAmount do
  @moduledoc "Validates reconciliation amounts before conversion or posting."
  use Ash.Resource.Validation

  alias Ash.Changeset
  alias Ash.Error.Changes.InvalidAttribute
  alias Backfill.Money.Currency

  # The persisted functional statement, book balance and difference are numeric(20,4).
  @balance_limit Decimal.new("10000000000000000")
  @snapshot_amounts [
    statement_ending_balance: :statement_currency,
    functional_statement_ending_balance: :functional_currency,
    functional_ending_book_balance: :functional_currency,
    functional_difference: :functional_currency
  ]

  @impl true
  def validate(changeset, _opts, _context) do
    Enum.reduce_while(@snapshot_amounts, :ok, fn {field, currency_field}, :ok ->
      amount = Changeset.get_attribute(changeset, field)
      currency = Changeset.get_attribute(changeset, currency_field)

      case cast(amount, currency, field) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc "Casts a complete finite amount and checks that it is exact in the currency's minor units."
  def cast(value, currency, field \\ :statement_ending_balance) do
    with {:ok, %Decimal{coef: coef} = amount} when is_integer(coef) <- Decimal.cast(value),
         {:ok, places} <- Currency.exponent(currency) do
      cond do
        field not in [:adjustment_amount, :target_balance] and
            Decimal.gte?(Decimal.abs(amount), @balance_limit) ->
          invalid(
            field,
            "Reconciliation balances can have at most 16 digits before the decimal point."
          )

        not Decimal.equal?(amount, Decimal.round(amount, places)) ->
          invalid(field, "#{currency} amounts can have at most #{places} decimal places.")

        true ->
          {:ok, amount}
      end
    else
      _ when field == :target_balance -> invalid(field, "Enter a valid target balance.")
      _ -> invalid(field, "Enter a valid amount for the statement currency.")
    end
  end

  defp invalid(field, message),
    do: {:error, InvalidAttribute.exception(field: field, message: message)}
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.Formatting do
  @moduledoc """
  Shared formatting helpers for dates, times, currency, and other display values.

  Import this module in your LiveView or use individual functions:

      use BackfillWeb, :live_view
      import BackfillWeb.Helpers.Formatting

  Or in templates:

      {Formatting.format_date(@date)}
  """

  alias Backfill.Money.Currency, as: MoneyCurrency

  @default_nil_placeholder "—"

  # Date Formatting

  @doc """
  Formats a date for display.

  ## Examples

      iex> format_date(~D[2024-01-15])
      "Jan 15, 2024"

      iex> format_date(nil)
      "—"
  """
  def format_date(value, opts \\ [])

  def format_date(nil, opts) do
    Keyword.get(opts, :nil_placeholder, @default_nil_placeholder)
  end

  def format_date(%Date{} = date, _opts) do
    Calendar.strftime(date, "%b %d, %Y")
  end

  def format_date(%DateTime{} = dt, opts) do
    dt |> DateTime.to_date() |> format_date(opts)
  end

  def format_date(%NaiveDateTime{} = ndt, opts) do
    ndt |> NaiveDateTime.to_date() |> format_date(opts)
  end

  def format_date(_, opts) do
    Keyword.get(opts, :nil_placeholder, @default_nil_placeholder)
  end

  @doc """
  Formats a date for HTML date input (ISO8601 format).

  ## Examples

      iex> format_date_input(~D[2024-01-15])
      "2024-01-15"

      iex> format_date_input(nil)
      ""
  """
  def format_date_input(nil), do: ""
  def format_date_input(%Date{} = date), do: Date.to_iso8601(date)
  def format_date_input(%DateTime{} = dt), do: dt |> DateTime.to_date() |> Date.to_iso8601()

  def format_date_input(%NaiveDateTime{} = ndt),
    do: ndt |> NaiveDateTime.to_date() |> Date.to_iso8601()

  def format_date_input(_), do: ""

  # DateTime Formatting

  @doc """
  Formats a datetime for display.

  ## Options

    * `:format` - `:short` (default), `:long`, or `:time_only`
    * `:nil_placeholder` - string to show for nil values (default: "—")

  ## Examples

      iex> format_datetime(~U[2024-01-15 14:30:00Z])
      "Jan 15, 2024 14:30"

      iex> format_datetime(~U[2024-01-15 14:30:00Z], format: :long)
      "Jan 15, 2024 02:30 PM"
  """
  def format_datetime(value, opts \\ [])

  def format_datetime(nil, opts) do
    Keyword.get(opts, :nil_placeholder, @default_nil_placeholder)
  end

  def format_datetime(%DateTime{} = dt, opts) do
    format = Keyword.get(opts, :format, :short)
    do_format_datetime(dt, format)
  end

  def format_datetime(%NaiveDateTime{} = ndt, opts) do
    format = Keyword.get(opts, :format, :short)
    do_format_datetime(ndt, format)
  end

  def format_datetime(_, opts) do
    Keyword.get(opts, :nil_placeholder, @default_nil_placeholder)
  end

  defp do_format_datetime(dt, :short), do: Calendar.strftime(dt, "%b %d, %Y %H:%M")
  defp do_format_datetime(dt, :long), do: Calendar.strftime(dt, "%b %d, %Y %I:%M %p")
  defp do_format_datetime(dt, :time_only), do: Calendar.strftime(dt, "%H:%M")
  defp do_format_datetime(dt, :iso), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")

  @doc """
  Formats a datetime as a relative time (e.g., "2 hours ago").

  ## Examples

      iex> format_relative(DateTime.add(DateTime.utc_now(), -3600, :second))
      "1 hour ago"
  """
  def format_relative(nil), do: @default_nil_placeholder

  def format_relative(%DateTime{} = dt) do
    now = DateTime.utc_now()
    diff = DateTime.diff(now, dt, :second)
    format_time_diff(diff)
  end

  def format_relative(%NaiveDateTime{} = ndt) do
    now = NaiveDateTime.utc_now()
    diff = NaiveDateTime.diff(now, ndt, :second)
    format_time_diff(diff)
  end

  defp format_time_diff(diff) when diff < 60, do: "just now"
  defp format_time_diff(diff) when diff < 3600, do: "#{div(diff, 60)} min ago"
  defp format_time_diff(diff) when diff < 86400, do: "#{div(diff, 3600)} hours ago"
  defp format_time_diff(diff) when diff < 604_800, do: "#{div(diff, 86400)} days ago"
  defp format_time_diff(_diff), do: "over a week ago"

  # Currency Formatting

  @doc """
  Formats an amount as currency.

  ## Options

    * `:symbol` - override the currency symbol (default: derived from currency code)
    * `:show_sign` - show +/- for positive/negative amounts (default: false)

  ## Examples

      iex> format_currency(Decimal.new("1234.56"), "USD")
      "$1,234.56"

      iex> format_currency(Decimal.new("-50.00"), "USD")
      "-$50.00"
  """
  def format_currency(amount, currency, opts \\ [])

  def format_currency(nil, _currency, _opts), do: @default_nil_placeholder

  def format_currency(amount, currency, opts) when is_binary(amount) do
    case Decimal.parse(amount) do
      {decimal, _} -> format_currency(decimal, currency, opts)
      :error -> @default_nil_placeholder
    end
  end

  def format_currency(amount, currency, opts) when is_integer(amount) do
    format_currency(Decimal.new(amount), currency, opts)
  end

  def format_currency(amount, currency, opts) when is_float(amount) do
    format_currency(Decimal.from_float(amount), currency, opts)
  end

  def format_currency(%Decimal{} = amount, currency, opts) do
    case MoneyCurrency.normalize_code(currency) do
      {:ok, currency} ->
        exponent = MoneyCurrency.exponent!(currency)
        symbol = Keyword.get(opts, :symbol) || currency_symbol(currency)
        is_negative = Decimal.negative?(amount)

        formatted =
          amount
          |> Decimal.abs()
          |> Decimal.round(exponent, :half_even)
          |> Decimal.to_string(:normal)
          |> add_thousands_separator(exponent)

        sign =
          cond do
            is_negative -> "-"
            Keyword.get(opts, :show_sign, false) and Decimal.compare(amount, 0) == :gt -> "+"
            true -> ""
          end

        "#{sign}#{symbol}#{formatted}"

      {:error, _error} ->
        "Unknown currency"
    end
  end

  defp currency_symbol("USD"), do: "$"
  defp currency_symbol("EUR"), do: "€"
  defp currency_symbol("GBP"), do: "£"
  defp currency_symbol("JPY"), do: "¥"
  defp currency_symbol("CAD"), do: "C$"
  defp currency_symbol("AUD"), do: "A$"
  defp currency_symbol(code) when is_binary(code), do: "#{code} "
  defp currency_symbol(_), do: ""

  defp add_thousands_separator(str, fractional_digits \\ 2) do
    [integer_part | decimal_parts] = String.split(str, ".")
    decimal_part = Enum.join(decimal_parts, ".")

    formatted_integer =
      integer_part
      |> String.graphemes()
      |> Enum.reverse()
      |> Enum.chunk_every(3)
      |> Enum.join(",")
      |> String.reverse()

    if fractional_digits == 0 do
      formatted_integer
    else
      padded_decimal = String.pad_trailing(decimal_part, fractional_digits, "0")
      formatted_integer <> "." <> String.slice(padded_decimal, 0, fractional_digits)
    end
  end

  # ID Formatting

  @doc """
  Truncates a UUID or long ID for display.

  ## Examples

      iex> truncate_id("550e8400-e29b-41d4-a716-446655440000")
      "550e8400..."
  """
  def truncate_id(nil), do: @default_nil_placeholder

  def truncate_id(id) when is_binary(id) and byte_size(id) > 8 do
    String.slice(id, 0, 8) <> "..."
  end

  def truncate_id(id) when is_binary(id), do: id
  def truncate_id(_), do: @default_nil_placeholder

  # Number Formatting

  @doc """
  Formats a number with thousands separators.

  ## Examples

      iex> format_number(1234567)
      "1,234,567"
  """
  def format_number(nil), do: @default_nil_placeholder

  def format_number(num) when is_integer(num) do
    num
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.join(",")
    |> String.reverse()
  end

  def format_number(%Decimal{} = num) do
    num
    |> Decimal.round(2)
    |> Decimal.to_string()
    |> add_thousands_separator()
  end

  def format_number(num) when is_float(num) do
    num |> Decimal.from_float() |> format_number()
  end

  # Percentage Formatting

  @doc """
  Formats a decimal as a percentage.

  ## Examples

      iex> format_percentage(Decimal.new("0.15"))
      "15%"

      iex> format_percentage(Decimal.new("0.156"), decimals: 1)
      "15.6%"
  """
  def format_percentage(value, opts \\ [])

  def format_percentage(nil, _opts), do: @default_nil_placeholder

  def format_percentage(%Decimal{} = value, opts) do
    decimals = Keyword.get(opts, :decimals, 0)

    value
    |> Decimal.mult(100)
    |> Decimal.round(decimals)
    |> Decimal.to_string()
    |> Kernel.<>("%")
  end

  def format_percentage(value, opts) when is_float(value) do
    value |> Decimal.from_float() |> format_percentage(opts)
  end

  # Account Display

  @doc """
  Formats an account for display on journal entry lines.

  Prefers the loaded account association, falls back to account_code snapshot.

  ## Examples

      iex> format_account(%{account: %{name: "Cash"}})
      "Cash"

      iex> format_account(%{account_code: "1000"})
      "1000"

      iex> format_account(%{})
      "—"
  """
  def format_account(%{account: %{name: name}}) when is_binary(name), do: name
  def format_account(%{account: %{code: code}}) when is_binary(code), do: code
  def format_account(%{account_code: code}) when is_binary(code), do: code
  def format_account(_), do: @default_nil_placeholder

  @doc "Humanizes payment methods while preserving common banking abbreviations."
  def format_payment_method(method) when is_binary(method) do
    case String.split(method, ~r/[\s_-]+/, trim: true) do
      [] -> @default_nil_placeholder
      words -> Enum.map_join(words, " ", &payment_method_word/1)
    end
  end

  def format_payment_method(_method), do: @default_nil_placeholder

  defp payment_method_word(word) do
    case String.upcase(word) do
      abbreviation when abbreviation in ~w(ACH EFT SEPA US) -> abbreviation
      _ -> String.capitalize(word)
    end
  end

  # Source Formatting

  @doc """
  Formats a source system identifier for display.

  ## Examples

      iex> format_source("qbo")
      "QuickBooks"

      iex> format_source("stripe")
      "Stripe"

      iex> format_source("csv")
      "CSV"
  """
  def format_source("ui"), do: "Manual"
  def format_source("quickbooks"), do: "QuickBooks"
  def format_source("qbo"), do: "QuickBooks"
  def format_source("stripe"), do: "Stripe"
  def format_source("csv"), do: "CSV"
  def format_source("api"), do: "API"
  def format_source("manual"), do: "Manual"
  def format_source("bank_import"), do: "Bank Import"
  def format_source("ocr"), do: "OCR"
  def format_source("opening_balance"), do: "Opening Balance"
  def format_source(source) when is_binary(source), do: String.capitalize(source)
  def format_source(_), do: "Unknown"
end

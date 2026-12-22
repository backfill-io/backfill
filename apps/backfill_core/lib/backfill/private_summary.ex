# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PrivateSummary do
  @moduledoc """
  Shared checks for fixed-schema reads by an authenticated private API client.
  The request binds a client and actor. Neither an inferred permission nor a
  wildcard authorizes a summary.
  """

  alias Backfill.Actor
  alias Backfill.ApiClients.{ApiClient, Profile}
  alias Backfill.Ledger.Reports.IncomeStatement
  alias Backfill.Money.Currency

  def authorize(
        %Actor{
          tenant: %{id: tenant_id},
          api_client_id: id,
          scopes: scopes,
          role: :member,
          user: nil,
          is_system_admin: false
        },
        %ApiClient{
          tenant_id: tenant_id,
          id: id,
          profile: "private_agent",
          scopes: scopes,
          revoked_at: nil,
          expires_at: expiry
        },
        grant
      )
      when is_binary(id) and is_binary(tenant_id) and is_list(scopes) do
    valid = is_nil(expiry) or DateTime.compare(expiry, DateTime.utc_now()) == :gt

    if valid and grant in scopes and Profile.valid?("private_agent", scopes),
      do: :ok,
      else: {:error, :forbidden}
  end

  def authorize(_, _, _), do: {:error, :forbidden}

  def only(params, keys) do
    if Map.keys(params) -- keys == [], do: :ok, else: {:error, :invalid}
  end

  def range(params) do
    with {:ok, first} <- date(params["start_date"]),
         {:ok, last} <- date(params["end_date"]),
         :ok <- IncomeStatement.validate_range(first, last) do
      {:ok, first, last}
    else
      _ -> {:error, :invalid}
    end
  end

  def date(value) when is_binary(value) and byte_size(value) == 10 do
    case Date.from_iso8601(value) do
      {:ok, %Date{year: y}} = result when y > 0 -> result
      _ -> {:error, :invalid}
    end
  end

  def date(_), do: {:error, :invalid}

  def amount(%Decimal{coef: coefficient} = value) when is_integer(coefficient),
    do: Decimal.to_string(value, :normal)

  def amount(_), do: raise(ArgumentError, "Invalid summary amount")

  def currency(code) do
    case Currency.normalize_code(code) do
      {:ok, ^code} -> code
      _ -> raise ArgumentError, "Invalid summary currency"
    end
  end
end

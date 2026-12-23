# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.RelinkDuplicates do
  @moduledoc """
  Flags a pending transaction for review when a previous Stripe connection
  supplied a similar entry in the same register. Both entries keep their IDs.
  """

  alias Backfill.Domains.Banking

  def flag(payload, tenant_id, inserted_at \\ nil)

  def flag(
        %{
          "status" => "pending",
          "posted_at" => posted_at,
          "metadata" => %{"fc_account_id" => connection}
        } = payload,
        tenant_id,
        inserted_at
      )
      when is_binary(connection) and connection != "" do
    payload = Map.update!(payload, "metadata", &Map.delete(&1, "possible_duplicate_of"))

    with description when description != "" <- normalize(payload["description"]),
         {:ok, rows} <- candidates(payload, tenant_id, inserted_at) do
      match =
        rows
        |> Enum.filter(
          &(other_connection?(&1, connection) and normalize(&1.description) == description)
        )
        |> Enum.min_by(&{abs(DateTime.diff(&1.posted_at, posted_at)), &1.id}, fn -> nil end)

      if match,
        do: {:ok, put_in(payload, ["metadata", "possible_duplicate_of"], match.id)},
        else: {:ok, payload}
    else
      "" -> {:ok, payload}
      {:error, _reason} = error -> error
    end
  end

  def flag(payload, _tenant_id, _inserted_at), do: {:ok, payload}

  defp candidates(payload, tenant_id, inserted_at) do
    midnight = DateTime.new!(DateTime.to_date(payload["posted_at"]), ~T[00:00:00], "Etc/UTC")

    # When Stripe corrects a pending row, only consider entries that predate it.
    # Replaying an original must never point it back at its own later copy.
    earlier = if inserted_at, do: [inserted_at: [less_than: inserted_at]], else: []

    filters = [
      source_system: payload["source_system"],
      source_id: [not_eq: payload["source_id"]],
      currency: payload["currency"],
      amount: payload["amount"],
      posted_at: [
        greater_than_or_equal: DateTime.add(midnight, -1, :day),
        less_than: DateTime.add(midnight, 2, :day)
      ]
    ]

    Banking.list_bank_transactions_for_account(payload["bank_account_id"],
      tenant: tenant_id,
      authorize?: false,
      query: [
        select: [:id, :metadata, :description, :posted_at],
        filter: filters ++ earlier
      ]
    )
  end

  defp other_connection?(%{metadata: %{"fc_account_id" => id}}, connection),
    do: is_binary(id) and id != "" and id != connection

  defp other_connection?(_row, _connection), do: false

  defp normalize(text) do
    (text || "") |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}]/u, "")
  end
end

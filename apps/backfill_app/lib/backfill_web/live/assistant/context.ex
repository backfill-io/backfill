# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Assistant.Context do
  @moduledoc "Applies an account suggestion to a form without persisting a transaction."
  import Phoenix.Component, only: [assign: 3]
  alias Backfill.Assistant
  alias Backfill.Domains.Banking
  alias Backfill.FinancialProposals

  def use_category(socket, record, params) do
    actor = socket.assigns.actor

    with %{id: id} <- record,
         true <- id == params["transaction_id"],
         {:ok, %{status: :pending} = current} <-
           Banking.get_bank_transaction(id, Assistant.opts(actor)),
         true <-
           FinancialProposals.digest(Map.take(current, [:id, :updated_at, :status])) ==
             params["transaction_digest"],
         {:ok, field} <- Assistant.category_account_field(actor, params),
         options_key =
           %{
             "expense_account_id" => :expense_accounts,
             "revenue_account_id" => :revenue_accounts,
             "transfer_account_id" => :transfer_accounts
           }[field],
         true <- Enum.any?(socket.assigns[options_key] || [], &(&1.id == params["account_id"])) do
      form =
        socket.assigns.categorize_form
        |> Map.put("transaction_type", params["transaction_type"])
        |> Map.put(field, params["account_id"])

      {:noreply, assign(socket, :categorize_form, form)}
    else
      {:error, reason} when is_binary(reason) ->
        {:noreply, Phoenix.LiveView.put_flash(socket, :error, reason)}

      _ ->
        {:noreply,
         Phoenix.LiveView.put_flash(
           socket,
           :error,
           "This suggestion no longer applies to the selected transaction."
         )}
    end
  end
end

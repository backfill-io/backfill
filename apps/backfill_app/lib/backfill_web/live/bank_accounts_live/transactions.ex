# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.Transactions do
  @moduledoc """
  Event handlers for transaction status operations in Bank Accounts.

  Handles quick-post, exclude, restore, unpost, view journal entry,
  and create-rule-from actions.

  All public functions accept `(params, socket)` and return
  `{:noreply, socket}` — intended to be called from
  `BankAccountsLive.handle_event/3` delegation clauses.
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_navigate: 2]
  import Phoenix.Component, only: [assign: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Finance.BankTransactionMutationService
  alias BackfillWeb.BankAccountsLive.Data

  require Logger

  def handle_quick_post(%{"id" => transaction_id}, socket) do
    tenant = socket.assigns.tenant

    with {:ok, transaction} <-
           Data.get_account_transaction(socket, transaction_id),
         {:ok, _result} <-
           BankTransactionMutationService.post(transaction, tenant,
             actor: socket.assigns[:actor],
             executor_id: "BackfillWeb.BankAccountsLive.Transactions/quick_post",
             surface: :ui
           ) do
      {:noreply,
       socket
       |> put_flash(:success, "Transaction posted")
       |> Data.load_filtered_transactions()}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to post: #{inspect(reason)}")}
    end
  end

  def handle_exclude(%{"id" => transaction_id}, socket) do
    tenant = socket.assigns.tenant

    with {:ok, transaction} <-
           Data.get_account_transaction(socket, transaction_id),
         {:ok, _updated} <-
           Banking.exclude_bank_transaction(transaction, %{reason: "Manual exclusion"},
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
      {:noreply,
       socket
       |> put_flash(:success, "Transaction excluded")
       |> Data.load_filtered_transactions()}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to exclude: #{inspect(reason)}")}
    end
  end

  def handle_restore(%{"id" => transaction_id}, socket) do
    tenant = socket.assigns.tenant

    with {:ok, transaction} <-
           Data.get_account_transaction(socket, transaction_id),
         {:ok, _updated} <-
           Banking.update_bank_transaction(
             transaction,
             %{status: :pending, excluded_reason: nil},
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
      {:noreply,
       socket
       |> put_flash(:success, "Transaction restored")
       |> Data.load_filtered_transactions()}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to restore: #{inspect(reason)}")}
    end
  end

  def handle_unpost(%{"id" => transaction_id}, socket) do
    tenant = socket.assigns.tenant

    with {:ok, transaction} <-
           Data.get_account_transaction(socket, transaction_id),
         {:ok, _updated} <-
           BankTransactionMutationService.unpost(transaction, tenant,
             actor: socket.assigns[:actor],
             executor_id: "BackfillWeb.BankAccountsLive.Transactions/unpost",
             surface: :ui
           ) do
      {:noreply,
       socket
       |> put_flash(:success, "Transaction unposted - now pending")
       |> assign(:selected_transaction, nil)
       |> assign(:selected_transaction_id, nil)
       |> Data.load_filtered_transactions()}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to unpost: #{inspect(reason)}")}
    end
  end

  def handle_create_rule_from(%{"id" => transaction_id}, socket) do
    case Data.get_account_transaction(socket, transaction_id) do
      {:ok, transaction} ->
        {:noreply,
         push_navigate(socket,
           to: ~p"/banking/rules/new?merchant=#{URI.encode(transaction.merchant_name || "")}"
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Transaction not found")}
    end
  end

  def handle_view_journal_entry(%{"id" => transaction_id}, socket) do
    case Data.get_account_transaction(socket, transaction_id) do
      {:ok, transaction} ->
        case journal_entry(socket, transaction.canonical_document_version_id) do
          {:ok, [entry]} ->
            {:noreply, push_navigate(socket, to: ~p"/ledger/entries/#{entry.id}")}

          _ ->
            {:noreply, put_flash(socket, :error, "No journal entry for this transaction")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Transaction not found")}
    end
  end

  defp journal_entry(_socket, nil), do: :not_found

  defp journal_entry(socket, version_id) do
    Ledger.list_journal_entries(
      tenant: socket.assigns.tenant.id,
      actor: socket.assigns.actor,
      authorize?: true,
      query: [
        filter: [
          canonical_document_version_id: version_id,
          reverses_entry_id: [is_nil: true],
          status: [in: [:draft, :posted, :pending_reversal]]
        ],
        sort: [inserted_at: :desc, id: :desc],
        limit: 1
      ]
    )
  end
end

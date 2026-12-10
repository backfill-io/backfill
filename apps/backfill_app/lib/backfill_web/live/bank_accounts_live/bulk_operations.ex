# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

# Batch validation and partial-result handling intentionally remain adjacent.
# credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
# credo:disable-for-this-file Credo.Check.Refactor.Nesting

defmodule BackfillWeb.BankAccountsLive.BulkOperations do
  @moduledoc """
  Event handlers for bulk transaction operations in Bank Accounts.

  All public functions accept `(params, socket)` or `(socket)` and return
  `{:noreply, socket}` — intended to be called from
  `BankAccountsLive.handle_event/3` delegation clauses.
  """
  import Phoenix.LiveView, only: [put_flash: 3]
  import Phoenix.Component, only: [assign: 3]

  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankTransactionMutationService
  alias BackfillWeb.BankAccountsLive.Data

  # ============================================================================
  # handle_event delegates
  # ============================================================================

  def handle_toggle_select(%{"id" => id}, socket) do
    selected_ids = socket.assigns.selected_ids

    updated_ids =
      if MapSet.member?(selected_ids, id) do
        MapSet.delete(selected_ids, id)
      else
        MapSet.put(selected_ids, id)
      end

    socket =
      if MapSet.size(updated_ids) > 1 and socket.assigns.selected_transaction_id do
        socket
        |> assign(:selected_transaction_id, nil)
        |> assign(:selected_transaction, nil)
        |> Data.push_transaction_url(nil)
      else
        socket
      end

    {:noreply, assign(socket, :selected_ids, updated_ids)}
  end

  def handle_toggle_select_all(_params, socket) do
    selected_ids = socket.assigns.selected_ids
    all_ids = Enum.map(socket.assigns.transactions, & &1.id)

    updated_ids =
      if MapSet.size(selected_ids) == length(all_ids) do
        MapSet.new()
      else
        MapSet.new(all_ids)
      end

    socket =
      if MapSet.size(updated_ids) > 1 and socket.assigns.selected_transaction_id do
        socket
        |> assign(:selected_transaction_id, nil)
        |> assign(:selected_transaction, nil)
        |> Data.push_transaction_url(nil)
      else
        socket
      end

    {:noreply, assign(socket, :selected_ids, updated_ids)}
  end

  def handle_select_all(%{"value" => "on"}, socket) do
    all_ids = Enum.map(socket.assigns.transactions, & &1.id)
    updated_ids = MapSet.new(all_ids)

    socket =
      if MapSet.size(updated_ids) > 1 and socket.assigns.selected_transaction_id do
        socket
        |> assign(:selected_transaction_id, nil)
        |> assign(:selected_transaction, nil)
        |> Data.push_transaction_url(nil)
      else
        socket
      end

    {:noreply, assign(socket, :selected_ids, updated_ids)}
  end

  def handle_select_all(_params, socket) do
    {:noreply, assign(socket, :selected_ids, MapSet.new())}
  end

  def handle_clear_selection(_params, socket) do
    {:noreply, assign(socket, :selected_ids, MapSet.new())}
  end

  def handle_bulk_categorize(_params, socket) do
    socket = Data.load_categorization_accounts(socket)

    {:noreply,
     socket
     |> assign(:bulk_categorizing, true)
     |> assign(:categorize_form, %{
       "transaction_type" => "expense",
       "expense_account_id" => nil,
       "revenue_account_id" => nil,
       "transfer_account_id" => nil,
       "category" => "",
       "save_as_rule" => false
     })}
  end

  def handle_close_bulk_categorize(_params, socket) do
    {:noreply,
     socket
     |> assign(:bulk_categorizing, false)
     |> assign(:bulk_account_dropdown_open, false)
     |> assign(:bulk_account_search, "")}
  end

  def handle_filter_bulk_accounts(%{"value" => search}, socket) do
    {:noreply,
     socket
     |> assign(:bulk_account_search, search)
     |> assign(:bulk_account_dropdown_open, true)}
  end

  def handle_filter_bulk_accounts(_params, socket) do
    {:noreply, assign(socket, :bulk_account_dropdown_open, true)}
  end

  def handle_select_bulk_account(%{"id" => account_id, "name" => _name}, socket) do
    form = socket.assigns.categorize_form
    txn_type = form["transaction_type"] || "expense"

    updated_form =
      case txn_type do
        type
        when type in ["expense", "bank_fee", "credit_card_charge", "credit_card_credit", "refund"] ->
          Map.put(form, "expense_account_id", account_id)

        "deposit" ->
          Map.put(form, "revenue_account_id", account_id)

        type when type in ["transfer_in", "transfer_out", "credit_card_payment"] ->
          Map.put(form, "transfer_account_id", account_id)

        _ ->
          Map.put(form, "expense_account_id", account_id)
      end

    {:noreply,
     socket
     |> assign(:categorize_form, updated_form)
     |> assign(:bulk_account_dropdown_open, false)
     |> assign(:bulk_account_search, "")}
  end

  def handle_select_bulk_account_close(_params, socket) do
    {:noreply,
     socket
     |> assign(:bulk_account_dropdown_open, false)
     |> assign(:bulk_account_search, "")}
  end

  def handle_save_bulk_categorization(_params, socket) do
    tenant = socket.assigns.tenant
    selected_ids = socket.assigns.selected_ids
    form = socket.assigns.categorize_form

    if MapSet.size(selected_ids) == 0 do
      {:noreply, put_flash(socket, :error, "No transactions selected")}
    else
      categorize_params = %{
        transaction_type: form["transaction_type"],
        category: form["category"],
        expense_account_id: form["expense_account_id"],
        revenue_account_id: form["revenue_account_id"],
        transfer_account_id: form["transfer_account_id"]
      }

      results =
        socket
        |> Data.account_transaction_results(selected_ids)
        |> Enum.map(fn {id, result} ->
          with {:ok, txn} <- result,
               {:ok, _updated} <-
                 Banking.categorize_bank_transaction(txn, categorize_params,
                   tenant: tenant.id,
                   actor: socket.assigns[:actor]
                 ) do
            {:ok, id}
          else
            {:error, reason} ->
              {:error, id, reason}

            other ->
              {:error, id, other}
          end
        end)

      success_count = Enum.count(results, &match?({:ok, _}, &1))
      fail_count = Enum.count(results, &match?({:error, _, _}, &1))

      socket =
        socket
        |> assign(:bulk_categorizing, false)
        |> assign(:selected_ids, MapSet.new())
        |> Data.load_filtered_transactions()

      if fail_count == 0 do
        {:noreply, put_flash(socket, :info, "Categorized #{success_count} transactions")}
      else
        {:noreply,
         put_flash(
           socket,
           :warning,
           "Categorized #{success_count} transactions, #{fail_count} failed"
         )}
      end
    end
  end

  def handle_bulk_post(_params, socket) do
    tenant = socket.assigns.tenant
    selected_ids = socket.assigns.selected_ids

    if MapSet.size(selected_ids) == 0 do
      {:noreply, put_flash(socket, :error, "No transactions selected")}
    else
      transactions =
        socket
        |> Data.account_transaction_results(Enum.sort(selected_ids))
        |> Enum.reduce_while({:ok, []}, fn {id, result}, {:ok, transactions} ->
          case result do
            {:ok, txn}
            when txn.status == :pending and is_nil(txn.canonical_document_version_id) ->
              if has_categorization?(txn),
                do: {:cont, {:ok, [txn | transactions]}},
                else: {:halt, {:error, {id, :categorization_required}}}

            {:ok, _txn} ->
              {:halt, {:error, {id, :not_pending}}}

            {:error, reason} ->
              {:halt, {:error, {id, reason}}}
          end
        end)

      case transactions do
        {:ok, transactions} ->
          transactions = Enum.reverse(transactions)

          case BankTransactionMutationService.post_batch(transactions, tenant,
                 actor: socket.assigns[:actor],
                 executor_id: "BackfillWeb.BankAccountsLive.BulkOperations/post",
                 surface: :ui
               ) do
            {:ok, posted} ->
              {:noreply,
               socket
               |> assign(:selected_ids, MapSet.new())
               |> put_flash(:info, "Posted #{length(posted)} transactions")
               |> Data.load_filtered_transactions()}

            {:error, reason} ->
              {:noreply, put_flash(socket, :error, "Bulk posting failed: #{inspect(reason)}")}
          end

        {:error, {id, reason}} ->
          {:noreply,
           put_flash(socket, :error, "Transaction #{id} is not eligible: #{inspect(reason)}")}
      end
    end
  end

  def handle_bulk_exclude(_params, socket) do
    tenant = socket.assigns.tenant
    selected_ids = socket.assigns.selected_ids

    if MapSet.size(selected_ids) == 0 do
      {:noreply, put_flash(socket, :error, "No transactions selected")}
    else
      results =
        socket
        |> Data.account_transaction_results(selected_ids)
        |> Enum.map(fn {id, result} ->
          with {:ok, txn} <- result,
               {:ok, _} <-
                 Banking.exclude_bank_transaction(txn, %{reason: "Bulk exclusion"},
                   tenant: tenant.id,
                   actor: socket.assigns[:actor]
                 ) do
            {:ok, id}
          else
            {:error, reason} -> {:error, id, reason}
          end
        end)

      success_count = Enum.count(results, &match?({:ok, _}, &1))

      {:noreply,
       socket
       |> assign(:selected_ids, MapSet.new())
       |> put_flash(:success, "Excluded #{success_count} transactions")
       |> Data.load_filtered_transactions()}
    end
  end

  def handle_bulk_unpost(_params, socket) do
    tenant = socket.assigns.tenant
    selected_ids = socket.assigns.selected_ids

    if MapSet.size(selected_ids) == 0 do
      {:noreply, put_flash(socket, :error, "No transactions selected")}
    else
      transactions =
        socket
        |> Data.account_transaction_results(Enum.sort(selected_ids))
        |> Enum.reduce_while({:ok, []}, fn {id, result}, {:ok, transactions} ->
          case result do
            {:ok, %{status: :posted} = txn} ->
              {:cont, {:ok, [txn | transactions]}}

            {:ok, _txn} ->
              {:halt, {:error, {id, :not_posted}}}

            {:error, reason} ->
              {:halt, {:error, {id, reason}}}
          end
        end)

      case transactions do
        {:ok, transactions} ->
          transactions = Enum.reverse(transactions)

          case BankTransactionMutationService.unpost_batch(transactions, tenant,
                 actor: socket.assigns[:actor],
                 executor_id: "BackfillWeb.BankAccountsLive.BulkOperations/unpost",
                 surface: :ui
               ) do
            {:ok, unposted} ->
              {:noreply,
               socket
               |> assign(:selected_ids, MapSet.new())
               |> put_flash(:success, "Unposted #{length(unposted)} transactions")
               |> Data.load_filtered_transactions()}

            {:error, reason} ->
              {:noreply, put_flash(socket, :error, "Bulk unpost failed: #{inspect(reason)}")}
          end

        {:error, {id, reason}} ->
          {:noreply,
           put_flash(socket, :error, "Transaction #{id} is not eligible: #{inspect(reason)}")}
      end
    end
  end

  def handle_bulk_restore(_params, socket) do
    tenant = socket.assigns.tenant
    selected_ids = socket.assigns.selected_ids

    if MapSet.size(selected_ids) == 0 do
      {:noreply, put_flash(socket, :error, "No transactions selected")}
    else
      results =
        socket
        |> Data.account_transaction_results(selected_ids)
        |> Enum.map(fn {id, result} ->
          with {:ok, txn} <- result,
               true <- txn.status == :excluded,
               {:ok, _} <-
                 Banking.update_bank_transaction(
                   txn,
                   %{status: :pending, excluded_reason: nil},
                   tenant: tenant.id,
                   actor: socket.assigns[:actor]
                 ) do
            {:ok, id}
          else
            false -> {:skipped, id, :not_excluded}
            {:error, reason} -> {:error, id, reason}
          end
        end)

      success_count = Enum.count(results, &match?({:ok, _}, &1))

      {:noreply,
       socket
       |> assign(:selected_ids, MapSet.new())
       |> put_flash(:success, "Restored #{success_count} transactions")
       |> Data.load_filtered_transactions()}
    end
  end

  # ============================================================================
  # handle_info delegates
  # ============================================================================

  def handle_bulk_account_selected(%{id: account_id, name: _name}, socket) do
    form = socket.assigns.categorize_form || %{}
    txn_type = form["transaction_type"] || "expense"

    updated_form =
      case txn_type do
        type
        when type in ["expense", "bank_fee", "credit_card_charge", "credit_card_credit", "refund"] ->
          Map.put(form, "expense_account_id", account_id)

        "deposit" ->
          Map.put(form, "revenue_account_id", account_id)

        type when type in ["transfer_in", "transfer_out", "credit_card_payment"] ->
          Map.put(form, "transfer_account_id", account_id)

        _ ->
          Map.put(form, "expense_account_id", account_id)
      end

    {:noreply, assign(socket, :categorize_form, updated_form)}
  end

  # ============================================================================
  # Public helpers (called from render template)
  # ============================================================================

  def bulk_actions_for_status(:posted) do
    [
      %{
        id: "bulk_unpost",
        label: "Unpost",
        icon: "hero-arrow-uturn-left",
        event: "bulk_unpost",
        dangerous?: true
      }
    ]
  end

  def bulk_actions_for_status(:excluded) do
    [
      %{id: "bulk_restore", label: "Restore", icon: "hero-arrow-path", event: "bulk_restore"}
    ]
  end

  def bulk_actions_for_status(_status) do
    [
      %{id: "bulk_categorize", label: "Categorize", icon: "hero-tag", event: "bulk_categorize"},
      %{id: "bulk_post", label: "Post", icon: "hero-check", event: "bulk_post"},
      %{
        id: "bulk_exclude",
        label: "Exclude",
        icon: "hero-x-mark",
        event: "bulk_exclude",
        dangerous?: true
      }
    ]
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp has_categorization?(txn) do
    case txn.transaction_type do
      type
      when type in ["expense", "credit_card_charge", "credit_card_credit", "bank_fee", "refund"] ->
        has_account_id?(txn.expense_account_id)

      "deposit" ->
        has_account_id?(txn.revenue_account_id)

      type when type in ["transfer_in", "transfer_out", "credit_card_payment"] ->
        has_account_id?(txn.transfer_account_id)

      _ ->
        false
    end
  end

  defp has_account_id?(id), do: not is_nil(id) and id != ""
end

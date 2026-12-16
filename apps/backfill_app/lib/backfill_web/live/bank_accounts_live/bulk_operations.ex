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
  import Phoenix.LiveView, only: [clear_flash: 1, put_flash: 3]
  import Phoenix.Component, only: [assign: 3]

  alias Backfill.Domains.Banking
  alias Backfill.Finance.{BankTransactionMutationService, BankTransactionPostingService}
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

    {:noreply, select_ids(socket, updated_ids)}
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

    {:noreply, select_ids(socket, updated_ids)}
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

    {:noreply, select_ids(socket, updated_ids)}
  end

  def handle_select_all(_params, socket) do
    {:noreply, select_ids(socket, MapSet.new())}
  end

  def handle_clear_selection(_params, socket) do
    {:noreply, select_ids(socket, MapSet.new())}
  end

  def handle_bulk_categorize(_params, socket) do
    socket = Data.load_accounts_if_needed(socket)

    {:noreply,
     socket
     |> clear_flash()
     |> assign(:bulk_issue, nil)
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
      total = MapSet.size(selected_ids)

      socket =
        socket
        |> assign(:bulk_categorizing, false)
        |> select_ids(MapSet.new())
        |> Data.load_filtered_transactions()

      if success_count == total do
        {:noreply, put_flash(socket, :success, "Categorized #{transaction_count(total)}")}
      else
        message =
          "Categorized #{success_count} of #{transaction_count(total)}. #{total - success_count} failed."

        {:noreply, put_flash(socket, :error, message)}
      end
    end
  end

  def handle_bulk_post(_params, socket) do
    socket = socket |> clear_flash() |> assign(:bulk_issue, nil)

    with {:ok, transactions} <- eligible_transactions(socket, :post) do
      %{tenant: tenant, actor: actor, selected_account: account} = socket.assigns
      view = self()

      # Each item commits separately. Let the batch finish even if the user navigates away.
      task =
        Task.Supervisor.async_nolink(Backfill.Platform.TaskSupervisor, fn ->
          BankTransactionMutationService.post_batch(transactions, tenant,
            actor: actor,
            executor_id: "BackfillWeb.BankAccountsLive.BulkOperations/post",
            surface: :ui,
            progress_pid: view
          )
          |> batch_result(transactions)
        end)

      post = %{ref: task.ref, pid: task.pid, account_id: account.id, progress: nil}
      {:noreply, assign(socket, :bulk_post, post)}
    end
  end

  def finish_bulk_post(result, socket) do
    account_id = socket.assigns.bulk_post.account_id
    socket = assign(socket, :bulk_post, nil)

    if socket.assigns.current_bank_account_id == account_id do
      finish_batch(socket, :post, result)
    else
      {:noreply, socket}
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
       |> select_ids(MapSet.new())
       |> put_flash(:success, "Excluded #{success_count} transactions")
       |> Data.load_filtered_transactions()}
    end
  end

  def handle_bulk_unpost(_params, socket) do
    socket = socket |> clear_flash() |> assign(:bulk_issue, nil)

    with {:ok, transactions} <- eligible_transactions(socket, :unpost) do
      result =
        BankTransactionMutationService.unpost_batch(transactions, socket.assigns.tenant,
          actor: socket.assigns.actor,
          executor_id: "BackfillWeb.BankAccountsLive.BulkOperations/unpost",
          surface: :ui
        )
        |> batch_result(transactions)

      finish_batch(socket, :unpost, result)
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
       |> select_ids(MapSet.new())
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
      %{
        id: "bulk_post",
        label: "Post",
        icon: "hero-check",
        event: "bulk_post",
        loading_label: "Posting..."
      },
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

  defp select_ids(socket, ids) do
    socket
    |> assign(:bulk_issue, nil)
    |> assign(:selected_ids, ids)
  end

  defp eligible_transactions(socket, action) do
    ids = Enum.sort(socket.assigns.selected_ids)

    socket
    |> Data.account_transaction_results(ids)
    |> Enum.reduce_while({:ok, []}, fn
      {_id, {:ok, txn}}, {:ok, transactions} ->
        case eligibility_error(txn, action) do
          nil -> {:cont, {:ok, [txn | transactions]}}
          message -> {:halt, transaction_issue(socket, txn, message)}
        end

      {_id, {:error, _}}, _acc ->
        message =
          "A selected transaction is unavailable in this account. Clear the selection and try again."

        {:halt, {:noreply, put_flash(socket, :error, message)}}
    end)
    |> case do
      {:ok, []} -> {:noreply, put_flash(socket, :error, "No transactions selected")}
      {:ok, transactions} -> {:ok, Enum.reverse(transactions)}
      error -> error
    end
  end

  defp eligibility_error(%{status: :posted}, :unpost), do: nil
  defp eligibility_error(_txn, :unpost), do: "Only posted transactions can be unposted."

  defp eligibility_error(%{status: :pending, canonical_document_version_id: nil} = txn, :post) do
    cond do
      txn.transaction_type == "invoice_payment" ->
        "Match this payment to an invoice before posting."

      txn.transaction_type == "bill_payment" ->
        "Match this payment to a bill or expense before posting."

      BankTransactionPostingService.suggested_account_id(txn) in [nil, ""] ->
        "Choose an account to categorize this transaction before posting."

      true ->
        nil
    end
  end

  defp eligibility_error(%{status: :pending}, :post),
    do: "This transaction is already linked to a posted entry."

  defp eligibility_error(_txn, :post), do: "Only pending transactions can be posted."

  # Keep the full mutation results in the worker. An item failure follows the
  # completed prefix in the same order that was passed to the service.
  defp batch_result({:ok, completed}, _transactions), do: {:ok, length(completed)}

  defp batch_result({:error, {:bank_transaction_batch_failed, reason, completed}}, transactions) do
    {finished, [failed | _]} = Enum.split(transactions, length(completed))
    {:error, failed, reason, Enum.map(finished, & &1.id)}
  end

  defp batch_result({:error, {id, reason}}, transactions) when is_binary(id),
    do: {:error, Enum.find(transactions, &(&1.id == id)), reason, []}

  defp batch_result({:error, _reason}, _transactions), do: :error

  defp transaction_count(1), do: "1 transaction"
  defp transaction_count(count), do: "#{count} transactions"

  defp finish_batch(socket, action, {:ok, count}) do
    verb = if action == :post, do: "Posted", else: "Unposted"

    {:noreply,
     socket
     |> select_ids(MapSet.new())
     |> put_flash(:success, "#{verb} #{transaction_count(count)}")
     |> Data.load_filtered_transactions()}
  end

  defp finish_batch(socket, action, {:error, %{} = txn, reason, completed}) do
    ids = socket.assigns.selected_ids
    remaining = MapSet.difference(ids, MapSet.new(completed))
    verb = if action == :post, do: "Posted", else: "Unposted"
    message = "#{verb} #{length(completed)} of #{MapSet.size(ids)}. " <> failure_message(reason)

    socket
    |> select_ids(remaining)
    |> Data.load_filtered_transactions()
    |> transaction_issue(txn, message)
  end

  defp finish_batch(socket, action, _error) do
    {:noreply,
     socket
     |> select_ids(MapSet.new())
     |> Data.load_filtered_transactions()
     |> put_flash(
       :error,
       "Could not confirm the bulk #{action}. Check transaction statuses before trying again."
     )}
  end

  defp transaction_issue(socket, txn, message) do
    {:noreply, assign(socket, :bulk_issue, %{transaction: txn, message: message})}
  end

  defp failure_message(:bank_transfer_accounts_must_differ),
    do: "Choose a different account for the other side of this transfer."

  defp failure_message(reason)
       when reason in [:bank_transaction_inflow_required, :bank_transaction_outflow_required],
       do: "Choose a transaction type that matches the direction of this payment."

  defp failure_message(reason)
       when reason in [
              :bank_transaction_account_dependency_inactive,
              :bank_transaction_account_dependency_missing
            ],
       do: "Choose an active account for this transaction."

  defp failure_message(_reason), do: "Review this transaction before trying again."
end

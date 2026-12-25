# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

# LiveView event branches preserve explicit per-command success and failure states.
# credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
# credo:disable-for-this-file Credo.Check.Refactor.Nesting

defmodule BackfillWeb.BankAccountsLive.Categorization do
  @moduledoc """
  Event handlers for single-transaction categorization in Bank Accounts.

  All public functions accept `(params, socket)` or `(socket)` and return
  `{:noreply, socket}` — intended to be called from
  `BankAccountsLive.handle_event/3` delegation clauses.
  """
  import Phoenix.LiveView, only: [put_flash: 3]
  import Phoenix.Component, only: [assign: 3]

  alias Backfill.Domains.Banking
  alias Backfill.Finance.{BankTransactionPostingService, BankTransactionSuccessorService}
  alias Backfill.Matching.BillMatcher
  alias Backfill.Matching.InvoiceMatcher
  alias Backfill.Matching.RuleMatcher
  alias BackfillWeb.BankAccountsLive.Data
  alias BackfillWeb.SettlementErrors

  import BackfillWeb.Helpers.BankAccounts, only: [categorization_type: 2]

  # ============================================================================
  # handle_event delegates
  # ============================================================================

  def handle_select_party(%{"id" => party_id, "name" => _name}, socket) do
    {customer_id, vendor_id} =
      case String.split(party_id, ":", parts: 2) do
        ["customer", id] -> {id, nil}
        ["vendor", id] -> {nil, id}
        _ -> {nil, nil}
      end

    form = socket.assigns.categorize_form || %{}

    updated_form =
      form
      |> Map.put("customer_id", customer_id)
      |> Map.put("vendor_id", vendor_id)

    {:noreply, assign(socket, :categorize_form, updated_form)}
  end

  def handle_select_party_close(_params, socket) do
    {:noreply, socket}
  end

  def handle_select_account(%{"id" => account_id, "name" => _name}, socket) do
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

  def handle_select_account_close(_params, socket) do
    {:noreply, socket}
  end

  def handle_update_categorize_form(params, socket) do
    form = socket.assigns.categorize_form || %{}
    old_type = form["transaction_type"]
    new_type = params["transaction_type"] || old_type

    updated_form =
      form
      |> Map.put("transaction_type", new_type)
      |> Map.put(
        "expense_account_id",
        params["expense_account_id"] || form["expense_account_id"]
      )
      |> Map.put(
        "revenue_account_id",
        params["revenue_account_id"] || form["revenue_account_id"]
      )
      |> Map.put(
        "transfer_account_id",
        params["transfer_account_id"] || form["transfer_account_id"]
      )
      |> Map.put("category", params["category"] || form["category"])
      |> Map.put("save_as_rule", params["save_as_rule"] == "true")
      |> maybe_update_party(params["party"])

    socket = assign(socket, :categorize_form, updated_form)

    {:noreply, maybe_load_matches_for_type(socket, old_type, new_type)}
  end

  defp maybe_load_matches_for_type(socket, "invoice_payment", "invoice_payment"), do: socket
  defp maybe_load_matches_for_type(socket, "bill_payment", "bill_payment"), do: socket

  defp maybe_load_matches_for_type(socket, _old_type, "invoice_payment"),
    do: handle_load_invoice_matches(socket)

  defp maybe_load_matches_for_type(socket, _old_type, "bill_payment"),
    do: handle_load_bill_matches(socket)

  defp maybe_load_matches_for_type(socket, _old_type, _new_type), do: socket

  # ============================================================================
  # Invoice Payment handlers
  # ============================================================================

  def handle_load_invoice_matches(socket) do
    socket
    |> load_transaction_matches(InvoiceMatcher, :matching_invoices, "invoice")
    |> assign(:selected_invoices, MapSet.new())
    |> assign(:invoice_allocations, %{})
  end

  def handle_toggle_invoice(%{"source-id" => invoice_id}, socket) do
    selected = socket.assigns.selected_invoices
    allocations = socket.assigns.invoice_allocations

    if MapSet.member?(selected, invoice_id) do
      {:noreply,
       socket
       |> assign(:selected_invoices, MapSet.delete(selected, invoice_id))
       |> assign(:invoice_allocations, Map.delete(allocations, invoice_id))}
    else
      match =
        Enum.find(socket.assigns.matching_invoices, fn m -> m.invoice.id == invoice_id end)

      default_amount = if match, do: match.amount_due, else: Decimal.new(0)

      {:noreply,
       socket
       |> assign(:selected_invoices, MapSet.put(selected, invoice_id))
       |> assign(:invoice_allocations, Map.put(allocations, invoice_id, default_amount))}
    end
  end

  def handle_update_allocation(%{"source-id" => invoice_id, "value" => value}, socket) do
    amount =
      case Decimal.parse(value) do
        {decimal, _} -> decimal
        :error -> Decimal.new(0)
      end

    allocations = Map.put(socket.assigns.invoice_allocations, invoice_id, amount)
    {:noreply, assign(socket, :invoice_allocations, allocations)}
  end

  # ============================================================================
  # Bill Payment handlers
  # ============================================================================

  def handle_load_bill_matches(socket) do
    socket
    |> load_transaction_matches(BillMatcher, :matching_bills, "bill")
    |> assign(:selected_bills, MapSet.new())
    |> assign(:bill_allocations, %{})
  end

  def handle_toggle_bill_match(%{"match-key" => match_key}, socket) do
    selected = socket.assigns.selected_bills
    allocations = socket.assigns.bill_allocations

    if MapSet.member?(selected, match_key) do
      {:noreply,
       socket
       |> assign(:selected_bills, MapSet.delete(selected, match_key))
       |> assign(:bill_allocations, Map.delete(allocations, match_key))}
    else
      match = Enum.find(socket.assigns.matching_bills, &(&1.match_key == match_key))
      default_amount = if match, do: match.payable_amount, else: Decimal.new(0)

      {:noreply,
       socket
       |> assign(:selected_bills, MapSet.new([match_key]))
       |> assign(:bill_allocations, Map.put(%{}, match_key, default_amount))}
    end
  end

  def handle_update_bill_allocation(%{"match-key" => match_key, "value" => value}, socket) do
    amount =
      case Decimal.parse(value) do
        {decimal, _} -> decimal
        :error -> Decimal.new(0)
      end

    allocations = Map.put(socket.assigns.bill_allocations, match_key, amount)
    {:noreply, assign(socket, :bill_allocations, allocations)}
  end

  def handle_inline_update_party(
        %{"transaction_id" => transaction_id, "party_id" => party_value},
        socket
      ) do
    tenant = socket.assigns.tenant

    {customer_id, vendor_id} =
      case String.split(party_value, ":", parts: 2) do
        ["customer", id] -> {id, nil}
        ["vendor", id] -> {nil, id}
        _ -> {nil, nil}
      end

    with {:ok, transaction} <-
           Data.get_account_transaction(socket, transaction_id) do
      party_update = %{customer_id: customer_id, vendor_id: vendor_id}

      result =
        cond do
          transaction.status in [:posted, :reconciled] ->
            BankTransactionSuccessorService.amend(
              transaction,
              party_update,
              tenant,
              successor_opts(socket, transaction, "inline-party")
            )

          transaction.status == :pending ->
            Banking.update_bank_transaction(
              transaction,
              party_update,
              tenant: tenant.id,
              actor: socket.assigns[:actor]
            )

          true ->
            {:error, :bank_transaction_not_editable}
        end

      case result do
        {:ok, _updated} ->
          {:noreply, Data.load_filtered_transactions(socket)}

        {:error, _} ->
          {:noreply, socket}
      end
    else
      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_inline_update_account(
        %{"transaction_id" => transaction_id, "account_id" => account_id} = params,
        socket
      ) do
    tenant = socket.assigns.tenant

    with {:ok, transaction} <-
           Data.get_account_transaction(socket, transaction_id) do
      bank_account = socket.assigns[:selected_account]

      txn_type = params["transaction_type"] || categorization_type(transaction, bank_account)

      account_update =
        case txn_type do
          type
          when type in [
                 "expense",
                 "bank_fee",
                 "credit_card_charge",
                 "credit_card_credit",
                 "refund"
               ] ->
            %{expense_account_id: account_id}

          "deposit" ->
            %{revenue_account_id: account_id}

          type when type in ["transfer_in", "transfer_out", "credit_card_payment"] ->
            %{transfer_account_id: account_id}

          _ ->
            %{expense_account_id: account_id}
        end

      account_update =
        if params["transaction_type"] do
          Map.put(account_update, :transaction_type, params["transaction_type"])
        else
          account_update
        end

      result =
        cond do
          transaction.status in [:posted, :reconciled] ->
            BankTransactionSuccessorService.amend(
              transaction,
              account_update,
              tenant,
              successor_opts(socket, transaction, "inline-account")
            )

          transaction.status == :pending ->
            Banking.update_bank_transaction(transaction, account_update,
              tenant: tenant.id,
              actor: socket.assigns[:actor]
            )

          true ->
            {:error, :bank_transaction_not_editable}
        end

      case result do
        {:ok, _updated} ->
          {:noreply, Data.load_filtered_transactions(socket)}

        {:error, _} ->
          {:noreply, socket}
      end
    else
      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_post_transaction(%{"id" => transaction_id}, socket) do
    tenant = socket.assigns.tenant
    form = socket.assigns.categorize_form || %{}

    case BankTransactionPostingService.validate_required_account(form) do
      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}

      :ok ->
        handle_post_transaction_validated(transaction_id, form, tenant, socket)
    end
  end

  defp handle_post_transaction_validated(transaction_id, form, tenant, socket) do
    with {:ok, transaction} <-
           Data.get_account_transaction(socket, transaction_id) do
      categorize_params = %{
        transaction_type: form["transaction_type"],
        category: form["category"],
        expense_account_id: form["expense_account_id"],
        revenue_account_id: form["revenue_account_id"],
        transfer_account_id: form["transfer_account_id"],
        customer_id: form["customer_id"],
        vendor_id: form["vendor_id"]
      }

      post_by_transaction_type(socket, transaction, categorize_params, form, tenant)
    else
      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Transaction not found")}
    end
  end

  defp post_by_transaction_type(socket, transaction, categorize_params, form, tenant) do
    case form["transaction_type"] do
      "invoice_payment" ->
        categorize_and_post_invoice_payment(socket, transaction, categorize_params, form, tenant)

      "bill_payment" ->
        categorize_and_post_bill_payment(socket, transaction, categorize_params, form, tenant)

      _ ->
        categorize_and_post_standard_transaction(
          socket,
          transaction,
          categorize_params,
          form,
          tenant
        )
    end
  end

  defp categorize_and_post_standard_transaction(
         socket,
         transaction,
         categorize_params,
         form,
         tenant
       ) do
    case BankTransactionPostingService.categorize_and_post(transaction, categorize_params, tenant,
           actor: socket.assigns[:actor],
           executor_id: "BackfillWeb.BankAccountsLive.Categorization/post_standard_transaction"
         ) do
      {:ok, categorized} ->
        rule_message = maybe_create_rule(categorized, form, tenant, socket.assigns[:actor])

        message =
          case rule_message do
            nil -> "Transaction posted"
            msg -> "Transaction posted. #{msg}"
          end

        socket
        |> deselect_posted(transaction.id)
        |> finish_standard_post(:success, message)

      {:error, {:post, _transaction, reason}} ->
        finish_standard_post(
          socket,
          :error,
          "Posting failed; no changes were applied: #{inspect(reason)}"
        )
    end
  end

  defp deselect_posted(socket, id) do
    assign(socket, :selected_ids, MapSet.delete(socket.assigns.selected_ids, id))
  end

  defp finish_standard_post(socket, flash_kind, message) do
    {:noreply,
     socket
     |> assign(:selected_transaction_id, nil)
     |> assign(:selected_transaction, nil)
     |> put_flash(flash_kind, message)
     |> Data.push_transaction_url(nil)
     |> Data.load_filtered_transactions()}
  end

  def handle_open_categorize(%{"id" => transaction_id}, socket) do
    current_account = socket.assigns.selected_account

    with {:ok, transaction} <- Data.get_account_transaction(socket, transaction_id) do
      socket = Data.load_accounts_if_needed(socket)

      form = %{
        "transaction_type" => categorization_type(transaction, current_account),
        "category" => transaction.category || "",
        "expense_account_id" => transaction.expense_account_id,
        "revenue_account_id" => transaction.revenue_account_id,
        "transfer_account_id" => transaction.transfer_account_id,
        "customer_id" => transaction.customer_id,
        "vendor_id" => transaction.vendor_id,
        "save_as_rule" => false
      }

      {:noreply,
       socket
       |> assign(:categorizing_transaction, transaction)
       |> assign(:categorize_form, form)
       |> initialize_matches(transaction)}
    else
      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Transaction not found")}
    end
  end

  def initialize_matches(socket, transaction) do
    socket = clear_matches(socket)

    if transaction.status == :pending,
      do: maybe_load_matches_for_type(socket, nil, transaction.transaction_type),
      else: socket
  end

  defp clear_matches(socket) do
    socket
    |> assign(:matching_invoices, [])
    |> assign(:selected_invoices, MapSet.new())
    |> assign(:invoice_allocations, %{})
    |> assign(:matching_bills, [])
    |> assign(:selected_bills, MapSet.new())
    |> assign(:bill_allocations, %{})
  end

  def handle_close_categorize(_params, socket) do
    {:noreply,
     socket
     |> assign(:categorizing_transaction, nil)
     |> assign(:categorize_form, %{
       "transaction_type" => "expense",
       "expense_account_id" => nil,
       "revenue_account_id" => nil,
       "transfer_account_id" => nil,
       "category" => "",
       "save_as_rule" => false
     })
     |> clear_matches()}
  end

  def handle_save_categorization(_params, socket) do
    tenant = socket.assigns.tenant

    transaction = categorizing_transaction(socket)

    form = socket.assigns.categorize_form

    cond do
      is_nil(transaction) ->
        {:noreply, put_flash(socket, :error, "No transaction selected")}

      match?({:error, _}, BankTransactionPostingService.validate_required_account(form)) ->
        {:error, msg} = BankTransactionPostingService.validate_required_account(form)
        {:noreply, put_flash(socket, :error, msg)}

      true ->
        categorize_params = %{
          transaction_type: form["transaction_type"],
          category: form["category"],
          expense_account_id: form["expense_account_id"],
          revenue_account_id: form["revenue_account_id"],
          transfer_account_id: form["transfer_account_id"],
          customer_id: form["customer_id"],
          vendor_id: form["vendor_id"]
        }

        if transaction.status in [:posted, :reconciled] do
          case BankTransactionSuccessorService.amend(
                 transaction,
                 categorize_params,
                 tenant,
                 successor_opts(socket, transaction, "categorization-modal")
               ) do
            {:ok, _updated} ->
              {:noreply,
               socket
               |> assign(:categorizing_transaction, nil)
               |> assign(:selected_transaction, nil)
               |> assign(:selected_transaction_id, nil)
               |> put_flash(:success, "Posted transaction categorization updated")
               |> Data.push_transaction_url(nil)
               |> Data.load_filtered_transactions()}

            {:error, reason} ->
              {:noreply,
               put_flash(socket, :error, "Categorization update failed: #{inspect(reason)}")}
          end
        else
          {tag, socket} =
            categorize_and_post_transaction(socket, transaction, categorize_params, form, tenant)

          {tag, socket}
        end
    end
  end

  # ============================================================================
  # handle_info delegates
  # ============================================================================

  def handle_party_created(%{party: party} = payload, socket) do
    party_type =
      payload
      |> Map.get(:party_type, Map.get(payload, :type))
      |> to_string()

    socket = Data.load_parties(socket)

    # The detail pane's phx-click-away may have already cleared selected_transaction
    # (clicking inside the pane fires click-away on the detail pane behind it).
    # Fall back to the saved transaction ID from when the pane was opened.
    txn = socket.assigns[:selected_transaction]
    txn_id = if txn, do: txn.id, else: socket.assigns[:party_creator_txn_id]

    tenant = socket.assigns.tenant

    socket =
      case Data.get_account_transaction(socket, txn_id) do
        {:ok, transaction} ->
          {update_field, form_field} =
            if party_type == "customer",
              do: {:customer_id, "customer_id"},
              else: {:vendor_id, "vendor_id"}

          result =
            if transaction.status in [:posted, :reconciled] do
              BankTransactionSuccessorService.amend(
                transaction,
                %{update_field => party.id},
                tenant,
                successor_opts(socket, transaction, "party-created")
              )
            else
              Banking.categorize_bank_transaction(
                transaction,
                %{update_field => party.id},
                tenant: tenant.id,
                actor: socket.assigns[:actor]
              )
            end

          case result do
            {:ok, updated_txn} ->
              updated_form =
                socket.assigns.categorize_form
                |> Map.put("customer_id", nil)
                |> Map.put("vendor_id", nil)
                |> Map.put(form_field, party.id)

              socket
              |> assign(:selected_transaction, updated_txn)
              |> assign(:selected_transaction_id, updated_txn.id)
              |> assign(:categorize_form, updated_form)
              |> assign(:party_creator_txn_id, nil)
              |> Data.load_filtered_transactions()

            {:error, _} ->
              assign(socket, :party_creator_txn_id, nil)
          end

        {:error, _reason} ->
          assign(socket, :party_creator_txn_id, nil)
      end

    {:noreply, socket}
  end

  def handle_select_account_info(%{id: account_id, name: _name}, socket) do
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

  def handle_select_party_info(%{id: party_id, name: _name}, socket) do
    {customer_id, vendor_id} =
      case String.split(party_id, ":", parts: 2) do
        ["customer", id] -> {id, nil}
        ["vendor", id] -> {nil, id}
        _ -> {nil, nil}
      end

    form = socket.assigns.categorize_form || %{}

    updated_form =
      form
      |> Map.put("customer_id", customer_id)
      |> Map.put("vendor_id", vendor_id)

    {:noreply, assign(socket, :categorize_form, updated_form)}
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp load_transaction_matches(socket, matcher, assign_key, kind) do
    opts = [actor: socket.assigns.actor, date_window_days: 90, limit: 20]

    with {:ok, transaction} <- read_categorizing_transaction(socket),
         {:ok, matches} <- payment_matches(matcher, transaction, socket.assigns.tenant, opts) do
      assign(socket, assign_key, matches)
    else
      {:error, reason} ->
        socket
        |> put_flash(:error, match_error_message(reason, kind))
        |> assign(assign_key, [])
    end
  end

  # Automatic suggestions skip transactions already classified as payments.
  # When reviewing one, search for the document the user still needs to select.
  defp payment_matches(matcher, %{status: :pending} = txn, tenant, opts) do
    cond do
      matcher == InvoiceMatcher and txn.transaction_type == "invoice_payment" and
          Decimal.positive?(txn.amount) ->
        InvoiceMatcher.find_matching_invoices(txn, tenant, opts)

      matcher == BillMatcher and txn.transaction_type == "bill_payment" and
          Decimal.negative?(txn.amount) ->
        BillMatcher.find_matches(txn, tenant, opts)

      true ->
        matcher.suggest_matches(txn, tenant, opts)
    end
  end

  defp payment_matches(matcher, txn, tenant, opts), do: matcher.suggest_matches(txn, tenant, opts)

  defp match_error_message(:not_found, _kind),
    do: "The selected transaction is no longer available."

  defp match_error_message(%Ash.Error.Forbidden{}, kind),
    do: "You do not have permission to view #{kind} match suggestions."

  defp match_error_message(_reason, kind), do: "Could not load #{kind} match suggestions."

  defp categorizing_transaction(socket) do
    case read_categorizing_transaction(socket) do
      {:ok, transaction} -> transaction
      {:error, _reason} -> nil
    end
  end

  defp read_categorizing_transaction(socket) do
    case socket.assigns.categorizing_transaction || socket.assigns[:selected_transaction] do
      %{id: id} -> Data.get_account_transaction(socket, id)
      _ -> {:error, :not_found}
    end
  end

  defp categorize_and_post_transaction(socket, transaction, categorize_params, form, tenant) do
    case categorize_params[:transaction_type] do
      "invoice_payment" ->
        categorize_and_post_invoice_payment(socket, transaction, categorize_params, form, tenant)

      "bill_payment" ->
        categorize_and_post_bill_payment(socket, transaction, categorize_params, form, tenant)

      _ ->
        categorize_and_post_standard(socket, transaction, categorize_params, form, tenant)
    end
  end

  defp categorize_and_post_standard(socket, transaction, categorize_params, form, tenant) do
    case BankTransactionPostingService.categorize_and_post(transaction, categorize_params, tenant,
           actor: socket.assigns[:actor],
           executor_id: "BackfillWeb.BankAccountsLive.Categorization/post_standard"
         ) do
      {:ok, categorized} ->
        rule_message = maybe_create_rule(categorized, form, tenant, socket.assigns[:actor])

        message =
          case rule_message do
            nil -> "Transaction categorized and posted"
            msg -> "Transaction categorized and posted. #{msg}"
          end

        {:noreply,
         socket
         |> deselect_posted(transaction.id)
         |> assign(:categorizing_transaction, nil)
         |> assign(:selected_transaction_id, nil)
         |> assign(:selected_transaction, nil)
         |> put_flash(:success, message)
         |> Data.push_transaction_url(nil)
         |> Data.load_filtered_transactions()}

      {:error, {:post, _transaction, reason}} ->
        {:noreply,
         socket
         |> assign(:categorizing_transaction, nil)
         |> put_flash(:error, "Posting failed; no changes were applied: #{inspect(reason)}")
         |> Data.load_filtered_transactions()}
    end
  end

  defp categorize_and_post_invoice_payment(socket, transaction, _categorize_params, form, tenant) do
    allocations = socket.assigns.invoice_allocations

    if map_size(allocations) == 0 do
      {:noreply,
       put_flash(socket, :error, "Please select at least one invoice to apply payment to")}
    else
      case InvoiceMatcher.link_to_invoice(transaction, tenant, allocations,
             actor: socket.assigns[:actor],
             categorization: %{
               "category" => form["category"],
               "transaction_type" => "invoice_payment"
             },
             executor_id: "BackfillWeb.BankAccountsLive.Categorization/invoice_application",
             surface: :ui
           ) do
        {:ok, result} ->
          rule_message =
            maybe_create_rule(result.bank_transaction, form, tenant, socket.assigns[:actor])

          message =
            case rule_message do
              nil -> "Payment recorded and invoices updated"
              msg -> "Payment recorded and invoices updated. #{msg}"
            end

          {:noreply,
           socket
           |> deselect_posted(transaction.id)
           |> assign(:categorizing_transaction, nil)
           |> assign(:selected_transaction_id, nil)
           |> assign(:selected_transaction, nil)
           |> assign(:matching_invoices, [])
           |> assign(:selected_invoices, MapSet.new())
           |> assign(:invoice_allocations, %{})
           |> put_flash(:success, message)
           |> Data.push_transaction_url(nil)
           |> Data.load_filtered_transactions()}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, SettlementErrors.message(reason, "Failed to apply payment"))}
      end
    end
  end

  defp categorize_and_post_bill_payment(socket, transaction, _categorize_params, form, tenant) do
    selected = MapSet.to_list(socket.assigns.selected_bills)

    case selected do
      [] ->
        {:noreply,
         put_flash(socket, :error, "Please select a bill or expense to match this payment to")}

      [match_key] ->
        post_selected_bill_match(socket, transaction, form, tenant, match_key)

      _ ->
        {:noreply, put_flash(socket, :error, "Please select one match for this payment")}
    end
  end

  defp post_selected_bill_match(socket, transaction, form, tenant, match_key) do
    match = Enum.find(socket.assigns.matching_bills, &(&1.match_key == match_key))
    amount = Map.get(socket.assigns.bill_allocations, match_key, Decimal.abs(transaction.amount))

    with %{document_type: _} = match <- match,
         {:ok, result} <-
           BillMatcher.link_to_bill(transaction, tenant, match, amount,
             actor: socket.assigns[:actor],
             categorization: %{
               "category" => form["category"],
               "transaction_type" => "bill_payment"
             },
             executor_id: "BackfillWeb.BankAccountsLive.Categorization/payable_application",
             surface: :ui
           ) do
      rule_message =
        maybe_create_rule(result.bank_transaction, form, tenant, socket.assigns[:actor])

      message =
        case rule_message do
          nil -> "Payment matched"
          msg -> "Payment matched. #{msg}"
        end

      {:noreply,
       socket
       |> deselect_posted(transaction.id)
       |> reset_bill_payment_state()
       |> put_flash(:success, message)
       |> Data.push_transaction_url(nil)
       |> Data.load_filtered_transactions()}
    else
      nil ->
        {:noreply, put_flash(socket, :error, "Selected match was not found")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to match payment: #{inspect(reason)}")}
    end
  end

  defp reset_bill_payment_state(socket) do
    socket
    |> assign(:categorizing_transaction, nil)
    |> assign(:selected_transaction_id, nil)
    |> assign(:selected_transaction, nil)
    |> assign(:matching_bills, [])
    |> assign(:selected_bills, MapSet.new())
    |> assign(:bill_allocations, %{})
  end

  defp maybe_update_party(form, nil), do: form

  defp maybe_update_party(form, ""),
    do: form |> Map.put("customer_id", nil) |> Map.put("vendor_id", nil)

  defp maybe_update_party(form, party_value) do
    case String.split(party_value, ":", parts: 2) do
      ["customer", id] -> form |> Map.put("customer_id", id) |> Map.put("vendor_id", nil)
      ["vendor", id] -> form |> Map.put("customer_id", nil) |> Map.put("vendor_id", id)
      _ -> form
    end
  end

  defp maybe_create_rule(_transaction, %{"save_as_rule" => false}, _tenant, _actor), do: nil
  defp maybe_create_rule(_transaction, %{"save_as_rule" => nil}, _tenant, _actor), do: nil

  defp maybe_create_rule(transaction, %{"save_as_rule" => true}, tenant, actor) do
    match_pattern = transaction.description || transaction.merchant_name || "Unknown"
    rule_name = "Rule for #{String.slice(String.trim(match_pattern), 0, 80)}"

    case RuleMatcher.create_rule_from_transaction(
           transaction,
           rule_name,
           tenant,
           priority: 50,
           actor: actor
         ) do
      {:ok, rule} ->
        "Rule '#{rule.name}' created."

      {:error, :no_match_pattern} ->
        "Could not create rule — no transaction description or merchant name."

      {:error, :rule_exists} ->
        "Rule for this transaction description already exists."

      {:error, reason} ->
        if unique_constraint_error?(reason) do
          "Rule for this transaction description already exists."
        else
          "Rule creation failed: #{inspect(reason)}"
        end
    end
  end

  defp maybe_create_rule(_, _, _, _), do: nil

  defp successor_opts(socket, transaction, command) do
    predecessor =
      get_in(transaction.metadata || %{}, ["bank_successor_attempt_id"]) ||
        get_in(transaction.metadata || %{}, ["bank_mutation_attempt_id"]) || "legacy"

    [
      actor: socket.assigns[:actor],
      surface: :ui,
      idempotency_scope: "bank-transaction:ui:amend:#{command}",
      idempotency_key: "#{transaction.id}:#{predecessor}",
      correlation_id: "bank-transaction:#{transaction.id}:#{command}",
      executor_id: "BackfillWeb.BankAccountsLive.Categorization/#{command}"
    ]
  end

  defp unique_constraint_error?(%{errors: errors}) when is_list(errors) do
    Enum.any?(errors, fn
      %{class: :invalid, fields: fields} when is_list(fields) ->
        Enum.any?(fields, &(&1 == :name))

      %{class: :unknown, error: error} ->
        duplicate_rule_constraint_error?(error)

      _ ->
        false
    end)
  end

  defp unique_constraint_error?(reason) when is_binary(reason) do
    duplicate_rule_constraint_error?(reason) or String.contains?(reason, "unique")
  end

  defp unique_constraint_error?(_), do: false

  defp duplicate_rule_constraint_error?(error) do
    error
    |> inspect()
    |> then(fn message ->
      String.contains?(message, "finance_bank_transaction_rules_tenant_id_name_index") or
        String.contains?(message, "finance_bank_transaction_rules_unique_name_index")
    end)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

# credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity

defmodule BackfillWeb.BankAccountsLive.Data do
  @moduledoc """
  Data loading and manipulation functions for BankAccountsLive.

  Handles:
  - Loading bank accounts and connections
  - Loading and filtering transactions
  """

  import Phoenix.LiveView, only: [push_patch: 2]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Domains.{Banking, Document, Finance, Ledger}
  alias Backfill.Finance.BankAccountService
  import BackfillWeb.Helpers.BankAccounts, only: [transaction_display_name: 2]

  require Ash.Query

  @doc """
  Loads all bank accounts for the tenant and assigns to socket.
  Additionally loads unlinked GL accounts with bank/credit_card slots.
  """
  def load_bank_accounts(socket) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case Banking.list_bank_accounts(tenant: tenant.id, actor: actor) do
      {:ok, accounts} ->
        # Sort alphabetically by name (case-insensitive)
        sorted_accounts =
          Enum.sort_by(accounts, fn account ->
            (account.name || account.institution_name || "") |> String.downcase()
          end)

        # Load unlinked GL accounts (bank/credit_card slots not tied to a BankAccount)
        unlinked_gl_accounts =
          case load_unlinked_gl_accounts(tenant, sorted_accounts, actor) do
            [] when sorted_accounts == [] ->
              socket.assigns[:unlinked_gl_accounts] || []

            accounts ->
              accounts
          end

        socket
        |> Phoenix.Component.assign(:bank_accounts, sorted_accounts)
        |> Phoenix.Component.assign(:unlinked_gl_accounts, unlinked_gl_accounts)

      {:error, _reason} ->
        socket
        |> Phoenix.Component.assign(:bank_accounts, socket.assigns[:bank_accounts] || [])
        |> Phoenix.Component.assign(
          :unlinked_gl_accounts,
          socket.assigns[:unlinked_gl_accounts] || []
        )
    end
  end

  @doc """
  Loads GL accounts with bank/credit_card slots or sub_types that are not linked to a BankAccount.
  These represent "non-linked" accounts that can be used for manual expense/sales receipt tracking.
  """
  def load_unlinked_gl_accounts(tenant, existing_bank_accounts, actor \\ nil) do
    BankAccountService.list_unlinked_gl_accounts(tenant.id, existing_bank_accounts, actor: actor)
  end

  @doc """
  Loads transactions for an account and applies filters.
  Also calculates status counts for the status tabs.
  """
  def load_filtered_transactions(socket) do
    account = socket.assigns.selected_account

    if account do
      tenant_id = socket.assigns.tenant.id
      date_from = socket.assigns.date_from
      date_to = socket.assigns.date_to
      status_filter = socket.assigns.status_filter
      transaction_type_filter = socket.assigns[:transaction_type_filter]
      search_query = socket.assigns[:search_query] || ""
      sort_field = socket.assigns[:sort_field] || "date"
      sort_direction = socket.assigns[:sort_direction] || :desc

      actor = socket.assigns[:actor]

      # Load all transactions and filter by date first
      all_transactions =
        load_transactions(account.id, tenant_id, actor)
        |> filter_by_date(date_from, date_to)

      # Calculate status counts from date-filtered transactions
      status_counts = calculate_status_counts(all_transactions)

      customer_filter = socket.assigns[:customer_filter]
      vendor_filter = socket.assigns[:vendor_filter]
      category_filter = socket.assigns[:category_filter]

      # Then filter by status, transaction type, party, category, and search
      transactions =
        all_transactions
        |> filter_by_status(status_filter)
        |> filter_by_transaction_type(transaction_type_filter)
        |> filter_by_customer(customer_filter)
        |> filter_by_vendor(vendor_filter)
        |> filter_by_category(category_filter)
        |> filter_by_search(search_query)
        |> sort_transactions(sort_field, sort_direction)
        |> maybe_attach_linked_expenses(status_filter, tenant_id, actor)

      socket
      |> Phoenix.Component.assign(:transactions, transactions)
      |> Phoenix.Component.assign(:status_counts, status_counts)
      |> load_accounts_if_needed()
      |> load_parties_if_needed()
    else
      socket
      |> Phoenix.Component.assign(:transactions, [])
      |> Phoenix.Component.assign(:status_counts, %{pending: 0, posted: 0, excluded: 0})
    end
  end

  @doc """
  Calculates counts for each status from a list of transactions.
  """
  def calculate_status_counts(transactions) do
    Enum.reduce(transactions, %{pending: 0, posted: 0, excluded: 0, reconciled: 0}, fn txn, acc ->
      case txn.status do
        :pending -> Map.update!(acc, :pending, &(&1 + 1))
        :posted -> Map.update!(acc, :posted, &(&1 + 1))
        :excluded -> Map.update!(acc, :excluded, &(&1 + 1))
        :reconciled -> Map.update!(acc, :reconciled, &(&1 + 1))
        _ -> acc
      end
    end)
  end

  @doc """
  Loads all transactions for a bank account.
  """
  def load_transactions(bank_account_id, tenant_id, actor \\ nil) do
    case Banking.list_bank_transactions_for_account(bank_account_id,
           tenant: tenant_id,
           actor: actor
         ) do
      {:ok, transactions} -> transactions
      {:error, _} -> []
    end
  end

  @doc """
  Filters transactions by date range.
  Pass nil for either bound to skip that filter.
  """
  def filter_by_date(transactions, nil, nil), do: transactions

  def filter_by_date(transactions, date_from, nil) do
    Enum.filter(transactions, fn txn ->
      txn_date = DateTime.to_date(txn.posted_at)
      Date.compare(txn_date, date_from) != :lt
    end)
  end

  def filter_by_date(transactions, nil, date_to) do
    Enum.filter(transactions, fn txn ->
      txn_date = DateTime.to_date(txn.posted_at)
      Date.compare(txn_date, date_to) != :gt
    end)
  end

  def filter_by_date(transactions, date_from, date_to) do
    Enum.filter(transactions, fn txn ->
      txn_date = DateTime.to_date(txn.posted_at)
      Date.compare(txn_date, date_from) != :lt and Date.compare(txn_date, date_to) != :gt
    end)
  end

  @doc """
  Filters transactions by status.
  """
  def filter_by_status(transactions, "all"), do: transactions
  def filter_by_status(transactions, :all), do: transactions

  def filter_by_status(transactions, status) when is_binary(status) do
    filter_by_status(transactions, String.to_existing_atom(status))
  end

  def filter_by_status(transactions, status) when is_atom(status) do
    Enum.filter(transactions, &(&1.status == status))
  end

  @doc """
  Filters transactions by transaction type.
  """
  def filter_by_transaction_type(transactions, nil), do: transactions
  def filter_by_transaction_type(transactions, ""), do: transactions

  def filter_by_transaction_type(transactions, type) do
    Enum.filter(transactions, &(&1.transaction_type == type))
  end

  @doc """
  Filters transactions by search query.
  Searches across merchant name, description, and category.
  """
  def filter_by_search(transactions, ""), do: transactions
  def filter_by_search(transactions, nil), do: transactions

  def filter_by_search(transactions, query) do
    query_lower = String.downcase(query)

    Enum.filter(transactions, fn txn ->
      searchable_text =
        [
          txn.merchant_name,
          txn.description,
          txn.category,
          txn.expense_account_code,
          txn.revenue_account_code
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> String.downcase()

      String.contains?(searchable_text, query_lower)
    end)
  end

  @doc """
  Filters transactions by customer_id.
  """
  def filter_by_customer(transactions, nil), do: transactions
  def filter_by_customer(transactions, ""), do: transactions

  def filter_by_customer(transactions, customer_id) do
    Enum.filter(transactions, &(&1.customer_id == customer_id))
  end

  @doc """
  Filters transactions by vendor_id.
  """
  def filter_by_vendor(transactions, nil), do: transactions
  def filter_by_vendor(transactions, ""), do: transactions

  def filter_by_vendor(transactions, vendor_id) do
    Enum.filter(transactions, &(&1.vendor_id == vendor_id))
  end

  @doc """
  Filters transactions by category (GL account ID).
  Checks expense_account_id, revenue_account_id, and transfer_account_id.
  """
  def filter_by_category(transactions, nil), do: transactions
  def filter_by_category(transactions, ""), do: transactions

  def filter_by_category(transactions, account_id) do
    Enum.filter(transactions, fn txn ->
      txn.expense_account_id == account_id or
        txn.revenue_account_id == account_id or
        txn.transfer_account_id == account_id
    end)
  end

  @doc """
  Sorts transactions by the specified field and direction.
  """
  def sort_transactions(transactions, field, direction) do
    sorter =
      case field do
        "date" -> & &1.posted_at
        "amount" -> & &1.amount
        "merchant" -> &transaction_display_name(&1, "")
        "status" -> & &1.status
        _ -> & &1.posted_at
      end

    case direction do
      :asc -> Enum.sort_by(transactions, sorter, &compare_asc/2)
      :desc -> Enum.sort_by(transactions, sorter, &compare_desc/2)
      _ -> Enum.sort_by(transactions, sorter, &compare_desc/2)
    end
  end

  defp compare_asc(a, b) when is_struct(a, DateTime) and is_struct(b, DateTime) do
    DateTime.compare(a, b) != :gt
  end

  defp compare_asc(a, b) when is_struct(a, Decimal) and is_struct(b, Decimal) do
    Decimal.compare(a, b) != :gt
  end

  defp compare_asc(a, b), do: a <= b

  defp compare_desc(a, b) when is_struct(a, DateTime) and is_struct(b, DateTime) do
    DateTime.compare(a, b) != :lt
  end

  defp compare_desc(a, b) when is_struct(a, Decimal) and is_struct(b, Decimal) do
    Decimal.compare(a, b) != :lt
  end

  defp compare_desc(a, b), do: a >= b

  @doc """
  Attaches linked documents (expense, sales_receipt, bank_transfer) to transactions.
  Loads for "posted" and "pending" statuses (pending may have documents from unposting).
  """
  def maybe_attach_linked_expenses(transactions, status, tenant_id, actor \\ nil)

  def maybe_attach_linked_expenses(transactions, status, tenant_id, actor)
      when status in [:posted, :pending, "posted", "pending"] do
    attach_linked_documents(transactions, tenant_id, actor)
  end

  def maybe_attach_linked_expenses(transactions, _status, _tenant_id, _actor) do
    transactions
    |> Enum.map(&Map.put(&1, :linked_document, nil))
    |> Enum.map(&Map.put(&1, :linked_expense, nil))
    |> Enum.map(&Map.put(&1, :linked_sales_receipt, nil))
    |> Enum.map(&Map.put(&1, :linked_bank_transfer, nil))
  end

  defp attach_linked_documents([], _tenant_id, _actor), do: []

  defp attach_linked_documents(transactions, tenant_id, actor) do
    txn_ids = Enum.map(transactions, & &1.id)

    edges_by_transaction =
      case Document.get_bank_mutation_links(txn_ids,
             tenant: tenant_id,
             actor: actor
           ) do
        {:ok, edges} -> Enum.group_by(edges, & &1.source_document_id)
        {:error, _reason} -> %{}
      end

    Enum.map(transactions, fn txn ->
      attempt_id = get_in(txn.metadata || %{}, ["bank_mutation_attempt_id"])

      linked_document =
        edges_by_transaction
        |> Map.get(txn.id, [])
        |> Enum.find(fn edge ->
          metadata = edge.metadata || %{}

          is_binary(attempt_id) and edge.source_system == "bank_transaction_mutation" and
            edge.source_ref == attempt_id and metadata["attempt_id"] == attempt_id and
            metadata["application_status"] == "active"
        end)
        |> case do
          nil -> nil
          edge -> %{id: edge.target_document_id, type: edge.target_document_type}
        end

      txn
      |> Map.put(:linked_document, linked_document)
      |> Map.put(:linked_expense, nil)
      |> Map.put(:linked_sales_receipt, nil)
      |> Map.put(:linked_bank_transfer, nil)
    end)
  end

  @doc """
  Parses a date string with a fallback default.
  """
  def parse_date(nil, default), do: default
  def parse_date("", default), do: default

  def parse_date(date_string, default) do
    case Date.from_iso8601(date_string) do
      {:ok, date} -> date
      {:error, _} -> default
    end
  end

  @doc """
  Loads purchase categories (expenses and non-bank assets), revenue, and transfer accounts.
  """
  def load_categorization_accounts(socket) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]
    current_account = socket.assigns.selected_account

    {:ok, expense_accounts} =
      Ledger.list_accounts_by_type("expense", tenant: tenant.id, actor: actor)

    {:ok, revenue_accounts} =
      Ledger.list_accounts_by_type("revenue", tenant: tenant.id, actor: actor)

    # Load GL accounts for transfers (bank accounts and credit cards from COA)
    # Use slot-based filtering as it's more reliably set than sub_type
    slotted_accounts =
      Ledger.list_canonical_accounts!(
        query: [filter: [slot: [in: ["bank", "credit_card"]]]],
        tenant: tenant.id,
        actor: actor
      )

    # Also include asset/liability accounts with bank/credit_card sub_type as fallback
    {:ok, asset_accounts} = Ledger.list_accounts_by_type("asset", tenant: tenant.id, actor: actor)

    {:ok, liability_accounts} =
      Ledger.list_accounts_by_type("liability", tenant: tenant.id, actor: actor)

    bank_gl_accounts = Enum.filter(asset_accounts, &(&1.sub_type == "bank"))
    credit_card_gl_accounts = Enum.filter(liability_accounts, &(&1.sub_type == "credit_card"))

    # Combine and exclude current account's GL account if linked
    current_gl_account_id = current_account && current_account.gl_account_id

    transfer_accounts =
      (slotted_accounts ++ bank_gl_accounts ++ credit_card_gl_accounts)
      |> Enum.uniq_by(& &1.id)
      |> Enum.filter(fn acct ->
        is_nil(current_gl_account_id) || acct.id != current_gl_account_id
      end)
      |> Enum.sort_by(& &1.name)

    # Keep cash movements in the transfer flow, while allowing purchases to be capitalized.
    purchase_assets =
      Enum.filter(asset_accounts, fn account ->
        account.active and account.sub_type != "bank" and
          account.slot not in ["bank", "credit_card"] and account.id != current_gl_account_id
      end)

    socket
    |> Phoenix.Component.assign(:expense_accounts, expense_accounts ++ purchase_assets)
    |> Phoenix.Component.assign(:revenue_accounts, revenue_accounts)
    |> Phoenix.Component.assign(:transfer_accounts, transfer_accounts)
  end

  @doc """
  Calculates book balance from transactions in a date range.
  """
  def calculate_book_balance(bank_account, start_date, end_date, tenant) do
    {:ok, start_dt} = DateTime.new(start_date, ~T[00:00:00], "Etc/UTC")
    {:ok, end_dt} = DateTime.new(end_date, ~T[23:59:59], "Etc/UTC")

    case Banking.list_bank_transactions_in_date_range(bank_account.id, start_dt, end_dt,
           tenant: tenant.id
         ) do
      {:ok, transactions} ->
        posted = Enum.filter(transactions, &(&1.status in [:posted, :reconciled]))

        case Enum.find(posted, &(&1.currency != bank_account.currency)) do
          nil ->
            {:ok,
             Enum.reduce(posted, Decimal.new(0), fn txn, acc ->
               Decimal.add(acc, txn.amount)
             end)}

          transaction ->
            {:error,
             {:currency_mismatch,
              %{
                transaction_id: transaction.id,
                expected: bank_account.currency,
                got: transaction.currency
              }}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Loads expense, revenue, and transfer accounts if not already loaded.

  Options:
    - `:force` - reload accounts even if already loaded (default: false)
  """
  def load_accounts_if_needed(socket, opts \\ []) do
    force = Keyword.get(opts, :force, false)

    if force or Enum.empty?(socket.assigns.expense_accounts) do
      load_categorization_accounts(socket)
    else
      socket
    end
  end

  @doc """
  Loads customers and vendors for party selection dropdowns.
  """
  def load_parties(socket) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    customers =
      case Finance.list_canonical_customers(tenant: tenant.id, actor: actor) do
        {:ok, list} -> list
        _ -> []
      end

    vendors =
      case Ledger.list_canonical_vendors(tenant: tenant.id, actor: actor) do
        {:ok, list} -> list
        _ -> []
      end

    socket
    |> Phoenix.Component.assign(:customers, customers)
    |> Phoenix.Component.assign(:vendors, vendors)
  end

  @doc """
  Loads customers and vendors if not already loaded.
  """
  def load_parties_if_needed(socket) do
    if Enum.empty?(socket.assigns.customers) and Enum.empty?(socket.assigns.vendors) do
      load_parties(socket)
    else
      socket
    end
  end

  @doc """
  Loads GL accounts suitable for bank account linking.

  Returns accounts with 'bank' or 'credit_card' slots, plus asset/liability accounts
  that don't already have a bank account linked.
  """
  def load_gl_accounts_for_bank_account(tenant) do
    require Ash.Query
    alias Backfill.Resources.Finance.Account

    # Get accounts with bank or credit_card slots
    slotted_accounts =
      Account
      |> Ash.Query.filter(slot in ["bank", "credit_card"])
      |> Ash.read!(tenant: tenant.id)

    # Get asset and liability accounts
    asset_accounts =
      case Ledger.list_accounts_by_type("asset", tenant: tenant.id) do
        {:ok, accounts} -> accounts
        _ -> []
      end

    liability_accounts =
      case Ledger.list_accounts_by_type("liability", tenant: tenant.id) do
        {:ok, accounts} -> accounts
        _ -> []
      end

    # Get existing bank accounts to filter out already-linked GL accounts
    existing_gl_ids =
      case Banking.list_bank_accounts(tenant: tenant.id) do
        {:ok, bank_accounts} ->
          bank_accounts
          |> Enum.map(& &1.gl_account_id)
          |> Enum.reject(&is_nil/1)
          |> MapSet.new()

        _ ->
          MapSet.new()
      end

    # Combine and dedupe, filtering out already-linked accounts
    all_accounts =
      (slotted_accounts ++ asset_accounts ++ liability_accounts)
      |> Enum.uniq_by(& &1.id)
      |> Enum.reject(fn acct -> MapSet.member?(existing_gl_ids, acct.id) end)
      |> Enum.sort_by(& &1.code)

    all_accounts
  end

  @doc """
  Creates a manual bank account from form data.

  Form data should include:
  - account_type: "checking", "savings", "credit_card", etc.
  - name: Display name for the account
  - gl_account_id: Optional GL account to link
  """
  def create_manual_bank_account(tenant, form, actor) do
    require Logger
    alias Backfill.Resources.Finance.Account

    account_type = form["account_type"] || "checking"
    name = form["name"]
    gl_account_id = form["gl_account_id"]

    # Validate name is provided
    if is_nil(name) or name == "" do
      {:error, "Account name is required"}
    else
      # Resolve or auto-create the GL account
      with {:ok, gl_account_id, gl_account_code} <-
             resolve_or_create_gl_account(tenant, gl_account_id, name, account_type, actor) do
        source_id = "manual-#{Ecto.UUID.generate()}"

        Logger.info("Creating manual bank account",
          tenant_id: tenant.id,
          name: name,
          account_type: account_type,
          gl_account_id: gl_account_id
        )

        Banking.create_bank_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: source_id,
            institution_name: "Manual",
            name: name,
            account_type: account_type,
            gl_account_id: gl_account_id,
            gl_account_code: gl_account_code,
            status: :active,
            metadata: %{
              "created_from" => "ui",
              "created_at" => DateTime.to_iso8601(DateTime.utc_now())
            }
          },
          tenant: tenant.id,
          actor: actor
        )
      end
    end
  end

  # If the user selected an existing GL account, look it up.
  # Otherwise, auto-create a matching GL account based on bank account type.
  defp resolve_or_create_gl_account(tenant, gl_account_id, name, account_type, actor)
       when gl_account_id in [nil, ""] do
    alias Backfill.Resources.Finance.Account

    {gl_type, gl_sub_type} = gl_type_for_bank_account(account_type)

    case Ledger.create_canonical_account(
           %{
             tenant_id: tenant.id,
             source_system: "manual",
             source_id: "manual-gl-#{Ecto.UUID.generate()}",
             name: name,
             type: gl_type,
             sub_type: gl_sub_type,
             active: true
           },
           tenant: tenant.id,
           actor: actor
         ) do
      {:ok, gl_account} -> {:ok, gl_account.id, gl_account.code}
      {:error, reason} -> {:error, "Failed to create GL account: #{inspect(reason)}"}
    end
  end

  defp resolve_or_create_gl_account(tenant, gl_account_id, _name, _account_type, actor) do
    alias Backfill.Resources.Finance.Account

    case Ash.get(Account, gl_account_id, tenant: tenant.id, actor: actor) do
      {:ok, account} -> {:ok, account.id, account.code}
      {:error, _} -> {:error, "Selected GL account not found"}
    end
  end

  defp gl_type_for_bank_account("credit_card"), do: {"liability", "credit_card"}
  defp gl_type_for_bank_account(_), do: {"asset", "bank"}

  @doc """
  Creates a manual bank transaction from form data.

  Form data should include:
  - date: Transaction date (ISO8601 string)
  - description: Transaction description/merchant name
  - amount: Amount (string, will be parsed as decimal)
  - transaction_type: "expense", "deposit", etc.
  """
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def create_manual_transaction(tenant, bank_account, form, actor \\ nil) do
    require Logger

    date_string = form["date"]
    description = form["description"]
    amount_string = form["amount"]
    transaction_type = form["transaction_type"] || "expense"

    # Validate required fields
    cond do
      is_nil(description) or description == "" ->
        {:error, "Description is required"}

      is_nil(amount_string) or amount_string == "" ->
        {:error, "Amount is required"}

      true ->
        # Parse date
        date =
          case Date.from_iso8601(date_string) do
            {:ok, d} -> d
            _ -> Date.utc_today()
          end

        # Parse amount
        parsed_amount =
          amount_string
          |> String.replace(",", "")
          |> String.replace("$", "")
          |> String.trim()
          |> Decimal.parse()

        case parsed_amount do
          {amount, _} ->
            # For expenses, make amount negative if not already
            final_amount =
              case transaction_type do
                type when type in ["expense", "bank_fee", "transfer_out"] ->
                  if Decimal.positive?(amount), do: Decimal.negate(amount), else: amount

                _ ->
                  if Decimal.negative?(amount), do: Decimal.negate(amount), else: amount
              end

            # Create posted_at datetime from date
            {:ok, posted_at} = DateTime.new(date, ~T[12:00:00], "Etc/UTC")

            # Generate source_id for the transaction
            source_id = "manual-txn-#{Ecto.UUID.generate()}"

            Logger.info("Creating manual bank transaction",
              tenant_id: tenant.id,
              bank_account_id: bank_account.id,
              amount: Decimal.to_string(final_amount),
              description: description
            )

            Banking.ingest_bank_transaction(
              %{
                tenant_id: tenant.id,
                bank_account_id: bank_account.id,
                canonical: %{
                  "source_system" => "manual",
                  "source_id" => source_id,
                  "posted_at" => DateTime.to_iso8601(posted_at),
                  "amount" => Decimal.to_string(final_amount),
                  "currency" => bank_account.currency,
                  "description" => description,
                  "merchant_name" => description,
                  "transaction_type" => transaction_type,
                  "status" => "pending",
                  "metadata" => %{
                    "created_from" => "ui",
                    "created_at" => DateTime.to_iso8601(DateTime.utc_now())
                  }
                }
              },
              tenant: tenant.id,
              actor: actor
            )

          :error ->
            {:error, "Invalid amount format"}
        end
    end
  end

  # ============================================================================
  # Filtering / sorting handler delegates
  # ============================================================================

  @doc """
  Handles the "filter_transactions" event — updates date/status filters.
  """
  def handle_filter_transactions(params, socket) do
    date_from = parse_date(params["date_from"], socket.assigns.date_from)
    date_to = parse_date(params["date_to"], socket.assigns.date_to)
    status_filter = safe_status_atom(params["status"]) || socket.assigns.status_filter

    {:noreply,
     socket
     |> Phoenix.Component.assign(:date_from, date_from)
     |> Phoenix.Component.assign(:date_to, date_to)
     |> Phoenix.Component.assign(:status_filter, status_filter)
     |> load_filtered_transactions()}
  end

  @doc """
  Handles the "search_transactions" event.
  """
  def handle_search_transactions(%{"search" => query}, socket) do
    {:noreply,
     socket
     |> Phoenix.Component.assign(:search_query, query)
     |> load_filtered_transactions()}
  end

  @doc """
  Handles the "filter_transaction_type" event.
  """
  def handle_filter_transaction_type(%{"transaction_type" => type}, socket) do
    type_filter = if type == "", do: nil, else: type

    {:noreply,
     socket
     |> Phoenix.Component.assign(:transaction_type_filter, type_filter)
     |> load_filtered_transactions()}
  end

  @doc """
  Handles the "filter_customer_selected" message from SearchableSelect.
  """
  def handle_filter_customer_selected(%{id: id}, socket) do
    filter = if id == "" or is_nil(id), do: nil, else: id

    {:noreply,
     socket
     |> Phoenix.Component.assign(:customer_filter, filter)
     |> load_filtered_transactions()}
  end

  @doc """
  Handles the "filter_vendor_selected" message from SearchableSelect.
  """
  def handle_filter_vendor_selected(%{id: id}, socket) do
    filter = if id == "" or is_nil(id), do: nil, else: id

    {:noreply,
     socket
     |> Phoenix.Component.assign(:vendor_filter, filter)
     |> load_filtered_transactions()}
  end

  @doc """
  Handles the "filter_category_selected" message from SearchableSelect.
  """
  def handle_filter_category_selected(%{id: id}, socket) do
    filter = if id == "" or is_nil(id), do: nil, else: id

    {:noreply,
     socket
     |> Phoenix.Component.assign(:category_filter, filter)
     |> load_filtered_transactions()}
  end

  @doc """
  Handles the "set_status_filter" event — updates URL to persist status.
  """
  def handle_set_status_filter(%{"status" => status}, socket) do
    account = socket.assigns.selected_account
    selected_txn_id = socket.assigns[:selected_transaction_id]

    base_path =
      cond do
        account && selected_txn_id ->
          ~p"/banking/#{account.id}/transactions/#{selected_txn_id}"

        account ->
          ~p"/banking/#{account.id}"

        true ->
          ~p"/banking"
      end

    path = "#{base_path}?status=#{status}"

    {:noreply, push_patch(socket, to: path)}
  end

  @doc """
  Handles the "clear_filters" event — resets all filters to defaults.
  """
  def handle_clear_filters(_params, socket) do
    {:noreply,
     socket
     |> Phoenix.Component.assign(:date_from, nil)
     |> Phoenix.Component.assign(:date_to, nil)
     |> Phoenix.Component.assign(:status_filter, :pending)
     |> Phoenix.Component.assign(:transaction_type_filter, nil)
     |> Phoenix.Component.assign(:customer_filter, nil)
     |> Phoenix.Component.assign(:vendor_filter, nil)
     |> Phoenix.Component.assign(:category_filter, nil)
     |> Phoenix.Component.assign(:sort_direction, :asc)
     |> Phoenix.Component.assign(:search_query, "")
     |> load_filtered_transactions()}
  end

  @doc """
  Handles the "sort_change" event — toggles sort direction or changes field.
  """
  def handle_sort_change(%{"field" => field}, socket) do
    current_field = socket.assigns[:sort_field]
    current_dir = socket.assigns[:sort_direction] || :desc

    sort_dir =
      if field == current_field do
        if current_dir == :desc, do: :asc, else: :desc
      else
        :desc
      end

    {:noreply,
     socket
     |> Phoenix.Component.assign(:sort_field, field)
     |> Phoenix.Component.assign(:sort_direction, sort_dir)
     |> load_filtered_transactions()}
  end

  # ============================================================================
  # URL helpers
  # ============================================================================

  @doc """
  Builds and pushes the transaction URL with status filter.
  Used by multiple modules (categorization, bulk_operations, main live view).
  """
  def push_transaction_url(socket, transaction_id) do
    account = socket.assigns.selected_account
    status_filter = socket.assigns.status_filter

    base_path =
      cond do
        is_nil(account) ->
          ~p"/banking"

        is_nil(transaction_id) ->
          ~p"/banking/#{account.id}"

        true ->
          ~p"/banking/#{account.id}/transactions/#{transaction_id}"
      end

    path = "#{base_path}?status=#{status_filter}"

    push_patch(socket, to: path)
  end

  @doc """
  Converts a status string from URL params to an atom safely.
  Returns nil for nil/empty, passes through atoms unchanged.
  """
  def safe_status_atom(nil), do: nil
  def safe_status_atom(""), do: nil
  def safe_status_atom(status) when is_atom(status), do: status

  def safe_status_atom(status) when is_binary(status) do
    String.to_existing_atom(status)
  rescue
    ArgumentError -> nil
  end
end

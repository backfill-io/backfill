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

  alias Backfill.Domains.{Banking, Document, Inbox, Ledger}
  alias Backfill.Finance.BankAccountService
  alias Backfill.Finance.BankTransactionRegister
  alias Backfill.Finance.DirectoryList
  alias Backfill.Resources.Finance.{Customer, Vendor}
  alias Backfill.Resources.Inbox.Task, as: InboxTask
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

        Phoenix.Component.assign(socket,
          bank_accounts: sorted_accounts,
          book_balances:
            if(socket.assigns[:live_action] == :index,
              do: BankAccountService.book_balances(tenant.id, sorted_accounts, actor),
              else: %{}
            ),
          unlinked_gl_accounts: overview_gl_accounts(socket, sorted_accounts)
        )

      {:error, _reason} ->
        Phoenix.Component.assign(socket,
          bank_accounts: [],
          unlinked_gl_accounts: [],
          book_balances: %{}
        )
    end
  end

  defp overview_gl_accounts(socket, bank_accounts) do
    %{tenant: tenant, actor: actor} = socket.assigns

    case BankAccountService.list_unlinked_gl_accounts(tenant.id, bank_accounts, actor: actor) do
      {:ok, []} when bank_accounts == [] and actor.tenant.id == tenant.id ->
        Enum.filter(socket.assigns[:unlinked_gl_accounts] || [], fn account ->
          Map.get(account, :tenant_id) == tenant.id
        end)

      {:ok, accounts} ->
        accounts

      {:error, _reason} ->
        []
    end
  end

  @doc "Fetches a transaction in the selected bank account with the register caller's permissions."
  def get_account_transaction(socket, id) do
    [{^id, result}] = account_transaction_results(socket, [id])
    result
  end

  @doc "Reads the requested IDs in one account-scoped query, returning a result for each input in order."
  def account_transaction_results(socket, ids) do
    requested = Enum.map(ids, fn id -> {id, transaction_uuid(id)} end)
    valid_ids = for {_id, uuid} <- requested, uuid != nil, do: uuid

    case read_account_transactions(socket, valid_ids) do
      {:ok, transactions} ->
        by_id = Map.new(transactions, &{&1.id, {:ok, &1}})
        for {id, uuid} <- requested, do: {id, Map.get(by_id, uuid, {:error, :not_found})}

      {:error, reason} ->
        for {id, _uuid} <- requested, do: {id, {:error, reason}}
    end
  end

  # One malformed ID should only fail its own item in a partial-success action.
  defp transaction_uuid(id) do
    case Ash.Type.cast_input(:uuid, id) do
      {:ok, uuid} -> uuid
      _ -> nil
    end
  end

  defp read_account_transactions(
         %{assigns: %{selected_account: %{id: account_id}}} = socket,
         [_ | _] = ids
       ) do
    Banking.list_bank_transactions_for_account(account_id,
      tenant: socket.assigns.tenant.id,
      actor: socket.assigns.actor,
      authorize?: true,
      query: [filter: [id: [in: ids]]]
    )
  end

  defp read_account_transactions(_socket, _ids), do: {:ok, []}

  @empty_status_counts %{pending: 0, posted: 0, excluded: 0, reconciled: 0}

  @empty_register [
    transactions: [],
    status_counts: @empty_status_counts,
    amount_change_tasks: %{},
    expense_accounts: [],
    revenue_accounts: [],
    transfer_accounts: [],
    account_choices_scope: nil,
    customers: [],
    vendors: [],
    party_choices_scope: nil
  ]

  @doc "Loads filtered transactions and the status tab counts for the selected account."
  def load_filtered_transactions(%{assigns: %{selected_account: nil}} = socket) do
    Phoenix.Component.assign(socket, @empty_register)
  end

  def load_filtered_transactions(socket) do
    assigns = socket.assigns
    account = assigns.selected_account
    tenant_id = assigns.tenant.id
    actor = assigns[:actor]

    filters = [
      date_from: assigns.date_from,
      date_to: assigns.date_to,
      status: assigns.status_filter,
      transaction_type: assigns[:transaction_type_filter],
      customer_id: assigns[:customer_filter],
      vendor_id: assigns[:vendor_filter],
      category_id: assigns[:category_filter],
      search: assigns[:search_query],
      sort_field: assigns[:sort_field],
      sort_direction: assigns[:sort_direction]
    ]

    case BankTransactionRegister.read(account.id, tenant_id, actor, filters) do
      {:ok, rows, counts} ->
        transactions =
          rows
          |> sort_display_names(filters[:sort_field], filters[:sort_direction])
          |> maybe_attach_linked_documents(assigns.status_filter, tenant_id, actor)

        socket
        |> Phoenix.Component.assign(
          transactions: transactions,
          status_counts: counts,
          amount_change_tasks: amount_change_tasks(account.id, tenant_id, actor)
        )
        |> load_accounts_if_needed()
        |> load_parties_if_needed()

      {:error, _reason} ->
        socket
        |> Phoenix.Component.assign(@empty_register)
        |> Phoenix.LiveView.put_flash(:error, "Could not load bank transactions.")
    end
  end

  # Detail links can open transactions outside the current register filters.
  defp amount_change_tasks(account_id, tenant_id, actor) do
    query =
      InboxTask
      |> Ash.Query.filter(
        source_type == "stripe_bank_transaction_amount" and
          metadata["bank_account_id"] == ^account_id
      )
      |> Ash.Query.select([:id, :source_id, :title, :description, :metadata])

    case Inbox.list_tasks_by_type(:bank_amount_change,
           query: query,
           tenant: tenant_id,
           actor: actor,
           authorize?: true
         ) do
      {:ok, tasks} -> Map.new(tasks, &{&1.source_id, &1})
      {:error, _reason} -> %{}
    end
  end

  defp sort_display_names(rows, "merchant", direction) do
    order = if direction == :asc, do: :asc, else: :desc
    Enum.sort_by(rows, &transaction_display_name(&1, ""), order)
  end

  defp sort_display_names(rows, _field, _direction), do: rows

  # Pending transactions can retain document links after unposting.
  defp maybe_attach_linked_documents(transactions, status, tenant_id, actor)
       when status in [:posted, :pending, "posted", "pending"] do
    attach_linked_documents(transactions, tenant_id, actor)
  end

  defp maybe_attach_linked_documents(transactions, _status, _tenant_id, _actor) do
    Enum.map(transactions, &with_linked_document(&1, nil))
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

      with_linked_document(txn, linked_document)
    end)
  end

  defp with_linked_document(transaction, linked_document) do
    Map.merge(transaction, %{
      linked_document: linked_document,
      linked_expense: nil,
      linked_sales_receipt: nil,
      linked_bank_transfer: nil
    })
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

  @doc "Loads the selected register's account choices, including a successfully empty chart."
  def load_accounts_if_needed(socket, opts \\ []) do
    %{tenant: %{id: tenant_id}, selected_account: account, actor: actor} = socket.assigns
    current_gl_id = account && account.gl_account_id
    scope = {tenant_id, actor, current_gl_id}

    if scope == socket.assigns[:account_choices_scope] and not Keyword.get(opts, :force, false) do
      socket
    else
      with {:ok, purchases} <-
             DirectoryList.register_purchase_accounts(tenant_id, actor, current_gl_id),
           {:ok, revenue} <-
             Ledger.list_accounts_by_type("revenue",
               tenant: tenant_id,
               actor: actor,
               authorize?: true,
               query: [sort: [name: :asc, id: :asc]]
             ),
           {:ok, transfers} <- DirectoryList.transfer_accounts(tenant_id, actor, current_gl_id) do
        Phoenix.Component.assign(socket,
          account_choices_scope: scope,
          expense_accounts: purchases,
          revenue_accounts: revenue,
          transfer_accounts: transfers
        )
      else
        {:error, _reason} ->
          Phoenix.Component.assign(socket,
            account_choices_scope: nil,
            expense_accounts: [],
            revenue_accounts: [],
            transfer_accounts: []
          )
      end
    end
  end

  @doc "Refreshes the party dropdowns, including parties created while this register was open."
  def load_parties(socket) do
    %{tenant: %{id: tenant_id}, actor: actor} = socket.assigns
    customers = read_parties(Customer, tenant_id, actor)
    vendors = read_parties(Vendor, tenant_id, actor)

    scope = if match?({:ok, _}, customers) and match?({:ok, _}, vendors), do: {tenant_id, actor}

    Phoenix.Component.assign(socket,
      customers: choices_or_empty(customers),
      vendors: choices_or_empty(vendors),
      party_choices_scope: scope
    )
  end

  defp read_parties(resource, tenant_id, actor) do
    resource
    |> DirectoryList.party_query(tenant_id, actor)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(authorize?: true)
  end

  defp choices_or_empty({:ok, rows}), do: rows
  defp choices_or_empty({:error, _reason}), do: []

  @doc "Reuses both party dropdowns until the company or caller changes."
  def load_parties_if_needed(socket) do
    if socket.assigns[:party_choices_scope] == {socket.assigns.tenant.id, socket.assigns.actor},
      do: socket,
      else: load_parties(socket)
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
    case Ledger.get_canonical_account(gl_account_id, tenant: tenant.id, actor: actor) do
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
  def create_manual_transaction(tenant, bank_account, form, actor) do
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

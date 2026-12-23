# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.Components do
  @moduledoc """
  Render components for the BankAccountsLive LiveView.

  These components handle the visual presentation of:
  - Status pills for filtering
  - Transaction data table
  - Detail pane for transactions
  - Categorization panels (inline and bulk)
  """
  use Phoenix.Component

  use Phoenix.VerifiedRoutes, endpoint: BackfillWeb.Endpoint, router: BackfillWeb.Router

  import BackfillWeb.CoreComponents, only: [icon: 1, styled_select: 1]
  import BackfillWeb.Helpers.BankAccounts
  import BackfillWeb.Helpers.Formatting
  import BackfillWeb.Components.SlideOutPanel
  import BackfillWeb.Components.CategorizeFormFields
  import BackfillWeb.Components.ListPage.DetailPane, only: [detail_pane: 1]

  alias Backfill.Documents.RecordDisplay
  alias Backfill.Resources.Finance.BankReconciliation
  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.FilterPanel
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Helpers.AccountOptions
  alias Phoenix.LiveView.JS

  # ===========================================================================
  # Public Helpers
  # ===========================================================================

  @doc """
  Checks if any accounts are connected (non-manual).
  """
  def has_connected_accounts?(bank_accounts) do
    Enum.any?(bank_accounts, fn account ->
      account.source_system != "manual"
    end)
  end

  @doc "Displays bank observations and book balances with independent dates and currencies."
  attr(:bank, :map, default: nil)
  attr(:book, :map, default: nil)

  def account_balances(assigns) do
    ~H"""
    <div class="space-y-1 tabular-nums">
      <div :if={@bank} class="flex flex-wrap items-baseline gap-x-2">
        <p class="text-xs text-base-content/60">
          Bank balance {balance_date(@bank.balance_as_of)}
        </p>
        <p class="ml-auto text-sm font-semibold text-base-content">
          {format_currency(@bank.current_balance, @bank.currency)}
        </p>
      </div>
      <div :if={@book} class="flex flex-wrap items-baseline gap-x-2">
        <p class="text-xs text-base-content/60">Book balance {balance_date(@book.as_of)}</p>
        <p class="ml-auto text-sm font-semibold text-base-content">
          {if @book.unresolved?, do: "Currency unresolved", else: format_currency(@book.amount, @book.currency)}
        </p>
      </div>
      <span :if={is_nil(@bank) and is_nil(@book)} class="text-base-content/40">—</span>
    </div>
    """
  end

  defp balance_date(nil), do: "· Date unavailable"
  defp balance_date(date), do: "as of #{format_date(date)}"

  # ===========================================================================
  # Status Pills Component
  # ===========================================================================

  @doc """
  Status filter pills shown in the toolbar.
  Replaces the status tabs for a more compact UI.
  """
  attr(:status, :atom, required: true)
  attr(:counts, :map, required: true)
  attr(:account_id, :string, required: true)

  def status_pills(assigns) do
    ~H"""
    <div class="max-w-full overflow-x-auto pb-1">
      <div class="inline-flex min-w-max rounded-lg border border-neutral bg-base-200 p-1">
        <.status_pill
          status="pending"
          label="Pending"
          count={@counts[:pending] || 0}
          active={@status == :pending}
          account_id={@account_id}
        />
        <.status_pill
          status="posted"
          label="Posted"
          count={@counts[:posted] || 0}
          active={@status == :posted}
          account_id={@account_id}
        />
        <.status_pill
          status="excluded"
          label="Excluded"
          count={@counts[:excluded] || 0}
          active={@status == :excluded}
          account_id={@account_id}
        />
        <%!-- <.status_pill status="all" label="All" count={total_count(@counts)} active={@status == "all"} account_id={@account_id} /> --%>
      </div>
    </div>
    """
  end

  attr(:status, :string, required: true)
  attr(:label, :string, required: true)
  attr(:count, :integer, required: true)
  attr(:active, :boolean, default: false)
  attr(:account_id, :string, required: true)

  defp status_pill(assigns) do
    ~H"""
    <.link
      patch={~p"/banking/#{@account_id}?status=#{@status}"}
      class={[
        "px-3 py-1.5 text-sm font-medium rounded-md transition-colors flex items-center gap-2",
        @active && "bg-base-100 shadow-sm text-base-content",
        !@active && "text-base-content/60 hover:text-base-content"
      ]}
    >
      {@label}
      <span class={[
        "px-1.5 py-0.5 text-xs rounded-full",
        @active && status_badge_colors(String.to_existing_atom(@status)),
        !@active && "bg-base-300 text-base-content/60"
      ]}>
        {@count}
      </span>
    </.link>
    """
  end

  defp status_badge_colors(:pending), do: "bg-warning/20 text-warning"
  defp status_badge_colors(:posted), do: "bg-success/20 text-success"
  defp status_badge_colors(:excluded), do: "bg-error/20 text-error"
  defp status_badge_colors(:reconciled), do: "bg-info/20 text-info"
  defp status_badge_colors(_), do: "bg-primary/20 text-primary"

  # ===========================================================================
  # Date Range Filter
  # ===========================================================================

  @doc """
  Simplified date range filter for the transaction list.
  """
  attr(:date_from, :any, default: nil)
  attr(:date_to, :any, default: nil)
  attr(:transaction_type_filter, :string, default: nil)
  attr(:customer_filter, :string, default: nil)
  attr(:vendor_filter, :string, default: nil)
  attr(:category_filter, :string, default: nil)
  attr(:customers, :list, default: [])
  attr(:vendors, :list, default: [])
  attr(:expense_accounts, :list, default: [])
  attr(:revenue_accounts, :list, default: [])
  attr(:transfer_accounts, :list, default: [])

  def date_range_filter(assigns) do
    active_filter_count =
      [
        assigns.date_from,
        assigns.date_to,
        assigns.transaction_type_filter,
        assigns.customer_filter,
        assigns.vendor_filter,
        assigns.category_filter
      ]
      |> Enum.count(&filter_present?/1)

    assigns = assign(assigns, :active_filter_count, active_filter_count)

    ~H"""
    <FilterPanel.filter_panel id="bank-transaction-filters" active_count={@active_filter_count}>
      <div class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4">
        <.live_component
          module={DateRangePicker}
          id="txn-date-range"
          from_key={:date_from}
          to_key={:date_to}
          from_value={@date_from}
          to_value={@date_to}
          label="Date Range"
          filter_event="date_range_filter"
        />
        <form phx-change="filter_transaction_type" class="w-full md:w-auto">
          <.styled_select
            name="transaction_type"
            value={@transaction_type_filter}
            label="Type"
            prompt="All types"
            options={[
              {"Expense", "expense"},
              {"Deposit / Income", "deposit"},
              {"Transfer Out", "transfer_out"},
              {"Transfer In", "transfer_in"},
              {"Credit Card Payment", "credit_card_payment"},
              {"Bank Fee", "bank_fee"},
              {"Refund", "refund"},
              {"Invoice Payment", "invoice_payment"},
              {"Bill Payment", "bill_payment"}
            ]}
            wrapper_class="w-full md:w-52"
          />
        </form>
        <div class="w-full md:w-56">
          <label class="block text-xs font-medium text-base-content/60 mb-1">Customer</label>
          <.live_component
            module={SearchableSelect}
            id="filter-customer-select"
            name="customer_filter"
            value={@customer_filter}
            options={Enum.map(@customers, &%{id: &1.id, name: &1.name})}
            placeholder="All customers"
            on_select="filter_customer_selected"
          />
        </div>
        <div class="w-full md:w-56">
          <label class="block text-xs font-medium text-base-content/60 mb-1">Vendor</label>
          <.live_component
            module={SearchableSelect}
            id="filter-vendor-select"
            name="vendor_filter"
            value={@vendor_filter}
            options={Enum.map(@vendors, &%{id: &1.id, name: &1.name})}
            placeholder="All vendors"
            on_select="filter_vendor_selected"
          />
        </div>
        <div class="w-full md:w-56">
          <label class="block text-xs font-medium text-base-content/60 mb-1">Category</label>
          <.live_component
            module={SearchableSelect}
            id="filter-category-select"
            name="category_filter"
            value={@category_filter}
            options={build_category_options(@expense_accounts, @revenue_accounts, @transfer_accounts)}
            placeholder="All categories"
            on_select="filter_category_selected"
          />
        </div>
        <button
          :if={@active_filter_count > 0}
          type="button"
          phx-click="clear_filters"
          class="self-start px-3 py-2 text-sm text-base-content/70 hover:text-base-content md:self-auto"
        >
          Clear
        </button>
      </div>
    </FilterPanel.filter_panel>
    """
  end

  defp filter_present?(nil), do: false
  defp filter_present?(""), do: false
  defp filter_present?(_), do: true

  defp build_category_options(expense_accounts, revenue_accounts, transfer_accounts) do
    expenses =
      Enum.map(
        expense_accounts,
        &%{
          id: &1.id,
          name: &1.name,
          secondary: if(&1.type == "asset", do: "Asset", else: "Expense")
        }
      )

    revenues = Enum.map(revenue_accounts, &%{id: &1.id, name: &1.name, secondary: "Income"})

    transfers =
      Enum.map(transfer_accounts, &%{id: &1.id, name: &1.name || &1.code, secondary: "Transfer"})

    expenses ++ revenues ++ transfers
  end

  # ===========================================================================
  # Transaction Data Table Component
  # ===========================================================================

  @doc """
  Wrapper around DataTable for transactions.
  Uses the DataTable component with transaction-specific configuration.
  """
  attr(:transactions, :list, required: true)
  attr(:amount_change_tasks, :map, default: %{})
  attr(:selected_id, :string, default: nil)
  attr(:selected_ids, :any, default: MapSet.new())
  attr(:show_detail, :boolean, default: false)
  attr(:reconciliation, :map, default: nil)
  attr(:customers, :list, default: [])
  attr(:vendors, :list, default: [])
  attr(:expense_accounts, :list, default: [])
  attr(:revenue_accounts, :list, default: [])
  attr(:transfer_accounts, :list, default: [])
  attr(:sort_field, :string, default: "date")
  attr(:sort_dir, :atom, default: :desc)
  attr(:status_filter, :atom, default: :pending)

  def transaction_data_table(assigns) do
    # Define columns for the data table
    base_columns = [
      %{id: "date", label: "Date", sortable: true, width: "w-24"},
      %{id: "description", label: "Description", sortable: true},
      %{id: "amount", label: "Amount", sortable: true, width: "w-28", align: :right},
      %{id: "party", label: "From/To", sortable: true, width: "w-60"},
      %{id: "category", label: "Category", sortable: true}
    ]

    # Add "Linked" column for posted transactions
    columns =
      if assigns.status_filter == :posted do
        base_columns ++ [%{id: "linked", label: "Linked", width: "w-36", align: :right}]
      else
        base_columns
      end

    assigns = assign(assigns, :columns, columns)

    ~H"""
    <DataTable.data_table
      id="transactions-table"
      records={@transactions}
      columns={@columns}
      selected_ids={if @reconciliation, do: MapSet.new(@reconciliation.reconciled_transaction_ids), else: @selected_ids}
      selected_id={@selected_id}
      show_detail={@show_detail}
      sort_field={@sort_field}
      sort_dir={@sort_dir}
      toggle_select_event={if @reconciliation, do: JS.push("toggle_reconciled", target: "#bank-reconciliation-component"), else: "toggle_select"}
      select_all_event={unless @reconciliation, do: "select_all"}
      row_selectable?={@reconciliation && (&BankReconciliation.eligible_feed_selection?(@reconciliation, &1))}
      empty_icon="hero-banknotes"
      empty_title="No transactions found"
      empty_subtitle="Try adjusting your filters or sync your bank account"
    >
      <:row :let={txn}>
        <.transaction_row
          txn={txn}
          warning={transaction_warning_label(txn, @amount_change_tasks[txn.id])}
          customers={@customers}
          vendors={@vendors}
          expense_accounts={@expense_accounts}
          revenue_accounts={@revenue_accounts}
          transfer_accounts={@transfer_accounts}
          status_filter={@status_filter}
        />
      </:row>
    </DataTable.data_table>
    """
  end

  attr(:txn, :map, required: true)
  attr(:warning, :string, default: nil)
  attr(:customers, :list, default: [])
  attr(:vendors, :list, default: [])
  attr(:expense_accounts, :list, default: [])
  attr(:revenue_accounts, :list, default: [])
  attr(:transfer_accounts, :list, default: [])
  attr(:status_filter, :atom, default: :pending)

  defp transaction_row(assigns) do
    ~H"""
    <%!-- Date --%>
    <td class="px-4 py-3 text-sm whitespace-nowrap">
      {format_date(@txn.posted_at)}
    </td>

    <%!-- Description --%>
    <td class="px-4 py-3">
      <div class="text-sm text-base-content truncate max-w-[250px]">
        {transaction_display_name(@txn)}
      </div>
      <span :if={@warning} class="badge badge-warning badge-sm mt-1 whitespace-nowrap">
        <.icon name="hero-exclamation-triangle" class="size-3.5" />
        {@warning}
      </span>
    </td>

    <%!-- Amount --%>
    <td class="px-4 py-3 text-right whitespace-nowrap">
      <span class="text-sm">
        {format_currency(@txn.amount, @txn.currency)}
      </span>
    </td>

    <%!-- Customer/Vendor --%>
    <td class="px-4 py-3">
      <span class="text-sm text-base-content truncate block max-w-[150px]">
        {get_party_display(@txn, @customers, @vendors)}
      </span>
    </td>

    <%!-- Category --%>
    <td class="px-4 py-3">
      <div class="flex items-center gap-1.5">
        <span class="text-sm text-base-content truncate block">
          {get_category_display(@txn, @expense_accounts, @revenue_accounts, @transfer_accounts)}
        </span>
        <.rule_badge metadata={@txn.metadata} />
      </div>
    </td>

    <%!-- Linked Document (for posted transactions) --%>
    <%= if @status_filter == :posted do %>
      <td class="px-4 py-3 text-right">
        <%= case linked_document_link(@txn) do %>
          <% {label, path, _icon} -> %>
            <.link navigate={path} class="text-sm text-primary hover:underline">
              {label}
            </.link>
          <% nil -> %>
            <%= cond do %>
              <% linked_expense = Map.get(@txn, :linked_expense) -> %>
                <.link
                  navigate={~p"/expenses/#{linked_expense.id}"}
                  class="text-sm text-primary hover:underline"
                >
                  View Expense
                </.link>
              <% linked_sales_receipt = Map.get(@txn, :linked_sales_receipt) -> %>
                <.link
                  navigate={~p"/sales-receipts/#{linked_sales_receipt.id}"}
                  class="text-sm text-primary hover:underline"
                >
                  View Income
                </.link>
              <% linked_transfer = Map.get(@txn, :linked_bank_transfer) -> %>
                <.link
                  navigate={~p"/transfers/#{linked_transfer.id}"}
                  class="text-sm text-primary hover:underline"
                >
                  View Transfer
                </.link>
              <% true -> %>
                <span class="text-sm text-base-content/40">-</span>
            <% end %>
        <% end %>
      </td>
    <% end %>
    """
  end

  defp transaction_warning_label(_txn, %{metadata: %{"feed_status" => "void"}}),
    do: "Voided by bank"

  defp transaction_warning_label(txn, nil),
    do: if(possible_duplicate_id(txn), do: "Possible duplicate")

  defp transaction_warning_label(_txn, _task), do: "Amount changed"

  defp possible_duplicate_id(%{
         id: id,
         status: :pending,
         source_system: "stripe_financial_connections",
         metadata: %{"possible_duplicate_of" => earlier_id}
       }) do
    case Ash.Type.cast_input(:uuid, earlier_id) do
      {:ok, uuid} when uuid != id -> uuid
      _ -> nil
    end
  end

  defp possible_duplicate_id(_transaction), do: nil

  # ===========================================================================
  # No Account Selected Empty State
  # ===========================================================================

  @doc """
  Empty state shown when no bank account is selected.
  """
  attr(:linking, :boolean, default: false)
  attr(:is_admin, :boolean, default: false)

  def no_account_selected(assigns) do
    ~H"""
    <div class="flex-1 flex flex-col items-center justify-center text-center p-8 bg-base-100">
      <.icon name="hero-building-library" class="size-20 text-base-content/10 mb-6" />
      <h2 class="text-xl font-semibold text-base-content mb-2">No Linked Accounts</h2>
      <p class="text-base-content/60 mb-6 max-w-md">
        Link bank accounts to import transactions. Manual bank and credit card GL accounts still
        appear in the Banking nav and can be used from their registers.
      </p>
      <div :if={@is_admin} class="flex items-center gap-3">
        <button
          type="button"
          phx-click="start_linking"
          disabled={@linking}
          class="btn btn-primary"
          id="link-account-btn-empty"
        >
          <%= if @linking do %>
            <span class="loading loading-spinner loading-sm"></span>
          <% else %>
            <.icon name="hero-link" class="size-5 mr-2" />
          <% end %>
          Link Bank Account
        </button>
      </div>
      <p class="text-xs text-base-content/50 mt-4">
        Manual accounts appear automatically in the sidebar when a GL account uses the "bank" or "credit_card" slot.
      </p>
    </div>
    """
  end

  # ===========================================================================
  # Bulk Categorize Panel
  # ===========================================================================

  attr(:selected_count, :integer, required: true)
  attr(:expense_accounts, :list, default: [])
  attr(:revenue_accounts, :list, default: [])
  attr(:transfer_accounts, :list, default: [])
  attr(:form, :map, required: true)
  attr(:dropdown_open, :boolean, default: false)
  attr(:account_search, :string, default: "")

  def bulk_categorize_panel(assigns) do
    # Determine which accounts to show based on transaction type
    # Search filtering happens in SearchableSelect
    txn_type = assigns.form["transaction_type"] || "expense"

    {accounts, current_value, account_label} =
      case txn_type do
        type
        when type in ["expense", "bank_fee", "credit_card_charge", "credit_card_credit", "refund"] ->
          accts = AccountOptions.hierarchical_account_options(assigns.expense_accounts)
          {accts, assigns.form["expense_account_id"], "Category Account"}

        "deposit" ->
          accts = AccountOptions.hierarchical_account_options(assigns.revenue_accounts)
          {accts, assigns.form["revenue_account_id"], "Income Account"}

        type when type in ["transfer_out", "transfer_in"] ->
          label = if type == "transfer_out", do: "Transfer To", else: "Transfer From"
          # Transfer accounts are GL accounts, not hierarchical
          accts =
            Enum.map(assigns.transfer_accounts, fn acct ->
              %{id: acct.id, name: acct.name || acct.code}
            end)

          {accts, assigns.form["transfer_account_id"], label}

        "credit_card_payment" ->
          # Filter to credit card accounts only
          accts =
            assigns.transfer_accounts
            |> Enum.filter(&(&1.sub_type == "credit_card"))
            |> Enum.map(fn acct ->
              %{id: acct.id, name: acct.name || acct.code}
            end)

          {accts, assigns.form["transfer_account_id"], "Credit Card Account"}

        _ ->
          {[], nil, "Account"}
      end

    assigns =
      assigns
      |> assign(:filtered_accounts, accounts)
      |> assign(:current_account_value, current_value)
      |> assign(:account_label, account_label)

    bulk_categorize_panel_template(assigns)
  end

  # ===========================================================================
  # Transaction Detail Pane
  # ===========================================================================

  @doc """
  Detail pane for viewing and editing a selected transaction.
  Shows transaction details and a categorization form.
  """
  attr(:transaction, :map, required: true)
  attr(:amount_change, :map, default: nil)
  attr(:tenant, :map, required: true)
  attr(:actor, :map, default: nil)
  attr(:register_id, :string, default: nil)
  attr(:form, :map, required: true)
  attr(:active_tab, :string, default: "overview")
  attr(:detail_expanded, :boolean, default: false)
  attr(:expense_accounts, :list, default: [])
  attr(:revenue_accounts, :list, default: [])
  attr(:transfer_accounts, :list, default: [])
  attr(:customers, :list, default: [])
  attr(:vendors, :list, default: [])
  attr(:matching_invoices, :list, default: [])
  attr(:selected_invoices, :any, default: MapSet.new())
  attr(:invoice_allocations, :map, default: %{})
  attr(:matching_bills, :list, default: [])
  attr(:selected_bills, :any, default: MapSet.new())
  attr(:bill_allocations, :map, default: %{})

  def transaction_detail_pane(assigns) do
    txn_type = assigns.form["transaction_type"] || "expense"

    {accounts, current_value, account_label} =
      case txn_type do
        type
        when type in ["expense", "bank_fee", "credit_card_charge", "credit_card_credit", "refund"] ->
          accts = AccountOptions.hierarchical_account_options(assigns.expense_accounts)
          {accts, assigns.form["expense_account_id"], "Category Account"}

        "deposit" ->
          accts = AccountOptions.hierarchical_account_options(assigns.revenue_accounts)
          {accts, assigns.form["revenue_account_id"], "Income Account"}

        type when type in ["transfer_in", "transfer_out", "credit_card_payment"] ->
          # Transfer accounts are GL accounts, not hierarchical
          accts =
            Enum.map(assigns.transfer_accounts, fn acct ->
              %{id: acct.id, name: acct.name || acct.code}
            end)

          label = if type == "transfer_out", do: "Transfer To", else: "Transfer From"
          {accts, assigns.form["transfer_account_id"], label}

        _ ->
          accts = AccountOptions.hierarchical_account_options(assigns.expense_accounts)
          {accts, assigns.form["expense_account_id"], "Category Account"}
      end

    # Build party options
    party_options =
      Enum.map(assigns.customers, &%{id: "customer:#{&1.id}", name: &1.name}) ++
        Enum.map(assigns.vendors, &%{id: "vendor:#{&1.id}", name: &1.name})

    current_party =
      cond do
        assigns.form["customer_id"] -> "customer:#{assigns.form["customer_id"]}"
        assigns.form["vendor_id"] -> "vendor:#{assigns.form["vendor_id"]}"
        true -> nil
      end

    account_required = txn_type not in ["invoice_payment", "bill_payment"]
    account_set = current_value != nil and current_value != ""

    assigns =
      assigns
      |> assign(:accounts, accounts)
      |> assign(:current_account, current_value)
      |> assign(:account_label, account_label)
      |> assign(:party_options, party_options)
      |> assign(:current_party, current_party)
      |> assign(:account_valid, not account_required or account_set)
      |> assign(:possible_duplicate_id, possible_duplicate_id(assigns.transaction))

    transaction_detail_pane_template(assigns)
  end

  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  slot(:inner_block, required: true)

  defp transaction_warning(assigns) do
    ~H"""
    <div
      id={@id}
      role="note"
      class="flex items-start gap-3 rounded-xl border border-warning/40 bg-warning/10 px-4 py-3 text-sm"
    >
      <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0 text-warning" />
      <div class="space-y-1">
        <p class="font-semibold">{@title}</p>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  # Keep the register's normal 90-day span, centred on this bank observation.
  defp comparison_path(account_id, posted_at) do
    date = DateTime.to_date(posted_at)

    first = Date.to_iso8601(Date.add(date, -45))
    last = Date.to_iso8601(Date.add(date, 45))
    ~p"/ledger/accounts/#{account_id}?from=banking&start_date=#{first}&end_date=#{last}"
  end

  # ---------------------------------------------------------------------------
  # Transaction Details Section (read-only metadata above the form)
  # ---------------------------------------------------------------------------

  attr(:transaction, :map, required: true)

  defp transaction_details_section(assigns) do
    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-4">Transaction Details</h3>

      <dl class="grid grid-cols-2 gap-4 text-sm">
        <div class="min-w-0">
          <dt class="text-base-content/60">Transaction ID</dt>
          <dd class="font-medium truncate" title={@transaction.id}>{@transaction.id}</dd>
        </div>
        <div>
          <dt class="text-base-content/60">Posted Date</dt>
          <dd class="font-medium">{format_date(@transaction.posted_at)}</dd>
        </div>
        <div class="col-span-2">
          <dt class="text-base-content/60">Full Description</dt>
          <dd class="font-medium">{@transaction.description || "-"}</dd>
        </div>
        <div :if={@transaction.status == :excluded && Map.get(@transaction, :excluded_reason)} class="col-span-2">
          <dt class="text-base-content/60">Reason for exclusion</dt>
          <dd class="font-medium">{@transaction.excluded_reason}</dd>
        </div>
        <%= if @transaction.merchant_name do %>
          <div class="col-span-2">
            <dt class="text-base-content/60">Merchant Name</dt>
            <dd class="font-medium">{@transaction.merchant_name}</dd>
          </div>
        <% end %>
      </dl>

      <% linked = linked_record_links(@transaction) %>
      <%= if linked != [] do %>
        <div class="mt-4 pt-3 border-t border-neutral space-y-2">
          <%= for {label, path, icon, amount, currency} <- linked do %>
            <.link
              navigate={path}
              class="text-sm text-primary hover:underline inline-flex items-center gap-1"
            >
              <.icon name={icon} class="size-4" /> {label}
              <span class="text-base-content/50">
                ({format_currency(amount, currency)})
              </span>
            </.link>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  defp linked_record_links(transaction) do
    case linked_document_link(transaction) do
      {label, path, icon} -> [{label, path, icon, transaction.amount, transaction.currency}]
      nil -> []
    end
  end

  defp linked_document_link(%{linked_document: %{id: id, type: "expense"}}),
    do: {"View Expense", ~p"/expenses/#{id}", "hero-document-text"}

  defp linked_document_link(%{linked_document: %{id: id, type: "deposit"}}),
    do: {"View Deposit", ~p"/deposits/#{id}", "hero-banknotes"}

  defp linked_document_link(%{linked_document: %{id: id, type: "bank_transfer"}}),
    do: {"View Transfer", ~p"/transfers/#{id}", "hero-arrows-right-left"}

  defp linked_document_link(%{linked_document: %{id: id, type: "payment"}}),
    do: {"View Payment", ~p"/payments/#{id}", "hero-banknotes"}

  defp linked_document_link(%{linked_document: %{id: id, type: "bill_payment"}}),
    do: {"View Bill Payment", ~p"/bill-payments/#{id}", "hero-banknotes"}

  defp linked_document_link(_transaction), do: nil

  # ---------------------------------------------------------------------------
  # Categorize Section (the editable form)
  # ---------------------------------------------------------------------------

  attr(:transaction, :map, required: true)
  attr(:form, :map, required: true)
  attr(:accounts, :list, required: true)
  attr(:current_account, :string, default: nil)
  attr(:account_label, :string, required: true)
  attr(:party_options, :list, required: true)
  attr(:current_party, :string, default: nil)
  attr(:matching_invoices, :list, default: [])
  attr(:selected_invoices, :any, default: MapSet.new())
  attr(:invoice_allocations, :map, default: %{})
  attr(:matching_bills, :list, default: [])
  attr(:selected_bills, :any, default: MapSet.new())
  attr(:bill_allocations, :map, default: %{})

  defp categorize_section(assigns) do
    categorize_section_template(assigns)
  end

  # ---------------------------------------------------------------------------
  # Summary Panel (right rail)
  # ---------------------------------------------------------------------------

  attr(:transaction, :map, required: true)

  defp bank_transaction_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Amount</span>
          <span class="font-medium text-base-content">
            {format_currency(@transaction.amount, @transaction.currency)}
          </span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.transaction_status_badge status={@transaction.status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Currency</span>
          <span>{@transaction.currency}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@transaction.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{format_datetime(@transaction.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end

  # ===========================================================================
  # Invoice Allocation Panel
  # ===========================================================================

  attr(:transaction, :map, required: true)
  attr(:matching_invoices, :list, default: [])
  attr(:selected_invoices, :any, default: MapSet.new())
  attr(:invoice_allocations, :map, default: %{})

  defp invoice_allocation_panel(assigns) do
    deposit_amount = Decimal.abs(assigns.transaction.amount)

    total_allocated =
      assigns.invoice_allocations
      |> Map.values()
      |> Enum.reduce(Decimal.new(0), fn amt, acc -> Decimal.add(acc, amt) end)

    unapplied = Decimal.sub(deposit_amount, total_allocated)
    has_matches = assigns.matching_invoices != []

    assigns =
      assigns
      |> assign(:deposit_amount, deposit_amount)
      |> assign(:total_allocated, total_allocated)
      |> assign(:unapplied, unapplied)
      |> assign(:has_matches, has_matches)

    invoice_allocation_panel_template(assigns)
  end

  # ===========================================================================
  # Bill Match Panel
  # ===========================================================================

  attr(:transaction, :map, required: true)
  attr(:matching_bills, :list, default: [])
  attr(:selected_bills, :any, default: MapSet.new())
  attr(:bill_allocations, :map, default: %{})

  defp bill_match_panel(assigns) do
    payment_amount = Decimal.abs(assigns.transaction.amount)

    total_allocated =
      assigns.bill_allocations
      |> Map.values()
      |> Enum.reduce(Decimal.new(0), fn amt, acc -> Decimal.add(acc, amt) end)

    unapplied = Decimal.sub(payment_amount, total_allocated)

    assigns =
      assigns
      |> assign(:payment_amount, payment_amount)
      |> assign(:total_allocated, total_allocated)
      |> assign(:unapplied, unapplied)
      |> assign(:has_matches, assigns.matching_bills != [])

    bill_match_panel_template(assigns)
  end

  defp format_date_short(nil), do: "—"
  defp format_date_short(%Date{} = date), do: Calendar.strftime(date, "%b %d, %Y")
  defp format_date_short(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date_short(_), do: "—"

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp transaction_status_badge(assigns) do
    ~H"""
    <span class={[
      "px-2 py-0.5 rounded-full text-xs font-medium",
      @status == :pending && "bg-warning/20 text-warning",
      @status == :posted && "bg-success/20 text-success",
      @status == :excluded && "bg-error/20 text-error",
      @status == :reconciled && "bg-info/20 text-info"
    ]}>
      {@status |> to_string() |> String.capitalize()}
    </span>
    """
  end

  @doc """
  Small badge shown in transaction row when a rule matched this transaction.
  """
  attr(:metadata, :map, default: %{})

  def rule_badge(assigns) do
    matched_rule = get_in(assigns.metadata || %{}, ["matched_rule"])
    assigns = assign(assigns, :matched_rule, matched_rule)

    ~H"""
    <%= if @matched_rule do %>
      <span
        class="inline-flex items-center justify-center size-5 rounded-full shrink-0 bg-info/15 text-info"
        title={"Rule: #{@matched_rule["rule_name"] || "Matched rule"}"}
      >
        <.icon name="hero-funnel-solid" class="size-3" />
      </span>
    <% end %>
    """
  end

  defp get_party_display(txn, customers, vendors) do
    metadata = Map.get(txn, :metadata) || %{}
    customer_id = Map.get(txn, :customer_id) || metadata["customer_id"]
    vendor_id = Map.get(txn, :vendor_id) || metadata["vendor_id"]

    cond do
      customer_id ->
        case Enum.find(customers, &(&1.id == customer_id)) do
          nil -> "—"
          customer -> customer.name
        end

      vendor_id ->
        case Enum.find(vendors, &(&1.id == vendor_id)) do
          nil -> "—"
          vendor -> vendor.name
        end

      true ->
        "—"
    end
  end

  defp get_category_display(txn, expense_accounts, revenue_accounts, transfer_accounts) do
    cond do
      # Look up by ID first
      txn.expense_account_id ->
        find_account_name(txn.expense_account_id, expense_accounts)

      txn.revenue_account_id ->
        find_account_name(txn.revenue_account_id, revenue_accounts)

      txn.transfer_account_id ->
        find_account_name(txn.transfer_account_id, transfer_accounts)

      # Fall back to code fields (for legacy data)
      txn.expense_account_code && txn.expense_account_code != "" ->
        txn.expense_account_code

      txn.revenue_account_code && txn.revenue_account_code != "" ->
        txn.revenue_account_code

      txn.transfer_account_code && txn.transfer_account_code != "" ->
        txn.transfer_account_code

      txn.category && txn.category != "" ->
        txn.category

      true ->
        "—"
    end
  end

  defp find_account_name(account_id, accounts) do
    case Enum.find(accounts, &(&1.id == account_id)) do
      nil -> "—"
      account -> account.name || account.code || "—"
    end
  end

  embed_templates("templates/*.html", suffix: "_template")
end

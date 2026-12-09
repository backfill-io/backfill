# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankTransactionRuleLive do
  @moduledoc """
  LiveView for managing bank transaction auto-categorization rules.

  Paginated rules list with new/edit form via live_action routing.
  """
  use BackfillWeb, :live_view

  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias BackfillWeb.Components.ListPage
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Helpers.AccountOptions

  import BackfillWeb.CoreComponents, only: [styled_select: 1, icon: 1]

  @per_page 25

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant
    tenant_user = socket.assigns[:current_tenant_user]

    if tenant_user && tenant_user.role == :admin do
      socket =
        socket
        |> assign(:tenant, tenant)
        |> assign(:current_page, :banking)
        |> assign(:toolbar_width, :contained)
        |> assign(:page_title, "Transaction Rules")
        |> assign(:rules, [])
        |> assign(:page, 1)
        |> assign(:per_page, @per_page)
        |> assign(:total_rules, 0)
        |> assign(:bank_accounts, [])
        |> assign(:expense_account_groups, [])
        |> assign(:revenue_account_groups, [])
        |> assign(:selected_expense_account_id, nil)
        |> assign(:selected_revenue_account_id, nil)
        |> assign(:editing_rule, nil)
        |> assign(:form, nil)
        |> assign(:submitting, false)

      socket =
        cond do
          not connected?(socket) -> socket
          socket.assigns.live_action == :index -> load_rules(socket)
          true -> load_accounts(socket)
        end

      {:ok, socket, layout: false}
    else
      {:ok, push_navigate(socket, to: "/")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      case socket.assigns.live_action do
        :index ->
          socket
          |> assign(:editing_rule, nil)
          |> assign(:form, nil)

        :new ->
          socket
          |> assign(:editing_rule, nil)
          |> assign(:form, to_form(default_form_data()))
          |> assign(:page_title, "New Rule")
          |> assign(:selected_expense_account_id, nil)
          |> assign(:selected_revenue_account_id, nil)

        :edit ->
          load_rule_for_edit(socket, params["id"])
      end

    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app {assigns}>
      <div class="max-w-7xl mx-auto py-8 px-4">
        <%= if @live_action in [:new, :edit] do %>
          <.rule_form
            form={@form}
            editing_rule={@editing_rule}
            bank_accounts={@bank_accounts}
            expense_account_groups={@expense_account_groups}
            revenue_account_groups={@revenue_account_groups}
            selected_expense_account_id={@selected_expense_account_id}
            selected_revenue_account_id={@selected_revenue_account_id}
            submitting={@submitting}
            live_action={@live_action}
          />
        <% else %>
          <div class="flex items-center justify-between mb-6">
            <div>
              <.link navigate={~p"/banking"} class="text-sm text-primary hover:underline">
                &larr; Back to Bank Accounts
              </.link>
              <h1 class="text-2xl font-semibold text-base-content mt-2">Categorization Rules</h1>
              <p class="text-sm text-base-content/60 mt-1">
                Rules automatically categorize bank transactions by merchant name or description pattern.
              </p>
            </div>
            <.link navigate={~p"/banking/rules/new"} class="btn btn-primary">
              <.icon name="hero-plus" class="size-4" /> New Rule
            </.link>
          </div>

          <.rules_list
            rules={@rules}
            page={@page}
            total_rules={@total_rules}
            per_page={@per_page}
          />
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  # ============================================================================
  # Components
  # ============================================================================

  attr(:rules, :list, required: true)
  attr(:page, :integer, required: true)
  attr(:total_rules, :integer, required: true)
  attr(:per_page, :integer, required: true)

  defp rules_list(assigns) do
    total_pages = max(1, ceil(assigns.total_rules / assigns.per_page))
    assigns = assign(assigns, :total_pages, total_pages)

    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
      <%= if Enum.empty?(@rules) and @page == 1 do %>
        <div class="p-12 text-center">
          <.icon name="hero-funnel" class="size-12 mx-auto text-base-content/20 mb-4" />
          <h3 class="text-lg font-medium text-base-content mb-2">No rules yet</h3>
          <p class="text-sm text-base-content/60 max-w-sm mx-auto mb-6">
            Rules automatically categorize bank transactions when they sync.
          </p>
          <.link navigate={~p"/banking/rules/new"} class="btn btn-primary btn-sm">
            Create Your First Rule
          </.link>
        </div>
      <% else %>
        <table class="w-full">
          <thead class="bg-base-200/50 text-xs text-base-content/60 uppercase tracking-wide">
            <tr>
              <th class="px-4 py-3 text-left font-medium">Rule</th>
              <th class="px-4 py-3 text-left font-medium">Pattern</th>
              <th class="px-4 py-3 text-left font-medium">Action</th>
              <th class="px-4 py-3 text-center font-medium">Matches</th>
              <th class="px-4 py-3 text-center font-medium">Status</th>
              <th class="px-4 py-3 text-right font-medium"></th>
            </tr>
          </thead>
          <tbody class="divide-y divide-neutral">
            <%= for rule <- @rules do %>
              <tr class="hover:bg-base-200/30 transition-colors">
                <td class="px-4 py-3">
                  <div class="flex items-center gap-1.5">
                    <div>
                      <span class="font-medium text-sm text-base-content">{rule.name}</span>
                      <div class="text-xs text-base-content/40">Priority {rule.priority}</div>
                    </div>
                  </div>
                </td>
                <td class="px-4 py-3">
                  <code class="text-xs bg-base-200 px-2 py-0.5 rounded text-base-content/70">
                    {rule.description_pattern || rule.merchant_pattern || "\u2014"}
                  </code>
                </td>
                <td class="px-4 py-3">
                  <div class="text-sm">
                    <span class="capitalize text-base-content/80">{rule.transaction_type}</span>
                    <%= if rule.expense_account do %>
                      <span class="text-base-content/30"> &rarr; </span>
                      <span class="text-xs text-base-content/60">
                        {rule.expense_account.code} {rule.expense_account.name}
                      </span>
                    <% end %>
                    <%= if rule.revenue_account do %>
                      <span class="text-base-content/30"> &rarr; </span>
                      <span class="text-xs text-base-content/60">
                        {rule.revenue_account.code} {rule.revenue_account.name}
                      </span>
                    <% end %>
                  </div>
                  <%= if rule.category do %>
                    <div class="text-xs text-base-content/40">{rule.category}</div>
                  <% end %>
                </td>
                <td class="px-4 py-3 text-center">
                  <span class="font-mono text-sm text-base-content/70">{rule.match_count}</span>
                  <%= if rule.last_matched_at do %>
                    <div class="text-xs text-base-content/40">
                      {format_relative_time(rule.last_matched_at)}
                    </div>
                  <% end %>
                </td>
                <td class="px-4 py-3 text-center">
                  <button
                    type="button"
                    phx-click="toggle_enabled"
                    phx-value-id={rule.id}
                    class={[
                      "px-2.5 py-1 rounded-full text-xs font-medium transition-colors",
                      rule.enabled && "bg-success/15 text-success hover:bg-success/25",
                      not rule.enabled && "bg-base-300 text-base-content/40 hover:bg-base-200"
                    ]}
                  >
                    {if rule.enabled, do: "Enabled", else: "Disabled"}
                  </button>
                </td>
                <td class="px-4 py-3 text-right">
                  <div class="flex items-center justify-end gap-1">
                    <.link
                      navigate={~p"/banking/rules/#{rule.id}/edit"}
                      class="btn btn-ghost btn-xs"
                    >
                      <.icon name="hero-pencil" class="size-3.5" />
                    </.link>
                    <button
                      type="button"
                      phx-click="delete_rule"
                      phx-value-id={rule.id}
                      data-confirm="Are you sure you want to delete this rule?"
                      class="btn btn-ghost btn-xs text-error"
                    >
                      <.icon name="hero-trash" class="size-3.5" />
                    </button>
                  </div>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>

        <%= if @total_rules > @per_page do %>
          <ListPage.Layout.pagination
            page={@page}
            total_pages={@total_pages}
            per_page={@per_page}
            total_count={@total_rules}
            record_name="rules"
          />
        <% end %>
      <% end %>
    </div>
    """
  end

  attr(:form, :map, required: true)
  attr(:editing_rule, :map, default: nil)
  attr(:bank_accounts, :list, default: [])
  attr(:expense_account_groups, :list, default: [])
  attr(:revenue_account_groups, :list, default: [])
  attr(:selected_expense_account_id, :string, default: nil)
  attr(:selected_revenue_account_id, :string, default: nil)
  attr(:submitting, :boolean, default: false)
  attr(:live_action, :atom, required: true)

  defp rule_form(assigns) do
    ~H"""
    <div class="max-w-3xl mx-auto">
      <div class="mb-6">
        <.link navigate={~p"/banking/rules"} class="text-sm text-primary hover:underline">
          &larr; Back to Rules
        </.link>
        <h1 class="text-2xl font-semibold text-base-content mt-2">
          {if @live_action == :new, do: "New Rule", else: "Edit Rule"}
        </h1>
      </div>

      <.form for={@form} phx-change="validate" phx-submit="save" class="space-y-6">
        <%!-- Basic Info --%>
        <div class="bg-base-100 rounded-lg border border-neutral p-5">
          <h3 class="text-sm font-medium text-base-content mb-4">Rule Details</h3>
          <div class="space-y-4">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1">
                Rule Name <span class="text-error">*</span>
              </label>
              <input
                type="text"
                name="rule[name]"
                value={@form[:name].value}
                required
                placeholder="e.g., Amazon Purchases"
                class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
              />
            </div>

            <div class="grid grid-cols-2 gap-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Priority
                </label>
                <input
                  type="number"
                  name="rule[priority]"
                  value={@form[:priority].value}
                  min="0"
                  max="100"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
                <p class="text-xs text-base-content/50 mt-1">
                  Higher priority rules are evaluated first
                </p>
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Bank Account (Optional)
                </label>
                <.styled_select
                  name="rule[bank_account_id]"
                  value={@form[:bank_account_id].value}
                  options={
                    Enum.map(@bank_accounts, fn a -> {"#{a.name} (#{a.institution_name})", a.id} end)
                  }
                  prompt="All accounts"
                />
              </div>
            </div>
          </div>
        </div>

        <%!-- Matching Criteria --%>
        <div class="bg-base-100 rounded-lg border border-neutral p-5">
          <h3 class="text-sm font-medium text-base-content mb-4">Matching Criteria</h3>
          <div class="space-y-4">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1">
                Merchant Pattern (Optional)
              </label>
              <input
                type="text"
                name="rule[merchant_pattern]"
                value={@form[:merchant_pattern].value}
                required={@form[:description_pattern].value in [nil, ""]}
                placeholder="e.g., AMZN, Uber, Starbucks"
                class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
              />
              <p class="text-xs text-base-content/50 mt-1">
                Case-insensitive match against the merchant name; combine with a description when needed
              </p>
            </div>

            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1">
                Description Pattern (Optional)
              </label>
              <input
                type="text"
                name="rule[description_pattern]"
                value={@form[:description_pattern].value}
                required={@form[:merchant_pattern].value in [nil, ""]}
                placeholder="Additional pattern to match description"
                class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
              />
              <p class="text-xs text-base-content/50 mt-1">
                Case-insensitive match against the bank-provided transaction description
              </p>
              <p class="text-xs text-base-content/50 mt-1">
                At least one merchant or description pattern is required.
              </p>
            </div>

            <div class="grid grid-cols-2 gap-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Min Amount
                </label>
                <input
                  type="number"
                  name="rule[min_amount]"
                  value={@form[:min_amount].value}
                  step="0.01"
                  min="0"
                  placeholder="0.00"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Max Amount
                </label>
                <input
                  type="number"
                  name="rule[max_amount]"
                  value={@form[:max_amount].value}
                  step="0.01"
                  min="0"
                  placeholder="No limit"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
            </div>
          </div>
        </div>

        <%!-- Actions --%>
        <div class="bg-base-100 rounded-lg border border-neutral p-5">
          <h3 class="text-sm font-medium text-base-content mb-4">Categorization</h3>
          <div class="space-y-4">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1">
                Transaction Type <span class="text-error">*</span>
              </label>
              <.styled_select
                name="rule[transaction_type]"
                value={@form[:transaction_type].value}
                options={[
                  {"Expense", "expense"},
                  {"Deposit / Income", "deposit"},
                  {"Transfer Out", "transfer_out"},
                  {"Transfer In", "transfer_in"},
                  {"Credit Card Payment", "credit_card_payment"},
                  {"Bank Fee", "bank_fee"},
                  {"Refund", "refund"}
                ]}
                prompt="Select type..."
                required
              />
            </div>

            <%= if @form[:transaction_type].value in ["expense", "bank_fee"] do %>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Expense Account
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="expense-account-select"
                  name="rule[expense_account_id]"
                  value={@selected_expense_account_id}
                  grouped={true}
                  groups={@expense_account_groups}
                  placeholder="Search expense accounts..."
                  on_select="expense_account_selected"
                />
              </div>
            <% end %>

            <%= if @form[:transaction_type].value in ["deposit", "refund"] do %>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Income Account
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="revenue-account-select"
                  name="rule[revenue_account_id]"
                  value={@selected_revenue_account_id}
                  grouped={true}
                  groups={@revenue_account_groups}
                  placeholder="Search income accounts..."
                  on_select="revenue_account_selected"
                />
              </div>
            <% end %>

            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-1">
                Category / Memo
              </label>
              <input
                type="text"
                name="rule[category]"
                value={@form[:category].value}
                placeholder="e.g., Office Supplies"
                class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
              />
            </div>
          </div>
        </div>

        <%!-- Form Actions --%>
        <div class="flex items-center justify-end gap-3 pt-2">
          <.link
            navigate={~p"/banking/rules"}
            class="px-4 py-2 text-sm font-medium rounded-full bg-base-300 hover:bg-base-200 transition"
          >
            Cancel
          </.link>
          <button
            type="submit"
            disabled={@submitting}
            class="px-4 py-2 text-sm font-medium rounded-full bg-primary text-primary-content hover:bg-primary/90 transition disabled:opacity-50"
          >
            {if @submitting, do: "Saving...", else: save_button_text(@live_action)}
          </button>
        </div>
      </.form>
    </div>
    """
  end

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_info({"expense_account_selected", %{id: id}}, socket) do
    account_id = if id == "", do: nil, else: id
    {:noreply, assign(socket, :selected_expense_account_id, account_id)}
  end

  @impl true
  def handle_info({"revenue_account_selected", %{id: id}}, socket) do
    account_id = if id == "", do: nil, else: id
    {:noreply, assign(socket, :selected_revenue_account_id, account_id)}
  end

  @impl true
  def handle_event("prev_page", _params, socket) do
    page = max(1, socket.assigns.page - 1)

    {:noreply,
     socket
     |> assign(:page, page)
     |> load_rules()}
  end

  @impl true
  def handle_event("next_page", _params, socket) do
    total_pages = max(1, ceil(socket.assigns.total_rules / @per_page))
    page = min(total_pages, socket.assigns.page + 1)

    {:noreply,
     socket
     |> assign(:page, page)
     |> load_rules()}
  end

  @impl true
  def handle_event("validate", %{"rule" => params}, socket) do
    form = to_form(params)
    {:noreply, assign(socket, :form, form)}
  end

  @impl true
  def handle_event("save", %{"rule" => params}, socket) do
    socket = assign(socket, :submitting, true)

    result =
      case socket.assigns.live_action do
        :new ->
          create_rule(socket, params)

        :edit ->
          update_rule(socket, params)
      end

    case result do
      {:ok, _rule} ->
        {:noreply,
         socket
         |> put_flash(:success, flash_message(socket.assigns.live_action))
         |> push_navigate(to: ~p"/banking/rules")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Failed to save rule: #{format_error(reason)}")}
    end
  end

  @impl true
  def handle_event("toggle_enabled", %{"id" => rule_id}, socket) do
    opts = ash_opts(socket)

    with {:ok, rule} <- Banking.get_bank_transaction_rule(rule_id, opts),
         {:ok, _updated} <-
           Banking.update_bank_transaction_rule(rule, %{enabled: not rule.enabled}, opts) do
      {:noreply,
       socket
       |> put_flash(:success, "Rule #{if rule.enabled, do: "disabled", else: "enabled"}")
       |> load_rules()}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to update rule: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("delete_rule", %{"id" => rule_id}, socket) do
    opts = ash_opts(socket)

    with {:ok, rule} <- Banking.get_bank_transaction_rule(rule_id, opts),
         :ok <- Banking.destroy_bank_transaction_rule(rule, opts) do
      {:noreply,
       socket
       |> put_flash(:success, "Rule deleted")
       |> load_rules()}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to delete rule: #{inspect(reason)}")}
    end
  end

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp load_rules(socket) do
    page = socket.assigns.page
    offset = (page - 1) * @per_page

    opts =
      Keyword.merge(ash_opts(socket),
        query: [sort: [priority: :desc, inserted_at: :asc, id: :asc]],
        page: [offset: offset, limit: @per_page, count: true],
        load: [:expense_account, :revenue_account]
      )

    case Banking.list_bank_transaction_rules(opts) do
      {:ok, %{results: [], count: count}} when page > 1 and offset >= count ->
        socket |> assign(:page, max(1, ceil(count / @per_page))) |> load_rules()

      {:ok, %{results: rules, count: count}} ->
        assign(socket, rules: rules, total_rules: count)

      {:error, _reason} ->
        assign(socket, rules: [], total_rules: 0, page: 1)
    end
  end

  defp load_accounts(socket) do
    opts = ash_opts(socket)

    bank_accounts =
      case Banking.list_active_bank_accounts(opts) do
        {:ok, accounts} -> accounts
        {:error, _} -> []
      end

    expense_accounts =
      case Ledger.list_accounts_by_type("expense", opts) do
        {:ok, accounts} -> accounts
        {:error, _} -> []
      end

    revenue_accounts =
      case Ledger.list_accounts_by_type("revenue", opts) do
        {:ok, accounts} -> accounts
        {:error, _} -> []
      end

    expense_groups = AccountOptions.grouped_account_options(expense_accounts)
    revenue_groups = AccountOptions.grouped_account_options(revenue_accounts)

    socket
    |> assign(:bank_accounts, bank_accounts)
    |> assign(:expense_account_groups, expense_groups)
    |> assign(:revenue_account_groups, revenue_groups)
  end

  defp load_rule_for_edit(socket, rule_id) do
    case Banking.get_bank_transaction_rule(rule_id, ash_opts(socket)) do
      {:ok, rule} ->
        form_data = %{
          "name" => rule.name,
          "priority" => to_string(rule.priority || 0),
          "bank_account_id" => rule.bank_account_id,
          "merchant_pattern" => rule.merchant_pattern || "",
          "description_pattern" => rule.description_pattern || "",
          "min_amount" => format_decimal(rule.min_amount),
          "max_amount" => format_decimal(rule.max_amount),
          "transaction_type" => rule.transaction_type || "",
          "expense_account_id" => rule.expense_account_id,
          "revenue_account_id" => rule.revenue_account_id,
          "category" => rule.category || ""
        }

        socket
        |> assign(:editing_rule, rule)
        |> assign(:form, to_form(form_data))
        |> assign(:page_title, "Edit Rule • #{rule.name}")
        |> assign(:selected_expense_account_id, rule.expense_account_id)
        |> assign(:selected_revenue_account_id, rule.revenue_account_id)

      {:error, _} ->
        socket
        |> put_flash(:error, "Rule not found")
        |> push_navigate(to: ~p"/banking/rules")
    end
  end

  defp create_rule(socket, params) do
    attrs = %{
      tenant_id: socket.assigns.tenant.id,
      name: params["name"],
      priority: parse_integer(params["priority"]),
      bank_account_id: if(params["bank_account_id"] != "", do: params["bank_account_id"]),
      merchant_pattern: params["merchant_pattern"],
      description_pattern:
        if(params["description_pattern"] != "", do: params["description_pattern"]),
      min_amount: parse_decimal(params["min_amount"]),
      max_amount: parse_decimal(params["max_amount"]),
      transaction_type: params["transaction_type"],
      expense_account_id:
        if(params["expense_account_id"] != "", do: params["expense_account_id"]),
      revenue_account_id:
        if(params["revenue_account_id"] != "", do: params["revenue_account_id"]),
      category: if(params["category"] != "", do: params["category"])
    }

    Banking.create_bank_transaction_rule(attrs, ash_opts(socket))
  end

  defp update_rule(socket, params) do
    attrs = %{
      name: params["name"],
      priority: parse_integer(params["priority"]),
      bank_account_id: if(params["bank_account_id"] != "", do: params["bank_account_id"]),
      merchant_pattern: params["merchant_pattern"],
      description_pattern:
        if(params["description_pattern"] != "", do: params["description_pattern"]),
      min_amount: parse_decimal(params["min_amount"]),
      max_amount: parse_decimal(params["max_amount"]),
      transaction_type: params["transaction_type"],
      expense_account_id:
        if(params["expense_account_id"] != "", do: params["expense_account_id"]),
      revenue_account_id:
        if(params["revenue_account_id"] != "", do: params["revenue_account_id"]),
      category: if(params["category"] != "", do: params["category"])
    }

    Banking.update_bank_transaction_rule(socket.assigns.editing_rule, attrs, ash_opts(socket))
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp ash_opts(socket),
    do: [actor: socket.assigns.actor, tenant: socket.assigns.tenant.id, authorize?: true]

  defp default_form_data do
    %{
      "name" => "",
      "priority" => "0",
      "bank_account_id" => "",
      "merchant_pattern" => "",
      "description_pattern" => "",
      "min_amount" => "",
      "max_amount" => "",
      "transaction_type" => "expense",
      "expense_account_id" => nil,
      "revenue_account_id" => nil,
      "category" => ""
    }
  end

  defp save_button_text(:new), do: "Create Rule"
  defp save_button_text(:edit), do: "Update Rule"

  defp flash_message(:new), do: "Rule created successfully"
  defp flash_message(:edit), do: "Rule updated successfully"

  defp parse_integer(nil), do: 0
  defp parse_integer(""), do: 0
  defp parse_integer(str) when is_binary(str), do: String.to_integer(str)
  defp parse_integer(int) when is_integer(int), do: int

  defp parse_decimal(nil), do: nil
  defp parse_decimal(""), do: nil

  defp parse_decimal(str) when is_binary(str) do
    case Decimal.parse(str) do
      {decimal, _} -> decimal
      :error -> nil
    end
  end

  defp format_decimal(nil), do: ""
  defp format_decimal(%Decimal{} = d), do: Decimal.to_string(d)

  defp format_error(%Ash.Error.Invalid{} = error) do
    error.errors
    |> Enum.map_join(", ", fn e -> e.message end)
  end

  defp format_error(reason), do: inspect(reason)

  defp format_relative_time(nil), do: ""

  defp format_relative_time(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "just now"
      diff < 3_600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3_600)}h ago"
      diff < 604_800 -> "#{div(diff, 86_400)}d ago"
      true -> Calendar.strftime(dt, "%b %d")
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.CommandPaletteLive do
  @moduledoc """
  Global command palette (⌘K / Ctrl+K).

  Provides quick navigation and search across:
  - Documents (by ID, external ID, type)
  - Quarantine records (by workflow, reason)
  - Policies (by name)
  - Navigation items
  - Recent items
  - Actions (create new policy, etc.)
  """
  use BackfillWeb, :live_view

  on_mount({BackfillWeb.Live.StickyAuth, "finance:read"})

  alias Backfill.Documents.RecordDisplay
  alias Backfill.Search
  alias BackfillWeb.CommandPalette.FilteredLists

  @max_results 8
  @debounce_ms 150

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:open, false)
     |> assign(:inline_mode, false)
     |> assign(:query, "")
     |> assign(:results, [])
     |> assign(:selected_index, 0)
     |> assign(:recent_items, [])
     |> assign(:active_tab, "all"), layout: false}
  end

  @impl true
  def handle_event("open", _, socket) do
    {:noreply,
     socket
     |> assign(:open, true)
     |> assign(:inline_mode, false)
     |> assign(:query, "")
     |> assign(:active_tab, "all")
     |> assign(:results, build_default_results(socket))
     |> assign(:selected_index, 0)}
  end

  @impl true
  def handle_event("open_inline", _, socket) do
    {:noreply,
     socket
     |> assign(:open, true)
     |> assign(:inline_mode, true)
     |> assign(:query, "")
     |> assign(:active_tab, "all")
     |> assign(:results, build_default_results(socket))
     |> assign(:selected_index, 0)}
  end

  @impl true
  def handle_event("close", _, socket) do
    {:noreply, assign(socket, :open, false)}
  end

  @impl true
  def handle_event("search", %{"query" => query}, socket) do
    # Reset tab when query changes
    socket = assign(socket, :active_tab, "all")

    results =
      if String.trim(query) == "" do
        build_default_results(socket)
      else
        search_all(query, socket)
      end

    {:noreply,
     socket
     |> assign(:query, query)
     |> assign(:results, results)
     |> assign(:selected_index, 0)}
  end

  @impl true
  def handle_event("select", %{"index" => index}, socket) do
    index = String.to_integer(index)
    {:noreply, assign(socket, :selected_index, index)}
  end

  @impl true
  def handle_event("navigate", %{"index" => index}, socket) do
    index = String.to_integer(index)
    result = Enum.at(socket.assigns.results, index)

    if result do
      handle_result_action(result, socket)
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("confirm", _, socket) do
    result = Enum.at(socket.assigns.results, socket.assigns.selected_index)

    if result do
      handle_result_action(result, socket)
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("move_up", _, socket) do
    new_index = max(0, socket.assigns.selected_index - 1)
    {:noreply, assign(socket, :selected_index, new_index)}
  end

  @impl true
  def handle_event("move_down", _, socket) do
    max_index = max(0, length(socket.assigns.results) - 1)
    new_index = min(max_index, socket.assigns.selected_index + 1)
    {:noreply, assign(socket, :selected_index, new_index)}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    # Temporarily set active_tab so search_all applies the right filter
    socket = assign(socket, :active_tab, tab)

    results =
      if String.trim(socket.assigns.query) == "" do
        # For specific tabs with no query, load recent records from that category
        case tab do
          "all" ->
            build_default_results(socket)

          "customers" ->
            results = Search.recent(socket.assigns.tenant.id, socket.assigns[:actor], :customers)
            browse_customers(results.customers) ++ browse_vendors(results.vendors)

          "invoices" ->
            results = Search.recent(socket.assigns.tenant.id, socket.assigns[:actor], :invoices)
            browse_invoices(results.invoices)

          _ ->
            filter_by_tab(build_default_results(socket), tab)
        end
      else
        search_all(socket.assigns.query, socket)
      end

    {:noreply,
     socket
     |> assign(:results, results)
     |> assign(:selected_index, 0)}
  end

  # Smart prompt detection - checks if query looks like a natural language JE request
  defp handle_result_action(%{type: :navigate, path: path}, socket) when is_binary(path) do
    add_to_recent(socket, path)
    # Push navigation to client hook for fast live navigation
    {:noreply,
     socket
     |> assign(:open, false)
     |> push_event("navigate", %{path: path})}
  end

  defp handle_result_action(%{type: :action, action: {:navigate, path}}, socket)
       when is_binary(path) do
    # Push navigation to client hook for fast live navigation
    {:noreply,
     socket
     |> assign(:open, false)
     |> push_event("navigate", %{path: path})}
  end

  defp handle_result_action(%{type: :action}, socket) do
    {:noreply, assign(socket, :open, false)}
  end

  defp handle_result_action(_, socket), do: {:noreply, socket}

  # Search functions

  defp build_default_results(socket) do
    nav_items(socket) ++ actions(socket) ++ socket.assigns.recent_items
  end

  defp search_all(query, socket) do
    query = String.downcase(query)

    # In-memory searches (no DB)
    nav_results = search_nav(query, socket)
    action_results = search_actions(query, socket)
    filtered_list_results = FilteredLists.search(query)

    results = Search.search(socket.assigns.tenant.id, socket.assigns[:actor], query)

    db_results =
      search_documents(results.documents) ++
        search_entities(results.entities) ++
        search_accounts(results.accounts) ++
        search_uploads(results.uploads) ++
        search_quarantine(results.quarantine) ++ search_policies(results.policies)

    (nav_results ++ action_results ++ filtered_list_results ++ db_results)
    |> filter_by_tab(socket.assigns.active_tab)
    |> Enum.take(@max_results * 2)
  end

  defp search_nav(query, socket) do
    nav_items(socket)
    |> Enum.filter(fn item -> fuzzy_match?(item.label, query) end)
    |> Enum.take(3)
  end

  defp search_actions(query, socket) do
    actions(socket)
    |> Enum.filter(fn item -> fuzzy_match?(item.label, query) end)
    |> Enum.take(2)
  end

  # Filtered list search — matches queries like "paid invoices" against the registry
  @document_meta %{
    "Invoice" => %{icon: "hero-document-currency-dollar", path: "/invoices"},
    "Credit Memo" => %{icon: "hero-document-minus", path: "/credit-memos"},
    "Sales Receipt" => %{icon: "hero-arrow-down-circle", path: "/sales-receipts"},
    "Bill" => %{icon: "hero-document-minus", path: "/vendor-bills"},
    "Bill Payment" => %{icon: "hero-banknotes", path: "/bill-payments"},
    "Payment" => %{icon: "hero-banknotes", path: "/payments"},
    "Expense" => %{icon: "hero-receipt-percent", path: "/expenses"},
    "Deposit" => %{icon: "hero-arrow-down-on-square", path: "/deposits"},
    "Payout" => %{icon: "hero-arrow-up-on-square", path: "/payouts"},
    "Transfer" => %{icon: "hero-arrows-right-left", path: "/transfers"},
    "Item" => %{icon: "hero-cube", path: "/items"}
  }

  defp search_documents(rows) do
    Enum.map(rows, fn [id, doc_type, display_label] ->
      meta = Map.fetch!(@document_meta, doc_type)

      %{
        type: :navigate,
        category: doc_type <> "s",
        icon: meta.icon,
        label: display_label,
        description: doc_type,
        path: "#{meta.path}/#{id}"
      }
    end)
    |> Enum.take(@max_results)
  end

  defp search_entities(rows) do
    Enum.map(rows, fn [id, entity_type, name, email] ->
      {icon, path_prefix, category} =
        case entity_type do
          "Customer" -> {"hero-user-group", "/customers", "Customers"}
          "Vendor" -> {"hero-building-storefront", "/vendors", "Vendors"}
        end

      %{
        type: :navigate,
        category: category,
        icon: icon,
        label: name,
        description: email || entity_type,
        path: "#{path_prefix}/#{id}"
      }
    end)
  end

  defp search_accounts(results) do
    Enum.map(results, fn acct ->
      %{
        type: :navigate,
        category: "Accounts",
        icon: "hero-banknotes",
        label: "#{acct.code || ""} #{acct.name}" |> String.trim(),
        description: "#{acct.type} account register",
        path: ~p"/ledger/accounts/#{acct.id}"
      }
    end)
  end

  defp search_uploads(results) do
    Enum.map(results, fn u ->
      %{
        type: :navigate,
        category: "File Cabinet",
        icon: "hero-folder-open",
        label: u.filename,
        description: u.content_type || "File",
        path: "/files/#{u.id}"
      }
    end)
  end

  defp search_quarantine(results) do
    Enum.map(results, fn record ->
      %{
        type: :navigate,
        category: "Quarantine",
        icon: "hero-exclamation-triangle",
        label: record.workflow,
        description: "#{record.reason} (#{record.status})",
        path:
          if(record.task_id,
            do: ~p"/inbox/#{record.task_id}?type=errors",
            else: ~p"/inbox?type=errors"
          )
      }
    end)
  end

  defp search_policies(results) do
    Enum.map(results, fn policy ->
      %{
        type: :navigate,
        category: "Policies",
        icon: "hero-document-text",
        label: policy.name,
        description: policy.description || "Accounting policy",
        path: ~p"/policies/#{policy.id}/edit"
      }
    end)
  end

  defp browse_customers(results) do
    Enum.map(results, fn c ->
      %{
        type: :navigate,
        category: "Customers",
        icon: "hero-user-group",
        label: c.name,
        description: c.email || "Customer",
        path: ~p"/customers/#{c.id}"
      }
    end)
  end

  defp browse_vendors(results) do
    Enum.map(results, fn v ->
      %{
        type: :navigate,
        category: "Vendors",
        icon: "hero-building-storefront",
        label: v.name,
        description: v.email || "Vendor",
        path: ~p"/vendors/#{v.id}"
      }
    end)
  end

  defp browse_invoices(results) do
    Enum.map(results, fn doc ->
      %{
        type: :navigate,
        category: "Invoices",
        icon: "hero-document-currency-dollar",
        label: RecordDisplay.label(doc),
        description: "Invoice",
        path: ~p"/invoices/#{doc.id}"
      }
    end)
  end

  @tab_categories %{
    "pages" => ["Overview", "Money In", "Money Out", "Banking", "Ledger", "Settings"],
    "invoices" => ["Invoices"],
    "customers" => ["Customers", "Vendors"],
    "actions" => ["Create"]
  }

  defp filter_by_tab(results, "all"), do: results

  defp filter_by_tab(results, tab) do
    case Map.get(@tab_categories, tab) do
      nil -> results
      categories -> Enum.filter(results, &(&1.category in categories))
    end
  end

  # Navigation items - matches current nav.ex structure

  defp nav_items(socket) do
    tenant = socket.assigns[:tenant]

    if tenant do
      [
        # Overview
        %{
          type: :navigate,
          category: "Overview",
          icon: "hero-home",
          label: "Dashboard",
          description: "Go to dashboard",
          path: ~p"/dashboard"
        },
        %{
          type: :navigate,
          category: "Overview",
          icon: "hero-inbox",
          label: "Inbox",
          description: "View tasks and notifications",
          path: ~p"/inbox"
        },
        # Money In
        %{
          type: :navigate,
          category: "Money In",
          icon: "hero-document-currency-dollar",
          label: "Invoices",
          description: "Manage invoices",
          path: ~p"/invoices"
        },
        %{
          type: :navigate,
          category: "Money In",
          icon: "hero-banknotes",
          label: "Payments",
          description: "View payments received",
          path: ~p"/payments"
        },
        %{
          type: :navigate,
          category: "Money In",
          icon: "hero-clipboard-document-list",
          label: "Sales Orders",
          description: "View sales orders",
          path: ~p"/sales-orders"
        },
        %{
          type: :navigate,
          category: "Money In",
          icon: "hero-arrow-down-circle",
          label: "Sales Receipts",
          description: "View sales receipts",
          path: ~p"/sales-receipts"
        },
        %{
          type: :navigate,
          category: "Money In",
          icon: "hero-document-minus",
          label: "Credit Memos",
          description: "View credit memos",
          path: ~p"/credit-memos"
        },
        %{
          type: :navigate,
          category: "Money In",
          icon: "hero-user-group",
          label: "Customers",
          description: "Manage customers",
          path: ~p"/customers"
        },
        # Money Out
        %{
          type: :navigate,
          category: "Money Out",
          icon: "hero-document-minus",
          label: "Bills",
          description: "Manage vendor bills",
          path: ~p"/vendor-bills"
        },
        %{
          type: :navigate,
          category: "Money Out",
          icon: "hero-banknotes",
          label: "Bill Payments",
          description: "View bill payments",
          path: ~p"/bill-payments"
        },
        %{
          type: :navigate,
          category: "Money Out",
          icon: "hero-receipt-percent",
          label: "Expenses",
          description: "Track expenses",
          path: ~p"/expenses"
        },
        %{
          type: :navigate,
          category: "Money Out",
          icon: "hero-building-storefront",
          label: "Vendors",
          description: "Manage vendors",
          path: ~p"/vendors"
        },
        # Banking
        %{
          type: :navigate,
          category: "Banking",
          icon: "hero-building-library",
          label: "Bank Accounts",
          description: "View bank accounts",
          path: ~p"/banking"
        },
        %{
          type: :navigate,
          category: "Banking",
          icon: "hero-arrows-right-left",
          label: "Transfers",
          description: "View bank transfers",
          path: ~p"/transfers"
        },
        %{
          type: :navigate,
          category: "Banking",
          icon: "hero-arrow-down-on-square",
          label: "Deposits",
          description: "View deposits",
          path: ~p"/deposits"
        },
        %{
          type: :navigate,
          category: "Banking",
          icon: "hero-arrow-up-on-square",
          label: "Payouts",
          description: "View payouts",
          path: ~p"/payouts"
        },
        # Accounting
        %{
          type: :navigate,
          category: "Accounting",
          icon: "hero-book-open",
          label: "Ledger",
          description: "Browse journal entries",
          path: ~p"/ledger"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "Profit & Loss",
          description: "Income statement report",
          path: ~p"/reports/profit-and-loss"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "Balance Sheet",
          description: "Assets, liabilities & equity",
          path: ~p"/reports/balance-sheet"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "AR Aging",
          description: "Accounts receivable aging",
          path: ~p"/reports/ar-aging"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "AP Aging",
          description: "Accounts payable aging",
          path: ~p"/reports/ap-aging"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-document-text",
          label: "Form 1099",
          description: "1099 payment report",
          path: ~p"/reports/form-1099"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "Revenue Collection",
          description: "Revenue collection report",
          path: ~p"/reports/revenue-collection"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "Revenue by Customer",
          description: "Revenue breakdown by customer",
          path: ~p"/reports/revenue-by-customer"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "Revenue by Product",
          description: "Revenue breakdown by product",
          path: ~p"/reports/revenue-by-product"
        },
        %{
          type: :navigate,
          category: "Reports",
          icon: "hero-chart-bar",
          label: "Reconciliation",
          description: "Account reconciliation",
          path: ~p"/reports/reconciliation"
        },
        %{
          type: :navigate,
          category: "Accounting",
          icon: "hero-banknotes",
          label: "Chart of Accounts",
          description: "Manage accounts",
          path: ~p"/ledger/accounts"
        },
        %{
          type: :navigate,
          category: "Accounting",
          icon: "hero-adjustments-horizontal",
          label: "Posting Rules",
          description: "Manage posting rules",
          path: ~p"/policies"
        },

        # Products
        %{
          type: :navigate,
          category: "Products",
          icon: "hero-cube",
          label: "Items",
          description: "Manage products and services",
          path: ~p"/items"
        },
        # Settings
        %{
          type: :navigate,
          category: "Settings",
          icon: "hero-building-office-2",
          label: "Company",
          description: "Company settings",
          path: ~p"/settings/general"
        },
        # Data
        %{
          type: :navigate,
          category: "Data",
          icon: "hero-link",
          label: "Connectors",
          description: "Manage integrations",
          path: ~p"/connectors"
        },
        %{
          type: :navigate,
          category: "Data",
          icon: "hero-folder-open",
          label: "File Cabinet",
          description: "Browse uploaded files",
          path: ~p"/files"
        },
        %{
          type: :navigate,
          category: "Data",
          icon: "hero-clock",
          label: "Import History",
          description: "View import history",
          path: ~p"/imports"
        }
      ]
    else
      []
    end
  end

  # Actions

  defp actions(socket) do
    tenant = socket.assigns[:tenant]

    if tenant do
      [
        %{
          type: :action,
          category: "Create",
          icon: "hero-plus",
          label: "New Invoice",
          description: "Create a new invoice",
          action: {:navigate, ~p"/invoices/new"}
        },
        %{
          type: :action,
          category: "Create",
          icon: "hero-plus",
          label: "New Customer",
          description: "Add a new customer",
          action: {:navigate, ~p"/customers/new"}
        },
        %{
          type: :action,
          category: "Create",
          icon: "hero-plus",
          label: "New Vendor",
          description: "Add a new vendor",
          action: {:navigate, ~p"/vendors/new"}
        },
        %{
          type: :action,
          category: "Create",
          icon: "hero-plus",
          label: "New Bill",
          description: "Create a vendor bill",
          action: {:navigate, ~p"/vendor-bills/new"}
        },
        %{
          type: :action,
          category: "Create",
          icon: "hero-plus",
          label: "New Expense",
          description: "Record an expense",
          action: {:navigate, ~p"/expenses/new"}
        }
      ]
    else
      []
    end
  end

  defp add_to_recent(_socket, _path) do
    # For now, no-op. In future, could store in ETS or session
    :ok
  end

  # Matching — substring or word-prefix based (not character-level fuzzy)

  defp fuzzy_match?(text, query) when is_binary(text) and is_binary(query) do
    text = String.downcase(text)
    query = String.downcase(query)

    String.contains?(text, query) or word_prefix_match?(text, query) or
      chars_in_order?(text, query)
  end

  defp fuzzy_match?(_, _), do: false

  defp word_prefix_match?(text, query) do
    text
    |> String.split()
    |> Enum.any?(&String.starts_with?(&1, query))
  end

  defp chars_in_order?(text, query) when is_binary(text) and is_binary(query) do
    text_chars = String.graphemes(text)
    query_chars = String.graphemes(query)
    chars_in_order?(text_chars, query_chars)
  end

  defp chars_in_order?(_text_chars, []), do: true
  defp chars_in_order?([], _query_chars), do: false

  defp chars_in_order?([tc | text_rest], [qc | query_rest] = query_chars) do
    if tc == qc do
      chars_in_order?(text_rest, query_rest)
    else
      chars_in_order?(text_rest, query_chars)
    end
  end

  defp palette_tab(assigns) do
    active_class =
      if assigns.tab == assigns.active_tab,
        do: "bg-primary text-primary-content",
        else: "text-base-content/60 hover:bg-base-200"

    assigns = assign(assigns, :class, active_class)

    ~H"""
    <button
      type="button"
      phx-click="switch_tab"
      phx-value-tab={@tab}
      class={"px-3 py-1 text-xs font-medium rounded-full #{@class}"}
    >
      {@label}
    </button>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id="command-palette"
      phx-hook="CommandPalette"
      class="contents"
    >
      <%= if @open do %>
        <%!-- Click-away overlay (transparent, no blur) --%>
        <div
          class="fixed inset-0 z-[99]"
          phx-click="close"
        >
        </div>

        <%!-- Dropdown positioned under the toolbar search box --%>
        <div
          id="command-palette-dropdown"
          class={[
            "fixed z-[100]",
            not @inline_mode && "w-full max-w-xl left-1/2 -translate-x-1/2 top-[15vh]"
          ]}
          role="dialog"
          aria-modal="true"
          {if @inline_mode, do: [{"phx-hook", "CommandPalettePosition"}], else: []}
        >
          <div class="bg-base-100 rounded-xl shadow-2xl border border-neutral overflow-hidden">
            <%!-- Search Input (only shown in standalone mode) --%>
            <%= if not @inline_mode do %>
              <form phx-change="search" phx-submit="confirm" class="flex items-center px-4 border-b border-neutral">
                <.icon name="hero-magnifying-glass" class="size-5 text-base-content/50" />
                <input
                  type="text"
                  name="query"
                  value={@query}
                  placeholder="Search for anything..."
                  class="flex-1 px-3 py-3 text-sm bg-transparent text-base-content placeholder:text-base-content/40 focus:outline-none"
                  phx-debounce="150"
                  autofocus
                  autocomplete="off"
                  id="command-palette-input"
                />
                <button type="button" phx-click="close" class="p-1 rounded hover:bg-base-200 transition-colors">
                  <.icon name="hero-x-mark" class="size-4 text-base-content/50" />
                </button>
              </form>
            <% end %>

            <%!-- Category Tabs --%>
            <div class="flex items-center gap-1 px-4 py-2 border-b border-neutral bg-base-200/30 overflow-x-auto">
              <.palette_tab tab="all" active_tab={@active_tab} label="All" />
              <.palette_tab tab="pages" active_tab={@active_tab} label="Pages" />
              <.palette_tab tab="invoices" active_tab={@active_tab} label="Invoices" />
              <.palette_tab tab="customers" active_tab={@active_tab} label="Customers" />
              <.palette_tab tab="actions" active_tab={@active_tab} label="Actions" />
            </div>

            <%!-- Results --%>
            <div class="max-h-[400px] overflow-y-auto">
              <%= if length(@results) == 0 do %>
                <div class="px-4 py-8 text-center text-base-content/50">
                  <.icon name="hero-magnifying-glass" class="size-8 mx-auto mb-2 opacity-50" />
                  <p class="text-sm">No results found</p>
                </div>
              <% else %>
                <div class="py-1">
                  <%= if @query == "" do %>
                    <div class="px-4 py-1.5 text-xs font-medium text-base-content/40 uppercase tracking-wider">
                      Quick Actions
                    </div>
                  <% end %>
                  <ul role="listbox">
                    <%= for {result, index} <- Enum.with_index(@results) do %>
                      <.result_item
                        result={result}
                        index={index}
                        selected={index == @selected_index}
                      />
                    <% end %>
                  </ul>
                </div>
              <% end %>
            </div>

            <%!-- Footer --%>
            <div class="px-4 py-2 border-t border-neutral bg-base-200/30 flex items-center justify-between text-xs text-base-content/40">
              <div class="flex items-center gap-3">
                <span class="flex items-center gap-1">
                  <kbd class="px-1 py-0.5 bg-base-300 rounded text-[10px]">↑↓</kbd>
                  <span>navigate</span>
                </span>
                <span class="flex items-center gap-1">
                  <kbd class="px-1 py-0.5 bg-base-300 rounded text-[10px]">↵</kbd>
                  <span>select</span>
                </span>
              </div>
              <span class="flex items-center gap-1">
                <kbd class="px-1 py-0.5 bg-base-300 rounded text-[10px]">esc</kbd>
                <span>close</span>
              </span>
            </div>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  attr(:result, :map, required: true)
  attr(:index, :integer, required: true)
  attr(:selected, :boolean, required: true)

  defp result_item(assigns) do
    ~H"""
    <li
      role="option"
      aria-selected={@selected}
      phx-click="navigate"
      phx-value-index={@index}
      phx-mouseenter="select"
      class={[
        "px-4 py-2 cursor-pointer flex items-center gap-3",
        @selected && "bg-primary/10"
      ]}
    >
      <div class={[
        "flex items-center justify-center size-8 rounded-lg shrink-0",
        @result.type == :navigate && "bg-base-200 text-base-content/70",
        @result.type == :action && "bg-primary/20 text-primary"
      ]}>
        <.icon name={@result.icon} class="size-4" />
      </div>
      <div class="flex-1 min-w-0">
        <div class="flex items-center gap-2">
          <span class="text-sm font-medium text-base-content truncate">
            {@result.label}
          </span>
          <span class="text-xs text-base-content/40 shrink-0">
            {@result.category}
          </span>
        </div>
        <%= if @result[:description] do %>
          <p class="text-xs text-base-content/50 truncate">
            {@result.description}
          </p>
        <% end %>
      </div>
      <%= if @selected do %>
        <.icon name="hero-arrow-right" class="size-4 text-base-content/30 shrink-0" />
      <% end %>
    </li>
    """
  end

  # Expose debounce_ms for tests
  def debounce_ms, do: @debounce_ms
end

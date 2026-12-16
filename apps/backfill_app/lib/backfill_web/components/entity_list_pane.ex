# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.EntityListPane do
  @moduledoc """
  A reusable LiveComponent that renders an entity list pane.

  Handles all list logic internally:
  - Data loading based on entity type
  - Search with toggle mode
  - Keyboard navigation (j/k, arrows)
  - Item selection with navigation

  ## Usage

      <.live_component
        module={EntityListPane}
        id="invoice-list"
        entity={:invoice}
        tenant={@tenant}
        selected_id={@selected_id}
      />

  ## Supported Entities

  - `:invoice` - Invoices list
  - `:payment` - Payments list
  - `:customer` - Customers list
  - `:vendor` - Vendors list
  - `:vendor_bill` - Vendor bills list
  - `:expense` - Expenses list
  """
  use BackfillWeb, :live_component

  import BackfillWeb.CoreComponents, only: [icon: 1]

  alias Ash.Query
  alias BackfillWeb.Helpers.Formatting
  require Ash.Query

  @per_page 50

  # Entity configurations define how each entity type loads and displays
  def entity_config(:invoice) do
    %{
      resource: Backfill.Resources.Finance.Invoice,
      title: "Invoices",
      icon: "hero-document-currency-dollar",
      path_prefix: "/invoices",
      new_path: "/invoices/new",
      sort: [inserted_at: :desc],
      search_fn: &search_invoices/2,
      display: %{
        primary: :document_number,
        secondary: {:amount, :total_amount, :currency},
        tertiary: {:date, :document_date},
        badge: :status
      }
    }
  end

  def entity_config(:payment) do
    %{
      resource: Backfill.Resources.Finance.Payment,
      title: "Payments",
      icon: "hero-banknotes",
      path_prefix: "/payments",
      new_path: "/payments/new",
      sort: [inserted_at: :desc],
      search_fn: &search_payments/2,
      display: %{
        primary: :reference_number,
        secondary: {:amount, :amount, :currency},
        tertiary: {:date, :payment_date},
        badge: :status
      }
    }
  end

  def entity_config(:customer) do
    %{
      resource: Backfill.Resources.Finance.Customer,
      title: "Customers",
      icon: "hero-user-group",
      path_prefix: "/customers",
      new_path: "/customers/new",
      sort: [name: :asc],
      search_fn: &search_customers/2,
      display: %{
        primary: :name,
        secondary: {:text, :company_name},
        tertiary: {:text, :email},
        badge: nil
      }
    }
  end

  def entity_config(:vendor) do
    %{
      resource: Backfill.Resources.Finance.Vendor,
      title: "Vendors",
      icon: "hero-building-storefront",
      path_prefix: "/vendors",
      new_path: "/vendors/new",
      sort: [name: :asc],
      search_fn: &search_vendors/2,
      display: %{
        primary: :name,
        secondary: {:text, :email},
        tertiary: nil,
        badge: nil
      }
    }
  end

  def entity_config(:vendor_bill) do
    %{
      resource: Backfill.Resources.Finance.VendorBill,
      title: "Bills",
      icon: "hero-document-text",
      path_prefix: "/vendor-bills",
      new_path: "/vendor-bills/new",
      sort: [inserted_at: :desc],
      search_fn: &search_vendor_bills/2,
      display: %{
        primary: :document_number,
        secondary: {:amount, :total_amount, :currency},
        tertiary: {:date, :document_date},
        badge: :status
      }
    }
  end

  def entity_config(:expense) do
    %{
      resource: Backfill.Resources.Finance.Expense,
      title: "Expenses",
      icon: "hero-receipt-percent",
      path_prefix: "/expenses",
      new_path: "/expenses/new",
      sort: [inserted_at: :desc],
      search_fn: &search_expenses/2,
      display: %{
        primary: :merchant_name,
        secondary: {:amount, :amount, :currency},
        tertiary: {:date, :transaction_date},
        badge: :status
      }
    }
  end

  def entity_config(:credit_memo) do
    %{
      resource: Backfill.Resources.Finance.CreditMemo,
      title: "Credit Memos",
      icon: "hero-document-minus",
      path_prefix: "/credit-memos",
      new_path: "/credit-memos/new",
      sort: [inserted_at: :desc],
      search_fn: &search_credit_memos/2,
      display: %{
        primary: :document_number,
        secondary: {:amount, :total_amount, :currency},
        tertiary: {:date, :issued_at},
        badge: :application_status
      }
    }
  end

  def entity_config(:deposit) do
    %{
      resource: Backfill.Resources.Finance.Deposit,
      title: "Deposits",
      icon: "hero-arrow-down-on-square",
      path_prefix: "/deposits",
      new_path: "/deposits/new",
      sort: [inserted_at: :desc],
      search_fn: &search_deposits/2,
      display: %{
        primary: :document_number,
        secondary: {:amount, :total_amount, :currency},
        tertiary: {:date, :deposit_date},
        badge: :status
      }
    }
  end

  # Search functions - defined as named functions so Query.filter macro works properly
  defp search_invoices(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(document_number, ^like) or ilike(source_id, ^like))
  end

  defp search_payments(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(reference_number, ^like) or ilike(source_id, ^like))
  end

  defp search_customers(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(name, ^like) or ilike(email, ^like) or ilike(company_name, ^like))
  end

  defp search_vendors(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(name, ^like) or ilike(email, ^like))
  end

  defp search_vendor_bills(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(document_number, ^like) or ilike(source_id, ^like))
  end

  defp search_expenses(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(merchant_name, ^like) or ilike(description, ^like))
  end

  defp search_credit_memos(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(document_number, ^like) or ilike(source_id, ^like))
  end

  defp search_deposits(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(document_number, ^like) or ilike(source_id, ^like))
  end

  # ============================================================================
  # LiveComponent Callbacks
  # ============================================================================

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:items, [])
     |> assign(:total_count, 0)
     |> assign(:search, "")
     |> assign(:show_search, false)
     |> assign(:show_shortcuts, false)}
  end

  @impl true
  def update(assigns, socket) do
    config = entity_config(assigns.entity)

    socket =
      socket
      |> assign(assigns)
      |> assign(:config, config)

    # Load items if this is first load or tenant changed
    socket =
      if !socket.assigns[:loaded] || changed?(socket, :tenant) do
        socket
        |> assign(:loaded, true)
        |> load_items()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      class="w-80 h-full min-h-0 flex-shrink-0 border-r border-neutral bg-base-100 flex flex-col"
      phx-window-keydown="keydown"
      phx-target={@myself}
    >
      <%!-- Keyboard Shortcuts Modal --%>
      <%= if @show_shortcuts do %>
        <.shortcuts_modal myself={@myself} />
      <% end %>

      <%!-- Header --%>
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <%= if @show_search do %>
          <div class="flex items-center gap-2">
            <button
              type="button"
              phx-click="toggle_search"
              phx-target={@myself}
              class="p-1 text-base-content/60 hover:text-base-content rounded"
            >
              <.icon name="hero-arrow-left" class="size-5" />
            </button>
            <form phx-change="search" phx-submit="search" phx-target={@myself} class="flex-1">
              <input
                type="text"
                name="search"
                value={@search}
                placeholder="Search..."
                phx-debounce="300"
                autofocus
                class="w-full px-3 py-1.5 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary focus:outline-none"
              />
            </form>
          </div>
        <% else %>
          <div class="flex items-center justify-between">
            <h2 class="text-lg font-semibold text-base-content">{@config.title}</h2>
            <div class="flex items-center gap-1">
              <button
                type="button"
                phx-click="start_new"
                phx-target={@myself}
                class="p-1.5 text-base-content/60 hover:text-base-content hover:bg-base-300 rounded transition-colors"
                title="Create new"
              >
                <.icon name="hero-plus" class="size-5" />
              </button>
              <button
                type="button"
                phx-click="toggle_search"
                phx-target={@myself}
                class="p-1.5 text-base-content/60 hover:text-base-content hover:bg-base-300 rounded transition-colors"
                title="Search"
              >
                <.icon name="hero-magnifying-glass" class="size-5" />
              </button>
            </div>
          </div>
        <% end %>
      </div>

      <%!-- List --%>
      <div id={"#{@id}-list"} phx-hook="StableScroll" class="flex-1 min-h-0 overflow-y-auto">
        <%= if @total_count == 0 do %>
          <div class="flex flex-col items-center justify-center h-full text-center p-6">
            <.icon name={@config.icon} class="size-12 text-base-content/20 mb-3" />
            <p class="text-base-content/60">No {@config.title |> String.downcase()} found</p>
            <p class="text-sm text-base-content/40">
              <%= if @search != "", do: "Try adjusting your search", else: "Create your first one" %>
            </p>
          </div>
        <% else %>
          <%= for item <- @items do %>
            <.entity_row
              item={item}
              config={@config}
              selected={@selected_id == item.id}
              myself={@myself}
            />
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("select_item", %{"id" => id}, socket) do
    {:noreply, navigate_to_item(socket, id)}
  end

  @impl true
  def handle_event("start_new", _params, socket) do
    {:noreply, push_navigate(socket, to: socket.assigns.config.new_path)}
  end

  @impl true
  def handle_event("toggle_search", _params, socket) do
    show_search = !socket.assigns.show_search

    socket =
      socket
      |> assign(:show_search, show_search)
      |> then(fn s ->
        # Clear search and reload when closing search mode
        if !show_search && s.assigns.search != "" do
          s |> assign(:search, "") |> load_items()
        else
          s
        end
      end)

    {:noreply, socket}
  end

  @impl true
  def handle_event("search", %{"search" => search}, socket) do
    socket =
      socket
      |> assign(:search, search)
      |> load_items()

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_shortcuts", _params, socket) do
    {:noreply, assign(socket, :show_shortcuts, !socket.assigns.show_shortcuts)}
  end

  @impl true
  def handle_event("keydown", %{"key" => key}, socket) do
    case key do
      k when k in ["ArrowDown", "j"] ->
        {:noreply, select_next(socket)}

      k when k in ["ArrowUp", "k"] ->
        {:noreply, select_prev(socket)}

      "Enter" ->
        {:noreply, select_first_if_none(socket)}

      "Escape" ->
        {:noreply, clear_selection(socket)}

      "?" ->
        {:noreply, assign(socket, :show_shortcuts, !socket.assigns.show_shortcuts)}

      _ ->
        {:noreply, socket}
    end
  end

  # ============================================================================
  # Navigation Helpers
  # ============================================================================

  defp select_next(socket) do
    items = socket.assigns.items
    selected_id = socket.assigns.selected_id

    case find_next_id(items, selected_id) do
      nil -> socket
      next_id -> navigate_to_item(socket, next_id)
    end
  end

  defp select_prev(socket) do
    items = socket.assigns.items
    selected_id = socket.assigns.selected_id

    case find_prev_id(items, selected_id) do
      nil -> socket
      prev_id -> navigate_to_item(socket, prev_id)
    end
  end

  defp select_first_if_none(socket) do
    if socket.assigns.selected_id == nil do
      case List.first(socket.assigns.items) do
        nil -> socket
        item -> navigate_to_item(socket, item.id)
      end
    else
      socket
    end
  end

  defp clear_selection(socket) do
    push_navigate(socket, to: socket.assigns.config.path_prefix)
  end

  defp navigate_to_item(socket, id) do
    push_navigate(socket, to: "#{socket.assigns.config.path_prefix}/#{id}")
  end

  defp find_next_id(items, nil), do: if(item = List.first(items), do: item.id)

  defp find_next_id(items, current_id) do
    ids = Enum.map(items, & &1.id)
    current_idx = Enum.find_index(ids, &(&1 == current_id)) || -1
    Enum.at(ids, current_idx + 1)
  end

  defp find_prev_id(_items, nil), do: nil

  defp find_prev_id(items, current_id) do
    ids = Enum.map(items, & &1.id)
    current_idx = Enum.find_index(ids, &(&1 == current_id)) || 0

    if current_idx > 0 do
      Enum.at(ids, current_idx - 1)
    else
      nil
    end
  end

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp load_items(socket) do
    config = socket.assigns.config
    tenant = socket.assigns.tenant

    query =
      Query.new(config.resource)
      |> apply_search(socket.assigns.search, config.search_fn)
      |> Query.sort(config.sort)
      |> Query.limit(@per_page)

    case Ash.read(query, tenant: tenant.id) do
      {:ok, items} ->
        count = count_items(socket)

        socket
        |> assign(:items, items)
        |> assign(:total_count, count)

      {:error, _} ->
        socket
        |> assign(:items, [])
        |> assign(:total_count, 0)
    end
  end

  defp count_items(socket) do
    config = socket.assigns.config
    tenant = socket.assigns.tenant

    Query.new(config.resource)
    |> apply_search(socket.assigns.search, config.search_fn)
    |> Ash.count!(tenant: tenant.id)
  end

  defp apply_search(query, "", _search_fn), do: query
  defp apply_search(query, search, search_fn), do: search_fn.(query, search)

  # ============================================================================
  # Row Component
  # ============================================================================

  attr(:item, :map, required: true)
  attr(:config, :map, required: true)
  attr(:selected, :boolean, default: false)
  attr(:myself, :any, required: true)

  defp entity_row(assigns) do
    ~H"""
    <div
      id={"item-#{@item.id}"}
      class={[
        "flex items-start gap-3 px-4 py-3 border-b border-neutral cursor-pointer transition-colors",
        @selected && "bg-primary/10 border-l-2 border-l-primary",
        !@selected && "hover:bg-base-200/50"
      ]}
      phx-click="select_item"
      phx-value-id={@item.id}
      phx-target={@myself}
    >
      <div class="flex-1 min-w-0">
        <p class="text-sm font-medium text-base-content truncate">
          <%= display_primary(@item, @config) %>
        </p>
        <p class="text-xs text-base-content/60 truncate">
          <%= display_secondary(@item, @config) %>
        </p>
        <%= if @config.display.tertiary do %>
          <p class="text-xs text-base-content/40 mt-1">
            <%= display_tertiary(@item, @config) %>
          </p>
        <% end %>
      </div>
      <%= if @config.display.badge do %>
        <div class="flex-shrink-0">
          <.status_badge status={Map.get(@item, @config.display.badge)} />
        </div>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Display Helpers
  # ============================================================================

  defp display_primary(item, config) do
    field = config.display.primary
    value = Map.get(item, field)

    if value && value != "" do
      value
    else
      truncate_id(item.id)
    end
  end

  defp display_secondary(item, config) do
    case config.display.secondary do
      {:amount, amount_field, currency_field} ->
        amount = Map.get(item, amount_field)
        currency = Map.get(item, currency_field)
        Formatting.format_currency(amount, currency)

      {:text, field} ->
        Map.get(item, field) || "-"

      field when is_atom(field) ->
        Map.get(item, field) || "-"

      _ ->
        "-"
    end
  end

  defp display_tertiary(item, config) do
    case config.display.tertiary do
      {:date, field} ->
        Map.get(item, field) |> format_date()

      {:text, field} ->
        Map.get(item, field) || ""

      field when is_atom(field) ->
        Map.get(item, field) || ""

      _ ->
        ""
    end
  end

  defp format_date(nil), do: ""
  defp format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d, %Y")
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(_), do: ""

  defp truncate_id(nil), do: "-"
  defp truncate_id(id) when is_binary(id), do: String.slice(id, 0, 8) <> "..."
  defp truncate_id(id), do: "#{id}"

  # ============================================================================
  # Status Badge
  # ============================================================================

  attr(:status, :any, required: true)

  defp status_badge(assigns) do
    {bg, text} = status_colors(assigns.status)

    assigns =
      assigns
      |> assign(:bg, bg)
      |> assign(:text, text)

    ~H"""
    <span class={["px-2 py-0.5 text-xs font-medium rounded-full", @bg, @text]}>
      <%= format_status(@status) %>
    </span>
    """
  end

  defp format_status(nil), do: "Unknown"

  defp format_status(status) when is_atom(status),
    do: status |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  defp format_status(status) when is_binary(status),
    do: status |> String.replace("_", " ") |> String.capitalize()

  defp format_status(_), do: "Unknown"

  # Success statuses (green)
  defp status_colors("paid"), do: {"bg-success/20", "text-success"}
  defp status_colors(:paid), do: {"bg-success/20", "text-success"}
  defp status_colors("succeeded"), do: {"bg-success/20", "text-success"}
  defp status_colors(:succeeded), do: {"bg-success/20", "text-success"}
  defp status_colors("posted"), do: {"bg-success/20", "text-success"}
  defp status_colors(:posted), do: {"bg-success/20", "text-success"}
  defp status_colors("completed"), do: {"bg-success/20", "text-success"}
  defp status_colors(:completed), do: {"bg-success/20", "text-success"}
  defp status_colors("approved"), do: {"bg-success/20", "text-success"}
  defp status_colors(:approved), do: {"bg-success/20", "text-success"}

  # Info statuses (blue)
  defp status_colors("open"), do: {"bg-info/20", "text-info"}
  defp status_colors(:open), do: {"bg-info/20", "text-info"}
  defp status_colors("refunded"), do: {"bg-info/20", "text-info"}
  defp status_colors(:refunded), do: {"bg-info/20", "text-info"}
  defp status_colors("partially_paid"), do: {"bg-info/20", "text-info"}
  defp status_colors(:partially_paid), do: {"bg-info/20", "text-info"}

  # Warning statuses (yellow)
  defp status_colors("pending"), do: {"bg-warning/20", "text-warning"}
  defp status_colors(:pending), do: {"bg-warning/20", "text-warning"}
  defp status_colors("pending_approval"), do: {"bg-warning/20", "text-warning"}
  defp status_colors(:pending_approval), do: {"bg-warning/20", "text-warning"}
  defp status_colors("unpaid"), do: {"bg-warning/20", "text-warning"}
  defp status_colors(:unpaid), do: {"bg-warning/20", "text-warning"}

  # Error statuses (red)
  defp status_colors("void"), do: {"bg-error/20", "text-error"}
  defp status_colors(:void), do: {"bg-error/20", "text-error"}
  defp status_colors("failed"), do: {"bg-error/20", "text-error"}
  defp status_colors(:failed), do: {"bg-error/20", "text-error"}
  defp status_colors("rejected"), do: {"bg-error/20", "text-error"}
  defp status_colors(:rejected), do: {"bg-error/20", "text-error"}
  defp status_colors("uncollectible"), do: {"bg-error/20", "text-error"}
  defp status_colors(:uncollectible), do: {"bg-error/20", "text-error"}

  # Neutral statuses (gray)
  defp status_colors("draft"), do: {"bg-base-300", "text-base-content/70"}
  defp status_colors(:draft), do: {"bg-base-300", "text-base-content/70"}
  defp status_colors(_), do: {"bg-base-300", "text-base-content/70"}

  # ============================================================================
  # Keyboard Shortcuts Modal
  # ============================================================================

  attr(:myself, :any, required: true)

  defp shortcuts_modal(assigns) do
    ~H"""
    <div
      class="fixed inset-0 z-50 flex items-center justify-center bg-base-300/50"
      phx-click="toggle_shortcuts"
      phx-target={@myself}
    >
      <div
        class="bg-base-100 rounded-lg shadow-xl p-6 max-w-md w-full mx-4"
        phx-click-away="toggle_shortcuts"
        phx-target={@myself}
      >
        <div class="flex items-center justify-between mb-4">
          <h3 class="text-lg font-semibold">Keyboard Shortcuts</h3>
          <button
            type="button"
            phx-click="toggle_shortcuts"
            phx-target={@myself}
            class="text-base-content/60 hover:text-base-content"
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>
        <div class="space-y-3 text-sm">
          <div class="font-medium text-base-content/60 uppercase text-xs">Navigation</div>
          <div class="grid grid-cols-2 gap-2">
            <div><kbd class="kbd kbd-sm">↑</kbd> / <kbd class="kbd kbd-sm">k</kbd></div>
            <div>Previous item</div>
            <div><kbd class="kbd kbd-sm">↓</kbd> / <kbd class="kbd kbd-sm">j</kbd></div>
            <div>Next item</div>
            <div><kbd class="kbd kbd-sm">Enter</kbd></div>
            <div>Select item</div>
            <div><kbd class="kbd kbd-sm">Esc</kbd></div>
            <div>Clear selection</div>
            <div><kbd class="kbd kbd-sm">?</kbd></div>
            <div>Toggle this help</div>
          </div>
        </div>
      </div>
    </div>
    """
  end
end

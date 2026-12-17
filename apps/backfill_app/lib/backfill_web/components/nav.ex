# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.Nav do
  @moduledoc """
  Global navigation sidebar component.
  """
  use BackfillWeb, :html

  alias Backfill.NavVisibility

  @doc """
  Renders the global navigation sidebar.

  ## Examples

      <.nav current_page={:dashboard} company={company} />
  """
  attr(:current_page, :atom, default: nil, doc: "the currently active page")
  attr(:current_user, :map, default: nil, doc: "the currently authenticated user")
  attr(:company, :map, default: nil, doc: "the current company (tenant)")
  attr(:user_tenants, :list, default: [], doc: "list of tenant_users the user belongs to")

  attr(:is_admin, :boolean, default: false, doc: "whether the current user is a tenant admin")

  attr(:open_inbox_count, :integer,
    default: 0,
    doc: "count of open inbox tasks"
  )

  attr(:bank_accounts, :list, default: [], doc: "bank accounts for navigation")
  attr(:unlinked_gl_accounts, :list, default: [], doc: "unlinked GL accounts for navigation")
  attr(:current_bank_account_id, :string, default: nil, doc: "currently selected bank account")
  attr(:current_gl_account_id, :string, default: nil, doc: "currently selected GL account")

  attr(:class, :string, default: nil, doc: "additional CSS classes")
  attr(:nav_visibility, :map, default: %{}, doc: "map of nav item visibility overrides")

  attr(:impersonating, :boolean,
    default: false,
    doc: "whether an impersonation session is active"
  )

  def nav(assigns) do
    assigns = assign(assigns, :release_version, to_string(Application.spec(:backfill_app, :vsn)))

    ~H"""
    <%!-- Mobile overlay backdrop --%>
    <div
      id="nav-backdrop"
      class="fixed inset-0 z-40 bg-black/50 lg:hidden hidden"
      phx-click={
        JS.add_class("hidden", to: "#nav-backdrop")
        |> JS.add_class("-translate-x-full", to: "#main-nav")
      }
    />
    <%!-- Navigation sidebar --%>
    <nav
      id="main-nav"
      phx-hook="MobileNav"
      class={[
        "fixed left-0 bottom-0 z-50 w-64 bg-base-200 border-r border-neutral/50 flex flex-col",
        "-translate-x-full lg:translate-x-0",
        if(@impersonating, do: "top-9", else: "top-0"),
        @class
      ]}
    >
      <%!-- Company Selector --%>
      <div class="px-3 pt-3 pb-2 border-b border-neutral/30">
        <div class="flex items-center gap-2">
          <%!-- Company/User Dropdown --%>
          <div class="dropdown dropdown-bottom flex-1 min-w-0">
            <button
              type="button"
              tabindex="0"
              class="flex items-center gap-2 w-full px-2 py-1.5 rounded-full hover:bg-base-200 transition-colors group cursor-pointer"
            >
              <%!-- User Avatar --%>
              <div class="flex size-7 items-center justify-center rounded-full bg-primary/10 text-primary text-xs font-semibold shrink-0">
                {user_initials(@current_user)}
              </div>
              <%!-- Company Name --%>
              <div class="flex-1 min-w-0 text-left">
                <p class="text-sm font-medium text-base-content truncate">
                  {if @company, do: @company.name, else: "Select Company"}
                </p>
              </div>
              <.icon
                name="hero-chevron-down"
                class="size-4 text-base-content/50 group-hover:text-base-content shrink-0"
              />
            </button>

            <%!-- Dropdown Menu --%>
            <div
              tabindex="0"
              class="dropdown-content z-50 mt-1 w-60 rounded-xl border border-neutral/50 bg-base-100 shadow-xl"
            >
              <%!-- Companies Section --%>
              <%= if length(@user_tenants) > 0 do %>
                <div class="py-2">
                  <%= for tenant_user <- @user_tenants do %>
                    <% is_current = @company && tenant_user.tenant_id == @company.id %>
                    <%= if is_current do %>
                      <div class="flex items-center gap-3 px-4 py-2 text-sm text-base-content bg-primary/10">
                        <.icon name="hero-check-circle-solid" class="size-4 text-primary" />
                        <span class="font-medium truncate">{tenant_user.tenant.name}</span>
                      </div>
                    <% else %>
                      <.link
                        href={~p"/companies/switch/#{tenant_user.tenant_id}"}
                        method="post"
                        class="flex items-center gap-3 px-4 py-2 text-sm text-base-content/80 hover:bg-base-200 hover:text-base-content transition-colors"
                      >
                        <.icon name="hero-building-office-2" class="size-4" />
                        <span class="truncate">{tenant_user.tenant.name}</span>
                      </.link>
                    <% end %>
                  <% end %>
                </div>
              <% end %>

              <%!-- Create New Company --%>
              <div class="py-2 border-t border-neutral/50">
                <.link
                  navigate={~p"/companies/new"}
                  phx-click={close_mobile_nav()}
                  class="flex items-center gap-3 px-4 py-2 text-sm text-primary hover:bg-base-200 transition-colors"
                >
                  <.icon name="hero-plus-circle" class="size-4" />
                  <span>Create new company</span>
                </.link>
              </div>

              <%!-- Sign Out --%>
              <div class="py-2 border-t border-neutral/50">
                <.link
                  href={~p"/log-out"}
                  method="delete"
                  class="flex items-center gap-3 px-4 py-2 text-sm text-base-content/80 hover:bg-base-200 hover:text-base-content transition-colors"
                >
                  <.icon name="hero-arrow-right-on-rectangle" class="size-4" /> Sign out
                </.link>
              </div>
            </div>
          </div>
        </div>
      </div>

      <%!-- Navigation Items --%>
      <div
        id="nav-scroll"
        phx-hook="NavScroll"
        data-nav-scroll-key={nav_scroll_key(@current_user, @company)}
        class="flex-1 overflow-y-auto px-3 py-4"
      >
        <%= if @company do %>
          <.nav_section title="Overview">
            <.nav_item
              label="Home"
              icon="hero-home"
              href={~p"/dashboard"}
              active={@current_page == :dashboard}
            />
            <.nav_item
              label="Inbox"
              icon="hero-inbox"
              href={~p"/inbox"}
              active={@current_page == :inbox}
              badge_count={@open_inbox_count}
              badge_variant="warning"
            />
          </.nav_section>

          <.nav_section title="Money In">
            <.nav_item
              label="Invoices"
              icon="hero-document-text"
              href={~p"/invoices"}
              active={@current_page == :invoices}
            />
            <.nav_item
              label="Payments"
              icon="hero-currency-dollar"
              href={~p"/payments"}
              active={@current_page == :payments}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "quotes")}
              label="Quotes"
              icon="hero-document-duplicate"
              href={~p"/quotes"}
              active={@current_page == :quotes}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "sales_orders")}
              label="Sales Orders"
              icon="hero-clipboard-document-list"
              href={~p"/sales-orders"}
              active={@current_page == :sales_orders}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "sales_receipts")}
              label="Sales Receipts"
              icon="hero-clipboard-document-check"
              href={~p"/sales-receipts"}
              active={@current_page == :sales_receipts}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "credit_memos")}
              label="Credit Memos"
              icon="hero-document-minus"
              href={~p"/credit-memos"}
              active={@current_page == :credit_memos}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "refund_receipts")}
              label="Refund Receipts"
              icon="hero-receipt-refund"
              href={~p"/refund-receipts"}
              active={@current_page == :refund_receipts}
            />
            <.nav_item
              label="Customers"
              icon="hero-user-group"
              href={~p"/customers"}
              active={@current_page == :customers}
            />
          </.nav_section>

          <.nav_section title="Money Out">
            <.nav_item
              label="Bills"
              icon="hero-document-currency-dollar"
              href={~p"/vendor-bills"}
              active={@current_page == :vendor_bills}
            />
            <.nav_item
              label="Bill Payments"
              icon="hero-banknotes"
              href={~p"/bill-payments"}
              active={@current_page == :bill_payments}
            />
            <.nav_item
              label="Expenses"
              icon="hero-receipt-percent"
              href={~p"/expenses"}
              active={@current_page == :expenses}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "vendor_credits")}
              label="Vendor Credits"
              icon="hero-document-minus"
              href={~p"/vendor-credits"}
              active={@current_page == :vendor_credits}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "purchase_orders")}
              label="Purchase Orders"
              icon="hero-clipboard-document-list"
              href={~p"/purchase-orders"}
              active={@current_page == :purchase_orders}
            />
            <.nav_item
              label="Vendors"
              icon="hero-building-storefront"
              href={~p"/vendors"}
              active={@current_page == :vendors}
            />
          </.nav_section>

          <.nav_section title="Products">
            <.nav_item
              label="Items"
              icon="hero-cube"
              href={~p"/items"}
              active={@current_page == :items}
            />
          </.nav_section>

          <.nav_section title="Banking">
            <.nav_item_with_collapse
              label="Accounts"
              icon="hero-building-library"
              href={~p"/banking"}
              active={@current_page == :banking and is_nil(@current_bank_account_id)}
              has_children={length(@bank_accounts) > 0 or length(@unlinked_gl_accounts) > 0}
              default_open={@current_page == :banking}
            >
              <%= for account <- @bank_accounts do %>
                <.nav_item
                  label={account_nav_label(account)}
                  icon={account_type_icon(account.account_type)}
                  href={~p"/banking/#{account.id}"}
                  active={@current_bank_account_id == account.id}
                  indent={true}
                />
              <% end %>
              <%= for gl_account <- @unlinked_gl_accounts do %>
                <.nav_item
                  label={gl_account.name}
                  icon={gl_account_type_icon(gl_account.sub_type || gl_account.slot)}
                  href={~p"/ledger/accounts/#{gl_account.id}?from=banking"}
                  active={@current_gl_account_id == gl_account.id}
                  indent={true}
                />
              <% end %>
            </.nav_item_with_collapse>
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "transfers")}
              label="Transfers"
              icon="hero-arrows-right-left"
              href={~p"/transfers"}
              active={@current_page == :transfers}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "deposits")}
              label="Deposits"
              icon="hero-arrow-down-on-square"
              href={~p"/deposits"}
              active={@current_page == :deposits}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "payouts")}
              label="Payouts"
              icon="hero-arrow-up-on-square"
              href={~p"/payouts"}
              active={@current_page == :payouts}
            />
          </.nav_section>

          <.nav_section title="Accounting">
            <.nav_item
              label="Ledger"
              icon="hero-book-open"
              href={~p"/ledger"}
              active={@current_page == :ledger}
            />
            <.nav_item
              label="Financial Reports"
              icon="hero-chart-bar"
              href={~p"/reports"}
              active={@current_page == :financial_reports}
            />
            <.nav_item
              label="Chart of Accounts"
              icon="hero-table-cells"
              href={~p"/ledger/accounts"}
              active={@current_page == :chart_of_accounts}
            />
            <.nav_item
              :if={NavVisibility.visible?(@nav_visibility, "dimensions")}
              label="Dimensions"
              icon="hero-tag"
              href={~p"/dimensions"}
              active={@current_page == :dimensions}
            />
            <.nav_item
              label="Posting Rules"
              icon="hero-adjustments-horizontal"
              href={~p"/policies"}
              active={@current_page == :policies}
            />
            <.nav_item
              label="Recurring Templates"
              icon="hero-arrow-path"
              href={~p"/recurring-templates"}
              active={@current_page == :recurring_templates}
            />
          </.nav_section>

          <.nav_section title="Data">
            <.nav_item
              label="Connectors"
              icon="hero-link"
              href={~p"/connectors"}
              active={@current_page == :connectors}
            />
            <.nav_item
              label="File Cabinet"
              icon="hero-folder-open"
              href={~p"/files"}
              active={@current_page == :files}
            />
            <.nav_item
              label="Import History"
              icon="hero-clock"
              href={~p"/imports"}
              active={@current_page == :imports}
            />
          </.nav_section>

          <%= if @is_admin do %>
            <.nav_section title="Settings">
              <.nav_item
                label="Company"
                icon="hero-building-office-2"
                href={~p"/settings/general"}
                active={@current_page == :settings}
              />
              <.nav_item
                label="Audit Log"
                icon="hero-clipboard-document-list"
                href={~p"/audit-log"}
                active={@current_page == :audit_log}
              />
            </.nav_section>
          <% end %>

          <%= if Map.get(@current_user || %{}, :is_system_admin, false) do %>
            <.nav_section title="System">
              <.nav_item
                label="Admin Panel"
                icon="hero-shield-check"
                href="/admin"
                active={@current_page == :admin}
              />
            </.nav_section>
          <% end %>
        <% else %>
          <%!-- No company --%>
          <div class="px-3 py-8 text-center text-base-content/60">
            <p class="text-sm">No company selected</p>
          </div>
        <% end %>
      </div>
      <div class="shrink-0 border-t border-neutral/30 px-6 py-2 text-xs text-base-content/70">
        <a
          href={"https://github.com/backfill-io/backfill/releases/tag/v#{@release_version}"}
          aria-label={"Release notes for Backfill v#{@release_version}"}
          target="_blank"
          rel="noopener noreferrer"
          class="no-underline hover:text-base-content"
        >
          Backfill v{@release_version}
        </a>
      </div>
    </nav>
    """
  end

  attr(:title, :string, required: true)
  attr(:visible, :boolean, default: true)
  slot(:inner_block, required: true)

  defp nav_section(assigns) do
    ~H"""
    <div :if={@visible} class="mb-6">
      <h3 class="px-3 mb-2 text-xs font-semibold uppercase tracking-wider text-base-content/50">
        {@title}
      </h3>
      <div class="space-y-1">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:icon, :string, required: true)
  attr(:href, :string, required: true)
  attr(:active, :boolean, default: false)
  attr(:has_children, :boolean, default: false)
  attr(:default_open, :boolean, default: false)
  slot(:inner_block)

  defp nav_item_with_collapse(assigns) do
    ~H"""
    <div x-data="navCollapse" data-default-open={to_string(@default_open)}>
      <div class="flex items-stretch">
        <.link
          navigate={@href}
          phx-click={close_mobile_nav()}
          data-active-nav={@active || nil}
          class={[
            "flex-1 flex items-center gap-3 px-3 py-2 rounded-l-md text-sm font-medium transition-colors",
            @active && "bg-base-300 text-base-content",
            not @active && "text-base-content/70 hover:bg-base-300/50 hover:text-base-content"
          ]}
        >
          <.icon name={@icon} class="size-5 shrink-0" />
          <span class="flex-1 truncate">{@label}</span>
        </.link>
        <%= if @has_children do %>
          <button
            type="button"
            aria-label={"Toggle #{@label} navigation"}
            x-on:click.stop="toggle"
            class={[
              "flex items-center px-2 rounded-r-md transition-colors cursor-pointer",
              @active && "bg-base-300 text-base-content",
              not @active && "text-base-content/70 hover:bg-base-300/50 hover:text-base-content"
            ]}
          >
            <span
              class="inline-block"
              x-bind:class="chevronClass"
            >
              <.icon name="hero-chevron-down" class="size-3" />
            </span>
          </button>
        <% end %>
      </div>
      <%= if @has_children do %>
        <div
          class="mt-1 space-y-1"
          x-show="open"
        >
          {render_slot(@inner_block)}
        </div>
      <% end %>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:icon, :string, default: nil)
  attr(:href, :string, required: true)
  attr(:active, :boolean, default: false)
  attr(:method, :atom, default: :get)
  attr(:badge_count, :integer, default: nil)
  attr(:badge_variant, :string, default: "error")
  attr(:indent, :boolean, default: false)

  defp nav_item(assigns) do
    ~H"""
    <%= if @method == :get do %>
      <.link
        navigate={@href}
        phx-click={close_mobile_nav()}
        data-active-nav={@active || nil}
        class={[
          "flex items-center gap-3 py-2 rounded-md text-sm font-medium transition-colors",
          @indent && "pl-6 pr-3",
          !@indent && "px-3",
          @active && "bg-base-300 text-base-content",
          not @active && "text-base-content/70 hover:bg-base-300/50 hover:text-base-content"
        ]}
      >
        <.icon :if={@icon} name={@icon} class="size-5 shrink-0" />
        <span class="flex-1 truncate">{@label}</span>
        <.nav_badge
          :if={@badge_count && @badge_count > 0}
          count={@badge_count}
          variant={@badge_variant}
        />
      </.link>
    <% else %>
      <.link
        href={@href}
        method={@method}
        class={[
          "flex items-center gap-3 py-2 rounded-md text-sm font-medium text-base-content/80 hover:bg-base-300 hover:text-base-content",
          @indent && "pl-6 pr-3",
          !@indent && "px-3"
        ]}
      >
        <.icon :if={@icon} name={@icon} class="size-5 shrink-0" />
        <span class="flex-1 truncate">{@label}</span>
        <.nav_badge
          :if={@badge_count && @badge_count > 0}
          count={@badge_count}
          variant={@badge_variant}
        />
      </.link>
    <% end %>
    """
  end

  attr(:count, :integer, required: true)
  attr(:variant, :string, default: "error")

  defp nav_badge(assigns) do
    ~H"""
    <span class={[
      "px-2 py-0.5 text-xs font-medium rounded-full",
      @variant == "error" && "bg-error text-error-content",
      @variant == "warning" && "bg-primary text-primary-content",
      @variant == "info" && "bg-primary text-primary-content"
    ]}>
      {@count}
    </span>
    """
  end

  defp close_mobile_nav do
    JS.add_class("hidden", to: "#nav-backdrop")
    |> JS.add_class("-translate-x-full", to: "#main-nav")
  end

  defp user_initials(%{email: email}) do
    email
    |> String.split("@")
    |> List.first()
    |> String.upcase()
    |> String.slice(0..1)
  end

  defp user_initials(_), do: "?"

  defp nav_scroll_key(current_user, company) do
    user_id = (current_user && current_user.id) || "anonymous"
    company_id = (company && company.id) || "no-company"

    "user:#{user_id}:company:#{company_id}"
  end

  defp account_nav_label(account) do
    name = account.name || account.institution_name || "Account"
    if account.mask, do: "#{name} ...#{account.mask}", else: name
  end

  defp account_type_icon("checking"), do: "hero-banknotes"
  defp account_type_icon("savings"), do: "hero-banknotes"
  defp account_type_icon("credit_card"), do: "hero-credit-card"
  defp account_type_icon(_), do: "hero-building-library"

  defp gl_account_type_icon("bank"), do: "hero-building-library"
  defp gl_account_type_icon("credit_card"), do: "hero-credit-card"
  defp gl_account_type_icon(_), do: "hero-banknotes"
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.RecordPage do
  @moduledoc """
  Shared layout component for canonical record pages (Invoice, Customer, Vendor, Item).

  Provides a consistent structure with:
  - Header with identity, status, and action buttons
  - Primary tabs (Overview, Ledger, Activity and invoice payment tabs)
  - Right rail for bookkeeping panels

  ## Usage

      <RecordPage.record_page
        tenant={@tenant}
        record={@record}
        resource_type={:invoice}
        display_id="INV-1001"
        status="posted"
        source="stripe"
        active_tab={@active_tab}
      >
        <:header_subtitle>
          Customer: Acme Corp
        </:header_subtitle>

        <:core_actions>
          <button phx-click="post">Post</button>
        </:core_actions>

        <:overview_content>
          <.invoice_overview invoice={@invoice} />
        </:overview_content>

        <:ledger_content>
          <.journal_entries_tab entries={@journal_entries} />
        </:ledger_content>
      </RecordPage.record_page>
  """
  use Phoenix.Component

  alias Backfill.Extensions.PaymentLinks
  alias BackfillWeb.Components.{ActivityTab, JournalEntriesTab, RelatedTab}
  alias BackfillWeb.Extensions.PaymentLinksComponents

  # ============================================================================
  # Main Record Page Component
  # ============================================================================

  @doc """
  Renders a canonical record page with header, tabs, and right rail.
  """
  attr(:tenant, :map, required: true, doc: "The current tenant")
  attr(:record, :map, required: true, doc: "The canonical record being displayed")

  attr(:resource_type, :atom,
    required: true,
    values: [
      :invoice,
      :customer,
      :vendor,
      :item,
      :payment,
      :vendor_bill,
      :bill_payment,
      :expense,
      :quote,
      :sales_order,
      :sales_receipt,
      :credit_memo,
      :vendor_credit,
      :deposit,
      :bank_transfer,
      :bank_transaction,
      :payout,
      :purchase_order,
      :refund_receipt
    ]
  )

  attr(:active_tab, :string, default: "overview", doc: "Currently active tab ID")
  attr(:display_id, :string, required: true, doc: "Human-readable record identifier")
  attr(:status, :string, default: nil, doc: "Record status for badge display")
  attr(:source, :string, default: nil, doc: "Source system (stripe, qbo, csv, etc.)")
  attr(:show_right_rail, :boolean, default: true, doc: "Whether to show the right rail")
  attr(:actor, :map, default: nil, doc: "Current user actor for policy-safe Ash reads")

  attr(:journal_entries, :list, default: nil, doc: "Entries for the standard ledger tab")
  attr(:related_documents, :list, default: nil, doc: "Edges for the overview's related documents")
  attr(:activity_timeline, :list, default: nil, doc: "Events for the standard activity tab")

  # Slots for customization
  slot(:header_subtitle, doc: "Optional subtitle below the display_id")
  slot(:core_actions, doc: "Core action buttons (Edit, Post, etc.)")
  slot(:overview_content, required: true, doc: "Content for Overview tab")
  slot(:ledger_content, doc: "Content for Ledger/Journal Entries tab")
  slot(:breakdown_content, doc: "Content for Breakdown tab (payout constituent records)")
  slot(:related_content, doc: "Related documents section content rendered within Overview")
  slot(:activity_content, doc: "Content for Activity/audit log tab")
  slot(:core_tabs, doc: "Additional core tabs after the built-in tabs")
  slot(:right_rail_core, doc: "Core right rail panels")

  def record_page(assigns) do
    assigns = assign(assigns, :active_tab, normalize_active_tab(assigns.active_tab))

    payment_links? =
      assigns.resource_type == :invoice and not is_nil(assigns.actor) and
        (PaymentLinks.auto_enabled?(assigns.tenant.id) or
           match?(
             {:ok, _},
             PaymentLinks.get_payment_link(assigns.tenant.id, assigns.record.id,
               actor: assigns.actor
             )
           ))

    # Build unified tab list with priorities for interleaved ordering
    # Core tabs have fixed priorities: Overview=10, Ledger=60, Activity=80
    core_tabs =
      [
        %{id: "overview", label: "Overview", priority: 10, type: :core},
        if(payment_links?,
          do: %{
            id: "ext:payment_links:payment_link",
            label: "Invoice Link",
            priority: 15,
            type: :core
          }
        ),
        if(assigns.breakdown_content != [],
          do: %{id: "breakdown", label: "Breakdown", priority: 20, type: :core}
        ),
        if(tab_enabled?(assigns.ledger_content, assigns.journal_entries),
          do: %{id: "ledger", label: "Journal Entries", priority: 60, type: :core}
        ),
        if(tab_enabled?(assigns.activity_content, assigns.activity_timeline),
          do: %{id: "activity", label: "Activity", priority: 80, type: :core}
        )
      ]
      |> Enum.reject(&is_nil/1)

    all_tabs = Enum.sort_by(core_tabs, & &1.priority)
    tab_options = Enum.map(all_tabs, &Map.take(&1, [:id, :label]))

    assigns =
      assigns
      |> assign(:payment_links?, payment_links?)
      |> assign(:all_tabs, all_tabs)
      |> assign(:tab_options, tab_options)
      |> assign(:tab_select_id, "record-page-tab-switcher-#{assigns.resource_type}")

    ~H"""
    <div class="flex min-h-full flex-col bg-base-100 lg:h-full lg:flex-row lg:overflow-hidden">
      <%!-- Main Content Area --%>
      <div class="flex min-w-0 flex-none flex-col overflow-visible lg:min-h-0 lg:flex-1 lg:overflow-hidden">
        <%!-- Header --%>
        <.record_header
          display_id={@display_id}
          status={@status}
          source={@source}
          resource_type={@resource_type}
          record={@record}
          tenant={@tenant}
        >
          <:subtitle>{render_slot(@header_subtitle)}</:subtitle>
          <:core_actions>{render_slot(@core_actions)}</:core_actions>
        </.record_header>

        <%!-- Mobile Tab Switcher --%>
        <form
          phx-change="change_tab"
          class="border-b border-neutral bg-base-100 px-4 py-3 sm:px-6 lg:hidden"
        >
          <label for={@tab_select_id} class="sr-only">Section</label>
          <div class="relative">
            <select
              id={@tab_select_id}
              name="tab"
              class="h-11 w-full appearance-none rounded-lg border border-neutral bg-base-100 px-3 pr-10 text-sm font-medium text-base-content focus:border-primary focus:outline-none focus:ring-2 focus:ring-primary/20"
            >
              <option
                :for={tab <- @tab_options}
                value={tab.id}
                selected={tab.id == @active_tab}
              >
                {tab.label}
              </option>
            </select>
            <span class="hero-chevron-down pointer-events-none absolute right-3 top-1/2 size-4 -translate-y-1/2 text-base-content/60" />
          </div>
        </form>

        <%!-- Desktop Tabs Bar --%>
        <div class="relative hidden bg-base-100 px-4 sm:px-6 lg:block">
          <div
            aria-hidden="true"
            class="pointer-events-none absolute inset-x-0 bottom-0 border-b border-neutral"
          >
          </div>
          <div class="relative overflow-x-auto overflow-y-hidden">
            <div class="flex min-w-max gap-1">
              <%!-- Unified tabs sorted by priority --%>
              <%= for tab <- @all_tabs do %>
                <.tab_button tab={tab.id} active={@active_tab} label={tab.label} />
              <% end %>

              <%!-- Custom Core Tabs (slot) --%>
              {render_slot(@core_tabs)}
            </div>
          </div>
        </div>

        <%!-- Tab Content --%>
        <div class="p-4 sm:p-6 lg:flex-1 lg:overflow-y-auto">
          <%= case @active_tab do %>
            <% "ext:payment_links:payment_link" -> %>
              <PaymentLinksComponents.payment_tab
                :if={@payment_links?}
                record={@record}
                tenant={@tenant}
                actor={@actor}
              />
            <% "overview" -> %>
              {render_slot(@overview_content)}
              {render_slot(@related_content)}
              <RelatedTab.render
                :if={@related_content == [] && @related_documents}
                related={@related_documents}
                document_id={@record.id}
                document_type={Atom.to_string(@resource_type)}
              />
            <% "breakdown" -> %>
              {render_slot(@breakdown_content)}
            <% "ledger" -> %>
              {render_slot(@ledger_content)}
              <JournalEntriesTab.render :if={@ledger_content == [] && @journal_entries} entries={@journal_entries} />
            <% "activity" -> %>
              {render_slot(@activity_content)}
              <.live_component
                :if={@activity_content == [] && @activity_timeline}
                module={ActivityTab}
                id="activity-tab"
                timeline={@activity_timeline}
                tenant={@tenant}
                actor={@actor}
              />
            <% _ -> %>
              {render_slot(@overview_content)}
          <% end %>
        </div>
      </div>

      <%!-- Right Rail --%>
      <%= if @show_right_rail do %>
        <div class="flex-shrink-0 border-t border-neutral bg-base-100 lg:w-80 lg:overflow-y-auto lg:border-t-0">
          <div class="space-y-4 p-4 pb-8">
            <%!-- Core Right Rail Content --%>
            {render_slot(@right_rail_core)}

            <div
              :if={@payment_links?}
              id="invoice-payment-status"
              class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden"
            >
              <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
                <h3 class="text-sm font-medium text-base-content">Payment Status</h3>
              </div>
              <div class="p-4">
                <PaymentLinksComponents.payment_status_panel
                  record={@record}
                  tenant={@tenant}
                  actor={@actor}
                />
              </div>
            </div>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  defp tab_enabled?(slot, records), do: slot != [] or is_list(records)

  defp normalize_active_tab("versions"), do: "activity"
  defp normalize_active_tab("related"), do: "overview"
  defp normalize_active_tab(tab), do: tab

  # ============================================================================
  # Header Component
  # ============================================================================

  attr(:display_id, :string, required: true)
  attr(:status, :string, default: nil)
  attr(:source, :string, default: nil)
  attr(:resource_type, :atom, required: true)
  attr(:record, :map, required: true)
  attr(:tenant, :map, required: true)

  slot(:subtitle)
  slot(:core_actions)

  defp record_header(assigns) do
    ~H"""
    <div class="border-b border-neutral bg-base-100 px-4 py-4 sm:px-6">
      <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <%!-- Left: Identity --%>
        <div class="min-w-0 flex-1">
          <div class="flex flex-wrap items-center gap-2 sm:gap-3">
            <h1 class="text-xl font-semibold text-base-content truncate">
              {@display_id}
            </h1>
            <%= if @status do %>
              <.status_badge status={@status} />
            <% end %>
            <%= if @source do %>
              <.source_badge source={@source} />
            <% end %>
          </div>

          <%!-- Subtitle --%>
          <div class="mt-1 text-sm text-base-content/60">
            {render_slot(@subtitle)}
          </div>
        </div>

        <%!-- Right: Actions --%>
        <div class="flex flex-wrap items-center gap-2 sm:flex-shrink-0 sm:justify-end">
          <%!-- Core Actions --%>
          {render_slot(@core_actions)}
        </div>
      </div>
    </div>
    """
  end

  attr(:actor, :map, required: true)
  attr(:duplicate_to, :string, required: true)
  slot(:inner_block)

  def actions_menu(assigns) do
    ~H"""
    <div
      :if={Backfill.Permissions.has_permission?(@actor, "finance:write")}
      class="dropdown dropdown-end"
    >
      <button
        type="button"
        tabindex="0"
        class="btn btn-ghost btn-sm btn-square"
        aria-label="More actions"
      >
        <span class="hero-ellipsis-horizontal size-5" />
      </button>
      <ul
        tabindex="0"
        class="dropdown-content menu p-2 shadow-lg bg-base-100 rounded-box w-48 z-30 border border-neutral"
      >
        <li>
          <.link navigate={@duplicate_to} class="no-underline text-base-content">
            <span class="hero-document-duplicate size-4" /> Duplicate
          </.link>
        </li>
        {render_slot(@inner_block)}
      </ul>
    </div>
    """
  end

  # ============================================================================
  # Tab Button Component
  # ============================================================================

  attr(:tab, :string, required: true)
  attr(:active, :string, required: true)
  attr(:label, :string, required: true)
  attr(:count, :integer, default: nil)
  attr(:icon, :string, default: nil)

  defp tab_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="change_tab"
      phx-value-tab={@tab}
      class={[
        "px-4 py-2 text-sm font-medium border-b-2 transition whitespace-nowrap",
        @active == @tab && "border-primary text-primary",
        @active != @tab && "border-transparent text-base-content/60 hover:text-base-content/80"
      ]}
    >
      <span :if={@icon} class={[@icon, "size-4 mr-1.5"]} />
      {@label}
      <%= if @count do %>
        <span class={[
          "ml-1.5 px-1.5 py-0.5 rounded-full text-xs",
          @active == @tab && "bg-primary/20 text-primary",
          @active != @tab && "bg-base-300 text-base-content/60"
        ]}>
          {@count}
        </span>
      <% end %>
    </button>
    """
  end

  # ============================================================================
  # Badge Components
  # ============================================================================

  attr(:status, :any, required: true)

  defp status_badge(assigns) do
    status_str = to_string(assigns.status)
    {bg, text} = status_colors(status_str)

    assigns =
      assigns
      |> assign(:bg, bg)
      |> assign(:text, text)
      |> assign(:label, status_str |> String.replace("_", " ") |> String.capitalize())

    ~H"""
    <span class={["px-2 py-0.5 text-xs font-medium rounded-full", @bg, @text]}>
      {@label}
    </span>
    """
  end

  defp status_colors("posted"), do: {"bg-success/20", "text-success"}
  defp status_colors("paid"), do: {"bg-success/20", "text-success"}
  defp status_colors("active"), do: {"bg-success/20", "text-success"}
  defp status_colors("approved"), do: {"bg-success/20", "text-success"}
  defp status_colors("deposited"), do: {"bg-success/20", "text-success"}
  defp status_colors("open"), do: {"bg-info/20", "text-info"}
  defp status_colors("draft"), do: {"bg-base-300", "text-base-content/70"}
  defp status_colors("pending"), do: {"bg-warning/20", "text-warning"}
  defp status_colors("pending_approval"), do: {"bg-warning/20", "text-warning"}
  defp status_colors("void"), do: {"bg-error/20", "text-error"}
  defp status_colors("voided"), do: {"bg-error/20", "text-error"}
  defp status_colors("reversed"), do: {"bg-error/20", "text-error"}
  defp status_colors("failed"), do: {"bg-error/20", "text-error"}
  defp status_colors("rejected"), do: {"bg-error/20", "text-error"}
  defp status_colors("unpaid"), do: {"bg-warning/20", "text-warning"}
  defp status_colors("partially_paid"), do: {"bg-info/20", "text-info"}
  defp status_colors("uncollectible"), do: {"bg-error/20", "text-error"}
  defp status_colors(_), do: {"bg-base-300", "text-base-content/70"}

  attr(:source, :string, required: true)

  defp source_badge(assigns) do
    ~H"""
    <span class="px-2 py-0.5 text-xs font-medium rounded bg-base-200 text-base-content/70 border border-neutral">
      {BackfillWeb.Helpers.Formatting.format_source(@source)}
    </span>
    """
  end

  # ============================================================================
  # Helper Components
  # ============================================================================

  @doc """
  Renders a back link for navigation.
  """
  attr(:to, :string, required: true)
  attr(:label, :string, default: "Back")

  def back_link(assigns) do
    ~H"""
    <.link
      navigate={@to}
      class="inline-flex items-center gap-1 text-sm text-base-content/60 hover:text-base-content transition mb-4"
    >
      <span class="hero-arrow-left size-4" />
      {@label}
    </.link>
    """
  end

  @doc """
  Renders an action button with consistent styling.
  """
  attr(:label, :string, required: true)
  attr(:variant, :atom, default: :secondary, values: [:primary, :secondary, :danger])
  attr(:icon, :string, default: nil)
  attr(:rest, :global, include: ~w(phx-click phx-value-id disabled data-confirm))

  def action_button(assigns) do
    ~H"""
    <button
      type="button"
      class={[
        "inline-flex items-center gap-1.5 px-3 py-1.5 text-sm font-medium rounded-full transition",
        @variant == :primary &&
          "bg-primary text-primary-content hover:bg-primary/90",
        @variant == :secondary &&
          "border border-neutral bg-base-100 text-base-content hover:bg-base-200",
        @variant == :danger && "bg-error text-error-content hover:bg-error/90"
      ]}
      {@rest}
    >
      <span :if={@icon} class={[@icon, "size-4"]} />
      {@label}
    </button>
    """
  end
end

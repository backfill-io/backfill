# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.ListPage.DetailPane do
  @moduledoc """
  Right-side detail view wrapper with breadcrumbs and close button.

  Wraps content in a consistent detail pane layout with:
  - Breadcrumb navigation
  - Close button
  - Actions slot for header buttons
  - Scrollable content area

  ## Usage

      <DetailPane.detail_pane
        title="Invoice #1234"
        breadcrumbs={[{"Invoices", ~p"/invoices"}]}
        on_close="close_detail"
      >
        <:actions>
          <button class="btn btn-sm">Edit</button>
        </:actions>

        <p>Detail content goes here...</p>
      </DetailPane.detail_pane>
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS
  import BackfillWeb.CoreComponents, only: [icon: 1]

  # ============================================================================
  # Detail Pane Component
  # ============================================================================

  @doc """
  Renders a detail pane with breadcrumbs and close button.
  """
  attr(:title, :string, required: true, doc: "Detail pane title (e.g., 'Invoice #1234')")
  attr(:breadcrumbs, :list, default: [], doc: "List of {label, path} tuples for breadcrumbs")
  attr(:on_close, :string, default: "close_detail", doc: "Event name for close button")

  attr(:close_path, :string,
    default: nil,
    doc: "Optional path to navigate on close instead of event"
  )

  attr(:class, :string, default: nil, doc: "Additional CSS classes")
  attr(:id, :string, default: "detail-pane", doc: "Element ID for animations")
  attr(:wide, :boolean, default: false, doc: "Use wider pane for forms with line items")
  attr(:split, :boolean, default: false, doc: "Keep the list in view beside the pane")
  attr(:expanded, :boolean, default: false, doc: "Whether the pane is expanded to full width")
  attr(:on_toggle_expand, :string, default: nil, doc: "Event name for expand/minimize toggle")

  attr(:content_scrollable, :boolean,
    default: true,
    doc: "Disable when the content fills the pane and manages its own scrolling"
  )

  slot(:actions, doc: "Header action buttons")
  slot(:footer, doc: "Sticky footer content (e.g., form buttons)")
  slot(:inner_block, required: true, doc: "Main content")

  def detail_pane(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="DetailPane"
      data-expanded={to_string(@expanded)}
      data-wide={to_string(@wide)}
      data-split={to_string(@split)}
      data-on-click-away={!@expanded && hide_detail(@id, @on_close)}
      class={
        [
          # Base styles
          "detail-pane flex flex-col bg-base-100 overflow-hidden h-full border-l border-neutral",
          # Expanded: fixed overlay. On mobile, keep the global toolbar visible.
          @expanded &&
            "fixed top-14 bottom-0 right-0 left-0 lg:top-0 lg:left-64 z-[100] shadow-xl border-l-0",
          # Normal mode: mobile overlay starts under the global toolbar; wider layouts keep the existing right pane.
          !@expanded &&
            "fixed top-14 bottom-0 left-0 right-0 z-[90] w-full shadow-xl md:absolute md:inset-y-0 md:left-auto md:z-20",
          @class
        ]
      }
    >
      <div
        :if={!@expanded}
        data-detail-pane-resizer
        role="separator"
        aria-label="Resize details pane"
        aria-orientation="vertical"
        tabindex="0"
        class="detail-pane-resizer hidden md:block absolute inset-y-0 left-0 z-30 w-1.5 cursor-col-resize touch-none hover:bg-primary/30 focus-visible:bg-primary/30 focus-visible:outline-none"
      ></div>
      <%!-- Header with breadcrumbs and close button --%>
      <div class="border-b border-neutral bg-base-200/50 px-4 py-3">
        <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <div class="flex min-w-0 items-center gap-2">
          <%!-- Breadcrumbs --%>
          <%= if @breadcrumbs != [] do %>
            <nav class="flex min-w-0 shrink-0 items-center gap-1 text-sm">
              <%= for {{label, path}, index} <- Enum.with_index(@breadcrumbs) do %>
                <%= if index > 0 do %>
                  <.icon name="hero-chevron-right" class="size-3 shrink-0 text-base-content/40" />
                <% end %>
                <.link
                  navigate={path}
                  class="max-w-28 truncate text-base-content/60 hover:text-base-content sm:max-w-none"
                >
                  {label}
                </.link>
              <% end %>
              <.icon name="hero-chevron-right" class="size-3 shrink-0 text-base-content/40" />
            </nav>
          <% end %>
          <%!-- Title --%>
            <h2 class="min-w-0 truncate text-sm font-semibold text-base-content">{@title}</h2>
          </div>

          <div class="flex w-full items-center gap-2 overflow-x-auto pb-1 sm:w-auto sm:flex-shrink-0 sm:justify-end sm:overflow-visible sm:pb-0 [&>*]:shrink-0">
          <%!-- Actions slot --%>
          <%= if @actions != [] do %>
            {render_slot(@actions)}
          <% end %>

          <%!-- Expand/Minimize toggle button --%>
          <%= if @on_toggle_expand do %>
            <button
              type="button"
              phx-click={@on_toggle_expand}
              class="btn btn-ghost btn-sm btn-square shrink-0"
              title={if @expanded, do: "Minimize", else: "Expand"}
            >
              <.icon
                name={if @expanded, do: "hero-arrows-pointing-in", else: "hero-arrows-pointing-out"}
                class="size-5"
              />
            </button>
          <% end %>

          <%!-- Close button --%>
          <button
            type="button"
            phx-click={hide_detail(@id, @on_close)}
            class="btn btn-ghost btn-sm btn-square shrink-0"
            title="Close"
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
          </div>
        </div>
      </div>

      <%!-- Content --%>
      <div class={[
        "min-h-0 flex-1",
        if(@content_scrollable, do: "overflow-y-auto pb-8", else: "overflow-hidden")
      ]}>
        {render_slot(@inner_block)}
      </div>

      <%!-- Footer --%>
      <%= if @footer != [] do %>
        <div class="flex-shrink-0 border-t border-neutral bg-base-100 px-4 py-3">
          {render_slot(@footer)}
        </div>
      <% end %>
    </div>
    """
  end

  defp hide_detail(_id, on_close), do: JS.push(on_close)

  # ============================================================================
  # Slide-in Variant
  # ============================================================================

  @doc """
  A slide-in detail pane variant that overlays the table.
  """
  attr(:title, :string, required: true)
  attr(:breadcrumbs, :list, default: [])
  attr(:on_close, :string, default: "close_detail")
  attr(:show, :boolean, default: false, doc: "Whether the pane is visible")
  attr(:width, :string, default: "w-1/2", doc: "Width class for the pane")

  slot(:actions)
  slot(:footer, doc: "Sticky footer content (e.g., form buttons)")
  slot(:inner_block, required: true)

  def slide_in_detail_pane(assigns) do
    ~H"""
    <%= if @show do %>
      <div
        class={[
          "absolute right-0 top-0 bottom-0 z-20 flex flex-col bg-base-100 shadow-xl border-l border-neutral",
          @width
        ]}
        phx-click-away={@on_close}
      >
        <%!-- Header --%>
        <div class="px-4 py-3 border-b border-neutral bg-base-200/50 flex items-center justify-between">
          <div class="flex items-center gap-2 min-w-0">
            <%= if @breadcrumbs != [] do %>
              <nav class="flex items-center gap-1 text-sm">
                <%= for {{label, path}, index} <- Enum.with_index(@breadcrumbs) do %>
                  <%= if index > 0 do %>
                    <.icon name="hero-chevron-right" class="size-3 text-base-content/40" />
                  <% end %>
                  <.link navigate={path} class="text-base-content/60 hover:text-base-content">
                    {label}
                  </.link>
                <% end %>
                <.icon name="hero-chevron-right" class="size-3 text-base-content/40" />
              </nav>
            <% end %>
            <h2 class="font-semibold text-base-content truncate">{@title}</h2>
          </div>

          <div class="flex items-center gap-2">
            <%= if @actions != [] do %>
              {render_slot(@actions)}
            <% end %>
            <button type="button" phx-click={@on_close} class="btn btn-ghost btn-sm btn-square">
              <.icon name="hero-x-mark" class="size-5" />
            </button>
          </div>
        </div>

        <%!-- Content --%>
        <div class="flex-1 overflow-y-auto">
          {render_slot(@inner_block)}
        </div>

        <%!-- Footer --%>
        <%= if @footer != [] do %>
          <div class="flex-shrink-0 border-t border-neutral bg-base-100 px-4 py-3">
            {render_slot(@footer)}
          </div>
        <% end %>
      </div>
    <% end %>
    """
  end

  # ============================================================================
  # Empty Detail State
  # ============================================================================

  @doc """
  Empty state shown when no record is selected.
  """
  attr(:icon, :string, default: "hero-document-text", doc: "Heroicon name")
  attr(:title, :string, default: "Select a record", doc: "Empty state title")
  attr(:subtitle, :string, default: "Click on a row to view details", doc: "Empty state subtitle")

  def empty_detail_state(assigns) do
    ~H"""
    <div class="w-1/2 flex flex-col items-center justify-center h-full text-center p-6 bg-base-100">
      <.icon name={@icon} class="size-16 text-base-content/20 mb-4" />
      <p class="text-base-content/60">{@title}</p>
      <p class="text-sm text-base-content/40 mt-2">{@subtitle}</p>
    </div>
    """
  end
end

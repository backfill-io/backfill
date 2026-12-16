# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.ListPage.BulkActionBar do
  @moduledoc """
  Sticky bar for bulk operations on selected records.

  Shows at the bottom of the viewport when items are selected,
  displaying selection count and available bulk actions.

  ## Action Definition

      %{
        id: "mark_paid",
        label: "Mark Paid",
        icon: "hero-check",
        dangerous?: false,
        event: "bulk_mark_paid"
      }

  ## Usage

      <BulkActionBar.bulk_action_bar
        selected_count={MapSet.size(@selected_ids)}
        actions={[
          %{id: "mark_paid", label: "Mark Paid", icon: "hero-check"},
          %{id: "void", label: "Void", icon: "hero-x-circle", dangerous?: true},
          %{id: "export", label: "Export CSV", icon: "hero-arrow-down-tray"}
        ]}
      />
  """
  use Phoenix.Component

  import BackfillWeb.CoreComponents, only: [icon: 1]

  # ============================================================================
  # Bulk Action Bar Component
  # ============================================================================

  @doc """
  Renders a sticky action bar at the bottom of the viewport.
  """
  attr(:selected_count, :integer, required: true, doc: "Number of selected items")
  attr(:actions, :list, required: true, doc: "List of action definitions")
  attr(:clear_event, :string, default: "clear_selection", doc: "Event to clear selection")
  attr(:action_event, :string, default: "bulk_action", doc: "Event prefix for actions")

  def bulk_action_bar(assigns) do
    ~H"""
    <%= if @selected_count > 0 do %>
      <div class="fixed bottom-4 left-1/2 -translate-x-1/2 z-30">
        <div class="flex flex-wrap items-center gap-2 sm:gap-3 px-4 py-3 bg-base-100 rounded-xl shadow-xl border border-neutral">
          <%!-- Selection count --%>
          <span class="text-sm font-medium text-base-content whitespace-nowrap">
            {@selected_count} selected
          </span>

          <div class="w-px h-6 bg-neutral"></div>

          <%!-- Action buttons --%>
          <%= for action <- @actions do %>
            <button
              type="button"
              phx-click={action[:event] || "#{@action_event}:#{action.id}"}
              class={[
                "btn btn-sm gap-2",
                action[:loading_label] && "phx-click-loading:pointer-events-none",
                action[:dangerous?] && "btn-error btn-outline hover:btn-error",
                !action[:dangerous?] && "btn-ghost"
              ]}
            >
              <span class={["contents", action[:loading_label] && "phx-click-loading:hidden"]}>
                <.icon :if={action[:icon]} name={action.icon} class="size-4" />
                {action.label}
              </span>
              <span :if={action[:loading_label]} class="hidden phx-click-loading:inline">
                {action.loading_label}
              </span>
            </button>
          <% end %>

          <div class="w-px h-6 bg-neutral"></div>

          <%!-- Clear selection --%>
          <button
            type="button"
            phx-click={@clear_event}
            class="btn btn-ghost btn-sm gap-1"
          >
            <.icon name="hero-x-mark" class="size-4" />
            Clear
          </button>
        </div>
      </div>
    <% end %>
    """
  end

  # ============================================================================
  # Inline Variant
  # ============================================================================

  @doc """
  An inline variant that appears above the table instead of floating.
  """
  attr(:selected_count, :integer, required: true)
  attr(:actions, :list, required: true)
  attr(:clear_event, :string, default: "clear_selection")
  attr(:action_event, :string, default: "bulk_action")

  def inline_action_bar(assigns) do
    ~H"""
    <%= if @selected_count > 0 do %>
      <div class="px-4 py-2 bg-primary/10 border-b border-primary/20 flex items-center gap-4">
        <span class="text-sm font-medium text-primary">
          {@selected_count} selected
        </span>

        <div class="flex items-center gap-2">
          <%= for action <- @actions do %>
            <button
              type="button"
              phx-click={action[:event] || "#{@action_event}:#{action.id}"}
              class={[
                "btn btn-xs gap-1",
                action[:dangerous?] && "btn-error btn-outline",
                !action[:dangerous?] && "btn-primary btn-outline"
              ]}
            >
              <%= if action[:icon] do %>
                <.icon name={action.icon} class="size-3" />
              <% end %>
              {action.label}
            </button>
          <% end %>
        </div>

        <button
          type="button"
          phx-click={@clear_event}
          class="ml-auto text-sm text-base-content/60 hover:text-base-content"
        >
          Clear selection
        </button>
      </div>
    <% end %>
    """
  end

  # ============================================================================
  # Action Dropdown Variant
  # ============================================================================

  @doc """
  A dropdown variant for more compact layouts.
  """
  attr(:selected_count, :integer, required: true)
  attr(:actions, :list, required: true)
  attr(:clear_event, :string, default: "clear_selection")
  attr(:action_event, :string, default: "bulk_action")

  def action_dropdown(assigns) do
    ~H"""
    <%= if @selected_count > 0 do %>
      <div class="dropdown dropdown-end">
        <label tabindex="0" class="btn btn-sm btn-primary gap-2">
          <span>{@selected_count} selected</span>
          <.icon name="hero-chevron-down" class="size-4" />
        </label>
        <ul tabindex="0" class="dropdown-content menu p-2 shadow-lg bg-base-100 rounded-box w-52 z-30 border border-neutral">
          <%= for action <- @actions do %>
            <li>
              <button
                type="button"
                phx-click={action[:event] || "#{@action_event}:#{action.id}"}
                class={action[:dangerous?] && "text-error hover:bg-error/10"}
              >
                <%= if action[:icon] do %>
                  <.icon name={action.icon} class="size-4" />
                <% end %>
                {action.label}
              </button>
            </li>
          <% end %>
          <li class="border-t border-neutral mt-1 pt-1">
            <button type="button" phx-click={@clear_event} class="text-base-content/60">
              <.icon name="hero-x-mark" class="size-4" />
              Clear selection
            </button>
          </li>
        </ul>
      </div>
    <% end %>
    """
  end
end

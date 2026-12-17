# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive do
  @moduledoc """
  Settings LiveView with tabbed interface for managing tenant configuration.

  Manages tenant-specific settings including company info, accounting settings, API keys, etc.
  Each tab is implemented as a LiveComponent under `BackfillWeb.SettingsLive.*Tab`.
  """
  use BackfillWeb, :live_view

  @tabs [
    {"general", "General"},
    {"team", "Team"},
    {"accounting", "Accounting"},
    {"customization", "Customization"},
    {"ai", "AI"},
    {"api-keys", "API Keys"},
    {"danger", "Danger Zone"}
  ]
  @tab_titles Map.new(@tabs)

  @impl true
  def mount(_params, _session, socket) do
    if match?(%{role: :admin}, socket.assigns[:current_tenant_user]) do
      {:ok,
       assign(socket,
         current_page: :settings,
         toolbar_width: :contained,
         tenant: socket.assigns.selected_tenant
       )}
    else
      {:ok, push_navigate(socket, to: "/")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab =
      case {socket.assigns.live_action, params["route"]} do
        {:tab, route} when is_map_key(@tab_titles, route) -> route
        _ -> "general"
      end

    label = Map.fetch!(@tab_titles, tab)

    {:noreply,
     assign(socket, tab: tab, active_tab_label: label, page_title: "Settings • #{label}")}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :settings_tabs, @tabs)

    ~H"""
    <div id="settings-page" class="max-w-7xl mx-auto px-4 py-8" phx-hook="Clipboard">
      <div class="mb-8">
        <h1 class="text-2xl font-semibold text-base-content">
          Settings for {@tenant.name}
        </h1>
        <p class="text-sm text-base-content/60 mt-1">
          Manage company settings and configuration.
        </p>
      </div>

      <%!-- Tabs --%>
      <div class="border-b border-neutral mb-6">
        <details id="settings-tab-switcher" class="dropdown mb-3 w-full md:hidden">
          <summary class="flex w-full cursor-pointer list-none items-center justify-between rounded-lg border border-neutral bg-base-100 px-4 py-3 text-base font-medium text-base-content">
            <span class="truncate">{@active_tab_label}</span>
            <.icon name="hero-chevron-down" class="ml-2 size-4 text-base-content/60" />
          </summary>
          <ul class="dropdown-content menu z-30 mt-2 max-h-96 w-full overflow-y-auto rounded-box border border-neutral bg-base-100 p-2 shadow-lg">
            <li :for={{tab, label} <- @settings_tabs}>
              <.link
                patch={~p"/settings/#{tab}"}
                class={[
                  "justify-between",
                  @tab == tab && "active font-medium"
                ]}
              >
                {label}
                <.icon :if={@tab == tab} name="hero-check" class="size-4" />
              </.link>
            </li>
          </ul>
        </details>

        <nav class="hidden gap-1 -mb-px md:flex">
          <.tab_link
            :for={{tab, label} <- @settings_tabs}
            tab={tab}
            current={@tab}
            label={label}
          />
        </nav>
      </div>

      <%!-- Tab Content --%>
      <div class="space-y-6">
        <%= case @tab do %>
          <% "general" -> %>
            <.live_component
              module={BackfillWeb.SettingsLive.GeneralTab}
              id="general-tab"
              tenant={@tenant}
              actor={@actor}
            />
          <% "accounting" -> %>
            <.live_component
              module={BackfillWeb.SettingsLive.AccountingTab}
              id="accounting-tab"
              tenant={@tenant}
              actor={@actor}
            />
          <% "customization" -> %>
            <.live_component
              module={BackfillWeb.SettingsLive.CustomizationTab}
              id="customization-tab"
              tenant={@tenant}
              actor={@actor}
            />
          <% "team" -> %>
            <.live_component
              module={BackfillWeb.SettingsLive.TeamTab}
              id="team-tab"
              tenant={@tenant}
              current_user={@current_user}
              actor={@actor}
            />
          <% "api-keys" -> %>
            <.live_component
              module={BackfillWeb.SettingsLive.ApiKeysTab}
              id="api-keys-tab"
              tenant={@tenant}
              actor={@actor}
            />
          <% "ai" -> %>
            <.live_component
              module={BackfillWeb.SettingsLive.AiTab}
              id="ai-tab"
              tenant={@tenant}
              actor={@actor}
            />
          <% "danger" -> %>
            <.live_component
              module={BackfillWeb.SettingsLive.DangerTab}
              id="danger-tab"
              tenant={@tenant}
              current_user={@current_user}
              actor={@actor}
            />
        <% end %>
      </div>
    </div>
    """
  end

  @impl true
  def handle_info({:tenant_updated, tenant}, socket) do
    {:noreply, assign(socket, :tenant, tenant)}
  end

  def handle_info({:put_flash, kind, msg}, socket) do
    {:noreply, put_flash(socket, kind, msg)}
  end

  # ========================================
  # Shared Components
  # ========================================

  attr(:tab, :string, required: true)
  attr(:current, :string, required: true)
  attr(:label, :string, required: true)

  defp tab_link(assigns) do
    ~H"""
    <.link
      patch={~p"/settings/#{@tab}"}
      class={[
        "px-4 py-3 text-sm font-medium border-b-2 transition-colors",
        @current == @tab && "border-primary text-primary",
        @current != @tab &&
          "border-transparent text-base-content/60 hover:text-base-content hover:border-neutral"
      ]}
    >
      {@label}
    </.link>
    """
  end

  attr(:title, :string, required: true)
  attr(:description, :string, default: nil)
  attr(:variant, :atom, default: :default)
  slot(:inner_block, required: true)

  def settings_card(assigns) do
    ~H"""
    <div class={[
      "bg-base-100 rounded-xl border shadow-sm p-6",
      @variant == :danger && "border-error/30",
      @variant == :default && "border-neutral/50"
    ]}>
      <div class="mb-4">
        <h3 class={[
          "font-semibold",
          @variant == :danger && "text-error",
          @variant == :default && "text-base-content"
        ]}>
          {@title}
        </h3>
        <%= if @description do %>
          <p class="text-sm text-base-content/60 mt-0.5">{@description}</p>
        <% end %>
      </div>
      {render_slot(@inner_block)}
    </div>
    """
  end
end

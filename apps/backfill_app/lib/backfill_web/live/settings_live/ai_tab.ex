# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.AiTab do
  use BackfillWeb, :live_component

  alias Backfill.Tenants

  import BackfillWeb.SettingsLive, only: [settings_card: 1]

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(:tenant, assigns.tenant)
     |> assign(:actor, assigns[:actor])}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <.settings_card title="In-app AI chat" description="Categorize bank transactions, draft entries and invoices, and review payment proposals.">
        <p class="text-sm mb-3">When enabled, chat sends your messages, attached files, chart of accounts, and records it reads for your request to the configured AI provider. When you ask chat to categorize bank transactions, it saves the categories and leaves the transactions pending. Posting entries and recording payments still require your approval.</p>
        <form id="assistant-settings" phx-change="toggle_assistant" phx-target={@myself}>
          <input type="hidden" name="assistant[enabled]" value="false" />
          <label class="flex gap-3 items-center text-sm">
            <input type="checkbox" name="assistant[enabled]" value="true" checked={@tenant.assistant_enabled} class="toggle toggle-primary" />
            Enable in-app chat
          </label>
        </form>
      </.settings_card>
    </div>
    """
  end

  # ========================================
  # Event Handlers
  # ========================================

  @impl true
  def handle_event("toggle_assistant", %{"assistant" => params}, socket) do
    actor = socket.assigns[:actor]

    if actor && actor.role == :admin do
      case Tenants.update_tenant(
             socket.assigns.tenant,
             %{assistant_enabled: params["enabled"] == "true"},
             actor: actor
           ) do
        {:ok, tenant} ->
          send(self(), {:tenant_updated, tenant})
          {:noreply, assign(socket, :tenant, tenant)}

        {:error, _} ->
          {:noreply, notify_flash(socket, :error, "Could not update assistant settings")}
      end
    else
      {:noreply,
       notify_flash(socket, :error, "Only an administrator can change assistant settings")}
    end
  end

  defp notify_flash(socket, kind, msg) do
    send(self(), {:put_flash, kind, msg})
    socket
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.SetupChecklist do
  @moduledoc """
  Setup checklist card shown on the dashboard for new companies.
  """
  use Phoenix.Component

  import BackfillWeb.CoreComponents
  alias BackfillWeb.Components.Card

  attr(:checklist, :any, required: true)
  attr(:tenant_id, :string, default: nil)

  def setup_checklist(assigns) do
    ~H"""
    <div
      :if={@checklist && @checklist.total_count > 0}
      id="setup-checklist"
      phx-hook="ChecklistDismiss"
      data-tenant-id={@tenant_id}
      class="hidden"
    >
      <%= if @checklist.completed_count == @checklist.total_count do %>
        <Card.card variant="highlighted">
          <div class="flex items-center justify-between">
            <div class="flex items-center gap-3">
              <div class="flex items-center justify-center size-10 rounded-full bg-success/10">
                <.icon name="hero-check-circle-solid" class="size-6 text-success" />
              </div>
              <div>
                <p class="text-base font-semibold text-base-content">You're all set!</p>
                <p class="text-sm text-base-content/60">
                  Your setup checklist is complete.
                </p>
              </div>
            </div>
            <button
              type="button"
              phx-click="dismiss_checklist"
              class="p-1.5 rounded-lg text-base-content/40 hover:text-base-content/70 hover:bg-base-200 transition-colors"
              title="Dismiss"
            >
              <.icon name="hero-x-mark" class="size-5" />
            </button>
          </div>
        </Card.card>
      <% else %>
        <Card.card variant="highlighted" inner_block_class="p-0">
          <:header>
            <div class="flex items-center justify-between w-full">
              <div>
                <h2 class="text-base font-semibold text-base-content">Get started</h2>
                <p class="text-xs text-base-content/60">
                  {@checklist.completed_count} of {@checklist.total_count} complete
                </p>
              </div>
              <button
                type="button"
                phx-click="dismiss_checklist"
                  class="p-1.5 rounded-lg text-base-content/40 hover:text-base-content/70 hover:bg-base-200 transition-colors"
                title="Dismiss"
              >
                <.icon name="hero-x-mark" class="size-5" />
              </button>
            </div>
          </:header>
          <%!-- Progress bar --%>
          <div class="px-6 pt-4">
            <div class="h-2 rounded-full bg-base-300 overflow-hidden">
              <div
                class="h-full rounded-full bg-primary transition-all duration-500"
                style={"width: #{progress_percent(@checklist)}%"}
              >
              </div>
            </div>
          </div>
          <%!-- Items grid: flows top-to-bottom then left-to-right --%>
          <div class="grid gap-1 sm:grid-cols-2 sm:grid-rows-4 sm:grid-flow-col p-4">
            <.checklist_item :for={item <- @checklist.items} item={item} />
          </div>
        </Card.card>
      <% end %>
    </div>
    """
  end

  defp checklist_item(assigns) do
    ~H"""
    <.link
      navigate={@item.link}
      class={[
        "group flex items-start gap-3 rounded-lg px-2 py-2.5 transition-colors",
        if(@item.completed, do: "opacity-60", else: "hover:bg-base-200/60")
      ]}
    >
      <div class="mt-0.5 shrink-0">
        <%= if @item.completed do %>
          <div class="flex items-center justify-center size-5 rounded-full bg-success">
            <.icon name="hero-check-mini" class="size-3.5 text-success-content" />
          </div>
        <% else %>
          <div class="flex items-center justify-center size-5 rounded-full border-2 border-primary/40 group-hover:border-primary">
          </div>
        <% end %>
      </div>
      <div class="min-w-0 flex-1">
        <p class={[
          "text-sm font-medium",
          if(@item.completed, do: "text-base-content/50 line-through", else: "text-base-content")
        ]}>
          {@item.title}
        </p>
        <p class="text-xs text-base-content/50 mt-0.5">{@item.description}</p>
      </div>
      <.icon
        :if={!@item.completed}
        name="hero-chevron-right-mini"
        class="size-4 text-base-content/30 group-hover:text-base-content/50 mt-0.5 shrink-0"
      />
    </.link>
    """
  end

  defp progress_percent(%{completed_count: completed, total_count: total}) when total > 0 do
    round(completed / total * 100)
  end

  defp progress_percent(_), do: 0
end

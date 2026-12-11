# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.FullscreenEditor do
  @moduledoc """
  A reusable fullscreen editor overlay component that covers the entire viewport.

  Designed for focused editing experiences like invoice creation, where users
  benefit from a distraction-free environment with a live preview pane.

  ## Usage

      <.fullscreen_editor
        title="New Invoice"
        on_close="close"
      >
        <:actions>
          <button type="button" phx-click="close">Cancel</button>
          <button type="submit">Create</button>
        </:actions>

        <:form>
          <!-- Left pane: Form fields -->
        </:form>

        <:preview>
          <!-- Right pane: Live preview -->
        </:preview>
      </.fullscreen_editor>

  ## Z-Index Hierarchy
  - Nav sidebar: default flow
  - Fullscreen editor: z-[60]
  - Mobile preview overlay: z-[61]
  - Customer slide-out panel: z-[70]
  - Command palette: z-[99]/z-[100]
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS
  import BackfillWeb.CoreComponents, only: [icon: 1]

  attr(:title, :string, required: true, doc: "Title shown in the header")
  attr(:on_close, :string, required: true, doc: "Event name to trigger when closing")
  attr(:id, :string, default: "fullscreen-editor", doc: "ID for accessibility")
  attr(:hook, :string, default: nil, doc: "Optional phx-hook name to attach to root div")

  slot(:actions, doc: "Action buttons for the header (Cancel, Save, etc.)")
  slot(:form, required: true, doc: "Left pane content (form fields)")
  slot(:preview, required: true, doc: "Right pane content (live preview)")

  def fullscreen_editor(assigns) do
    ~H"""
    <div
      id={@id}
      class="fixed inset-0 z-[60] flex flex-col bg-base-100"
      role="dialog"
      aria-modal="true"
      aria-labelledby={"#{@id}-title"}
      phx-window-keydown={@on_close}
      phx-key="Escape"
      phx-hook={@hook}
    >
      <%!-- Header --%>
      <header class="flex items-center justify-between px-3 py-3 sm:px-6 sm:py-4 border-b border-neutral/30 bg-base-100">
        <div class="flex items-center gap-3 sm:gap-4">
          <button
            type="button"
            phx-click={@on_close}
            class="flex items-center justify-center size-8 rounded-lg hover:bg-base-200 transition-colors"
            aria-label="Close"
          >
            <.icon name="hero-x-mark" class="size-5 text-base-content/70" />
          </button>
          <h1 id={"#{@id}-title"} class="text-base sm:text-lg font-semibold text-base-content">
            {@title}
          </h1>
        </div>
        <div class="flex items-center gap-2 sm:gap-3">
          <%!-- Mobile preview toggle --%>
          <button
            type="button"
            phx-click={JS.toggle(to: "#mobile-preview")}
            class="btn btn-ghost btn-sm lg:hidden"
          >
            <.icon name="hero-eye" class="size-4" />
            <span class="hidden sm:inline">Preview</span>
          </button>
          <%= for action <- @actions do %>
            {render_slot(action)}
          <% end %>
        </div>
      </header>

      <%!-- Split Pane Body --%>
      <div
        id={"#{@id}-panes"}
        class="flex flex-col lg:flex-row flex-1 min-h-0"
        phx-hook="ResizablePanes"
        data-resize-storage-key="fullscreen-editor-form-pane-pct"
      >
        <%!-- Left Pane: Form (scrollable). Width is controlled by the
             ResizablePanes hook on desktop; full width on mobile. --%>
        <div id={"#{@id}-form-pane"} data-pane="form" class="flex-1 overflow-y-auto">
          <div class="p-4 sm:p-6">
            <%= for form <- @form do %>
              {render_slot(form)}
            <% end %>
          </div>
        </div>

        <%!-- Drag handle (desktop only). Doubles as the border between panes. --%>
        <div
          data-resize-handle
          class="hidden lg:block shrink-0 w-1 -mx-px cursor-col-resize touch-none bg-neutral/30 hover:bg-primary/60 active:bg-primary focus-visible:bg-primary transition-colors"
          role="separator"
          tabindex="0"
          aria-orientation="vertical"
          aria-label="Resize form pane"
          aria-controls={"#{@id}-form-pane"}
        >
        </div>

        <%!-- Right Pane: Preview (desktop only) --%>
        <div class="hidden lg:block flex-1 overflow-y-auto bg-base-200/30">
          <div class="p-6">
            <%= for preview <- @preview do %>
              {render_slot(preview)}
            <% end %>
          </div>
        </div>
      </div>

      <%!-- Mobile Preview Overlay --%>
      <div id="mobile-preview" class="hidden fixed inset-0 z-[61] flex flex-col bg-base-100 lg:hidden">
        <div class="flex items-center justify-between px-3 py-3 border-b border-neutral/30">
          <h2 class="text-base font-semibold text-base-content">Preview</h2>
          <button
            type="button"
            phx-click={JS.toggle(to: "#mobile-preview")}
            class="btn btn-ghost btn-sm"
          >
            Back to form
          </button>
        </div>
        <div class="flex-1 overflow-y-auto p-4 bg-base-200/30">
          <%= for preview <- @preview do %>
            {render_slot(preview)}
          <% end %>
        </div>
      </div>
    </div>
    """
  end
end

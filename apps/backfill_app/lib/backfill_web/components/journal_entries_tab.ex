# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.JournalEntriesTab do
  @moduledoc """
  Shared component for displaying journal entries in canonical document views.

  Entries are sorted newest-first by creation date. Reversed entries show
  their reversal collapsed beneath them. Active entries get full detail.
  """
  use Phoenix.Component

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Helpers.Formatting

  attr(:entries, :list, required: true, doc: "List of JournalEntry structs with lines loaded")

  def render(assigns) do
    # Separate reversal entries from originals
    {reversals, originals} =
      Enum.split_with(assigns.entries, &(&1.reverses_entry_id != nil))

    reversal_lookup =
      Map.new(reversals, fn entry -> {entry.reverses_entry_id, entry} end)

    # Sort originals newest first, pair each with its reversal (if any)
    ordered =
      originals
      |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
      |> Enum.map(fn entry ->
        {entry, Map.get(reversal_lookup, entry.id)}
      end)

    assigns = assign(assigns, :ordered, ordered)

    ~H"""
    <div class="space-y-3">
      <%= if Enum.empty?(@entries) do %>
        <div class="text-center py-8 text-base-content/60">
          No journal entries yet
        </div>
      <% else %>
        <%= for {entry, reversal} <- @ordered do %>
          <%= if inactive?(entry.status) do %>
            <.reversed_group entry={entry} reversal={reversal} />
          <% else %>
            <.entry_card entry={entry} />
          <% end %>
        <% end %>
      <% end %>
    </div>
    """
  end

  # Full card for active entries (posted, draft, pending_reversal)
  defp entry_card(assigns) do
    ~H"""
    <div class={["rounded-lg border p-4", entry_card_classes(@entry.status)]}>
      <div class="flex items-center justify-between mb-1">
        <div class="flex items-center gap-2">
          <.status_badge status={to_string(@entry.status)} />
          <span class="text-sm font-medium">
            {RecordDisplay.label(@entry)}
          </span>
        </div>
        <span :if={RecordDisplay.reference(@entry)} class="text-xs text-base-content/50">
          <%= Formatting.format_date(@entry.entry_date) %>
        </span>
      </div>

      <%= if @entry.lines do %>
        <table class="w-full text-xs mt-2">
          <thead>
            <tr class="text-base-content/50">
              <th class="text-left py-1">Account</th>
              <th class="text-right py-1">Functional Debit</th>
              <th class="text-right py-1">Functional Credit</th>
            </tr>
          </thead>
          <tbody>
            <%= for line <- @entry.lines do %>
              <tr>
                <td class="py-1"><%= Formatting.format_account(line) %></td>
                <td class="text-right py-1">
                  <%= if line.functional_debit_amount, do: format_amount(line.functional_debit_amount, @entry.functional_currency) %>
                </td>
                <td class="text-right py-1">
                  <%= if line.functional_credit_amount, do: format_amount(line.functional_credit_amount, @entry.functional_currency) %>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      <% end %>
    </div>
    """
  end

  # Collapsed view for reversed entries — click to expand details
  defp reversed_group(assigns) do
    detail_id = "je-detail-#{assigns.entry.id}"
    assigns = assign(assigns, :detail_id, detail_id)

    ~H"""
    <div
      class="rounded-lg border border-neutral/30 bg-base-200/10 px-4 py-2.5 opacity-50 hover:opacity-70 cursor-pointer transition-opacity"
      phx-click={Phoenix.LiveView.JS.toggle(to: "##{@detail_id}")}
    >
      <div class="flex items-center justify-between">
        <div class="flex items-center gap-2">
          <.status_badge status={to_string(@entry.status)} />
          <span class="text-xs text-base-content/50">
            {RecordDisplay.label(@entry)}
          </span>
        </div>
        <span :if={RecordDisplay.reference(@entry)} class="text-xs text-base-content/40">
          <%= Formatting.format_date(@entry.entry_date) %>
        </span>
      </div>
      <%= if @reversal do %>
        <div class="flex items-center gap-2 mt-1 ml-6 text-xs text-base-content/40">
          <span>&#8627;</span>
          <span>Reversed by</span>
          <span class="font-medium">{RecordDisplay.label(@reversal)}</span>
        </div>
      <% end %>

      <div id={@detail_id} class="hidden mt-3">
        <%= if @entry.lines do %>
          <table class="w-full text-xs">
            <thead>
              <tr class="text-base-content/50">
                <th class="text-left py-1">Account</th>
                <th class="text-right py-1">Functional Debit</th>
                <th class="text-right py-1">Functional Credit</th>
              </tr>
            </thead>
            <tbody>
              <%= for line <- @entry.lines do %>
                <tr>
                  <td class="py-1"><%= Formatting.format_account(line) %></td>
                  <td class="text-right py-1">
                    <%= if line.functional_debit_amount, do: format_amount(line.functional_debit_amount, @entry.functional_currency) %>
                  </td>
                  <td class="text-right py-1">
                    <%= if line.functional_credit_amount, do: format_amount(line.functional_credit_amount, @entry.functional_currency) %>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        <% end %>
      </div>
    </div>
    """
  end

  defp inactive?(status), do: to_string(status) in ["reversed", "superseded"]

  defp entry_card_classes(status) do
    case to_string(status) do
      "pending_reversal" -> "bg-warning/5 border-warning/30"
      _ -> "bg-base-200/30 border-neutral"
    end
  end

  defp status_badge(assigns) do
    status_class =
      case assigns.status do
        "posted" -> "bg-success/20 text-success"
        "draft" -> "bg-warning/20 text-warning"
        "reversed" -> "bg-base-300 text-base-content/50 line-through"
        "superseded" -> "bg-base-300 text-base-content/50 line-through"
        "pending_reversal" -> "bg-warning/20 text-warning"
        _ -> "bg-base-300 text-base-content/70"
      end

    assigns = assign(assigns, :status_class, status_class)

    ~H"""
    <span class={"px-2 py-0.5 text-xs font-medium rounded-full #{@status_class}"}>
      <%= format_status(@status) %>
    </span>
    """
  end

  defp format_status("pending_reversal"), do: "Pending Reversal"
  defp format_status(status), do: String.capitalize(status)

  defp format_amount(nil, _currency), do: ""
  defp format_amount(_amount, nil), do: "Unavailable"
  defp format_amount(amount, currency), do: Formatting.format_currency(amount, currency)
end

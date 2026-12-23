# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.ReviewLive do
  @moduledoc "Proposal review for existing direct links."
  use BackfillWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:current_page, :inbox) |> assign(:page_title, "Review proposal")}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    {:noreply, assign(socket, :proposal_id, id)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="max-w-3xl mx-auto p-6">
      <.link navigate="/inbox" class="link text-sm">← Finance Inbox</.link>
      <h1 class="text-2xl font-semibold mt-4 mb-6">Review proposal</h1>
      <.live_component module={BackfillWeb.FinancialProposals.ReviewComponent}
        id={"draft-review-#{@proposal_id}"} proposal_id={@proposal_id} actor={@actor} />
    </div>
    """
  end

  @impl true
  def handle_info({:financial_proposal_updated, _proposal}, socket), do: {:noreply, socket}

  def handle_info({:put_flash, kind, message}, socket),
    do: {:noreply, put_flash(socket, kind, message)}
end

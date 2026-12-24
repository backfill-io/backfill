# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.ProposalReview do
  @moduledoc "Review the selected API proposals and approve only the revisions shown in the Inbox."
  use BackfillWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, stream: 4, stream_delete: 3]

  alias Backfill.FinancialProposals
  alias BackfillWeb.Components.Modal
  alias BackfillWeb.FinancialProposals.Cards
  alias BackfillWeb.InboxLive.{TaskActions, TaskFiltering}

  def open(socket) do
    %{actor: actor, selected_ids: selected} = socket.assigns

    case FinancialProposals.preview_selected(actor, MapSet.to_list(selected)) do
      {:ok, proposals} ->
        entries =
          Map.new(proposals, fn proposal ->
            {proposal.id,
             %{
               digest: proposal.digest,
               task_id: proposal.result["task_id"],
               label: label(proposal)
             }}
          end)

        {:noreply,
         socket
         |> assign(:proposal_review, %{token: Ecto.UUID.generate(), entries: entries})
         |> stream(:proposal_previews, proposals, reset: true)}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:proposal_review, nil)
         |> put_flash(:error, FinancialProposals.error_message(reason))}
    end
  end

  def leave_open(%{assigns: %{proposal_review: %{entries: entries} = review}} = socket, %{
        "id" => id
      })
      when is_map_key(entries, id) do
    {entry, entries} = Map.pop(entries, id)
    selected = MapSet.delete(socket.assigns.selected_ids, entry.task_id)

    review =
      if map_size(entries) > 0, do: %{review | entries: entries, token: Ecto.UUID.generate()}

    {:noreply,
     socket
     |> assign(:selected_ids, selected)
     |> assign(:selected_proposal_ids, selected)
     |> assign(:proposal_review, review)
     |> stream_delete(:proposal_previews, %{id: id})}
  end

  def leave_open(socket, _params), do: {:noreply, socket}

  # PubSub may refresh the table while the dialog is open. Never rebuild the
  # approval list from the current rows or from IDs or digests sent by the browser.
  def approve(
        %{assigns: %{proposal_review: %{token: token, entries: entries}}} = socket,
        %{"token" => token}
      )
      when map_size(entries) > 0 do
    revisions = Enum.map(entries, fn {id, entry} -> {id, entry.digest} end)
    results = FinancialProposals.approve_selected(socket.assigns.actor, revisions)
    socket = socket |> TaskActions.clear_selection() |> TaskFiltering.load_tasks()
    report(socket, entries, results)
  end

  def approve(socket, _params) do
    {:noreply, put_flash(socket, :error, "Review your selection again before approving.")}
  end

  defp report(socket, _entries, {:error, reason}) do
    {:noreply, put_flash(socket, :error, FinancialProposals.error_message(reason))}
  end

  defp report(socket, entries, results) do
    failures =
      for {id, {:error, reason}} <- results, into: %{} do
        {id, Map.put(entries[id], :message, FinancialProposals.error_message(reason))}
      end

    approved = length(results) - map_size(failures)

    if map_size(failures) == 0 do
      {:noreply, put_flash(socket, :success, "Approved #{proposal_count(approved)}")}
    else
      {:noreply, assign(socket, :proposal_review, %{approved: approved, failures: failures})}
    end
  end

  attr(:review, :map, required: true)
  attr(:previews, :any, required: true)

  def dialog(%{review: %{failures: _}} = assigns) do
    ~H"""
    <Modal.modal id="proposal-review-results" title="Approval results" size="xl"
      subtitle={"#{@review.approved} approved · #{map_size(@review.failures)} failed"} on_close="close_proposal_review">
      <ul class="max-h-[50vh] overflow-y-auto divide-y divide-neutral text-sm">
        <li :for={{id, failure} <- @review.failures} id={"proposal-error-#{id}"} class="space-y-1 py-3 break-words">
          <.link navigate={~p"/inbox/#{failure.task_id}?type=drafts"} class="link text-primary">
            {failure.label}
          </.link>
          <p class="text-error">{failure.message}</p>
        </li>
      </ul>
      <:footer>
        <button id="close-proposal-results" type="button" class="btn btn-sm" phx-click="close_proposal_review">
          Back to Inbox
        </button>
      </:footer>
    </Modal.modal>
    """
  end

  def dialog(assigns) do
    ~H"""
    <Modal.modal id="proposal-review" title="Review selected proposals" size="full" on_close="close_proposal_review"
      subtitle="Check the source files. Invoices are imported before payments are applied. Review any journal drafts separately in Ledger Explorer.">
      <div id="proposal-previews" phx-update="stream" class="max-h-[55vh] overflow-y-auto space-y-3">
        <section :for={{dom_id, proposal} <- @previews} id={dom_id}
          class="rounded-xl border border-neutral p-4 space-y-3">
          <div class="flex items-center justify-between gap-3">
            <h3 class="flex items-center gap-2 font-medium text-sm">
              <.icon name={if proposal.kind == :payment, do: "hero-banknotes", else: "hero-document-arrow-down"}
                class="size-4 text-primary" />
              {action(proposal.kind)}
            </h3>
            <button id={"leave-open-#{proposal.id}"} type="button" class="btn btn-sm btn-ghost"
              phx-click="leave_open" phx-value-id={proposal.id}>
              Leave open
            </button>
          </div>
          <Cards.review_details proposal={proposal} />
          <Cards.evidence proposal={proposal} />
        </section>
      </div>
      <:footer>
        <button id="cancel-proposal-review" type="button" class="btn btn-ghost btn-sm" phx-click="close_proposal_review">
          Cancel
        </button>
        <button id="approve-selected" type="button" class="btn btn-sm btn-primary"
          phx-click="approve_selected" phx-value-token={@review.token} phx-disable-with="Approving…">
          Approve {proposal_count(map_size(@review.entries))}
        </button>
      </:footer>
    </Modal.modal>
    """
  end

  defp label(proposal) do
    amount = proposal.payload["amount"] || proposal.payload["total_amount"]

    "#{action(proposal.kind)} · #{proposal.result["customer_name"]} · " <>
      "Invoice #{proposal.result["invoice_number"]} · #{proposal.payload["currency"]} #{amount}"
  end

  defp action(:invoice_import), do: "Import invoice"
  defp action(:payment), do: "Record payment"
  defp proposal_count(1), do: "1 proposal"
  defp proposal_count(count), do: "#{count} proposals"
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.ProposalReview do
  @moduledoc "Review the selected API proposals and approve only the revisions shown in the Inbox."
  use BackfillWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, stream: 4, stream_delete: 3]

  alias Backfill.FinancialProposals
  alias BackfillWeb.Components.Modal
  alias BackfillWeb.FinancialProposals.Cards
  alias BackfillWeb.Helpers.Formatting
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
               kind: proposal.kind,
               customer: proposal.result["customer_name"],
               invoice: proposal.result["invoice_number"],
               amount: amount(proposal)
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
    actor = socket.assigns.actor

    failures =
      for {id, {:error, reason}} <- results do
        message = FinancialProposals.failure_message(actor, id, reason)
        Map.merge(entries[id], %{id: id, message: message})
      end

    approved =
      for {id, {:ok, saved}} <- results do
        Map.merge(entries[id], %{id: id, path: document_path(saved)})
      end

    if failures == [] do
      {:noreply, put_flash(socket, :success, "Approved #{proposal_count(length(approved))}")}
    else
      {:noreply, assign(socket, :proposal_review, %{approved: approved, failures: failures})}
    end
  end

  attr(:review, :map, required: true)
  attr(:previews, :any, required: true)

  def dialog(%{review: %{failures: _}} = assigns) do
    ~H"""
    <Modal.modal id="proposal-review-results" title={results_title(@review)} size="xl"
      subtitle={results_subtitle(@review.failures)} on_close="close_proposal_review">
      <div class="max-h-[55vh] space-y-5 overflow-y-auto text-sm">
        <section class="space-y-2">
          <h3 class="font-medium text-base-content">Not approved</h3>
          <ul class="space-y-2">
            <li :for={failure <- @review.failures} id={"proposal-error-#{failure.id}"}
              class="flex gap-3 rounded-lg border border-warning/40 bg-warning/10 p-3">
              <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0 text-warning" />
              <div class="min-w-0 flex-1 space-y-2">
                <.result_summary entry={failure} />
                <p class="break-words text-base-content">{failure.message}</p>
                <.link navigate={~p"/inbox/#{failure.task_id}?type=drafts"} class="btn btn-sm btn-outline"
                  aria-label={"Open proposal for invoice #{failure.invoice}"}>
                  Open proposal
                </.link>
              </div>
            </li>
          </ul>
        </section>
        <section :if={@review.approved != []} id="approved-proposals" class="space-y-2">
          <h3 class="font-medium text-base-content">Approved</h3>
          <ul class="divide-y divide-neutral rounded-lg border border-neutral">
            <li :for={entry <- @review.approved} class="flex gap-3 p-3">
              <.icon name="hero-check-circle" class="mt-0.5 size-5 shrink-0 text-success" />
              <div class="min-w-0 flex-1"><.result_summary entry={entry} /></div>
            </li>
          </ul>
        </section>
      </div>
      <:footer>
        <button id="close-proposal-results" type="button" class="btn btn-sm btn-primary" phx-click="close_proposal_review">
          Done
        </button>
      </:footer>
    </Modal.modal>
    """
  end

  def dialog(assigns) do
    ~H"""
    <Modal.modal id="proposal-review" title="Review selected proposals" size="full" on_close="close_proposal_review"
      subtitle="Check the details and any source files. Invoices are imported before payments are applied. Review any journal drafts separately in Ledger Explorer.">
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
          <Cards.missing_file proposal={proposal} />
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

  attr(:entry, :map, required: true)

  defp result_summary(assigns) do
    ~H"""
    <div class="flex items-start justify-between gap-4">
      <div class="min-w-0">
        <.link :if={@entry[:path]} navigate={@entry.path} class="font-medium text-base-content hover:underline">
          {result_name(@entry)}
        </.link>
        <p :if={!@entry[:path]} class="font-medium text-base-content">{result_name(@entry)}</p>
        <p class="truncate text-xs text-base-content/60">{@entry.customer}</p>
      </div>
      <span class="shrink-0 font-medium tabular-nums text-base-content">{@entry.amount}</span>
    </div>
    """
  end

  defp result_name(%{kind: :payment, invoice: number}), do: "Payment for invoice #{number}"
  defp result_name(%{invoice: number}), do: "Invoice #{number}"

  defp results_title(%{approved: [], failures: failures}),
    do: "#{proposal_count(length(failures))} not approved"

  defp results_title(%{approved: approved, failures: failures}),
    do: "#{length(approved)} approved, #{length(failures)} not approved"

  defp results_subtitle([_]),
    do: "Nothing was recorded for the one that wasn’t approved. It’s still in your Inbox."

  defp results_subtitle(_),
    do: "Nothing was recorded for the ones that weren’t approved. They’re still in your Inbox."

  defp document_path(%{result: %{"document_id" => id}, kind: :payment}), do: ~p"/payments/#{id}"
  defp document_path(%{result: %{"document_id" => id}}), do: ~p"/invoices/#{id}"
  defp document_path(_), do: nil

  defp amount(%{payload: payload}) do
    Formatting.format_currency(payload["amount"] || payload["total_amount"], payload["currency"])
  end

  defp action(:invoice_import), do: "Import invoice"
  defp action(:payment), do: "Record payment"
  defp proposal_count(1), do: "1 proposal"
  defp proposal_count(count), do: "#{count} proposals"
end

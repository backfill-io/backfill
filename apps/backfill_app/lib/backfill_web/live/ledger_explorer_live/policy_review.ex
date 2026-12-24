# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.PolicyReview do
  @moduledoc "Read-only review of the exact policy drafts that will post together."
  use BackfillWeb, :html

  import Phoenix.LiveView, only: [clear_flash: 1, connected?: 1, put_flash: 3]

  alias Backfill.Ledger.{PeriodLock, PolicyJournalApproval}
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.LedgerExplorerLive.Data
  alias BackfillWeb.Live.UserAuthHooks

  def load(socket, %{lineage_kind: :policy_run, status: :draft, id: id}) do
    actor = socket.assigns.actor

    cond do
      not connected?(socket) or socket.assigns.live_action != :show ->
        nil

      not PolicyJournalApproval.reviewer?(actor) ->
        message(:forbidden)

      true ->
        case PolicyJournalApproval.review(actor, id) do
          {:ok, review} -> {:ok, Map.put(review, :token, Ecto.UUID.generate())}
          {:error, reason} -> message(reason)
        end
    end
  end

  def load(_, _), do: nil

  defp message(:forbidden), do: "A ledger reviewer must approve this draft."
  defp message(reason), do: PolicyJournalApproval.error_message(reason)

  # A browser click or closed-period retry must refer to this exact presentation.
  # The reviewed digest stays on the socket, including across a password challenge.
  def approve(socket, params, password \\ nil)

  def approve(
        %{assigns: %{selected_entry: %{id: id}, policy_review: {:ok, %{token: token} = review}}} =
          socket,
        %{"id" => id, "token" => token},
        password
      ) do
    UserAuthHooks.with_fresh_actor(socket, fn socket ->
      context =
        PeriodLock.context_for_password(password,
          reason: "Policy journal approval",
          context: %{"source" => "ledger_explorer"}
        )

      socket = socket |> assign(:period_unlock_modal, nil) |> clear_flash()

      case PolicyJournalApproval.approve(socket.assigns.actor, id, review.digest,
             context: context
           ) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(:success, "Approved and posted.")
           |> Data.load_entries()
           |> Data.reload_selected_entry(id)}

        {:error, reason} ->
          {:noreply, failed(socket, id, review, reason, is_binary(password))}
      end
    end)
  end

  def approve(socket, _, _) do
    {:noreply,
     socket
     |> assign(:period_unlock_modal, nil)
     |> put_flash(:error, "Review the current draft before approving.")}
  end

  defp failed(socket, id, review, reason, retry?) do
    if reason == :period_closed or PeriodLock.period_closed?(reason) do
      # Rotate on each challenge, even when reopening the same draft.
      review = %{review | token: Ecto.UUID.generate()}
      pending = %{action: :approve_policy_draft, review: %{"id" => id, "token" => review.token}}

      socket =
        socket
        |> assign(:policy_review, {:ok, review})
        |> Data.assign_period_closed_modal(pending, reason)

      if retry? and socket.assigns.period_unlock_modal.can_override,
        do: put_flash(socket, :error, "The closing-date password did not unlock this period."),
        else: socket
    else
      socket
      |> assign(:policy_review, message(reason))
      |> put_flash(:error, message(reason))
    end
  end

  attr(:review, :map, required: true)
  attr(:selected_id, :string, required: true)
  attr(:source_document, :map, default: nil)
  attr(:currency, :string, required: true)

  def details(assigns) do
    assigns = assign(assigns, :accounts, Map.new(assigns.review.accounts, &{&1.id, &1}))

    ~H"""
    <div id="policy-journal-review" class="p-5 space-y-5 text-sm">
      <div class="space-y-2">
        <h3 class="text-base font-semibold">Review before posting</h3>
        <p class="text-base-content/70">
          <%= if @review.reversal do %>
            Approve both entries together to reverse the
            <.link class="link text-primary" patch={~p"/ledger/entries/#{@review.original.id}"}>original entry</.link>
            and post the replacement.
          <% else %>
            The posting policy generated this draft. Make corrections on the source document.
          <% end %>
        </p>
        <.link :if={@source_document} class="link text-primary" navigate={@source_document.path}>
          {@source_document.label}
        </.link>
      </div>
      <.journal :if={@review.reversal} entry={@review.reversal} title="Reversal" accounts={@accounts} currency={@currency} />
      <.journal entry={@review.entry} title={if @review.reversal, do: "Replacement", else: "Journal lines"}
        accounts={@accounts} currency={@currency} />
      <button type="button" class="btn btn-primary w-full" id="approve-policy-draft"
        phx-click="approve_policy_draft" phx-value-id={@selected_id} phx-value-token={@review.token}
        phx-disable-with="Posting…">
        {if @review.reversal, do: "Approve & post both entries", else: "Approve & post"}
      </button>
    </div>
    """
  end

  defp journal(assigns) do
    ~H"""
    <section id={"policy-draft-#{@entry.id}"} class="rounded-lg border border-neutral overflow-hidden">
      <div class="bg-base-200/40 p-3 space-y-1">
        <h4 class="font-semibold">{@title} · {Formatting.format_date(@entry.entry_date)}</h4>
        <p :if={@entry.memo} class="break-words text-base-content/70">{@entry.memo}</p>
      </div>
      <div class="overflow-x-auto">
        <table class="table table-sm w-full tabular-nums">
          <thead>
            <tr>
              <th>Account · {@currency}</th>
              <th class="text-right">Debit</th>
              <th class="text-right">Credit</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={line <- Enum.sort_by(@entry.lines, & &1.line_number)}>
              <td>
                <div>{@accounts[line.account_id].code} {@accounts[line.account_id].name}</div>
                <div :if={line.memo} class="text-xs text-base-content/60">{line.memo}</div>
              </td>
              <td :for={{functional, transaction} <- [{line.functional_debit_amount, line.transaction_debit_amount},
                                                    {line.functional_credit_amount, line.transaction_credit_amount}]} class="text-right">
                {Formatting.format_currency(functional, @currency)}
                <div :if={transaction && line.transaction_currency && line.transaction_currency != @currency}
                  class="text-xs text-base-content/60">
                  {line.transaction_currency} {Formatting.format_currency(transaction, line.transaction_currency)}
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.CurrencyReview do
  @moduledoc "Find posted entries without a currency and confirm the company's currency for them."
  use BackfillWeb, :html

  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3]

  alias Backfill.Actor
  alias Backfill.Ledger.{CurrencyConfirmation, CurrencyResolution, Explorer}
  alias BackfillWeb.LedgerExplorerLive.Data
  alias BackfillWeb.Live.UserAuthHooks

  @doc "Reviews the open entry, or every listed entry when the list shows only unresolved ones."
  def load(socket) do
    %{tenant: tenant, actor: actor} = socket.assigns

    review =
      case connected?(socket) && entry_ids(socket) do
        [_ | _] = ids -> CurrencyConfirmation.review(tenant.id, actor, ids)
        _ -> nil
      end

    assign(socket, :currency_review, review)
  end

  defp entry_ids(%{assigns: %{selected_entry: %{} = entry}}) do
    if CurrencyResolution.unresolved?(entry), do: [entry.id], else: []
  end

  defp entry_ids(%{assigns: %{currency_status: "unresolved"}} = socket) do
    %{tenant: tenant, actor: actor} = socket.assigns
    Explorer.entry_ids(tenant.id, actor, Data.entry_query_options(socket))
  end

  defp entry_ids(_socket), do: []

  # The socket holds the exact entries and contents that the person was shown.
  def confirm(%{assigns: %{currency_review: %{} = review}} = socket) do
    UserAuthHooks.with_fresh_actor(socket, fn socket ->
      %{tenant: tenant, actor: actor, selected_entry: selected} = socket.assigns
      result = CurrencyConfirmation.confirm(tenant.id, actor, review)
      socket = socket |> put_result(result, review.currency) |> Data.load_entries()
      socket = if selected, do: Data.reload_selected_entry(socket, selected.id), else: socket
      {:noreply, load(socket)}
    end)
  end

  def confirm(socket), do: {:noreply, socket}

  defp put_result(socket, {:ok, count}, currency) do
    them = if count == 1, do: "it", else: "them"

    put_flash(
      socket,
      :success,
      "Recorded #{count} #{entries(count)} in #{currency}. Reports can include #{them} now."
    )
  end

  defp put_result(socket, {:error, :forbidden}, _currency),
    do: put_flash(socket, :error, "Only a company administrator can confirm a currency.")

  defp put_result(socket, {:error, :changed}, _currency) do
    put_flash(
      socket,
      :error,
      "These entries changed after you opened them. Check them again, then confirm."
    )
  end

  attr(:review, :map, default: nil)
  attr(:total_count, :integer, required: true)
  attr(:actor, :any, required: true)

  @doc "Explains the filtered list and offers to confirm every entry that can be confirmed."
  def list_notice(assigns) do
    ~H"""
    <div id="currency-review" class="mx-6 my-3 flex flex-col gap-3 rounded-lg border border-warning/50 bg-base-100 px-4 py-3 text-sm md:flex-row md:items-center md:justify-between">
      <div class="space-y-1">
        <h2 class="font-semibold text-base-content">
          {if @total_count == 0,
            do: "Every entry here has a currency",
            else: "#{@total_count} #{entries(@total_count)} without a currency"}
        </h2>
        <p :if={@total_count == 0} class="text-base-content/70">Reports for these dates can include them all.</p>
        <p :if={@total_count > 0} class="text-base-content/70">
          Reports stay on hold until {if @total_count == 1, do: "it has", else: "each one has"} a currency.
          <span :if={@review && @review.confirmable != []}>Check the amounts before you confirm.</span>
        </p>
        <% blocked = if @review, do: map_size(@review.entries) - length(@review.confirmable), else: 0 %>
        <p :if={blocked > 0} class="text-base-content/70">
          {blocked} can’t be confirmed here. Open {if blocked == 1, do: "it", else: "them"} to see why.
        </p>
      </div>
      <div class="flex shrink-0 flex-wrap items-center gap-2">
        <.link patch={~p"/ledger"} class="btn btn-ghost btn-sm">Show all entries</.link>
        <.confirm_button :if={@review} review={@review} actor={@actor} />
      </div>
    </div>
    """
  end

  attr(:review, :map, required: true)
  attr(:entry, :map, required: true)
  attr(:actor, :any, required: true)

  @doc "Explains why the open entry blocks reports, and what can be done about it."
  def entry_notice(assigns) do
    assigns = assign(assigns, :state, assigns.review.entries[assigns.entry.id])

    ~H"""
    <section :if={@state} id="entry-currency-notice"
      class="mx-6 mt-6 space-y-3 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm">
      <div class="flex gap-3">
        <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0 text-warning" />
        <div class="space-y-1">
          <h3 class="font-semibold text-base-content">This entry has no currency</h3>
          <p class="text-base-content/80">{explain(@state, @review.currency)}</p>
        </div>
      </div>
      <div :if={@review.confirmable != []} class="pl-8"><.confirm_button review={@review} actor={@actor} /></div>
    </section>
    """
  end

  defp confirm_button(assigns) do
    assigns = assign(assigns, :count, length(assigns.review.confirmable))

    ~H"""
    <button :if={@count > 0 and Actor.admin?(@actor)} id="confirm-currency" type="button"
      class="btn btn-primary btn-sm" phx-click="confirm_currency" phx-disable-with="Saving…"
      data-confirm={"Record #{@count} #{entries(@count)} in #{@review.currency}? Amounts, accounts and dates won’t change. You can’t undo this."}>
      {if @count == 1, do: "Confirm it’s in #{@review.currency}", else: "Confirm all #{@count} are in #{@review.currency}"}
    </button>
    <p :if={@count > 0 and not Actor.admin?(@actor)} class="text-base-content/70">
      A company administrator can confirm the currency.
    </p>
    """
  end

  defp explain(%{category: :provable_same}, currency),
    do:
      "The records linked to it are in #{currency}. Confirm to record this entry in #{currency} too, so that reports can include it."

  defp explain(%{category: :attestable}, currency),
    do:
      "It was saved before Backfill recorded currencies, and nothing linked to it says which one it’s in. Check the amounts below. If they’re in #{currency}, confirm that here so that reports can include it."

  defp explain(%{category: :known_foreign, evidence_currency: evidence}, currency),
    do:
      "The records linked to it are in #{evidence}, and no exchange rate to #{currency} was saved. Backfill can’t convert it without that rate, so it can’t be fixed on this page."

  defp explain(%{category: :conflicting_evidence}, _currency),
    do:
      "The records linked to it disagree about its currency, so Backfill can’t tell which is right. It can’t be fixed on this page."

  defp explain(_state, _currency),
    do:
      "Only part of its currency information was saved, so its amounts can’t be trusted in a report. It can’t be fixed on this page."

  defp entries(1), do: "entry"
  defp entries(_count), do: "entries"
end

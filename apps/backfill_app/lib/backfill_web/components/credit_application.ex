# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.CreditApplication do
  @moduledoc "Allocation table for applying a customer or vendor credit to open documents."
  use BackfillWeb, :html

  alias Backfill.Finance.CreditList
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Live.Canonical.CreditAllocation

  def page(assigns) do
    ~H"""
    <BackfillWeb.Layouts.app {assigns}>
      <.allocation_table :if={@credit} kind={@kind} credit={@credit} party={@party} documents={@documents}
        existing_applications={@existing_applications} allocations={@allocations} submitting={@submitting} />
    </BackfillWeb.Layouts.app>
    """
  end

  attr(:credit, :any, required: true)
  attr(:party, :any, required: true)
  attr(:documents, :list, required: true)
  attr(:existing_applications, :list, required: true)
  attr(:allocations, :map, required: true)
  attr(:submitting, :boolean, required: true)
  attr(:kind, :atom, values: [:customer, :vendor], required: true)

  def allocation_table(assigns) do
    assigns =
      assigns
      |> assign(details(assigns.kind, assigns.credit.id))
      |> assign(:credit_reference, DocumentReference.reference(assigns.credit))
      |> assign(:total_allocated, CreditAllocation.total_allocated(assigns.allocations))

    ~H"""
    <div class="max-w-4xl mx-auto p-4 sm:p-6 space-y-6">
      <div class="flex items-center gap-3">
        <.link navigate={@credit_path} aria-label={"Back to #{@title}"} class="btn btn-ghost btn-sm btn-square">
          <.icon name="hero-arrow-left" class="size-5" />
        </.link>
        <div>
          <h1 class="text-xl font-semibold text-base-content">Apply {@title}</h1>
          <p class="text-sm text-base-content/70">
            {@credit_reference || Formatting.format_date(CreditList.date(@credit))}
          </p>
        </div>
      </div>

      <%!-- Credit summary --%>
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <div class="grid grid-cols-2 sm:grid-cols-4 gap-4 text-sm">
          <div>
            <span class="text-base-content/60 block">Total Amount</span>
            <span class="font-medium text-lg">
              {Formatting.format_currency(@credit.total_amount, @credit.currency)}
            </span>
          </div>
          <div>
            <span class="text-base-content/60 block">Already Applied</span>
            <span class="font-medium text-lg">
              {Formatting.format_currency(@credit.amount_applied, @credit.currency)}
            </span>
          </div>
          <div>
            <span class="text-base-content/60 block">Available to Apply</span>
            <span class="font-medium text-lg text-primary">
              {Formatting.format_currency(@credit.amount_remaining, @credit.currency)}
            </span>
          </div>
          <div>
            <span class="text-base-content/60 block">{@party_label}</span>
            <span class="font-medium">
              {if @party, do: @party.name, else: "-"}
            </span>
          </div>
        </div>
      </div>

      <%!-- Existing Applications --%>
      <%= if @existing_applications != [] do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h2 class="text-sm font-medium text-base-content mb-3">Current Applications</h2>
          <table id="current-applications" class="w-full text-sm">
            <thead>
              <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
                <th class="text-left pb-2">{@document_label}</th>
                <th class="text-right pb-2">Amount Applied</th>
                <th class="text-right pb-2 w-20"></th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral/50">
              <%= for app <- @existing_applications do %>
                <% document_id = Map.fetch!(app, @application_key) %>
                <% reference = DocumentReference.label(app.document, @document_type) %>
                <tr>
                  <td class="py-2">
                    <.review_link href={@document_path.(document_id)} reference={reference} />
                  </td>
                  <td class="py-2 text-right tabular-nums">
                    {Formatting.format_currency(app.amount, @credit.currency)}
                  </td>
                  <td class="py-2 text-right">
                    <button
                      type="button"
                      phx-click="unapply"
                      {%{@event_key => document_id}}
                      aria-label={"Remove credit from #{reference}"}
                      data-confirm={"Remove the credit applied to #{reference}?"}
                      class="btn btn-ghost btn-xs text-error"
                    >
                      <.icon name="hero-x-mark" class="size-4" />
                    </button>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>

      <%!-- Apply to documents --%>
      <%= if Decimal.compare(@credit.amount_remaining, 0) == :gt do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4 overflow-x-auto">
          <div class="flex flex-wrap items-center justify-between gap-3 mb-3">
            <h2 class="text-sm font-medium text-base-content">Apply to {@document_label}s</h2>
            <button :if={@documents != []} type="button" phx-click="auto_apply" class="btn btn-ghost btn-sm gap-1">
              <.icon name="hero-bolt" class="size-4" />
              Auto-Apply (Oldest First)
            </button>
          </div>

          <%= if @documents == [] do %>
            <div class="text-center py-8 text-base-content/60">
              <.icon name="hero-document-check" class="size-8 mx-auto mb-2 opacity-40" />
              <p>No open {String.downcase(@document_label)}s for this {String.downcase(@party_label)}</p>
            </div>
          <% else %>
            <table id="open-documents" class="w-full min-w-lg text-sm">
              <thead>
                <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
                  <th scope="col" class="text-center pb-2 pr-5 w-16">Apply</th>
                  <th scope="col" class="text-left pb-2 pr-4">{@document_label}</th>
                  <th scope="col" class="text-right pb-2 pr-5">Balance Due</th>
                  <th scope="col" class="text-right pb-2 w-32">Credit to Apply</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-neutral/50">
                <%= for document <- @documents do %>
                  <% allocation_value = Map.get(@allocations, document.id, "") %>
                  <% checked = Map.has_key?(@allocations, document.id) %>
                  <% balance_due = Map.fetch!(document, @balance_field) || document.total_amount %>
                  <% reference = DocumentReference.label(document, @document_type) %>
                  <tr class={["hover:bg-base-200/50", checked && "bg-primary/5"]}>
                    <td class="py-3 pr-5 text-center">
                      <input
                        type="checkbox"
                        aria-label={"Apply credit to #{reference}"}
                        checked={checked}
                        disabled={!checked && Decimal.compare(@total_allocated, @credit.amount_remaining) != :lt}
                        class="checkbox checkbox-sm checkbox-primary"
                        phx-click={@toggle_event}
                        {%{@event_key => document.id}}
                        phx-value-amount={Decimal.to_string(balance_due)}
                      />
                    </td>
                    <td class="py-3 pr-4">
                      <.review_link href={@document_path.(document.id)} reference={reference} />
                      <div :if={DocumentReference.reference(document)} class="text-xs mt-1 text-base-content/70">
                        {Formatting.format_date(Map.fetch!(document, @date_field) || document.document_date)}
                      </div>
                    </td>
                    <td class="py-3 text-right pr-5 tabular-nums">
                      {Formatting.format_currency(balance_due, @credit.currency)}
                    </td>
                    <td class="py-3 text-right">
                      <input
                        type="number"
                        aria-label={"Credit amount for #{reference}"}
                        name={"allocation_#{document.id}"}
                        value={allocation_value}
                        phx-blur="update_allocation"
                        {%{@event_key => document.id}}
                        step="0.01"
                        min="0"
                        max={Decimal.to_string(balance_due)}
                        placeholder="0.00"
                        class="w-full px-2 py-1 text-sm text-right border border-neutral rounded bg-base-100 focus:ring-2 focus:ring-primary"
                      />
                    </td>
                  </tr>
                <% end %>
              </tbody>
              <tfoot>
                <tr class="border-t-2 border-neutral font-medium">
                  <td colspan="3" class="pt-3 pr-5 text-right">Total to Apply</td>
                  <td class="pt-3 text-right">
                    <span class={CreditAllocation.allocation_status_class(@allocations, @credit.amount_remaining)}>
                      {Formatting.format_currency(@total_allocated, @credit.currency)}
                    </span>
                  </td>
                </tr>
                <tr class="text-base-content/60">
                  <td colspan="3" class="pt-1 pr-5 text-right text-xs">Remaining after apply</td>
                  <td class="pt-1 text-right text-xs">
                    {Formatting.format_currency(Decimal.sub(@credit.amount_remaining, @total_allocated), @credit.currency)}
                  </td>
                </tr>
              </tfoot>
            </table>
          <% end %>
        </div>

        <%!-- Submit --%>
        <%= if @total_allocated |> Decimal.compare(0) == :gt do %>
          <div class="flex justify-end gap-3">
            <.link navigate={@credit_path} class="btn btn-ghost">
              Cancel
            </.link>
            <button
              type="button"
              phx-click="apply_credit"
              class="btn btn-primary"
              disabled={@submitting}
            >
              <%= if @submitting do %>
                <span class="loading loading-spinner loading-sm"></span>
              <% end %>
              Apply Credit
            </button>
          </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  attr(:href, :string, required: true)
  attr(:reference, :string, required: true)

  defp review_link(assigns) do
    ~H"""
    <.link
      href={@href}
      target="_blank"
      rel="noopener noreferrer"
      class="inline-flex items-center gap-1 font-medium text-primary hover:underline"
    >
      <span class="[overflow-wrap:anywhere]">{@reference}</span>
      <.icon name="hero-arrow-top-right-on-square" class="size-3.5 shrink-0" />
      <span class="sr-only">(opens in a new tab)</span>
    </.link>
    """
  end

  defp details(:vendor, id) do
    [
      title: "Vendor Credit",
      party_label: "Vendor",
      document_label: "Bill",
      document_type: :vendor_bill,
      credit_path: ~p"/vendor-credits/#{id}",
      document_path: fn id -> ~p"/vendor-bills/#{id}" end,
      application_key: :bill_id,
      balance_field: :amount_remaining,
      date_field: :bill_date,
      event_key: "phx-value-bill-id",
      toggle_event: "toggle_bill"
    ]
  end

  defp details(:customer, id) do
    [
      title: "Credit Memo",
      party_label: "Customer",
      document_label: "Invoice",
      document_type: :invoice,
      credit_path: ~p"/credit-memos/#{id}",
      document_path: fn id -> ~p"/invoices/#{id}" end,
      application_key: :invoice_id,
      balance_field: :balance_due,
      date_field: :document_date,
      event_key: "phx-value-invoice-id",
      toggle_event: "toggle_invoice"
    ]
  end
end

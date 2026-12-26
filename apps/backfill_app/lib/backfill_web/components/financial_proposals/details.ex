# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.Details do
  @moduledoc "Payment, invoice and bank proposals laid out for the inbox detail pane."
  use BackfillWeb, :html

  alias BackfillWeb.FinancialProposals.Cards
  alias BackfillWeb.Helpers.Formatting

  attr(:proposal, :map, required: true)
  attr(:accounts, :map, required: true)
  attr(:target, :any, required: true)
  attr(:batch_only, :boolean, required: true)

  def details(%{proposal: %{payload: payload, result: result}} = assigns) do
    account_id =
      payload["deposit_account_id"] || payload["deposit_to_account_id"] ||
        payload["expense_account_id"]

    assigns =
      assign(assigns,
        note: review_note(assigns.proposal, assigns.batch_only),
        payload: payload,
        result: result,
        amount: payload["total_amount"] || payload["amount"],
        account: result["deposit_account_name"] || Map.get(assigns.accounts, account_id),
        invoice_id: payload["invoice_id"] || result["invoice_id"]
      )

    ~H"""
    <div id={"proposal-#{@proposal.id}"} class="p-6 space-y-6 break-words text-sm">
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div>
          <p class="text-base-content/60">{label(@proposal.kind)}</p>
          <p class="mt-1 text-3xl font-semibold tabular-nums text-base-content">{money(@amount, @payload)}</p>
        </div>
        <button :if={not @batch_only and @proposal.status == :draft and @proposal.kind in [:payment, :invoice_import]} type="button"
          phx-click="approve_proposal" phx-target={@target} phx-value-id={@proposal.id} phx-value-digest={@proposal.digest}
          phx-disable-with="Saving…" class="btn btn-primary">
          {if @proposal.kind == :payment, do: "Record payment", else: "Import invoice"}
        </button>
        <span :if={@proposal.status == :dismissed} class="badge badge-ghost">Dismissed</span>
      </div>

      <p :if={@note} role="status" class="flex items-start gap-2 rounded-lg border border-neutral bg-base-200/30 px-4 py-3 text-base-content/70">
        <.icon name={if @proposal.status == :complete, do: "hero-check-circle", else: "hero-information-circle"}
          class={"size-5 shrink-0" <> if(@proposal.status == :complete, do: " text-success", else: "")} />
        <span>{@note}</span>
      </p>

      <Cards.missing_file proposal={@proposal} />

      <.section title={if @proposal.kind == :invoice_import, do: "Invoice details", else: "Details"}>
        <dl class="grid grid-cols-2 gap-4">
          <.field :if={@result["customer_name"]} label="Customer">
            <.link :if={@result["customer_id"]} navigate={~p"/customers/#{@result["customer_id"]}"} class="text-primary hover:underline">{@result["customer_name"]}</.link>
            <span :if={!@result["customer_id"]}>{@result["customer_name"]}</span>
          </.field>
          <.field :if={@proposal.kind == :invoice_import} label="Invoice number">{@result["invoice_number"]}</.field>
          <.field :if={@payload["payment_date"]} label="Received">{date(@payload["payment_date"])}</.field>
          <.field :if={@payload["posted_at"]} label="Bank date">{date(@payload["posted_at"])}</.field>
          <.field :if={@payload["document_date"]} label="Issued">{date(@payload["document_date"])}</.field>
          <.field :if={@payload["due_date"]} label="Due">{date(@payload["due_date"])}</.field>
          <.field :if={@account} label={if @proposal.kind == :bank_category, do: "Category", else: "Deposit to"}>{@account}</.field>
          <.field :if={@payload["reference"]} label="Reference">{@payload["reference"]}</.field>
          <.field :if={@proposal.kind == :bank_deposit and @invoice_id} label="Invoice">
            <.link navigate={~p"/invoices/#{@invoice_id}"} class="text-primary hover:underline">View invoice</.link>
          </.field>
          <.field :if={@proposal.batch_id} label="Batch" class="col-span-2">{@proposal.batch_id}</.field>
        </dl>
      </.section>

      <.section :if={@proposal.kind == :payment and @result["balance_due"]} title="Applied to invoice">
        <:action>
          <.link :if={@invoice_id} navigate={~p"/invoices/#{@invoice_id}"} class="font-medium text-primary hover:underline">{@result["invoice_number"] || "View invoice"}</.link>
          <.link :if={!@invoice_id and @payload["invoice_proposal_id"]} navigate={~p"/inbox/proposals/#{@payload["invoice_proposal_id"]}"} class="font-medium text-primary hover:underline">
            {@result["invoice_number"]}
          </.link>
        </:action>
        <dl class="space-y-3 tabular-nums">
          <div class="flex justify-between gap-4">
            <dt class="text-base-content/60">Balance before</dt>
            <dd>{money(@result["balance_due"], @payload)}</dd>
          </div>
          <div class="flex justify-between gap-4">
            <dt class="text-base-content/60">This payment</dt>
            <dd>−{money(@amount, @payload)}</dd>
          </div>
          <div class="flex justify-between gap-4 border-t border-neutral pt-3 text-base font-semibold">
            <dt>Balance after</dt>
            <dd>{money(Decimal.sub(@result["balance_due"], @amount), @payload)}</dd>
          </div>
        </dl>
      </.section>

      <.section :if={@proposal.kind == :invoice_import} title="Line items">
        <div class="overflow-x-auto">
          <table class="w-full">
            <thead>
              <tr class="border-b border-neutral text-xs uppercase tracking-wider text-base-content/60">
                <th class="pb-2 text-left">Description</th>
                <th class="pb-2 pl-3 text-right">Qty</th>
                <th class="pb-2 pl-3 text-right">Rate</th>
                <th class="pb-2 pl-3 text-right">Amount</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral/50">
              <tr :for={line <- @payload["lines"]} class="align-top">
                <td class="py-2">
                  <Cards.item_name line={line} result={@result} />
                  {line["description"]}
                  <span class="block text-xs text-base-content/60">
                    {Map.get(@result["account_names"] || @accounts, line["account_id"], line["account_id"])}
                  </span>
                </td>
                <td class="py-2 pl-3 text-right tabular-nums">{line["quantity"] || "—"}</td>
                <td class="py-2 pl-3 text-right tabular-nums">{line["unit_price"] || "—"}</td>
                <td class="py-2 pl-3 text-right font-medium tabular-nums">{money(line["amount"], @payload)}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <.link :if={@proposal.status == :complete} navigate={~p"/invoices/#{@result["document_id"]}"} class="mt-4 inline-block text-primary hover:underline">
          View imported invoice
        </.link>
      </.section>

      <Cards.evidence proposal={@proposal} />
    </div>
    """
  end

  attr(:title, :string, required: true)
  slot(:action)
  slot(:inner_block, required: true)

  defp section(assigns) do
    ~H"""
    <section class="rounded-lg border border-neutral bg-base-200/30 p-4">
      <div class="mb-4 flex items-center justify-between gap-4">
        <h3 class="font-medium text-base-content">{@title}</h3>
        {render_slot(@action)}
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr(:label, :string, required: true)
  attr(:class, :string, default: nil)
  slot(:inner_block, required: true)

  defp field(assigns) do
    ~H"""
    <div class={["min-w-0", @class]}>
      <dt class="text-base-content/60">{@label}</dt>
      <dd class="font-medium">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  defp label(:payment), do: "Payment"
  defp label(:invoice_import), do: "Issued invoice"
  defp label(:bank_deposit), do: "Bank deposit"
  defp label(:bank_category), do: "Bank category"

  defp review_note(%{kind: kind}, true) when kind in [:invoice_import, :payment],
    do: Backfill.FinancialProposals.error_message(:workspace_required)

  defp review_note(proposal, _), do: note(proposal)

  defp note(%{status: :draft, kind: :payment}),
    do:
      "This updates the invoice balance. Approve any journal draft separately in Ledger Explorer."

  defp note(%{status: :complete, kind: :payment}),
    do: "Payment recorded. Check Ledger Explorer for any journal awaiting approval."

  defp note(%{status: :complete, result: %{"posting" => "pending_approval"}}),
    do: "This invoice was imported for approval. Check its status before recording payments."

  defp note(%{status: :complete, kind: :invoice_import}), do: "Invoice imported."

  defp note(%{status: :draft, kind: :invoice_import}),
    do: "This records an already-issued invoice. No email will be sent."

  defp note(%{status: :draft, kind: :bank_deposit}), do: "Approve this change from its batch."

  defp note(%{status: :draft, kind: :bank_category}),
    do: "Approve this change from its batch. The withdrawal stays pending until it is posted."

  defp note(_), do: nil

  defp money(amount, payload), do: Formatting.format_currency(amount, payload["currency"])

  defp date(value) do
    case Date.from_iso8601(String.slice(value, 0, 10)) do
      {:ok, date} -> Formatting.format_date(date)
      _ -> value
    end
  end
end

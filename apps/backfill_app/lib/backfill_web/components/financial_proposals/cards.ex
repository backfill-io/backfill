# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.Cards do
  @moduledoc "Shared accounting proposal preview for chat and review."
  use BackfillWeb, :html

  attr(:proposal, :map, required: true)
  attr(:accounts, :map, default: %{})
  attr(:event, :string, default: "approve_proposal")

  attr(:disabled, :boolean, default: false)
  attr(:batch_only, :boolean, default: false)
  attr(:target, :any, default: nil)
  attr(:show_links, :boolean, default: true)

  def card(assigns) do
    ~H"""
    <section id={"proposal-#{@proposal.id}"} class="rounded-xl border border-base-300 bg-base-100 p-4 my-3 space-y-3">
      <div class="flex justify-between gap-2 text-sm font-medium">
        <span>{label(@proposal.kind)}</span>
        <span class="text-xs text-base-content/60">{status_label(@proposal)}</span>
      </div>
      <p :if={@proposal.payload["memo"]} class="text-sm">{@proposal.payload["memo"]}</p>
      <%= case @proposal.kind do %>
        <% :journal_entry -> %>
          <p class="text-xs text-base-content/60">{@proposal.payload["entry_date"]} · {@proposal.payload["currency"]}</p>
          <div class="overflow-x-auto">
            <table class="w-full text-xs">
              <thead><tr class="text-left"><th class="py-2">Account</th><th class="text-right">Debit</th><th class="text-right">Credit</th></tr></thead>
              <tbody>
                <tr :for={line <- @proposal.payload["lines"]} class="border-t border-base-200">
                  <td class="py-2 pr-2">{Map.get(@accounts, line["account_id"], line["account_id"])}</td>
                  <td class="text-right tabular-nums">{line["debit_amount"]}</td>
                  <td class="text-right tabular-nums">{line["credit_amount"]}</td>
                </tr>
              </tbody>
            </table>
          </div>
        <% :invoice -> %>
          <p class="text-sm">{@proposal.payload["customer_name"]} · {@proposal.payload["currency"]} {@proposal.payload["total_amount"]}</p>
          <.link navigate={"/invoices/#{@proposal.result["document_id"]}"} class="link text-sm">Open draft invoice</.link>
        <% kind when kind in [:invoice_import, :payment] -> %>
          <.review_details proposal={@proposal} accounts={@accounts} />
        <% :invoice_extraction -> %>
          <p class="text-sm">
            Invoice {@proposal.result["invoice_number"] || "—"} · line total {@proposal.result["line_subtotal"]}
            <span :if={@proposal.result["extracted_total"]} class="text-base-content/60">(document total {@proposal.result["extracted_total"]})</span>
          </p>
          <div :if={@proposal.payload["line_items"]} class="overflow-x-auto">
            <table class="w-full text-xs">
              <thead><tr class="text-left"><th class="py-2">Line</th><th class="text-right">Qty</th><th class="text-right">Rate</th><th class="text-right">Amount</th></tr></thead>
              <tbody>
                <tr :for={line <- @proposal.payload["line_items"]} class="border-t border-base-200 align-top">
                  <td class="py-2 pr-2">
                    <span class="font-medium">{line["item_name"] || "No product/service"}</span>
                    <span class="block text-base-content/60">{line["description"]}</span>
                    <span :if={line["account_id"]} class="block text-base-content/60">{Map.get(@accounts, line["account_id"], line["account_id"])}</span>
                  </td>
                  <td class="py-2 text-right tabular-nums">{line["quantity"]}</td>
                  <td class="py-2 text-right tabular-nums">{line["rate"]}</td>
                  <td class="py-2 text-right tabular-nums">{line["amount"]}</td>
                </tr>
              </tbody>
            </table>
          </div>
          <p class="text-xs text-base-content/60">
            Updated {Enum.map_join(@proposal.result["fields"] || [], ", ", &String.replace(&1, "_", " "))}. Create the invoice from the inbox after reviewing.
          </p>
        <% :bank_categorization -> %>
          <p class="text-sm font-medium">{@proposal.result["bank_account_name"]}</p>
          <p class="text-sm">{@proposal.result["categorized_count"]} categorized · {@proposal.result["skipped_count"]} skipped</p>
          <p class="text-xs text-base-content/60">Saved categories leave transactions pending for posting.</p>
          <details class="text-sm">
            <summary class="cursor-pointer">Transaction details</summary>
            <ul class="mt-2 space-y-2">
              <li :for={row <- @proposal.result["transactions"]}>
                <%= if row["status"] == "categorized" do %>
                  <.link navigate={~p"/banking/#{@proposal.result["bank_account_id"]}/transactions/#{row["transaction_id"]}"} class="link">
                    {row["description"]}
                  </.link>
                  · {row["account_name"]}
                <% else %>
                  {row["description"] || row["transaction_id"]} · {row["reason"]}
                <% end %>
              </li>
            </ul>
          </details>
          <.link navigate={~p"/banking/#{@proposal.result["bank_account_id"]}"} class="link text-sm">Open bank register</.link>
        <% :category -> %>
          <p class="text-sm font-medium">{Map.get(@accounts, @proposal.payload["account_id"], @proposal.payload["account_id"])}</p>
          <p class="text-sm">{@proposal.payload["reason"]}</p>
          <button :if={@proposal.status == :draft} type="button" phx-click="use_category" phx-value-id={@proposal.id} class="btn btn-sm btn-outline">Use category</button>
      <% end %>
      <.evidence :if={!@show_links} proposal={@proposal} />
      <div class="flex flex-wrap gap-2">
        <p :if={@batch_only} role="status">{Backfill.FinancialProposals.error_message(:workspace_required)}</p>
        <button :if={not @batch_only and @proposal.status == :draft and @proposal.kind in [:journal_entry, :invoice_import, :payment]} type="button"
          phx-click={@event} phx-target={@target} phx-value-id={@proposal.id} phx-value-digest={@proposal.digest}
          disabled={@disabled} phx-disable-with="Saving…" class="btn btn-sm btn-primary">
          {approve_label(@proposal.kind)}
        </button>
        <.link :if={@show_links and @proposal.kind == :journal_entry and @proposal.status == :draft}
          navigate={if @proposal.result["task_id"], do: ~p"/inbox/#{@proposal.result["task_id"]}", else: ~p"/inbox/proposals/#{@proposal.id}"} class="btn btn-sm btn-ghost">Edit</.link>
        <.link :if={@show_links && @proposal.result["task_id"]} navigate={~p"/inbox/#{@proposal.result["task_id"]}"}
          class="btn btn-sm btn-ghost">Review in Inbox</.link>
      </div>
    </section>
    """
  end

  attr(:proposal, :map, required: true)
  attr(:accounts, :map, default: %{})

  def review_details(assigns) do
    assigns = assign(assigns, :payload, assigns.proposal.payload)

    ~H"""
    <div class="space-y-2 break-words text-sm">
      <div class="flex flex-wrap justify-between gap-2 font-medium">
        <span>{@proposal.result["customer_name"]} · Invoice {@proposal.result["invoice_number"]}</span>
        <span class="tabular-nums">{@payload["currency"]} {@payload["total_amount"] || @payload["amount"]}</span>
      </div>
      <p :if={@proposal.batch_id} class="text-xs text-base-content/60">Batch {@proposal.batch_id}</p>
      <%= if @proposal.kind == :invoice_import do %>
        <p>Issued {@payload["document_date"]} · Due {@payload["due_date"]}</p>
        <div class="overflow-x-auto">
          <table class="w-full text-xs">
            <thead>
              <tr class="text-left">
                <th class="py-2">Description / Account</th>
                <th class="text-right">Qty</th>
                <th class="text-right">Unit price</th>
                <th class="text-right">Amount</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={line <- @payload["lines"]} class="border-t border-base-200 align-top">
                <td class="py-2 pr-2">
                  <.item_name line={line} result={@proposal.result} />
                  {line["description"]}
                  <span class="block text-base-content/60">
                    {Map.get(@proposal.result["account_names"] || @accounts, line["account_id"], line["account_id"])}
                  </span>
                </td>
                <td class="py-2 pl-3 text-right tabular-nums">{line["quantity"] || "—"}</td>
                <td class="py-2 pl-3 text-right tabular-nums">{line["unit_price"] || "—"}</td>
                <td class="py-2 pl-3 text-right tabular-nums">{line["amount"]}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p :if={@proposal.status == :draft} class="text-xs text-base-content/70">
          This records an already-issued invoice. No email will be sent.
        </p>
        <p :if={@proposal.result["posting"] == "pending_approval"} class="text-xs text-base-content/70">
          This invoice was imported for approval. Check its status before recording payments.
        </p>
        <.link :if={@proposal.status == :complete} navigate={~p"/invoices/#{@proposal.result["document_id"]}"} class="link">
          View imported invoice
        </.link>
      <% else %>
        <p>
          Received {@payload["payment_date"]} into {@proposal.result["deposit_account_name"] || Map.get(@accounts, @payload["deposit_account_id"], @payload["deposit_account_id"])}
        </p>
        <p :if={@payload["reference"]} class="text-xs">Reference {@payload["reference"]}</p>
        <p class="text-xs">Balance before payment · {@payload["currency"]} {@proposal.result["balance_due"]}</p>
        <p :if={@proposal.status == :complete} class="text-xs">Payment recorded. Ledger processing may still be in progress.</p>
        <.link :if={@payload["invoice_id"] || @proposal.result["invoice_id"]}
          navigate={~p"/invoices/#{@payload["invoice_id"] || @proposal.result["invoice_id"]}"} class="link">View invoice</.link>
        <.link :if={@payload["invoice_proposal_id"] && !@proposal.result["invoice_id"]}
          href={~p"/inbox/proposals/#{@payload["invoice_proposal_id"]}"} target="_blank" rel="noopener" class="link">
          View linked invoice import
        </.link>
      <% end %>
    </div>
    """
  end

  attr(:proposal, :map, required: true)

  def evidence(assigns) do
    ~H"""
    <section :if={(@proposal.evidence["attachments"] || []) != []}
      class="rounded-lg border border-neutral bg-base-200/30 p-3 space-y-2">
      <h3 class="text-xs font-medium text-base-content">Source files</h3>
      <.link :for={attachment <- @proposal.evidence["attachments"]}
        href={~p"/assistant/evidence/#{@proposal.id}/#{attachment["id"]}"}
        class="flex items-center gap-2 text-sm text-primary hover:underline">
        <.icon name="hero-paper-clip" class="size-4 shrink-0" />
        <span class="break-all">{attachment["filename"]}</span>
      </.link>
    </section>
    """
  end

  attr(:line, :map, required: true)
  attr(:result, :map, required: true)

  @doc "The product or service on an invoice line, above its description."
  def item_name(assigns) do
    ~H"""
    <.link :if={id = @line["item_id"]} navigate={~p"/items/#{id}"} class="block font-medium text-primary hover:underline">
      {(@result["item_names"] || %{})[id] || "Product/Service"}
    </.link>
    """
  end

  attr(:proposal, :map, required: true)

  @doc "Tells the reviewer that an invoice or payment came without its original."
  def missing_file(assigns) do
    ~H"""
    <p :if={missing_file?(@proposal)} data-no-source-file
      class="flex items-start gap-2 rounded-lg border border-warning/40 bg-warning/10 px-4 py-3 text-sm text-base-content">
      <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-warning" />
      <span><span class="font-medium">No file attached.</span> {missing_file_hint(@proposal)}</span>
    </p>
    """
  end

  defp missing_file?(%{origin: origin, kind: kind, evidence: %{"attachments" => []}}),
    do: origin in [:api, :operator] and kind in [:invoice_import, :payment]

  defp missing_file?(_), do: false

  defp missing_file_hint(%{status: :draft, kind: :payment}),
    do: "Check your bank account for this deposit before you approve."

  defp missing_file_hint(%{status: :draft}),
    do: "Check these details against your own records before you approve."

  defp missing_file_hint(_), do: nil

  defp approve_label(:journal_entry), do: "Approve & post"
  defp approve_label(:invoice_import), do: "Import invoice"
  defp approve_label(:payment), do: "Record payment"

  defp status_label(%{status: :dismissed}), do: "dismissed"
  defp status_label(%{result: %{"state" => state}}) when is_binary(state), do: state
  defp status_label(%{status: :draft}), do: "needs approval"
  defp status_label(%{status: status}), do: to_string(status)

  defp label(:journal_entry), do: "Journal entry"
  defp label(:invoice), do: "Invoice draft"
  defp label(:invoice_import), do: "Issued invoice import"
  defp label(:payment), do: "Payment review"
  defp label(:category), do: "Suggested category"
  defp label(:bank_categorization), do: "Bank transaction categories"
  defp label(:invoice_extraction), do: "Invoice review updated"
end

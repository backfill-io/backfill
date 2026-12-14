# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.CreditDetail do
  @moduledoc "Record details, approvals, applications and balances for customer and vendor credits."
  use BackfillWeb, :html

  alias Backfill.ApprovalSettings
  alias Backfill.Finance.CreditList
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting

  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.Formatting,
    only: [format_datetime: 1, format_source: 1, truncate_id: 1]

  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [format_date: 1]

  attr(:kind, :atom, values: [:credit_memo, :vendor_credit], required: true)
  attr(:credit, :map, required: true)
  attr(:party, :any, required: true)
  attr(:line_items, :list, required: true)
  attr(:credit_applications, :list, required: true)
  attr(:calculation, :any, required: true)
  attr(:tenant, :any, required: true)
  attr(:actor, :any, required: true)
  attr(:active_tab, :any, required: true)
  attr(:detail_expanded, :boolean, required: true)
  attr(:journal_entries, :list, required: true)
  attr(:related_documents, :any, required: true)
  attr(:activity_timeline, :any, required: true)

  def panel(assigns) do
    assigns =
      assigns
      |> assign(details(assigns.kind, assigns.credit, assigns.party))
      |> assign(:display_id, assigns.credit.document_number || truncate_id(assigns.credit.id))
      |> assign(:status, CreditList.status(assigns.credit))

    ~H"""
    <DetailPane.detail_pane
      title={@display_id}
      breadcrumbs={@breadcrumbs}
      expanded={@detail_expanded}
      on_toggle_expand="toggle_detail_expand"
    >
      <div id={"#{@prefix}-show"} class="h-full">
        <RecordPage.record_page
          tenant={@tenant}
          record={@credit}
          resource_type={@kind}
          display_id={@display_id}
          status={@status}
          source={@credit.source_system}
          active_tab={@active_tab}
          actor={@actor}
          journal_entries={@journal_entries}
          related_documents={@related_documents}
          activity_timeline={@activity_timeline}
        >
          <:header_subtitle>
            <%= if @credit.source_id do %>
              Source: {@credit.source_id}
            <% end %>
          </:header_subtitle>

          <:core_actions>
            <%= if @credit.approval_status == :draft do %>
              <button
                type="button"
                phx-click={"submit_#{@kind}"}
                phx-value-id={@credit.id}
                class="btn btn-primary btn-sm"
              >
                <span class="hero-paper-airplane size-4" />
                {if ApprovalSettings.submit_action(@tenant, "finance.#{@kind}") == :submit, do: "Submit #{@short_name}", else: "Post #{@short_name}"}
              </button>
            <% end %>
            <%= if @credit.approval_status == :pending_approval do %>
              <button
                type="button"
                phx-click={"reject_#{@kind}"}
                phx-value-id={@credit.id}
                class="btn btn-outline btn-error btn-sm"
              >
                Reject
              </button>
              <button
                type="button"
                phx-click={"approve_#{@kind}"}
                phx-value-id={@credit.id}
                class="btn btn-success btn-sm"
              >
                Approve
              </button>
            <% end %>
            <.link
              :if={
                @credit.approval_status == :approved &&
                  @credit.amount_remaining &&
                  Decimal.compare(@credit.amount_remaining, 0) == :gt
              }
              navigate={@apply_path}
              class="btn btn-primary btn-sm gap-1"
            >
              <.icon name="hero-arrow-path" class="size-4" /> Apply to {@target_label}s
            </.link>
            <.link
              patch={@edit_path}
              class="btn btn-ghost btn-sm"
            >
              <.icon name="hero-pencil-square" class="size-4" /> Edit
            </.link>
            <div class="dropdown dropdown-end">
              <button type="button" tabindex="0" class="btn btn-ghost btn-sm btn-square">
                <.icon name="hero-ellipsis-horizontal" class="size-5" />
              </button>
              <ul
                tabindex="0"
                class="dropdown-content menu p-2 shadow-lg bg-base-100 rounded-box w-48 z-30 border border-neutral"
              >
                <li :if={@credit.approval_status != :void}>
                  <button
                    type="button"
                    phx-click={"void_#{@kind}"}
                    phx-value-id={@credit.id}
                    data-confirm={"Void this #{String.downcase(@title)}? This cannot be undone."}
                    class="text-warning"
                  >
                    <span class="hero-no-symbol size-4" /> Void
                  </button>
                </li>
                <li>
                  <button
                    type="button"
                    phx-click={"delete_#{@kind}"}
                    phx-value-id={@credit.id}
                    data-confirm={@delete_confirmation}
                    class="text-error"
                  >
                    <span class="hero-trash size-4" /> Delete
                  </button>
                </li>
              </ul>
            </div>
          </:core_actions>

          <:overview_content>
            <.overview {assigns} />
          </:overview_content>

          <:right_rail_core>
            <TransactionTotalsPanel.transaction_totals_panel
              id={"#{@prefix}-detail-totals-panel"}
              title="Totals"
              variant={:details}
              calculation={@calculation}
              currency={@credit.currency}
              fallback_totals={DocumentTotalsSource.rollup_totals(@credit)}
            />
            <.summary credit={@credit} status={@status} />
          </:right_rail_core>
        </RecordPage.record_page>
      </div>
    </DetailPane.detail_pane>
    """
  end

  defp details(:credit_memo, memo, customer) do
    [
      title: "Credit Memo",
      short_name: "Memo",
      prefix: "credit-memo",
      breadcrumbs: [{"Credit Memos", ~p"/credit-memos"}],
      apply_path: ~p"/credit-memos/#{memo.id}/apply",
      edit_path: ~p"/credit-memos/#{memo.id}/edit",
      party_label: "Customer",
      party_path: customer && ~p"/customers/#{customer.id}",
      date_label: "Issued",
      date: CreditList.date(memo),
      description: nil,
      target_label: "Invoice",
      target_path: fn id -> ~p"/invoices/#{id}" end,
      application_key: :invoice_id,
      delete_confirmation:
        "Remove this credit memo? It will be retained as a voided audit tombstone."
    ]
  end

  defp details(:vendor_credit, credit, vendor) do
    [
      title: "Vendor Credit",
      short_name: "Credit",
      prefix: "vendor-credit",
      breadcrumbs: [{"Vendor Credits", ~p"/vendor-credits"}],
      apply_path: ~p"/vendor-credits/#{credit.id}/apply",
      edit_path: ~p"/vendor-credits/#{credit.id}/edit",
      party_label: "Vendor",
      party_path: vendor && ~p"/vendors/#{vendor.id}",
      date_label: "Credit Date",
      date: credit.credit_date || credit.document_date,
      description: credit.description,
      target_label: "Bill",
      target_path: fn id -> ~p"/vendor-bills/#{id}" end,
      application_key: :bill_id,
      delete_confirmation: "Delete this vendor credit permanently? This cannot be undone."
    ]
  end

  defp overview(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">{@title} Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">{@party_label}</dt>
            <dd class="font-medium">
              <%= if @party do %>
                <.link
                  navigate={@party_path}
                  class="text-sm text-primary hover:underline"
                >
                  {@party.name}
                </.link>
              <% else %>
                -
              <% end %>
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">{@date_label}</dt>
            <dd class="font-medium">
              {format_date(@date) || "-"}
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Document Number</dt>
            <dd class="font-medium">{@credit.document_number || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd class="font-medium">{@credit.currency}</dd>
          </div>
          <%= if @description do %>
            <div class="col-span-2">
              <dt class="text-base-content/60">Description</dt>
              <dd>{@description}</dd>
            </div>
          <% end %>
        </dl>

        <.document_addresses document={@credit} />
      </div>

      <DocumentTable.line_items lines={@line_items} currency={@credit.currency} />

      <%= if @credit_applications != [] do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Applications</h3>
          <table class="w-full text-sm">
            <thead>
              <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
                <th class="text-left pb-2">{@target_label}</th>
                <th class="text-right pb-2">Amount Applied</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral/50">
              <%= for app <- @credit_applications do %>
                <tr>
                  <td class="py-2">
                    <.link
                      navigate={@target_path.(Map.fetch!(app, @application_key))}
                      class="link link-primary text-sm"
                    >
                      {truncate_id(Map.fetch!(app, @application_key))}
                    </.link>
                  </td>
                  <td class="py-2 text-right tabular-nums">
                    {Formatting.format_currency(app.amount, @credit.currency)}
                  </td>
                </tr>
              <% end %>
            </tbody>
            <tfoot>
              <tr class="border-t border-neutral font-medium">
                <td class="pt-2">Total Applied</td>
                <td class="pt-2 text-right tabular-nums">
                  {Formatting.format_currency(@credit.amount_applied, @credit.currency)}
                </td>
              </tr>
            </tfoot>
          </table>
        </div>
      <% end %>
    </div>
    """
  end

  defp summary(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.status_badge status={@status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{format_source(@credit.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Currency</span>
          <span>{@credit.currency}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Applied</span>
          <span>{Formatting.format_currency(@credit.amount_applied, @credit.currency)}</span>
        </div>
        <div class="flex justify-between font-medium">
          <span class="text-base-content/60">Remaining</span>
          <span class="text-primary">
            {Formatting.format_currency(@credit.amount_remaining, @credit.currency)}
          </span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@credit.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{format_datetime(@credit.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end
end

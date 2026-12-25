# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.Views do
  @moduledoc """
  HEEx view components for InboxLive.

  Contains form components, badge components, document preview,
  and display helper functions for the inbox detail pane.
  """
  use BackfillWeb, :html

  alias Backfill.Domains.Document
  alias Backfill.Errors.UserMessage
  alias Backfill.Quarantine
  alias Backfill.Quarantine.ErrorFormatter
  alias Backfill.Quarantine.Guidance
  alias Backfill.TaxIdPrivacy
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.InboxLive.DocumentReview

  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  # ============================================================================
  # Badge components
  # ============================================================================

  attr(:type, :atom, required: true)

  def task_type_badge(assigns) do
    {icon, color} =
      Map.get(
        %{
          uncategorized_transaction: {"hero-question-mark-circle", "text-amber-600 bg-amber-100"},
          needs_account: {"hero-banknotes", "text-blue-600 bg-blue-100"},
          bank_amount_change: {"hero-exclamation-triangle", "text-amber-700 bg-amber-100"},
          import_error: {"hero-exclamation-triangle", "text-red-600 bg-red-100"},
          csv_review: {"hero-document-text", "text-amber-600 bg-amber-100"},
          ai_question: {"hero-chat-bubble-left-ellipsis", "text-purple-600 bg-purple-100"},
          ai_automation: {"hero-cog-6-tooth", "text-green-600 bg-green-100"},
          policy_failure: {"hero-document-minus", "text-orange-600 bg-orange-100"},
          document_review: {"hero-document-magnifying-glass", "text-teal-600 bg-teal-100"},
          journal_entry_review: {"hero-book-open", "text-violet-600 bg-violet-100"},
          invoice_import_review: {"hero-document-arrow-down", "text-teal-600 bg-teal-100"},
          payment_review: {"hero-banknotes", "text-blue-600 bg-blue-100"}
        },
        assigns.type,
        {"hero-inbox", "text-gray-600 bg-gray-100"}
      )

    assigns = assign(assigns, :icon, icon)
    assigns = assign(assigns, :color, color)

    ~H"""
    <span class={["p-1 rounded", @color]}>
      <.icon name={@icon} class="size-3" />
      <span :if={@type == :bank_amount_change} class="sr-only">Bank feed alert</span>
    </span>
    """
  end

  attr(:status, :atom, required: true)

  def status_badge(assigns) do
    ~H"""
    <span class={[
      "px-2 py-0.5 text-xs font-medium rounded",
      @status == :open && "bg-warning/20 text-warning",
      @status == :in_progress && "bg-info/20 text-info",
      @status == :resolved && "bg-success/20 text-success",
      @status == :dismissed && "bg-base-300 text-base-content/60",
      @status == :snoozed && "bg-purple-100 text-purple-600"
    ]}>
      {status_label(@status)}
    </span>
    """
  end

  # ============================================================================
  # Detail pane sections
  # ============================================================================

  def detail_actions(assigns) do
    ~H"""
    <%= if @detail_source == :inbox_task do %>
      <.status_badge status={@detail.status} />
      <%= if @detail.status in [:open, :in_progress] && @detail.task_type not in [:document_review, :journal_entry_review, :invoice_import_review, :payment_review, :import_error, :policy_failure] do %>
        <button
          phx-click="resolve"
          phx-value-id={@detail.id}
          class="btn btn-success btn-sm"
        >
          <.icon name="hero-check" class="size-4" /> Resolve
        </button>
        <button
          phx-click="dismiss"
          phx-value-id={@detail.id}
          class="btn btn-ghost btn-sm"
        >
          Dismiss
        </button>
      <% end %>
    <% else %>
      <.status_badge status={:open} />
    <% end %>
    """
  end

  def proposal?(task),
    do: task.task_type in [:journal_entry_review, :invoice_import_review, :payment_review]

  @doc "Payment and invoice proposals carry their own approve button."
  def footer?(%{status: :resolved}), do: false
  def footer?(%{status: :dismissed}), do: true
  def footer?(task), do: task.task_type not in [:invoice_import_review, :payment_review]

  def detail_footer(assigns) do
    assigns = assign_new(assigns, :detail_quarantine, fn -> nil end)

    ~H"""
    <%= if @detail_source == :inbox_task do %>
      <%= if @detail.status in [:open, :in_progress] do %>
        <%= case @detail.task_type do %>
          <% :journal_entry_review -> %>
            <BackfillWeb.Components.ListPage.DetailPaneFooter.detail_pane_footer
              form_id="journal-draft-editor" cancel_event="close_detail" save_label="Save Draft" save_close_label="Post Entry" />
          <% :document_review -> %>
            <DocumentReview.footer_actions
              task={@detail}
              selected_transaction_ids={@selected_transaction_ids}
            />
          <% :import_error -> %>
            <.import_error_footer_actions
              task={@detail}
              detail_quarantine={@detail_quarantine}
            />
          <% :policy_failure -> %>
            <.policy_failure_footer_actions task={@detail} />
          <% _ -> %>
        <% end %>
      <% end %>
      <%= if @detail.status == :dismissed do %>
        <div class="flex items-center justify-end gap-2">
          <button
            phx-click="reopen"
            phx-value-id={@detail.id}
            class="btn btn-primary btn-sm"
          >
            <.icon name="hero-arrow-uturn-left" class="size-4" /> Re-open
          </button>
        </div>
      <% end %>
    <% end %>
    """
  end

  def detail_content(assigns) do
    assigns =
      assigns
      |> assign_new(:detail_quarantine, fn -> nil end)
      |> assign_new(:resubmit_editor_open, fn -> false end)
      |> assign_new(:resubmit_parse_error, fn -> nil end)
      |> assign_new(:resubmit_errors, fn -> [] end)
      |> assign_new(:resubmit_form, fn -> to_form(%{"payload" => ""}, as: :resubmit) end)

    ~H"""
    <%= if @detail_source == :bank_transaction do %>
      <.bank_transaction_form
        transaction={@detail}
        categorize_form={@categorize_form}
        expense_accounts={@expense_accounts}
        revenue_accounts={@revenue_accounts}
        transfer_accounts={@transfer_accounts}
        customers={@customers}
        vendors={@vendors}
        active_tab={@active_inbox_txn_tab}
      />
    <% else %>
      <%= if @detail.task_type == :document_review && @document_preview_url do %>
        <div class="flex h-full min-h-0">
          <div class="w-1/2 border-r border-neutral bg-base-200/30">
            <.document_preview
              url={@document_preview_url}
              content_type={@document_preview_content_type}
              filename={@detail.metadata["filename"]}
            />
          </div>
          <div class="w-1/2 overflow-y-auto p-6">
            <.task_form
              task={@detail}
              actor={assigns[:actor]}
              tenant={@tenant}
              categorize_form={@categorize_form}
              expense_accounts={@expense_accounts}
              revenue_accounts={@revenue_accounts}
              transfer_accounts={@transfer_accounts}
              document_form={@document_form}
              selected_transaction_ids={@selected_transaction_ids}
              bank_accounts={@doc_review_bank_accounts}
              selected_bank_account_id={@selected_bank_account_id}
              line_items={@line_items}
              line_visible_columns={@line_visible_columns}
              line_column_picker_open={@line_column_picker_open}
              customers={@customers}
              items={@items}
              selected_customer={@selected_customer}
              detail_quarantine={@detail_quarantine}
              resubmit_editor_open={@resubmit_editor_open}
              resubmit_parse_error={@resubmit_parse_error}
              resubmit_errors={@resubmit_errors}
              resubmit_form={@resubmit_form}
            />
          </div>
        </div>
      <% else %>
        <div class={if @detail.task_type in [:journal_entry_review, :invoice_import_review, :payment_review], do: "", else: "p-6"}>
          <.task_form
            task={@detail}
            actor={assigns[:actor]}
            tenant={@tenant}
            categorize_form={@categorize_form}
            expense_accounts={@expense_accounts}
            revenue_accounts={@revenue_accounts}
            transfer_accounts={@transfer_accounts}
            document_form={@document_form}
            selected_transaction_ids={@selected_transaction_ids}
            bank_accounts={@doc_review_bank_accounts}
            selected_bank_account_id={@selected_bank_account_id}
            line_items={@line_items}
            line_visible_columns={@line_visible_columns}
            line_column_picker_open={@line_column_picker_open}
            customers={@customers}
            items={@items}
            selected_customer={@selected_customer}
            detail_quarantine={@detail_quarantine}
            resubmit_editor_open={@resubmit_editor_open}
            resubmit_parse_error={@resubmit_parse_error}
            resubmit_errors={@resubmit_errors}
            resubmit_form={@resubmit_form}
          />
        </div>
      <% end %>
    <% end %>
    """
  end

  # ============================================================================
  # Tab component
  # ============================================================================

  attr(:type, :string, required: true)
  attr(:label, :string, required: true)
  attr(:count, :integer, required: true)
  attr(:active, :boolean, default: false)

  def type_tab(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="set_type_filter"
      phx-value-type={@type}
      class={[
        "px-3 py-1.5 text-sm font-medium rounded-md transition-colors flex items-center gap-2",
        @active && "bg-base-100 shadow-sm text-base-content",
        !@active && "text-base-content/60 hover:text-base-content"
      ]}
    >
      {@label}
      <span class={[
        "px-1.5 py-0.5 text-xs rounded-full",
        @active && "bg-primary/20 text-primary",
        !@active && "bg-base-300 text-base-content/60"
      ]}>
        {@count}
      </span>
    </button>
    """
  end

  # ============================================================================
  # Form components
  # ============================================================================

  defp current_party(form) do
    cond do
      form["customer_id"] -> "customer:#{form["customer_id"]}"
      form["vendor_id"] -> "vendor:#{form["vendor_id"]}"
      true -> nil
    end
  end

  attr(:transaction, :map, required: true)
  attr(:categorize_form, :map, default: %{})
  attr(:expense_accounts, :list, default: [])
  attr(:revenue_accounts, :list, default: [])
  attr(:transfer_accounts, :list, default: [])
  attr(:customers, :list, default: [])
  attr(:vendors, :list, default: [])
  attr(:active_tab, :string, default: "overview")

  defp bank_transaction_form(assigns) do
    txn_type = assigns.categorize_form["transaction_type"] || "expense"

    {accounts, current_value, account_label} =
      case txn_type do
        type when type in ["expense", "bank_fee", "refund"] ->
          accts = AccountOptions.hierarchical_account_options(assigns.expense_accounts)
          {accts, assigns.categorize_form["expense_account_id"], "Expense Account"}

        "deposit" ->
          accts = AccountOptions.hierarchical_account_options(assigns.revenue_accounts)
          {accts, assigns.categorize_form["revenue_account_id"], "Income Account"}

        type when type in ["transfer_in", "transfer_out", "credit_card_payment"] ->
          accts =
            Enum.map(assigns.transfer_accounts, fn acct ->
              %{id: acct.id, name: acct.name || acct.code}
            end)

          label = if type == "transfer_out", do: "Transfer To", else: "Transfer From"
          {accts, assigns.categorize_form["transfer_account_id"], label}

        _ ->
          accts = AccountOptions.hierarchical_account_options(assigns.expense_accounts)
          {accts, assigns.categorize_form["expense_account_id"], "Expense Account"}
      end

    # Build party options
    party_options =
      Enum.map(assigns.customers, &%{id: "customer:#{&1.id}", name: &1.name}) ++
        Enum.map(assigns.vendors, &%{id: "vendor:#{&1.id}", name: &1.name})

    suggestion = generate_bank_transaction_suggestion(assigns.transaction)

    assigns =
      assigns
      |> assign(:accounts, accounts)
      |> assign(:current_account, current_value)
      |> assign(:account_label, account_label)
      |> assign(:party_options, party_options)
      |> assign(:current_party, current_party(assigns.categorize_form))
      |> assign(:suggestion, suggestion)

    ~H"""
    <div class="h-full flex flex-col">
      <%!-- Record-style Header --%>
      <div class="px-6 py-4 border-b border-neutral bg-base-100">
        <div class="flex items-start justify-between gap-4">
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-3">
              <h1 class="text-xl font-semibold text-base-content truncate">
                {@transaction.merchant_name || @transaction.description || "Transaction"}
              </h1>
              <span class="px-2 py-0.5 rounded-full text-xs font-medium bg-warning/20 text-warning">
                Pending
              </span>
            </div>
            <div class="mt-2 flex items-center gap-4 text-sm">
              <div class="flex items-center gap-1.5">
                <span class="text-base-content/50">Amount:</span>
                <span class="font-medium text-base-content">
                  {format_currency(@transaction.amount, @transaction.currency)}
                </span>
              </div>
              <span class="text-base-content/50">
                {format_date(@transaction.posted_at)}
              </span>
            </div>
          </div>
          <div class="flex items-center gap-2 shrink-0">
            <button type="button" phx-click="skip" class="btn btn-ghost btn-sm">
              Skip
            </button>
            <button
              type="button"
              phx-click="exclude"
              phx-value-id={@transaction.id}
              class="btn btn-ghost btn-sm text-error phx-click-loading:opacity-60 phx-click-loading:pointer-events-none"
            >
              <span class="phx-click-loading:hidden">Exclude</span>
              <span class="hidden phx-click-loading:inline">Excluding...</span>
            </button>
            <button
              type="button"
              phx-click="post_transaction"
              phx-value-id={@transaction.id}
              class="btn btn-primary btn-sm phx-click-loading:opacity-60 phx-click-loading:pointer-events-none"
            >
              <span class="phx-click-loading:hidden">Save & Post</span>
              <span class="hidden phx-click-loading:inline">Posting...</span>
            </button>
          </div>
        </div>
      </div>

      <%!-- Tab Navigation --%>
      <div class="px-6 border-b border-neutral bg-base-100">
        <div class="flex gap-1 -mb-px">
          <button
            type="button"
            phx-click="change_inbox_txn_tab"
            phx-value-tab="overview"
            class={[
              "px-4 py-2 text-sm font-medium border-b-2 -mb-px transition whitespace-nowrap",
              @active_tab == "overview" && "border-primary text-primary",
              @active_tab != "overview" &&
                "border-transparent text-base-content/60 hover:text-base-content/80"
            ]}
          >
            Categorize
          </button>
          <button
            type="button"
            phx-click="change_inbox_txn_tab"
            phx-value-tab="details"
            class={[
              "px-4 py-2 text-sm font-medium border-b-2 -mb-px transition whitespace-nowrap",
              @active_tab == "details" && "border-primary text-primary",
              @active_tab != "details" &&
                "border-transparent text-base-content/60 hover:text-base-content/80"
            ]}
          >
            Details
          </button>
        </div>
      </div>

      <%!-- Tab Content --%>
      <div class="flex-1 overflow-y-auto">
        <%= if @active_tab == "overview" do %>
          <%!-- AI Suggestion Panel --%>
          <%= if @suggestion do %>
            <div class="mx-6 mt-4 bg-primary/5 border border-primary/20 rounded-lg p-4">
              <div class="flex items-start gap-3">
                <div class="flex-shrink-0 size-8 rounded-full bg-primary/20 flex items-center justify-center">
                  <.icon name="hero-sparkles" class="size-4 text-primary" />
                </div>
                <div class="flex-1">
                  <h4 class="text-sm font-medium text-base-content mb-1">AI Suggestion</h4>
                  <p class="text-sm text-base-content/70 mb-3">{@suggestion.message}</p>
                  <div class="flex flex-wrap gap-2">
                    <button
                      type="button"
                      phx-click="apply_suggestion"
                      phx-value-type={@suggestion.type}
                      phx-value-account_id={@suggestion.account_id}
                      class="px-3 py-1.5 text-sm font-medium bg-primary text-primary-content rounded-full hover:bg-primary/90"
                    >
                      Apply: {@suggestion.label}
                    </button>
                    <button
                      type="button"
                      phx-click="dismiss_suggestion"
                      class="px-3 py-1.5 text-sm text-base-content/60 hover:text-base-content"
                    >
                      Ignore
                    </button>
                  </div>
                </div>
              </div>
            </div>
          <% end %>

          <form phx-change="categorize_form_change" class="px-6 py-4 space-y-4">
            <section
              id="inbox-categorize-classification"
              class="bg-base-200/30 rounded-lg border border-neutral p-4 space-y-4"
            >
              <h3 class="text-sm font-medium text-base-content">Categorization</h3>

              <%!-- Transaction Type --%>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Transaction Type
                </label>
                <select name="transaction_type" class="select select-bordered w-full">
                  <option
                    value="expense"
                    selected={@categorize_form["transaction_type"] == "expense"}
                  >
                    Expense
                  </option>
                  <option
                    value="deposit"
                    selected={@categorize_form["transaction_type"] == "deposit"}
                  >
                    Deposit / Income
                  </option>
                  <option
                    value="transfer_out"
                    selected={@categorize_form["transaction_type"] == "transfer_out"}
                  >
                    Transfer Out
                  </option>
                  <option
                    value="transfer_in"
                    selected={@categorize_form["transaction_type"] == "transfer_in"}
                  >
                    Transfer In
                  </option>
                  <option
                    value="credit_card_payment"
                    selected={@categorize_form["transaction_type"] == "credit_card_payment"}
                  >
                    Credit Card Payment
                  </option>
                  <option
                    value="bank_fee"
                    selected={@categorize_form["transaction_type"] == "bank_fee"}
                  >
                    Bank Fee
                  </option>
                  <option value="refund" selected={@categorize_form["transaction_type"] == "refund"}>
                    Refund
                  </option>
                </select>
              </div>

              <%!-- Account --%>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  {@account_label}
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="inbox-account-select"
                  name="account_id"
                  value={@current_account}
                  options={@accounts}
                  placeholder="Select account..."
                  on_select="select_account"
                />
              </div>
            </section>

            <section
              id="inbox-categorize-details"
              class="bg-base-200/30 rounded-lg border border-neutral p-4 space-y-4"
            >
              <h3 class="text-sm font-medium text-base-content">Details</h3>

              <%!-- Customer/Vendor --%>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Customer / Vendor
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="inbox-party-select"
                  name="party"
                  value={@current_party}
                  options={@party_options}
                  placeholder="Select customer or vendor..."
                  on_select="select_party"
                />
              </div>

              <%!-- Memo --%>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Memo
                </label>
                <textarea
                  name="category"
                  rows="3"
                  class="textarea textarea-bordered w-full"
                  placeholder="Add a memo..."
                >{@categorize_form["category"]}</textarea>
              </div>
            </section>

            <section
              id="inbox-categorize-automation"
              class="bg-base-200/30 rounded-lg border border-neutral p-4"
            >
              <h3 class="text-sm font-medium text-base-content mb-3">Automation</h3>

              <%!-- Save as Rule --%>
              <div class="form-control">
                <label class="label cursor-pointer justify-start gap-2 p-0">
                  <input
                    type="checkbox"
                    name="save_as_rule"
                    value="true"
                    checked={@categorize_form["save_as_rule"]}
                    class="checkbox checkbox-sm"
                  />
                  <span class="label-text">
                    Save as rule using description "<span class="font-medium">{@transaction.description || @transaction.merchant_name || "this transaction"}</span>"
                  </span>
                </label>
              </div>
            </section>
          </form>
        <% else %>
          <%!-- Details Tab --%>
          <div class="px-6 py-4 space-y-4">
            <section
              id="inbox-transaction-details"
              class="bg-base-200/30 rounded-lg border border-neutral p-4"
            >
              <h3 class="text-sm font-medium text-base-content mb-4">Transaction Details</h3>
              <div class="grid gap-4 sm:grid-cols-2">
                <div>
                  <div class="text-sm text-base-content/60">
                    Posted Date
                  </div>
                  <div class="text-sm font-medium text-base-content mt-1">
                    {format_date(@transaction.posted_at)}
                  </div>
                </div>
                <div>
                  <div class="text-sm text-base-content/60">
                    Currency
                  </div>
                  <div class="text-sm font-medium text-base-content mt-1">
                    {@transaction.currency || "Unknown currency"}
                  </div>
                </div>
                <div class="sm:col-span-2">
                  <div class="text-sm text-base-content/60">
                    Transaction ID
                  </div>
                  <div
                    class="text-sm font-medium text-base-content mt-1 break-all"
                    title={@transaction.id}
                  >
                    {@transaction.id}
                  </div>
                </div>
              </div>
            </section>

            <section
              id="inbox-merchant-details"
              class="bg-base-200/30 rounded-lg border border-neutral p-4"
            >
              <h3 class="text-sm font-medium text-base-content mb-4">Merchant Details</h3>
              <div class="grid gap-4 sm:grid-cols-2">
                <%= if @transaction.merchant_name do %>
                  <div>
                    <div class="text-sm text-base-content/60">
                      Merchant Name
                    </div>
                    <div class="text-sm font-medium text-base-content mt-1">
                      {@transaction.merchant_name}
                    </div>
                  </div>
                <% end %>
                <div class={if @transaction.merchant_name, do: "", else: "sm:col-span-2"}>
                  <div class="text-sm text-base-content/60">
                    Full Description
                  </div>
                  <div class="text-sm font-medium text-base-content mt-1">
                    {@transaction.description || "—"}
                  </div>
                </div>
              </div>
            </section>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  defp import_error_form(assigns) do
    assigns = assign_import_error_context(assigns)

    ~H"""
    <div class="space-y-6">
      <%!-- Guidance --%>
      <div id="inbox-import-error-guidance" class="bg-error/5 border border-error/20 rounded-lg p-4">
        <div class="flex items-center gap-2 mb-2">
          <.icon name="hero-exclamation-triangle" class="size-5 text-error" />
          <h3 class="text-sm font-medium text-error">{Guidance.category(@workflow, @reason)}</h3>
        </div>
        <p id="inbox-import-error-summary" class="text-sm text-base-content">
          {@explanation}
        </p>
        <div class="mt-3 rounded-md bg-primary/10 border border-primary/20 p-3 text-sm text-primary">
          {@suggested_action}
        </div>
        <%= if @occurrence_count && @occurrence_count > 1 do %>
          <p class="mt-3 text-xs text-base-content/60">
            Seen {@occurrence_count} times &middot; last {format_detail_datetime(@last_seen_at)}
          </p>
        <% end %>
      </div>

      <%= if @reason == "invalid_payload" && @field_errors != [] do %>
        <div id="inbox-import-error-fields" class="bg-base-200/40 rounded-lg p-4">
          <h3 class="text-sm font-medium text-base-content mb-3">Field Errors</h3>
          <ul class="space-y-2 text-sm">
            <li :for={{field, message} <- @field_errors} class="flex gap-2">
              <span class="font-medium text-base-content">{field}</span>
              <span class="text-base-content/40">&mdash;</span>
              <span class="text-base-content/70">{message}</span>
            </li>
          </ul>
        </div>
      <% end %>

      <%= if @reason == "late_data" && @late_data_rows != [] do %>
        <div id="inbox-import-error-late-data" class="bg-base-200/40 rounded-lg p-4">
          <h3 class="text-sm font-medium text-base-content mb-3">Version Comparison</h3>
          <div class="space-y-2 text-sm">
            <div :for={{label, value} <- @late_data_rows} class="flex justify-between gap-4">
              <span class="text-base-content/50">{label}</span>
              <span class="text-right font-medium text-base-content">{value}</span>
            </div>
          </div>
        </div>
      <% end %>

      <%= if @other_error_text do %>
        <div id="inbox-import-error-message" class="bg-base-200/40 rounded-lg p-4">
          <h3 class="text-sm font-medium text-base-content mb-2">Error</h3>
          <p class="text-sm text-base-content/70">{@other_error_text}</p>
        </div>
      <% end %>

      <%!-- Workflow Info --%>
      <div class="bg-base-200/50 rounded-lg p-4">
        <h3 class="text-sm font-medium text-base-content mb-3">Details</h3>
        <div class="space-y-2 text-sm">
          <div class="flex justify-between">
            <span class="text-base-content/50">Workflow</span>
            <span class="font-mono">{@workflow || "—"}</span>
          </div>
          <div class="flex justify-between">
            <span class="text-base-content/50">Source</span>
            <span>{@task.source_type || "—"}</span>
          </div>
          <%= if @retry_count do %>
            <div class="flex justify-between gap-4">
              <span class="text-base-content/50">Retry history</span>
              <span class="text-right">
                Retried {@retry_count} {if @retry_count == 1, do: "time", else: "times"}
                <%= if @last_retry_error do %>
                  &middot; last error: {@last_retry_error}
                <% end %>
              </span>
            </div>
          <% end %>
        </div>
      </div>

      <%= if @resubmit_editor_open do %>
        <div id="inbox-import-resubmit-editor" class="bg-base-200/30 rounded-lg p-4">
          <h3 class="text-sm font-medium text-base-content mb-3">Edit & Resubmit</h3>
          <p :if={@protected_fields?} class="text-sm text-base-content/70 mb-3">
            Fields containing tax IDs are hidden and will be kept when you resubmit.
          </p>
          <.form
            for={@resubmit_form}
            id="inbox-import-resubmit-form"
            phx-submit="resubmit_import_payload"
            class="space-y-3"
          >
            <%= if @resubmit_parse_error do %>
              <p id="inbox-import-resubmit-parse-error" class="text-sm text-error">
                {@resubmit_parse_error}
              </p>
            <% end %>
            <%= if @resubmit_errors != [] do %>
              <div id="inbox-import-resubmit-errors" class="rounded-md bg-error/5 border border-error/20 p-3">
                <ul class="space-y-1 text-sm text-error">
                  <li :for={message <- @resubmit_errors}>{message}</li>
                </ul>
              </div>
            <% end %>
            <%!-- Keep malformed drafts in the browser. Only seed the textarea when
                  the editor opens, since unparsed input cannot be safely redacted. --%>
            <div id={"inbox-import-resubmit-draft-#{@task.id}"} phx-update="ignore">
              <textarea
                id="inbox-import-resubmit-payload"
                name={@resubmit_form[:payload].name}
                rows="14"
                class="textarea textarea-bordered w-full font-mono text-xs"
              >{@resubmit_form[:payload].value}</textarea>
            </div>
            <div class="flex justify-end gap-2">
              <button type="button" phx-click="close_resubmit_editor" class="btn btn-ghost btn-sm">
                Cancel
              </button>
              <button type="submit" class="btn btn-primary btn-sm">
                <.icon name="hero-arrow-up-tray" class="size-4" /> Resubmit
              </button>
            </div>
          </.form>
        </div>
      <% end %>

      <%!-- Payload Preview --%>
      <%= if @payload do %>
        <details id="inbox-import-error-raw-payload" class="group">
          <summary class="cursor-pointer text-sm font-medium text-base-content mb-2">
            Import payload
          </summary>
          <div class="bg-base-200 rounded-lg p-3 overflow-auto max-h-48">
            <pre class="text-xs font-mono">{Jason.encode!(@payload, pretty: true)}</pre>
          </div>
        </details>
      <% end %>

    </div>
    """
  end

  defp import_error_summary(task) do
    metadata = task.metadata || %{}
    reason = metadata["reason"] || task.description
    details = TaxIdPrivacy.without_identifiers(metadata["details"] || %{})

    case ErrorFormatter.summary(reason, details) do
      "" -> task.description || "Import error"
      summary -> summary
    end
  end

  defp import_error_footer_actions(assigns) do
    assigns = assign_new(assigns, :detail_quarantine, fn -> nil end)

    workflow = import_error_workflow(assigns.task, assigns.detail_quarantine)
    reason = import_error_reason(assigns.task, assigns.detail_quarantine)
    retryable = retryable_import_error?(assigns.detail_quarantine, workflow)
    quarantine_sourced? = quarantine_sourced?(assigns.task)

    gl_replay_retired? =
      Quarantine.gl_replay_retired?(assigns.detail_quarantine || workflow)

    edit_allowed? =
      import_error_edit_allowed?(
        assigns.detail_quarantine,
        gl_replay_retired?,
        retryable,
        reason
      )

    retry_label =
      case workflow do
        "document_extraction.invoice" -> "Retry Invoice"
        "document_extraction.receipt" -> "Retry Expense"
        "document_extraction." <> type -> "Retry #{String.capitalize(type)}"
        _ -> "Retry Import"
      end

    assigns =
      assigns
      |> assign(:retryable, retryable)
      |> assign(:edit_allowed, edit_allowed?)
      |> assign(:gl_replay_retired, gl_replay_retired?)
      |> assign(:quarantine_sourced, quarantine_sourced?)
      |> assign(
        :dismiss_confirm,
        if(quarantine_sourced?,
          do: "Dismiss this quarantine item? This document will not be posted to your books.",
          else: nil
        )
      )
      |> assign(:retry_label, retry_label)

    ~H"""
    <div class="space-y-2">
      <.retired_gl_replay_notice retired?={@gl_replay_retired} />
      <%= if @quarantine_sourced do %>
        <p class="text-xs text-base-content/60 text-right">
          Resolving or dismissing will not post this document to your books.
        </p>
      <% end %>
      <div class="flex items-center justify-end gap-2">
        <button
          phx-click="dismiss"
          phx-value-id={@task.id}
          data-confirm={@dismiss_confirm}
          class="btn btn-ghost btn-sm"
        >
          Dismiss
        </button>
        <button phx-click="resolve" phx-value-id={@task.id} class="btn btn-success btn-sm btn-outline">
          <.icon name="hero-check" class="size-4" /> Resolve
        </button>
        <%= if @edit_allowed do %>
          <button id="inbox-import-open-resubmit" phx-click="open_resubmit_editor" class="btn btn-outline btn-sm">
            <.icon name="hero-pencil-square" class="size-4" /> Edit & Resubmit
          </button>
        <% end %>
        <%= if @retryable do %>
          <button phx-click="retry_import" phx-value-id={@task.id} class="btn btn-primary btn-sm">
            <.icon name="hero-arrow-path" class="size-4" /> {@retry_label}
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  defp retired_gl_replay_notice(%{retired?: false} = assigns), do: ~H""

  defp retired_gl_replay_notice(assigns) do
    ~H"""
    <p id="inbox-import-replay-retired" class="text-sm text-error text-right">
      {Quarantine.retry_error_message(:gl_mutation_replay_retired)}
    </p>
    """
  end

  defp import_error_edit_allowed?(nil, _retired?, _retryable?, _reason), do: false

  defp import_error_edit_allowed?(_record, retired?, retryable?, reason) do
    not retired? and (retryable? or reason_key(reason) == "invalid_payload")
  end

  defp assign_import_error_context(assigns) do
    assigns = assign_new(assigns, :detail_quarantine, fn -> nil end)

    task = assigns.task
    quarantine_record = assigns.detail_quarantine
    workflow = import_error_workflow(task, quarantine_record)
    reason = import_error_reason(task, quarantine_record)
    details = import_error_details(task, quarantine_record)
    payload = quarantine_value(quarantine_record, :payload) || (task.metadata || %{})["payload"]
    visible_payload = TaxIdPrivacy.without_identifiers(payload)
    retryable? = retryable_import_error?(quarantine_record, workflow)
    gl_replay_retired? = Quarantine.gl_replay_retired?(quarantine_record || workflow)
    occurrence_count = quarantine_value(quarantine_record, :occurrence_count)
    last_seen_at = quarantine_value(quarantine_record, :last_seen_at)
    retry_count = details_value(details, :retry_count)
    last_retry_error = details_value(details, :last_retry_error)

    assigns
    |> assign(:workflow, workflow)
    |> assign(:reason, reason_key(reason))
    |> assign(:details, details)
    |> assign(:payload, visible_payload)
    |> assign(:protected_fields?, visible_payload != payload)
    |> assign(:retryable, retryable?)
    |> assign(
      :explanation,
      if(gl_replay_retired?,
        do: Quarantine.retry_error_message(:gl_mutation_replay_retired),
        else: Guidance.explanation(reason, details)
      )
    )
    |> assign(
      :suggested_action,
      if(gl_replay_retired?,
        do: "Correct the record at its source and run an authenticated connector sync.",
        else: Guidance.suggested_action(workflow, reason, retryable?)
      )
    )
    |> assign(:field_errors, validation_field_errors(details))
    |> assign(:late_data_rows, late_data_rows(details))
    |> assign(:other_error_text, other_error_text(reason, details, task))
    |> assign(:occurrence_count, occurrence_count)
    |> assign(:last_seen_at, last_seen_at)
    |> assign(:retry_count, retry_count)
    |> assign(
      :last_retry_error,
      if(is_binary(last_retry_error), do: UserMessage.sanitize(last_retry_error), else: nil)
    )
  end

  defp import_error_workflow(task, quarantine_record) do
    quarantine_value(quarantine_record, :workflow) || (task.metadata || %{})["workflow"] || ""
  end

  defp import_error_reason(task, quarantine_record) do
    quarantine_value(quarantine_record, :reason) || (task.metadata || %{})["reason"] ||
      task.description || "import_error"
  end

  defp import_error_details(task, quarantine_record) do
    details =
      quarantine_value(quarantine_record, :details) || (task.metadata || %{})["details"] || %{}

    TaxIdPrivacy.without_identifiers(details)
  end

  defp quarantine_value(nil, _field), do: nil
  defp quarantine_value(record, field), do: Map.get(record, field)

  defp retryable_import_error?(quarantine_record, workflow) do
    document_extraction_workflow?(workflow) ||
      if quarantine_record,
        do: Quarantine.retryable?(quarantine_record),
        else: Quarantine.retryable?(workflow)
  end

  defp document_extraction_workflow?(workflow) when is_binary(workflow) do
    String.starts_with?(workflow, "document_extraction.")
  end

  defp document_extraction_workflow?(_workflow), do: false

  defp quarantine_sourced?(%{source_type: "quarantine_record"}), do: true
  defp quarantine_sourced?(%{metadata: %{"quarantine_id" => id}}) when is_binary(id), do: true
  defp quarantine_sourced?(_task), do: false

  defp reason_key(reason) when is_binary(reason), do: reason
  defp reason_key(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_key(_reason), do: "import_error"

  defp validation_field_errors(details) do
    case details_value(details, :errors) do
      errors when is_map(errors) ->
        Enum.flat_map(errors, fn {field, messages} ->
          validation_message_entries(field, messages)
        end)

      _ ->
        []
    end
  end

  defp validation_message_entries(field, messages) do
    Enum.map(List.wrap(messages), fn message ->
      {field_label(field), error_message_text(message)}
    end)
  end

  defp late_data_rows(details) do
    [
      {"Incoming recorded at", details_value(details, :incoming_recorded_at)},
      {"Latest posted recorded at", details_value(details, :latest_recorded_at)},
      {"Incoming version", details_value(details, :incoming_version_id)},
      {"Latest posted version", details_value(details, :latest_version_id)}
    ]
    |> Enum.flat_map(fn
      {_label, nil} ->
        []

      {_label, ""} ->
        []

      {label, value} when label in ["Incoming recorded at", "Latest posted recorded at"] ->
        [{label, format_detail_datetime(value)}]

      {label, value} ->
        [{label, to_string(value)}]
    end)
  end

  defp other_error_text(reason, details, task) do
    if reason_key(reason) in ["invalid_payload", "late_data"] do
      nil
    else
      message =
        details_value(details, :error) ||
          details_value(details, :message) ||
          import_error_summary(task)

      case message do
        message when is_binary(message) and message != "" ->
          user_safe_error_text(message, task)

        _ ->
          nil
      end
    end
  end

  defp user_safe_error_text(message, task) do
    sanitized = UserMessage.sanitize(message)

    if raw_inspect_text?(sanitized) do
      import_error_summary(task)
    else
      sanitized
    end
  end

  defp raw_inspect_text?(message) when is_binary(message) do
    String.starts_with?(String.trim(message), [":", "{", "%", "#"])
  end

  defp raw_inspect_text?(_message), do: true

  defp details_value(details, key) when is_map(details) do
    Map.get(details, key) || Map.get(details, Atom.to_string(key))
  end

  defp details_value(_details, _key), do: nil

  defp error_message_text(message) when is_binary(message), do: UserMessage.sanitize(message)

  defp error_message_text(message) when is_atom(message),
    do: message |> Atom.to_string() |> UserMessage.sanitize()

  defp error_message_text(message) when is_number(message),
    do: message |> to_string() |> UserMessage.sanitize()

  defp error_message_text(_message), do: "Invalid value"

  defp field_label(field) do
    field
    |> to_string()
    |> String.replace("_", " ")
    |> String.split(" ", trim: true)
    |> Enum.map_join(" ", fn
      "id" -> "ID"
      part -> String.capitalize(part)
    end)
  end

  defp format_detail_datetime(nil), do: "-"
  defp format_detail_datetime(%DateTime{} = value), do: format_datetime(value)

  defp format_detail_datetime(%NaiveDateTime{} = value),
    do: Calendar.strftime(value, "%b %d, %Y %H:%M")

  defp format_detail_datetime(%Date{} = value), do: Date.to_iso8601(value)

  defp format_detail_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        format_datetime(datetime)

      _ ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, datetime} -> format_detail_datetime(datetime)
          _ -> value
        end
    end
  end

  defp format_detail_datetime(value), do: to_string(value)

  defp csv_review_form(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-amber-50 border border-amber-200 rounded-lg p-4">
        <div class="flex items-center gap-2 mb-2">
          <.icon name="hero-document-text" class="size-5 text-amber-600" />
          <h3 class="text-sm font-medium text-amber-800">CSV Review Required</h3>
        </div>
        <p class="text-sm text-amber-700">{@task.description}</p>
      </div>

      <p class="text-sm text-base-content/60">
        CSV review functionality coming soon...
      </p>

      <div class="flex gap-2 pt-2">
        <button phx-click="resolve" phx-value-id={@task.id} class="btn btn-success btn-outline">
          Mark Reviewed
        </button>
        <button phx-click="dismiss" phx-value-id={@task.id} class="btn btn-ghost">
          Cancel Import
        </button>
      </div>
    </div>
    """
  end

  defp ai_question_form(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-purple-50 border border-purple-200 rounded-lg p-4">
        <div class="flex items-center gap-2 mb-2">
          <.icon name="hero-chat-bubble-left-ellipsis" class="size-5 text-purple-600" />
          <h3 class="text-sm font-medium text-purple-800">AI Needs Your Input</h3>
        </div>
        <p class="text-sm text-purple-700">{@task.ai_prompt || @task.description}</p>
      </div>

      <form phx-submit="answer_ai_question" class="space-y-4">
        <input type="hidden" name="task_id" value={@task.id} />

        <div>
          <label class="block text-sm font-medium text-base-content mb-1">Your Response</label>
          <textarea
            name="response"
            rows="3"
            class="textarea textarea-bordered w-full"
            placeholder="Type your answer..."
          ></textarea>
        </div>

        <div class="flex gap-2 pt-2">
          <button type="submit" class="btn btn-primary">
            Submit Answer
          </button>
          <button type="button" phx-click="dismiss" phx-value-id={@task.id} class="btn btn-ghost">
            Cancel
          </button>
        </div>
      </form>
    </div>
    """
  end

  defp policy_failure_form(assigns) do
    {doc_path, doc_info} = document_info_for_task(assigns.task)
    posting_mode = format_posting_mode(assigns.task.metadata["posting_mode"])
    error = assigns.task.metadata["error"]
    how_to_fix = how_to_fix_text(error)
    error_type = error_type_label(error)

    assigns =
      assigns
      |> assign(:doc_path, doc_path)
      |> assign(:doc_info, doc_info)
      |> assign(:posting_mode, posting_mode)
      |> assign(:error_type, error_type)
      |> assign(:how_to_fix, how_to_fix)

    ~H"""
    <div class="space-y-6">
      <%!-- Record-style Header --%>
      <div class="border-b border-neutral pb-4">
        <div class="flex items-start justify-between gap-4">
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-3">
              <h1 class="text-xl font-semibold text-base-content truncate">
                {@doc_info.display_id}
              </h1>
              <%= if @posting_mode do %>
                <span class="px-2 py-0.5 text-xs font-medium rounded bg-base-300 text-base-content/60">
                  {@posting_mode}
                </span>
              <% end %>
            </div>
            <div class="mt-1 flex items-center gap-3 text-sm text-base-content/60">
              <span>{@doc_info.type_name}</span>
              <%= if @doc_path do %>
                <span class="text-base-content/30">&middot;</span>
                <.link navigate={@doc_path} class="text-primary hover:underline">
                  View {@doc_info.type_name}
                </.link>
              <% end %>
            </div>
          </div>
        </div>
      </div>

      <%!-- Error Banner --%>
      <div class="bg-orange-50 border border-orange-200 rounded-lg p-4">
        <div class="flex items-center gap-2 mb-2">
          <.icon name="hero-document-minus" class="size-5 text-orange-600" />
          <h3 class="text-sm font-medium text-orange-800">Journal Entry Creation Failed</h3>
        </div>
        <p class="text-sm text-orange-700">{@task.description}</p>
      </div>

      <%!-- Details --%>
      <div class="bg-base-200/50 rounded-lg p-4">
        <h3 class="text-sm font-medium text-base-content mb-3">Details</h3>
        <div class="space-y-2 text-sm">
          <%= if @error_type do %>
            <div class="flex justify-between">
              <span class="text-base-content/50">Error Type</span>
              <span>{@error_type}</span>
            </div>
          <% end %>
          <%= if @posting_mode do %>
            <div class="flex justify-between">
              <span class="text-base-content/50">Posting Mode</span>
              <span>{@posting_mode}</span>
            </div>
          <% end %>
        </div>
      </div>

      <%!-- How to Fix --%>
      <div class="bg-base-200/30 rounded-lg p-4">
        <h3 class="text-sm font-medium text-base-content mb-2">How to Fix</h3>
        <p class="text-sm text-base-content/70 mb-3">{@how_to_fix}</p>
        <p class="text-sm text-base-content/70">
          Once the issue is resolved, you can retry or resolve this task.
        </p>
      </div>
    </div>
    """
  end

  defp policy_failure_footer_actions(assigns) do
    ~H"""
    <div class="flex items-center justify-end gap-2">
      <button phx-click="dismiss" phx-value-id={@task.id} class="btn btn-ghost btn-sm">
        Dismiss
      </button>
      <button phx-click="resolve" phx-value-id={@task.id} class="btn btn-success btn-sm btn-outline">
        <.icon name="hero-check" class="size-4" /> Resolve
      </button>
      <button phx-click="retry_policy_run" phx-value-id={@task.id} class="btn btn-primary btn-sm">
        <.icon name="hero-arrow-path" class="size-4" /> Retry
      </button>
    </div>
    """
  end

  defp bank_amount_change(assigns) do
    metadata = assigns.task.metadata || %{}

    status =
      case metadata["transaction_status"] do
        status when status in ["pending", "reconciled"] -> status
        _ -> "posted"
      end

    assigns = assign(assigns, account_id: metadata["bank_account_id"], transaction_status: status)

    ~H"""
    <div id="inbox-bank-amount-change" class="space-y-3 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm">
      <p>{@task.description}</p>
      <p class="text-base-content/70">
        Resolving or dismissing this alert leaves the {@transaction_status} transaction unchanged.
      </p>
      <.link
        :if={is_binary(@account_id) && @task.source_id}
        navigate={~p"/banking/#{@account_id}/transactions/#{@task.source_id}?status=#{@transaction_status}"}
        class="link link-primary inline-flex items-center gap-1"
      >
        Review {@transaction_status} transaction <.icon name="hero-arrow-right" class="size-4" />
      </.link>
    </div>
    """
  end

  defp generic_form(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/50 rounded-lg p-4">
        <h3 class="text-sm font-medium text-base-content mb-3">Task Details</h3>
        <p class="text-sm text-base-content/70">{@task.description || "No description provided."}</p>
      </div>

      <%= if @task.metadata && map_size(@task.metadata) > 0 do %>
        <div class="bg-base-200/50 rounded-lg p-4">
          <h3 class="text-sm font-medium text-base-content mb-3">Metadata</h3>
          <div class="overflow-auto max-h-48">
            <pre class="text-xs font-mono">{Jason.encode!(@task.metadata, pretty: true)}</pre>
          </div>
        </div>
      <% end %>

      <div class="flex gap-2 pt-2">
        <button phx-click="resolve" phx-value-id={@task.id} class="btn btn-success btn-outline">
          <.icon name="hero-check" class="size-4 mr-1" /> Resolve
        </button>
        <button phx-click="dismiss" phx-value-id={@task.id} class="btn btn-ghost">
          Dismiss
        </button>
      </div>
    </div>
    """
  end

  attr(:proposal_id, :string, required: true)
  attr(:actor, :any, required: true)
  attr(:status, :atom, default: nil)

  def proposal_review(assigns) do
    ~H"""
    <.live_component module={BackfillWeb.FinancialProposals.ReviewComponent}
      id={"inbox-draft-review-#{@proposal_id}-#{@status}"}
      proposal_id={@proposal_id} actor={@actor} />
    """
  end

  # Dispatcher — must be defined after all form functions it calls
  defp task_form(assigns) do
    case assigns.task.task_type do
      :bank_amount_change ->
        bank_amount_change(assigns)

      :import_error ->
        import_error_form(assigns)

      :csv_review ->
        csv_review_form(assigns)

      :ai_question ->
        ai_question_form(assigns)

      :policy_failure ->
        policy_failure_form(assigns)

      :document_review ->
        DocumentReview.document_review_form(assigns)

      type when type in [:journal_entry_review, :invoice_import_review, :payment_review] ->
        ~H"""
        <.proposal_review proposal_id={@task.metadata["proposal_id"]} status={@task.status} actor={@actor} />
        """

      _ ->
        generic_form(assigns)
    end
  end

  attr(:url, :string, required: true)
  attr(:content_type, :string, default: nil)
  attr(:filename, :string, default: nil)

  defp document_preview(assigns) do
    is_pdf = String.starts_with?(assigns.content_type || "", "application/pdf")
    is_image = String.starts_with?(assigns.content_type || "", "image/")
    assigns = assign(assigns, :is_pdf, is_pdf)
    assigns = assign(assigns, :is_image, is_image)

    ~H"""
    <div class="h-full flex flex-col">
      <div class="px-4 py-2 border-b border-neutral bg-base-200/50 flex items-center gap-2 shrink-0">
        <.icon name="hero-document" class="size-4 text-base-content/50" />
        <span class="text-xs text-base-content/60 truncate flex-1">{@filename || "Document"}</span>
        <a href={@url} download={@filename} class="btn btn-ghost btn-xs" title="Download">
          <.icon name="hero-arrow-down-tray" class="size-3.5" />
        </a>
      </div>
      <div class="flex-1 min-h-0">
        <%= cond do %>
          <% @is_pdf -> %>
            <iframe src={@url} class="w-full h-full border-0" title={@filename || "Document preview"} />
          <% @is_image -> %>
            <div class="w-full h-full overflow-auto p-4">
              <img src={@url} alt={@filename || "Document preview"} class="max-w-full" />
            </div>
          <% true -> %>
            <div class="flex flex-col items-center justify-center h-full text-base-content/50 gap-3">
              <.icon name="hero-document-arrow-down" class="size-8" />
              <p class="text-sm">Preview not available for this file type</p>
              <a href={@url} target="_blank" class="btn btn-sm btn-outline">
                <.icon name="hero-arrow-down-tray" class="size-4" /> Download
              </a>
            </div>
        <% end %>
      </div>
    </div>
    """
  end

  # Returns {path, %{label: ..., type_name: ...}} for the task's source document.
  # Falls back to looking up from version_id for older tasks without document_type in metadata.
  defp document_info_for_task(task) do
    metadata = task.metadata || %{}

    {doc_type, doc_number} =
      case {metadata["document_type"], metadata["document_number"]} do
        {type, number} when is_binary(type) ->
          {type, number}

        _ ->
          lookup_document_info(metadata["version_id"], task.tenant_id)
      end

    doc_id = metadata["document_id"]
    type_name = document_type_name(doc_type)

    display_id = doc_number || task.title

    path =
      if doc_type && doc_id do
        document_type_to_path(doc_type, doc_id)
      end

    {path, %{display_id: display_id, type_name: type_name || "Document"}}
  end

  @doc_type_paths %{
    "finance.invoice" => "/invoices",
    "finance.payment" => "/payments",
    "finance.vendor_bill" => "/vendor-bills",
    "finance.bill_payment" => "/bill-payments",
    "finance.expense" => "/expenses",
    "finance.sales_receipt" => "/sales-receipts",
    "invoice" => "/invoices",
    "payment" => "/payments",
    "vendor_bill" => "/vendor-bills",
    "bill_payment" => "/bill-payments",
    "expense" => "/expenses",
    "sales_receipt" => "/sales-receipts"
  }

  defp document_type_to_path(doc_type, doc_id) do
    case @doc_type_paths[doc_type] do
      nil -> nil
      base -> "#{base}/#{doc_id}"
    end
  end

  @doc_type_names %{
    "finance.invoice" => "Invoice",
    "finance.payment" => "Payment",
    "finance.vendor_bill" => "Vendor Bill",
    "finance.bill_payment" => "Bill Payment",
    "finance.expense" => "Expense",
    "finance.sales_receipt" => "Sales Receipt",
    "finance.credit_memo" => "Credit Memo",
    "finance.refund_receipt" => "Refund Receipt",
    "finance.bank_transfer" => "Bank Transfer",
    "finance.deposit" => "Deposit",
    "invoice" => "Invoice",
    "payment" => "Payment",
    "vendor_bill" => "Vendor Bill",
    "bill_payment" => "Bill Payment",
    "expense" => "Expense",
    "sales_receipt" => "Sales Receipt"
  }

  defp document_type_name(nil), do: nil
  defp document_type_name(doc_type), do: @doc_type_names[doc_type]

  defp lookup_document_info(nil, _tenant_id), do: {nil, nil}

  defp lookup_document_info(version_id, tenant_id) do
    case Document.get_canonical_document_version(version_id, tenant: tenant_id) do
      {:ok, version} ->
        doc_number = get_in(version.payload || %{}, ["document_number"])
        {version.document_type, doc_number}

      _ ->
        {nil, nil}
    end
  rescue
    _ -> {nil, nil}
  end

  defp format_posting_mode("auto_post"), do: "Auto-post"
  defp format_posting_mode("require_approval"), do: "Requires approval"
  defp format_posting_mode("manual"), do: "Manual"
  defp format_posting_mode(_), do: nil

  defp error_type_label(nil), do: nil

  defp error_type_label(%{"type" => "Ash.Error.Changes.Required"}),
    do: "Missing required field"

  defp error_type_label(%{"type" => "Backfill.Policies.Error.ConfigError"}),
    do: "Missing account configuration"

  defp error_type_label(%{"type" => "Backfill.Policies.Error.ValidationError"}),
    do: "Validation error"

  defp error_type_label(%{"type" => "Backfill.Policies.Error.BalanceError"}),
    do: "Balance mismatch"

  defp error_type_label(%{"category" => "config_missing"}),
    do: "Missing account configuration"

  defp error_type_label(%{"type" => "period_closed"}), do: "Period closed"
  defp error_type_label(%{type: :period_closed}), do: "Period closed"

  defp error_type_label(%{"type" => "dimension_validation"}), do: "Dimension validation"
  defp error_type_label(%{type: :dimension_validation}), do: "Dimension validation"

  defp error_type_label(%{"type" => type}) when is_binary(type) do
    type
    |> String.split(".")
    |> List.last()
    |> String.replace(~r/([A-Z])/, " \\1")
    |> String.trim()
  end

  defp error_type_label(_), do: nil

  @slot_assignment_fix "This error occurs when account slot assignments are missing. Check your " <>
                         "accounting settings to ensure all required slots have accounts assigned."

  @period_closed_fix "The accounting period for this transaction's date is closed. " <>
                       "Reopen the period or adjust the transaction date."

  @dimension_fix "One or more journal entry lines have invalid dimension values. " <>
                   "Review the document and correct any dimension assignments."

  @generic_fix "Review the error above and retry once the issue is resolved."

  defp how_to_fix_text(nil), do: @generic_fix

  # ConfigError from policy packs (slot assignments)
  defp how_to_fix_text(%{"type" => "Backfill.Policies.Error.ConfigError"}),
    do: @slot_assignment_fix

  defp how_to_fix_text(%{"category" => "config_missing"}), do: @slot_assignment_fix

  # Ash required field errors (also usually slot assignments)
  defp how_to_fix_text(%{"type" => "Ash.Error.Changes.Required"}), do: @slot_assignment_fix

  # Period closed
  defp how_to_fix_text(%{"type" => "period_closed"}), do: @period_closed_fix
  defp how_to_fix_text(%{type: :period_closed}), do: @period_closed_fix

  # Dimension validation
  defp how_to_fix_text(%{"type" => "dimension_validation"}), do: @dimension_fix
  defp how_to_fix_text(%{type: :dimension_validation}), do: @dimension_fix

  # Balance errors
  defp how_to_fix_text(%{"type" => "Backfill.Policies.Error.BalanceError"}) do
    "The journal entry lines do not balance (debits do not equal credits). " <>
      "This usually indicates a configuration issue. Check your accounting settings."
  end

  defp how_to_fix_text(%{"category" => "balance_mismatch"}) do
    "The journal entry lines do not balance (debits do not equal credits). " <>
      "This usually indicates a configuration issue. Check your accounting settings."
  end

  # Fallback: check message content for common patterns
  defp how_to_fix_text(%{"message" => message}) when is_binary(message) do
    cond do
      String.contains?(message, "slot assignment") ->
        @slot_assignment_fix

      String.contains?(message, "period") and String.contains?(message, "closed") ->
        @period_closed_fix

      true ->
        @generic_fix
    end
  end

  defp how_to_fix_text(_), do: @generic_fix

  # ============================================================================
  # Display helpers
  # ============================================================================

  def detail_title(detail, :bank_transaction) do
    detail.merchant_name || detail.description || "Uncategorized Transaction"
  end

  def detail_title(%{task_type: :policy_failure} = detail, _source) do
    {_path, doc_info} = document_info_for_task(detail)
    doc_info.display_id
  end

  def detail_title(detail, _source), do: detail.title

  def format_date(dt), do: Formatting.format_date(dt)

  def format_datetime(nil), do: "-"

  def format_datetime(dt) do
    Calendar.strftime(dt, "%b %d, %Y %H:%M")
  end

  defp status_label(:open), do: "Open"
  defp status_label(:in_progress), do: "In Progress"
  defp status_label(:resolved), do: "Resolved"
  defp status_label(:dismissed), do: "Dismissed"
  defp status_label(:snoozed), do: "Snoozed"
  defp status_label(_), do: "Unknown"

  # ============================================================================
  # AI Categorization Suggestions
  # ============================================================================

  @merchant_patterns [
    {~r/amazon|amzn|staples|office depot|officemax/i, "expense", "Office Supplies & Equipment"},
    {~r/github|aws|google cloud|azure|digitalocean|heroku|vercel|netlify|stripe|twilio/i,
     "expense", "Software & Subscriptions"},
    {~r/uber|lyft|taxi|airline|delta|united|american air|southwest|expedia|airbnb|hotel/i,
     "expense", "Travel & Transportation"},
    {~r/restaurant|cafe|coffee|starbucks|dunkin|chipotle|mcdonald|grubhub|doordash|uber eats/i,
     "expense", "Meals & Entertainment"},
    {~r/facebook ads|google ads|linkedin|twitter ads|meta ads/i, "expense",
     "Advertising & Marketing"},
    {~r/law firm|attorney|accountant|cpa|consultant/i, "expense", "Professional Services"},
    {~r/electric|gas company|water|utility|comcast|verizon|at&t|t-mobile/i, "expense",
     "Utilities & Communications"},
    {~r/monthly fee|overdraft|wire fee|bank charge|service charge/i, "bank_fee", "Bank Fees"},
    {~r/payment received|deposit|client payment|invoice payment/i, "deposit", "Revenue"},
    {~r/refund|credit|reversal|chargeback/i, "refund", "Refund"}
  ]

  defp generate_bank_transaction_suggestion(transaction) do
    merchant = transaction.merchant_name || ""
    description = transaction.description || ""
    combined = "#{merchant} #{description}"

    Enum.find_value(@merchant_patterns, fn {pattern, type, label} ->
      if Regex.match?(pattern, combined) do
        %{
          type: type,
          account_id: nil,
          label: label,
          message: "Based on \"#{merchant || description}\", this looks like #{label}."
        }
      end
    end)
  end
end

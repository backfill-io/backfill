# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.CreditEditorForm do
  @moduledoc "Line editor and document fields for customer and vendor credit forms."
  use BackfillWeb, :html

  alias BackfillWeb.Components.DocumentLineForm
  alias BackfillWeb.Components.LineItemsColumns

  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter

  attr(:form_mode, :atom, required: true)
  attr(:expanded, :boolean, required: true)
  attr(:submitting, :boolean, required: true)
  attr(:kind, :atom, values: [:credit_memo, :vendor_credit], required: true)
  attr(:form, :any, required: true)
  attr(:command_token, :string, required: true)
  attr(:line_items, :list, default: [])
  attr(:items, :list, default: [])
  attr(:account_options, :list, default: [])
  attr(:party_source, :any, required: true)
  attr(:classes, :list, default: [])
  attr(:locations, :list, default: [])
  attr(:dimension_class, :string, default: nil)
  attr(:dimension_location, :string, default: nil)
  attr(:dimensions_per_line, :boolean, default: false)
  attr(:line_visible_columns, :list, required: true)
  attr(:line_column_picker_open, :boolean, default: false)
  attr(:calculation, :map, default: nil)
  attr(:calculation_status, :atom, default: :idle)
  attr(:calculation_stale?, :boolean, default: false)

  def editor(assigns) do
    assigns = assign(assigns, fields(assigns.kind))

    ~H"""
    <DetailPane.detail_pane
      title={"#{if @form_mode == :new, do: "New", else: "Edit"} #{@title}"}
      breadcrumbs={[{@title <> "s", @list_path}]}
      expanded={@expanded}
      on_toggle_expand="toggle_detail_expand"
    >
      <div class="p-4">
        <.form
          for={@form}
          id={"#{@prefix}-form"}
          phx-window-focus="refresh_editor_options" phx-change="validate"
          phx-submit="save"
          phx-auto-recover="recover"
          class="space-y-6"
        >
          <input
            type="hidden"
            name={"_#{@kind}_form_command"}
            value={@command_token}
          />
          <DocumentLineForm.editor
            prefix={@prefix}
            columns={@columns}
            items={@items}
            accounts={@account_options}
            classes={@classes}
            locations={@locations}
            dimension_class={@dimension_class}
            dimension_location={@dimension_location}
            dimensions_per_line={@dimensions_per_line}
            line_items={@line_items}
            visible_columns={@line_visible_columns}
            picker_open={@line_column_picker_open}
            currency={@form[:currency].value}
            calculation={@calculation}
            status={@calculation_status}
            stale={@calculation_stale?}
          >
            <DocumentLineForm.party
              type={@party_type}
              id={"form-#{@party_type}-select"}
              name={"#{@kind}[#{@party_field}]"}
              value={@form[@party_field].value}
              party_source={@party_source}
              on_select={"form_#{@party_type}_selected"}
              target={@party_target}
              required
              allow_clear={false}
            />

            <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
              <h3 class="text-sm font-medium text-base-content mb-4">{@title} Details</h3>
              <div class="grid grid-cols-2 gap-4">
                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Document Number
                  </label>
                  <input
                    type="text"
                    name={"#{@kind}[document_number]"}
                    value={@form[:document_number].value}
                    placeholder={@number_placeholder}
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    {@date_label} <span class="text-error">*</span>
                  </label>
                  <input
                    type="date"
                    name={"#{@kind}[#{@date_field}]"}
                    value={@form[@date_field].value}
                    required
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Currency
                  </label>
                  <.styled_select
                    name={"#{@kind}[currency]"}
                    value={@form[:currency].value}
                    options={
                      BackfillWeb.Live.Canonical.DocumentFormHelpers.currency_options(
                        assigns,
                        @form[:currency].value
                      )
                    }
                  />
                </div>

                <div :if={@kind == :vendor_credit} class="col-span-2">
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Description
                  </label>
                  <input
                    type="text"
                    name={"#{@kind}[description]"}
                    value={@form[:description].value}
                    placeholder="Reason for credit..."
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>
              </div>
            </div>
          </DocumentLineForm.editor>
        </.form>
      </div>
      <:footer>
        <DetailPaneFooter.detail_pane_footer form_id={"#{@prefix}-form"} submitting={@submitting} cancel_event="close_detail" />
      </:footer>
    </DetailPane.detail_pane>
    """
  end

  defp fields(:vendor_credit) do
    [
      title: "Vendor Credit",
      prefix: "vendor-credit",
      list_path: ~p"/vendor-credits",
      columns: &LineItemsColumns.vendor_credit_columns/1,
      party_type: :vendor,
      party_field: :vendor_id,
      party_target: :vendor_credit_vendor,
      date_label: "Credit Date",
      date_field: :credit_date,
      number_placeholder: "e.g., VC-001"
    ]
  end

  defp fields(:credit_memo) do
    [
      title: "Credit Memo",
      prefix: "credit-memo",
      list_path: ~p"/credit-memos",
      columns: &LineItemsColumns.credit_memo_columns/1,
      party_type: :customer,
      party_field: :customer_id,
      party_target: :credit_memo_customer,
      date_label: "Issue Date",
      date_field: :issued_at,
      number_placeholder: "e.g., CM-001"
    ]
  end
end

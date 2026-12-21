# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorLive.EditorForm do
  @moduledoc false
  use BackfillWeb, :html

  alias BackfillWeb.Components.AddressBook
  alias BackfillWeb.Components.PartyFormFields

  # ============================================================================
  # Vendor Form
  # ============================================================================

  attr(:form, :any, required: true)
  attr(:form_mode, :atom, required: true)
  attr(:tenant, :map, required: true)
  attr(:selected_vendor, :map, default: nil)
  attr(:actor, :any, default: nil)

  def vendor_form(assigns) do
    ~H"""
    <div class="p-4 space-y-6">
      <.form for={@form} id="vendor-form" phx-change="validate" phx-submit="save" class="space-y-6">
        <PartyFormFields.contact_fields kind={:vendor} form={@form} tenant={@tenant} />
        <%!-- Tax Information (1099) --%>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Tax Information</h3>
          <div class="space-y-4">
            <.input
              type="checkbox"
              name="vendor[is_1099]"
              id="is_1099"
              value={@form[:is_1099].value}
              label="1099 Vendor"
            />
            <p class="text-xs text-base-content/60">
              Include this vendor's eligible payments in the 1099 report.
            </p>

            <%= if @form[:is_1099].value == "true" do %>
              <div class="grid grid-cols-2 gap-4 mt-4 pt-4 border-t border-neutral/50">
                <div>
                  <label for="vendor-tax-id-type" class="block text-sm font-medium text-base-content/70 mb-1">
                    Tax ID Type
                  </label>
                  <.styled_select
                    id="vendor-tax-id-type"
                    name="vendor[tax_id_type]"
                    value={@form[:tax_id_type].value}
                    options={[{"SSN", "ssn"}, {"EIN", "ein"}]}
                    prompt="Select type..."
                  />
                </div>
                <div>
                  <label for="vendor-tax-id-last4" class="block text-sm font-medium text-base-content/70 mb-1">
                    Tax ID (last 4 digits)
                  </label>
                  <input
                    id="vendor-tax-id-last4"
                    type="text"
                    name="vendor[tax_id_last4]"
                    value={@form[:tax_id_last4].value}
                    maxlength="4"
                    pattern="[0-9]{4}"
                    autocomplete="off"
                    inputmode="numeric"
                    phx-debounce="blur"
                    aria-describedby="vendor-tax-id-hint"
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>
                <p id="vendor-tax-id-hint" class="col-span-2 text-xs text-base-content/70">
                  Optional. Enter only the last four digits. Never enter a full tax ID.
                </p>
                <p
                  :for={{message, _} <- @form[:tax_id_last4].errors}
                  id="vendor-tax-id-error"
                  role="alert"
                  class="col-span-2 text-sm text-error"
                >
                  {message}
                </p>
                <.input
                  id="vendor-w9-on-file"
                  name="vendor[w9_on_file]"
                  type="checkbox"
                  value={@form[:w9_on_file].value}
                  label="W-9 on file"
                />
              </div>
            <% end %>
          </div>
        </div>
        <PartyFormFields.initial_fields :if={@form_mode == :new} kind={:vendor} form={@form} />
      </.form>

      <%!-- Addresses (AddressBook for edit) --%>
      <%= if @form_mode == :edit && @selected_vendor do %>
        <.live_component
          module={AddressBook}
          id={"vendor-edit-addresses-#{@selected_vendor.id}"}
          tenant={@tenant}
          actor={@actor}
          addressable_type="vendor"
          addressable_id={@selected_vendor.id}
        />
      <% end %>
    </div>
    """
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ApplyVendorCreditLive do
  @moduledoc """
  LiveView for applying a vendor credit to one or more vendor bills.
  """
  use BackfillWeb, :live_view

  alias Backfill.Inbound.Finance.VendorCreditWorkflow
  alias BackfillWeb.Components.CreditApplication
  alias BackfillWeb.Live.Canonical.CreditAllocation

  @impl true
  def mount(%{"id" => id}, _session, socket),
    do: CreditAllocation.mount(socket, :vendor, id, "Apply Vendor Credit", ~p"/vendor-credits")

  @impl true
  defdelegate render(assigns), to: CreditApplication, as: :page

  @impl true
  def handle_event("toggle_bill", %{"bill-id" => id, "amount" => amount}, socket),
    do:
      {:noreply,
       CreditAllocation.toggle(socket, id, amount, socket.assigns.credit.amount_remaining)}

  def handle_event("update_allocation", %{"bill-id" => id} = params, socket),
    do: {:noreply, CreditAllocation.update(socket, id, params["value"])}

  def handle_event("auto_apply", _params, socket), do: CreditAllocation.auto_apply(socket)

  @impl true
  def handle_event("apply_credit", _params, socket) do
    socket = assign(socket, :submitting, true)

    result =
      with {:ok, allocations} <- CreditAllocation.submitted(socket, :bill_id) do
        VendorCreditWorkflow.apply_credit(
          socket.assigns.tenant,
          socket.assigns.credit,
          allocations,
          CreditAllocation.command_options(
            socket,
            :apply,
            "vendor_credit:ui:application",
            "BackfillWeb.Canonical.ApplyVendorCreditLive"
          )
        )
      end

    CreditAllocation.finish(
      socket,
      result,
      ~p"/vendor-credits/#{socket.assigns.credit.id}"
    )
  end

  @impl true
  def handle_event("unapply", %{"bill-id" => bill_id}, socket) do
    result =
      VendorCreditWorkflow.unapply_credit(
        socket.assigns.tenant,
        socket.assigns.credit,
        bill_id,
        CreditAllocation.command_options(
          socket,
          :unapply,
          "vendor_credit:ui:application",
          "BackfillWeb.Canonical.ApplyVendorCreditLive"
        )
      )

    CreditAllocation.removed(socket, result)
  end
end

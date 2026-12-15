# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ApplyCreditLive do
  @moduledoc """
  LiveView for applying a credit memo to one or more invoices.
  """
  use BackfillWeb, :live_view

  alias Backfill.Inbound.Finance.CreditMemoWorkflow
  alias BackfillWeb.Components.CreditApplication
  alias BackfillWeb.Live.Canonical.CreditAllocation

  @impl true
  def mount(%{"id" => id}, _session, socket),
    do: CreditAllocation.mount(socket, :customer, id, "Apply Credit", ~p"/credit-memos")

  @impl true
  defdelegate render(assigns), to: CreditApplication, as: :page

  @impl true
  def handle_event("toggle_invoice", %{"invoice-id" => id, "amount" => amount}, socket),
    do:
      {:noreply,
       CreditAllocation.toggle(socket, id, amount, socket.assigns.credit.amount_remaining)}

  def handle_event("update_allocation", %{"invoice-id" => id} = params, socket),
    do: {:noreply, CreditAllocation.update(socket, id, params["value"])}

  def handle_event("auto_apply", _params, socket), do: CreditAllocation.auto_apply(socket)

  @impl true
  def handle_event("apply_credit", _params, socket) do
    socket = assign(socket, :submitting, true)

    result =
      with {:ok, allocations} <- CreditAllocation.submitted(socket, :invoice_id) do
        CreditMemoWorkflow.apply_credit(
          socket.assigns.tenant,
          socket.assigns.credit,
          allocations,
          CreditAllocation.command_options(
            socket,
            :apply,
            "credit_memo:ui:application",
            "BackfillWeb.Canonical.ApplyCreditLive"
          )
        )
      end

    CreditAllocation.finish(socket, result, ~p"/credit-memos/#{socket.assigns.credit.id}")
  end

  @impl true
  def handle_event("unapply", %{"invoice-id" => invoice_id}, socket) do
    result =
      CreditMemoWorkflow.unapply_credit(
        socket.assigns.tenant,
        socket.assigns.credit,
        invoice_id,
        CreditAllocation.command_options(
          socket,
          :unapply,
          "credit_memo:ui:application",
          "BackfillWeb.Canonical.ApplyCreditLive"
        )
      )

    CreditAllocation.removed(socket, result)
  end
end

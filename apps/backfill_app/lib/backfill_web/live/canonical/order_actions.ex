# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.Canonical.OrderActions do
  @moduledoc "Lifecycle controls for quotes and purchase orders."

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Backfill.ApprovalSettings
  alias Backfill.Documents.OrderDeletion
  alias Backfill.Domains.Procurement
  alias Backfill.Resources.Finance.{PurchaseOrder, Quote}

  def finish_create({:ok, %{document_id: id}}, kind, attrs, opts) do
    %{read: read} = order(kind)

    with {:ok, record} <- read.(id, opts) do
      attrs = Map.reject(attrs, fn {_field, value} -> is_nil(value) end)

      if map_size(attrs) == 0,
        do: {:ok, record},
        else: Ash.update(record, attrs, [action: :update] ++ opts)
    end
  end

  def finish_create({:error, {:invalid_payload, errors, _}}, _kind, _attrs, _opts),
    do: {:error, errors}

  def finish_create({:error, {:processing_failed, %{reason: reason}}}, _kind, _attrs, _opts),
    do: {:error, reason}

  def finish_create({:error, _reason} = error, _kind, _attrs, _opts), do: error

  def handle(socket, kind, action, id, refresh) do
    opts = [actor: socket.assigns[:actor], tenant: socket.assigns.tenant.id]
    order = order(kind)

    case order.read.(id, opts) do
      {:ok, record} ->
        transition = transition(action, kind, socket)

        result = perform(record, transition, opts)

        socket =
          case resolve_decision_conflict(result, record, action, opts) do
            :ok ->
              socket |> refresh.() |> put_flash(:success, "#{order.label} deleted")

            {:ok, updated} ->
              socket
              |> assign(order.selected, updated)
              |> refresh.()
              |> put_flash(:success, "#{order.label} #{status(transition)}")

            {:already_decided, current} ->
              socket
              |> assign(order.selected, current)
              |> refresh.()
              |> put_flash(:error, "This purchase order was already #{current.approval_status}.")

            {:error, reason} ->
              put_flash(socket, :error, error_message(reason, transition, order.label))
          end

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "#{order.label} not found")}
    end
  end

  # A decision may commit between this tab's read and its update. Only report
  # the saved outcome after a status conflict and a fresh, authorized read.
  defp resolve_decision_conflict(
         {:error, %Ash.Error.Invalid{errors: errors}} = result,
         %PurchaseOrder{id: id},
         action,
         opts
       )
       when action in [:approve, :approve_direct, :reject] do
    with true <- Enum.any?(errors, &approval_status_conflict?/1),
         {:ok, %{approval_status: status} = current} when status in [:approved, :rejected] <-
           Procurement.get_canonical_purchase_order(id, opts) do
      {:already_decided, current}
    else
      _ -> result
    end
  end

  defp resolve_decision_conflict(result, _record, _action, _opts), do: result

  defp approval_status_conflict?(%Ash.Error.Changes.InvalidAttribute{field: :approval_status}),
    do: true

  defp approval_status_conflict?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp approval_status_conflict?(_error), do: false

  defp order(:quote),
    do: %{label: "Quote", selected: :selected_quote, read: &Procurement.get_canonical_quote/2}

  defp order(:purchase_order),
    do: %{
      label: "Purchase order",
      selected: :selected_po,
      read: &Procurement.get_canonical_purchase_order/2
    }

  defp transition(:submit, kind, socket) do
    if ApprovalSettings.requires_approval?(socket.assigns.tenant, "finance.#{kind}"),
      do: :submit,
      else: {:submit_and_approve, "auto"}
  end

  defp transition(:approve_direct, _kind, socket),
    do: {:submit_and_approve, socket.assigns.current_user.email}

  defp transition(:approve, _kind, socket), do: {:approve, socket.assigns.current_user.email}

  defp transition(action, _kind, _socket), do: action

  def bulk_void(socket, records, label, reload) do
    opts = [actor: socket.assigns[:actor], tenant: socket.assigns.tenant.id]
    count = Enum.count(records, &match?({:ok, _}, perform(&1, :void, opts)))
    socket |> put_flash(:success, "Voided #{count} #{label}(s)") |> reload.()
  end

  defp status(:submit), do: "submitted for approval"
  defp status(:void), do: "voided"
  defp status(:reject), do: "rejected"
  defp status(:send), do: "sent to customer"
  defp status(:accept), do: "marked as accepted"
  defp status(:expire), do: "marked as expired"
  defp status({action, _email}) when action in [:approve, :submit_and_approve], do: "approved"

  defp error_message(%Ash.Error.Invalid{} = error, {action, _email}, _label)
       when action in [:approve, :submit_and_approve], do: Exception.message(error)

  defp error_message(_reason, {_approval, _email}, label),
    do: "Failed to approve #{String.downcase(label)}"

  defp error_message(_reason, action, label), do: "Failed to #{action} #{String.downcase(label)}"

  defp perform(%Quote{} = quote, :send, opts), do: Procurement.send_quote(quote, opts)
  defp perform(%Quote{} = quote, :accept, opts), do: Procurement.accept_quote(quote, opts)
  defp perform(%Quote{} = quote, :expire, opts), do: Procurement.expire_quote(quote, opts)

  defp perform(record, :delete, opts),
    do: OrderDeletion.delete(record, opts)

  defp perform(record, {:submit_and_approve, email}, opts) do
    with {:ok, submitted} <- perform(record, :submit, opts),
         do: perform(submitted, {:approve, email}, opts)
  end

  defp perform(%resource{} = order, :submit, opts) when resource in [Quote, PurchaseOrder],
    do: Ash.update(order, %{}, [action: :submit_for_approval] ++ opts)

  defp perform(%resource{} = order, {:approve, email}, opts)
       when resource in [Quote, PurchaseOrder],
       do: Ash.update(order, %{approved_by: email}, [action: :approve] ++ opts)

  defp perform(%resource{} = order, action, opts)
       when resource in [Quote, PurchaseOrder] and action in [:reject, :void],
       do: Ash.update(order, %{}, [action: action] ++ opts)
end

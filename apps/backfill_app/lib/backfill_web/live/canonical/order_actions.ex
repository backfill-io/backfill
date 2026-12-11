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
    %{read: read, update: update} = order(kind)

    with {:ok, record} <- read.(id, opts) do
      attrs = Map.reject(attrs, fn {_field, value} -> is_nil(value) end)

      if map_size(attrs) == 0,
        do: {:ok, record},
        else: update.(record, attrs, opts)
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
    reload = fn -> order.read.(id, opts) end

    case reload.() do
      {:ok, record} ->
        transition = transition(action, kind, socket)

        result = perform(record, transition, opts)

        socket =
          case resolve_decision_conflict(result, action, reload) do
            :ok ->
              socket |> refresh.() |> put_flash(:success, "#{order.label} deleted")

            {:ok, updated} ->
              socket
              |> assign(order.selected, updated)
              |> refresh.()
              |> put_flash(:success, "#{order.label} #{status(transition)}")

            {:conflict, current} ->
              socket
              |> assign(order.selected, current)
              |> refresh.()
              |> put_flash(:error, conflict_message(order.label, current))

            {:error, _reason} ->
              put_flash(socket, :error, error_message(transition, order.label))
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
         action,
         reload
       )
       when action in [:submit, :approve, :approve_direct, :reject, :send, :accept, :expire] do
    with true <- Enum.any?(errors, &status_conflict?/1),
         {:ok, %{approval_status: status} = current}
         when status in [:pending_approval, :approved, :rejected, :void] <- reload.() do
      {:conflict, current}
    else
      _ -> result
    end
  end

  defp resolve_decision_conflict(result, _action, _reload), do: result

  defp conflict_message(_label, %Quote{status: :open}), do: "This quote was already sent."

  defp conflict_message(_label, %Quote{status: status}) when status in [:accepted, :expired],
    do: "This quote was already #{status}."

  defp conflict_message(label, %{approval_status: status}) do
    outcome =
      case status do
        :pending_approval -> "submitted for approval"
        :void -> "voided"
        decision -> decision
      end

    "This #{String.downcase(label)} was already #{outcome}."
  end

  defp status_conflict?(%Ash.Error.Changes.InvalidAttribute{field: field}),
    do: field in [:approval_status, :status]

  defp status_conflict?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp status_conflict?(_error), do: false

  defp order(:quote),
    do: %{
      label: "Quote",
      selected: :selected_quote,
      read: &Procurement.get_canonical_quote/2,
      update: &Procurement.update_quote/3
    }

  defp order(:purchase_order),
    do: %{
      label: "Purchase order",
      selected: :selected_po,
      read: &Procurement.get_canonical_purchase_order/2,
      update: &Procurement.update_purchase_order/3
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

  defp error_message({_approval, _email}, label),
    do: "Failed to approve #{String.downcase(label)}"

  defp error_message(action, label), do: "Failed to #{action} #{String.downcase(label)}"

  # An old Mark as Sent button must not reopen an accepted or expired quote.
  defp perform(%Quote{status: :draft} = quote, :send, opts),
    do: Procurement.send_quote(quote, opts)

  defp perform(%Quote{} = quote, :send, _opts), do: {:conflict, quote}
  defp perform(%Quote{} = quote, :accept, opts), do: Procurement.accept_quote(quote, opts)
  defp perform(%Quote{} = quote, :expire, opts), do: Procurement.expire_quote(quote, opts)

  defp perform(record, :delete, opts),
    do: OrderDeletion.delete(record, opts)

  defp perform(record, {:submit_and_approve, email}, opts),
    do: Procurement.submit_and_approve_order(record, email, opts)

  defp perform(record, :submit, opts), do: Procurement.submit_order(record, opts)

  defp perform(record, {:approve, email}, opts),
    do: Procurement.approve_order(record, email, opts)

  defp perform(%Quote{} = quote, :reject, opts), do: Procurement.reject_quote(quote, opts)
  defp perform(%Quote{} = quote, :void, opts), do: Procurement.void_quote(quote, opts)

  defp perform(%PurchaseOrder{} = order, :reject, opts),
    do: Procurement.reject_purchase_order(order, opts)

  defp perform(%PurchaseOrder{} = order, :void, opts),
    do: Procurement.void_purchase_order(order, opts)
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceLive.Actions do
  @moduledoc """
  Authenticated lifecycle and list-bulk command host for InvoiceLive.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.SettlementErrors

  def selected_invoice(socket) do
    tenant = socket.assigns.tenant

    with %{id: id, tenant_id: tenant_id} = selected <- socket.assigns[:selected_invoice],
         true <- tenant_id == tenant.id,
         {:ok, authorized} <-
           Finance.get_canonical_invoice(id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         true <- locator(selected) == locator(authorized) do
      {:ok, authorized}
    else
      _missing_or_mismatched -> {:error, :invoice_action_target_invalid}
    end
  end

  def perform(socket, invoice, action, success_message, failure_message, load_fn, opts \\ []) do
    tenant = socket.assigns.tenant

    case InvoiceWorkflow.perform_action(tenant, invoice, action,
           actor: socket.assigns[:actor],
           actor_provenance: lifecycle_provenance(socket, action)
         ) do
      {:ok, updated} ->
        socket =
          socket
          |> assign(:selected_invoice, updated)
          |> assign(:invoice_action_command_key, Ecto.UUID.generate())
          |> load_fn.()

        socket =
          case Keyword.get(opts, :clear_selection) do
            nil -> socket
            clear_fn -> clear_fn.(socket)
          end

        {:noreply, put_flash(socket, :success, success_message)}

      {:error, error} ->
        message =
          case {error, Keyword.get(opts, :show_invalid?, false)} do
            {%Ash.Error.Invalid{}, true} ->
              Exception.message(error)

            {_reason, _show_invalid?} ->
              SettlementErrors.message(error, failure_message)
          end

        {:noreply,
         socket
         |> refresh_failed_action(invoice, load_fn)
         |> put_flash(:error, message)}
    end
  end

  def post(socket, invoice, load_fn) do
    tenant = socket.assigns.tenant

    case InvoiceWorkflow.post(tenant, invoice,
           actor: socket.assigns[:actor],
           actor_provenance: lifecycle_provenance(socket, :post)
         ) do
      {:ok, approved} ->
        {:noreply,
         socket
         |> assign(:selected_invoice, approved)
         |> assign(:invoice_action_command_key, Ecto.UUID.generate())
         |> load_fn.()
         |> put_flash(:success, "Invoice posted")}

      {:error, error} ->
        {error, terminal?} =
          case error do
            {:invoice_post_command_terminal, _status, reason} -> {reason, true}
            reason -> {reason, false}
          end

        message =
          case error do
            %Ash.Error.Invalid{} -> Exception.message(error)
            _reason -> SettlementErrors.message(error, "Failed to post invoice")
          end

        socket = refresh_failed_action(socket, invoice, load_fn)

        socket =
          if terminal?,
            do: assign(socket, :invoice_action_command_key, Ecto.UUID.generate()),
            else: socket

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def execute_bulk(socket, records, action, message, load_fn) do
    route_action = if action == :mark_paid, do: :bulk_mark_paid, else: :bulk_void

    result =
      InvoiceWorkflow.perform_bulk_action(socket.assigns.tenant, records, action,
        actor: socket.assigns[:actor],
        actor_provenance: bulk_provenance(socket, route_action)
      )

    case result do
      {:ok, summary} ->
        success_message =
          String.replace(message, "%{count}", Integer.to_string(summary.success_count))

        {flash_kind, flash_message} =
          cond do
            summary.failure_count == 0 ->
              {:success, success_message}

            summary.success_count == 0 ->
              {:error, "No selected invoices were updated"}

            true ->
              {:error, "#{success_message}; #{summary.failure_count} failed"}
          end

        socket
        |> assign(:invoice_bulk_command_key, Ecto.UUID.generate())
        |> put_flash(flash_kind, flash_message)
        |> load_fn.()

      {:error, _reason} ->
        put_flash(socket, :error, "Failed to update selected invoices")
    end
  end

  defp lifecycle_provenance(socket, action) do
    command_key = socket.assigns.invoice_action_command_key

    DocumentFormHelpers.command_provenance(
      action,
      nil,
      command_key,
      "invoice:ui:lifecycle",
      "BackfillWeb.Canonical.InvoiceLive:#{action}"
    )
  end

  defp bulk_provenance(socket, action) do
    command_key = socket.assigns.invoice_bulk_command_key

    [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      idempotency_scope: "invoice:ui:bulk",
      executor_id: "BackfillWeb.Canonical.InvoiceLive:#{action}"
    ]
  end

  defp refresh_failed_action(socket, original, load_fn) do
    tenant = socket.assigns.tenant
    socket = load_fn.(socket)

    case Finance.get_canonical_invoice(original.id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, current} ->
        socket = assign(socket, :selected_invoice, current)

        if Map.take(current, [:approval_status, :payment_status]) ==
             Map.take(original, [:approval_status, :payment_status]) do
          socket
        else
          assign(socket, :invoice_action_command_key, Ecto.UUID.generate())
        end

      {:error, _reason} ->
        socket
        |> assign(:selected_invoice, nil)
        |> assign(:invoice_action_command_key, Ecto.UUID.generate())
    end
  end

  defp locator(invoice) do
    {
      invoice.tenant_id,
      invoice.connection_id,
      invoice.source_system,
      invoice.source_id
    }
  end
end

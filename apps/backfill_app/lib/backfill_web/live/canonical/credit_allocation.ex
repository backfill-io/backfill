# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.Canonical.CreditAllocation do
  @moduledoc "Shared allocation input handling for customer and vendor credits."

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, clear_flash: 2, put_flash: 3, push_navigate: 2]
  import BackfillWeb.Helpers.ListPage.Parsing, only: [parse_decimal: 1]

  alias Backfill.Finance.CreditList
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.SettlementErrors

  def mount(socket, kind, id, title, path) do
    tenant = socket.assigns.selected_tenant

    socket =
      assign(socket,
        tenant: tenant,
        kind: kind,
        page_title: title,
        credit: nil,
        party: nil,
        documents: [],
        allocations: %{},
        existing_applications: [],
        submitting: false,
        application_command_key: Ecto.UUID.generate()
      )

    socket = if connected?(socket), do: load_credit(socket, id, path), else: socket
    {:ok, socket, layout: false}
  end

  defp load_credit(socket, id, path) do
    opts = [tenant: socket.assigns.tenant.id, actor: socket.assigns[:actor]]

    case CreditList.fetch(socket.assigns.kind, id, opts) do
      {:ok, credit} ->
        socket |> assign(:party, CreditList.party(credit, opts)) |> load_documents(credit)

      {:error, _} ->
        label = if socket.assigns.kind == :customer, do: "Credit memo", else: "Vendor credit"
        socket |> put_flash(:error, "#{label} not found") |> push_navigate(to: path)
    end
  end

  defp load_documents(socket, credit) do
    opts = [tenant: socket.assigns.tenant.id, actor: socket.assigns.actor]

    assign(socket,
      credit: credit,
      documents: CreditList.open_documents(credit, opts),
      existing_applications: CreditList.applications(credit, opts)
    )
  end

  def removed(socket, {:ok, credit}) do
    {:noreply,
     socket
     |> load_documents(credit)
     |> assign(:application_command_key, Ecto.UUID.generate())
     |> put_flash(:success, "Credit application removed")}
  end

  def removed(socket, {:error, reason}) do
    message =
      SettlementErrors.message(reason, "Could not remove this credit. Refresh and try again.")

    {:noreply, put_flash(socket, :error, message)}
  end

  def auto_apply(socket) do
    {date, balance} =
      case socket.assigns.kind do
        :customer -> {& &1.document_date, &(&1.balance_due || &1.total_amount)}
        :vendor -> {& &1.bill_date, &(&1.amount_remaining || &1.total_amount)}
      end

    allocations =
      oldest_first(
        socket.assigns.documents,
        socket.assigns.credit.amount_remaining,
        date,
        balance
      )

    {:noreply, assign(socket, :allocations, allocations)}
  end

  def command_options(socket, action, scope, executor) do
    credit = socket.assigns.credit
    key = "#{socket.assigns.application_command_key}:#{action}:#{credit.id}"

    provenance =
      DocumentFormHelpers.command_provenance(
        action,
        credit.id,
        key,
        scope,
        "#{executor}:#{action}"
      )

    [actor: socket.assigns[:actor], actor_provenance: provenance]
  end

  def update(socket, document_id, value) do
    allocations = Map.delete(socket.assigns.allocations, document_id)
    socket = socket |> assign(:allocations, allocations) |> clear_flash(:error)

    case parse_decimal(value) do
      %Decimal{} = amount ->
        if Decimal.positive?(amount) do
          assign(
            socket,
            :allocations,
            Map.put(allocations, document_id, Decimal.to_string(amount))
          )
        else
          socket
        end

      nil when value in [nil, ""] ->
        socket

      nil ->
        put_flash(socket, :error, "Enter a valid, finite amount without separators")
    end
  end

  def toggle(socket, document_id, balance, remaining) do
    if Map.has_key?(socket.assigns.allocations, document_id) do
      update(socket, document_id, nil)
    else
      case parse_decimal(balance) do
        %Decimal{} = amount ->
          available = Decimal.sub(remaining, total_allocated(socket.assigns.allocations))
          update(socket, document_id, Decimal.min(available, amount))

        nil ->
          put_flash(socket, :error, "Enter a valid, finite amount without separators")
      end
    end
  end

  def oldest_first(documents, remaining, date, balance) do
    {allocations, _remaining} =
      documents
      |> Enum.sort_by(date)
      |> Enum.reduce_while({%{}, remaining}, fn document, {allocations, available} ->
        if Decimal.positive?(available) do
          amount = Decimal.min(available, balance.(document))

          {:cont,
           {Map.put(allocations, document.id, Decimal.to_string(amount)),
            Decimal.sub(available, amount)}}
        else
          {:halt, {allocations, available}}
        end
      end)

    allocations
  end

  def submitted(socket, target_key) do
    %{credit: credit, kind: kind, actor: actor, tenant: tenant} = socket.assigns

    # A total calculated from a stale form could undo another user's allocation.
    with {:ok, current} <- CreditList.fetch(kind, credit.id, tenant: tenant.id, actor: actor),
         true <- current.updated_at == credit.updated_at do
      {:ok, application_totals(socket, target_key)}
    else
      false -> {:error, :credit_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  # The form collects additional amounts. The workflows replace the total for
  # each submitted settlement and retain other targets. Legacy refunds are separate.
  defp application_totals(socket, target_key) do
    settled =
      for %{^target_key => id, edge_type: :settles, amount: amount} <-
            socket.assigns.existing_applications,
          into: %{},
          do: {id, amount}

    socket.assigns.allocations
    |> Map.reject(fn {_id, value} -> value in ["", "0", "0.00"] end)
    |> Map.new(fn {id, value} ->
      {id, Decimal.add(Map.get(settled, id, 0), Decimal.new(value))}
    end)
  end

  def finish(socket, {:ok, _credit}, path) do
    {:noreply,
     socket
     |> assign(:submitting, false)
     |> put_flash(:success, "Credit applied successfully")
     |> push_navigate(to: path)}
  end

  def finish(socket, {:error, reason}, _path) do
    message =
      case reason do
        :credit_changed ->
          "This credit changed. Refresh the page and review the current applications before trying again."

        code
        when code in [
               :allocation_exceeds_remaining,
               :credit_memo_allocation_exceeds_credit_memo,
               :vendor_credit_allocation_exceeds_vendor_credit
             ] ->
          "Total allocation exceeds available credit"

        _ ->
          SettlementErrors.message(
            reason,
            "Could not apply credit. Check the available credit and balance due, then try again."
          )
      end

    {:noreply, socket |> assign(:submitting, false) |> put_flash(:error, message)}
  end

  def total_allocated(allocations) do
    Enum.reduce(allocations, Decimal.new(0), fn {_id, value}, total ->
      Decimal.add(total, parse_decimal(value) || Decimal.new(0))
    end)
  end

  def allocation_status_class(allocations, available) do
    total = total_allocated(allocations)

    cond do
      Decimal.compare(total, 0) == :eq -> "text-base-content/60"
      Decimal.compare(total, available) == :gt -> "text-error"
      Decimal.compare(total, available) == :eq -> "text-success"
      true -> "text-warning"
    end
  end
end

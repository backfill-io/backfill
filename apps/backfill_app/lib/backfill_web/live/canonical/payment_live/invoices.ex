# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive.Invoices do
  @moduledoc """
  Invoice choices for a payment. The form keeps one page plus the allocation
  amounts keyed by invoice UUID, independent of the currently visible page.
  """

  import Phoenix.Component, only: [assign: 2, to_form: 1]

  alias Backfill.Domains.Finance
  alias BackfillWeb.Helpers.DocumentReference

  @page_size 50

  def load_new(socket, customer_id, invoice_id) do
    invoice_id = uuid(invoice_id)
    customer_id = uuid(customer_id) || invoice_customer(socket.assigns, invoice_id) || ""
    form = Map.put(socket.assigns.form.source, "customer_id", customer_id)

    socket =
      socket
      |> assign(
        form: to_form(form),
        selected_customer_id: customer_id,
        explicit_invoice_id: invoice_id
      )
      |> load_page()

    # A URL reference can move an eligible invoice to the front, never bypass eligibility.
    case Enum.find(socket.assigns.customer_invoices, &(&1.id == invoice_id)) do
      nil ->
        socket

      invoice ->
        amount = Decimal.to_string(invoice.available)

        assign(socket,
          allocations: %{invoice.id => amount},
          form: to_form(Map.put(form, "amount", amount))
        )
    end
  end

  @doc "Parse a text UUID without reinterpreting a 16-byte legacy source ID as a binary UUID."
  def uuid(value) do
    case Ecto.UUID.dump(value) do
      {:ok, _} -> String.downcase(value)
      :error -> nil
    end
  end

  defp invoice_customer(_assigns, nil), do: nil

  defp invoice_customer(assigns, id) do
    case Finance.get_canonical_invoice(id,
           tenant: assigns.tenant.id,
           actor: assigns.actor,
           query: [select: [:customer_id]]
         ) do
      {:ok, invoice} -> invoice.customer_id
      {:error, _} -> nil
    end
  end

  def change_page(socket, "next") when socket.assigns.more_invoices?,
    do: load_page(socket, socket.assigns.invoice_page + 1)

  def change_page(socket, "previous") when socket.assigns.invoice_page > 1,
    do: load_page(socket, socket.assigns.invoice_page - 1)

  def change_page(socket, _direction), do: socket

  def load_page(socket, number \\ 1) do
    socket = assign(socket, unavailable_invoice_ids: [])
    assigns = socket.assigns

    if valid_scope?(assigns) do
      priority_ids =
        List.wrap(assigns.explicit_invoice_id) ++ Map.keys(assigns.allocation_ids)

      page = [limit: @page_size, offset: (number - 1) * @page_size]
      result = invoices(assigns, [page: page], priority_ids)
      rows = Enum.map(result.results, &invoice_row(&1, assigns))

      if rows == [] and number > 1 do
        load_page(socket, 1)
      else
        assign(socket,
          customer_invoices: rows,
          invoice_page: number,
          more_invoices?: result.more?
        )
      end
    else
      assign(socket, customer_invoices: [], invoice_page: 1, more_invoices?: false)
    end
  end

  defp invoice_row(invoice, assigns) do
    invoice
    |> Map.take([:id, :document_number, :source_id, :document_date, :currency])
    |> Map.put(:available, available(invoice, assigns))
  end

  def auto_apply(assigns, amount) do
    if valid_scope?(assigns) and Decimal.positive?(amount) do
      assigns
      |> invoices(stream?: true, stream_options: [batch_size: @page_size])
      |> Stream.reject(&withdrawal_only?/1)
      |> Enum.reduce_while({%{}, amount}, &apply_to_invoice(&1, &2, assigns))
      |> elem(0)
    else
      %{}
    end
  end

  defp apply_to_invoice(invoice, {allocations, remaining}, assigns) do
    applied = Decimal.min(remaining, available(invoice, assigns))
    allocations = Map.put(allocations, invoice.id, Decimal.to_string(applied))
    remaining = Decimal.sub(remaining, applied)
    step = if Decimal.positive?(remaining), do: :cont, else: :halt
    {step, {allocations, remaining}}
  end

  def validate(%{allocations: allocations}, _params) when map_size(allocations) == 0, do: :ok

  def validate(assigns, params) do
    if valid_scope?(assigns) and params["customer_id"] == assigns.selected_customer_id and
         params["currency"] == assigns.tenant.functional_currency do
      validate_balances(assigns)
    else
      {:error, "The selected invoices must match the payment customer and company currency."}
    end
  end

  defp validate_balances(assigns) do
    ids = Map.keys(assigns.allocations)
    selected = invoices(assigns, query: [filter: [id: [in: ids]]], page: false)

    if length(selected) == length(ids) do
      Enum.find_value(selected, :ok, &over_allocated(&1, assigns))
    else
      {:unavailable, ids -- Enum.map(selected, & &1.id)}
    end
  end

  defp over_allocated(invoice, assigns) do
    amount = Map.fetch!(assigns.allocations, invoice.id)
    balance = available(invoice, assigns)

    if Decimal.gt?(Decimal.new(amount), balance) do
      name = DocumentReference.label(invoice, :invoice)
      {:error, "Cannot allocate #{amount} to invoice #{name} - only #{balance} is due"}
    end
  end

  defp valid_scope?(assigns) do
    assigns.form[:currency].value == assigns.tenant.functional_currency and
      not is_nil(uuid(assigns.selected_customer_id))
  end

  defp invoices(assigns, options, priority_ids \\ []) do
    Finance.list_payment_invoices!(
      %{
        customer_id: assigns.selected_customer_id,
        functional_currency: assigns.tenant.functional_currency,
        allocated_ids: Map.keys(assigns.original_allocations),
        priority_ids: priority_ids
      },
      Keyword.merge(options, tenant: assigns.tenant.id, actor: assigns.actor)
    )
  end

  # Historical applications on closed invoices may be reduced or removed only.
  defp withdrawal_only?(invoice) do
    invoice.approval_status not in [:draft, :approved] or invoice.payment_status == :uncollectible
  end

  # Replacing a payment releases its own applications, including on fully paid invoices.
  defp available(invoice, assigns) do
    original = Decimal.new(Map.get(assigns.original_allocations, invoice.id, "0"))

    due =
      if withdrawal_only?(invoice) or invoice.payment_status == :paid,
        do: Decimal.new(0),
        else: invoice.balance_due || invoice.total_amount

    Decimal.min(invoice.total_amount, Decimal.add(Decimal.max(due, 0), original))
  end
end

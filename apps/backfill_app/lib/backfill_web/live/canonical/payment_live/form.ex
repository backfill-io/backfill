# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive.Form do
  @moduledoc """
  Form event handlers, CRUD operations, and parsing helpers for PaymentLive.

  Public functions accept `(params, socket)` and return `{:noreply, socket}`.
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_navigate: 2]
  import Phoenix.Component, only: [assign: 3, to_form: 1]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Domains.{Document, Finance}
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Resources.CanonicalUtils
  alias BackfillWeb.Api.Payments.Params, as: PaymentApiParams
  alias BackfillWeb.Canonical.PaymentLive.Data
  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.SettlementErrors

  # ============================================================================
  # Form Event Handlers
  # ============================================================================

  def handle_validate(%{"payment" => params}, socket) do
    new_customer_id = params["customer_id"] || ""
    old_customer_id = socket.assigns.selected_customer_id || ""
    currency_changed? = params["currency"] != socket.assigns.form[:currency].value

    socket =
      if new_customer_id != old_customer_id or currency_changed? do
        socket
        |> assign(:form, to_form(params))
        |> assign(:selected_customer_id, new_customer_id)
        |> Data.load_customer_invoices(new_customer_id)
        |> assign(:selected_invoices, MapSet.new())
        |> assign(:allocations, %{})
      else
        socket
        |> assign(:form, to_form(params))
        |> assign(:selected_customer_id, new_customer_id)
      end

    {:noreply, socket}
  end

  def handle_save(%{"payment" => params} = all_params, socket) do
    allocations = socket.assigns.allocations
    deposit_account_id = socket.assigns.deposit_account_id
    customer_invoices = socket.assigns.customer_invoices

    over_allocated_invoice =
      find_over_allocated_invoice(
        allocations,
        socket.assigns.original_allocations,
        customer_invoices
      )

    cond do
      socket.assigns.unresolved_allocations? ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Cannot save because an existing invoice allocation could not be resolved."
         )}

      is_nil(deposit_account_id) or deposit_account_id == "" ->
        {:noreply, put_flash(socket, :error, "Deposit account is required")}

      is_nil(params["amount"]) or params["amount"] == "" ->
        {:noreply, put_flash(socket, :error, "Amount is required")}

      over_allocated_invoice != nil ->
        {invoice, allocated, balance} = over_allocated_invoice
        invoice_name = invoice.document_number || invoice.source_id

        {:noreply,
         put_flash(
           socket,
           :error,
           "Cannot allocate #{allocated} to invoice #{invoice_name} - only #{balance} is due"
         )}

      true ->
        socket = assign(socket, :submitting, true)

        actor = socket.assigns[:actor]

        result =
          case socket.assigns.form_mode do
            :new ->
              create_payment(
                socket.assigns.tenant,
                params,
                allocations,
                deposit_account_id,
                actor,
                socket.assigns.payment_form_command_key,
                socket.assigns.allocation_ids
              )

            :edit ->
              update_payment(
                socket.assigns.tenant,
                socket.assigns.selected_payment,
                params,
                allocations,
                deposit_account_id,
                actor,
                socket.assigns.payment_form_command_key,
                socket.assigns.allocation_ids
              )
          end

        handle_save_result(result, socket, all_params["save_action"])
    end
  end

  def handle_toggle_invoice(%{"invoice-id" => invoice_id, "amount" => amount}, socket) do
    selected = socket.assigns.selected_invoices
    allocations = socket.assigns.allocations

    {new_selected, new_allocations} =
      if MapSet.member?(selected, invoice_id) do
        {MapSet.delete(selected, invoice_id), Map.delete(allocations, invoice_id)}
      else
        {MapSet.put(selected, invoice_id), Map.put(allocations, invoice_id, amount)}
      end

    new_total = total_allocated(new_allocations)
    form_params = Map.put(socket.assigns.form.source, "amount", Decimal.to_string(new_total))

    {:noreply,
     socket
     |> assign(:selected_invoices, new_selected)
     |> assign(:allocations, new_allocations)
     |> assign(:form, to_form(form_params))}
  end

  def handle_update_allocation(%{"invoice-id" => invoice_id, "value" => value}, socket) do
    allocations = socket.assigns.allocations

    new_allocations =
      if value == "" || value == "0" || value == "0.00" do
        Map.delete(allocations, invoice_id)
      else
        Map.put(allocations, invoice_id, value)
      end

    new_total = total_allocated(new_allocations)
    form_params = Map.put(socket.assigns.form.source, "amount", Decimal.to_string(new_total))

    {:noreply,
     socket
     |> assign(:allocations, new_allocations)
     |> assign(:form, to_form(form_params))}
  end

  def handle_auto_apply(_params, socket) do
    payment_amount =
      CanonicalUtils.to_decimal(socket.assigns.form[:amount].value) || Decimal.new(0)

    invoices = socket.assigns.customer_invoices

    {allocations, selected, _remaining} =
      invoices
      |> Enum.sort_by(& &1.document_date)
      |> Enum.reduce({%{}, MapSet.new(), payment_amount}, fn invoice, {allocs, sel, remaining} ->
        if Decimal.gt?(remaining, Decimal.new(0)) do
          balance_due = Map.get(invoice, :balance_due) || invoice.total_amount
          to_apply = Decimal.min(remaining, balance_due)
          new_remaining = Decimal.sub(remaining, to_apply)

          {Map.put(allocs, invoice.id, Decimal.to_string(to_apply)), MapSet.put(sel, invoice.id),
           new_remaining}
        else
          {allocs, sel, remaining}
        end
      end)

    {:noreply,
     socket
     |> assign(:selected_invoices, selected)
     |> assign(:allocations, allocations)}
  end

  # ============================================================================
  # Allocation Helpers (public — used by templates)
  # ============================================================================

  def total_allocated(allocations) do
    allocations
    |> Map.values()
    |> Enum.reduce(Decimal.new(0), fn val, acc ->
      case CanonicalUtils.to_decimal(val) do
        nil -> acc
        decimal -> Decimal.add(acc, decimal)
      end
    end)
  end

  def unapplied_amount(allocations, payment_amount) do
    total = total_allocated(allocations)
    amount = CanonicalUtils.to_decimal(payment_amount) || Decimal.new(0)
    Decimal.sub(amount, total) |> Decimal.max(Decimal.new(0))
  end

  def allocation_status_class(allocations, payment_amount) do
    total = total_allocated(allocations)
    amount = CanonicalUtils.to_decimal(payment_amount) || Decimal.new(0)

    cond do
      Decimal.eq?(total, Decimal.new(0)) -> "text-base-content/60"
      Decimal.gt?(total, amount) -> "text-error"
      Decimal.eq?(total, amount) -> "text-success"
      true -> "text-warning"
    end
  end

  # ============================================================================
  # Form Data Helpers
  # ============================================================================

  def default_payment_form_data(currency) do
    %{
      "amount" => "",
      "currency" => currency,
      "payment_method" => "",
      "occurred_at" => Date.to_iso8601(Date.utc_today()),
      "customer_id" => "",
      "reference_number" => ""
    }
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp find_over_allocated_invoice(allocations, original_allocations, customer_invoices) do
    Enum.find_value(allocations, fn {invoice_id, allocated_str} ->
      invoice = Enum.find(customer_invoices, &(&1.id == invoice_id))

      if invoice do
        allocated = parse_allocation_amount(allocated_str)

        current_amount =
          original_allocations
          |> Map.get(invoice_id)
          |> parse_allocation_amount()

        balance_due =
          Decimal.add(
            Map.get(invoice, :balance_due) || invoice.total_amount,
            current_amount
          )

        if Decimal.gt?(allocated, balance_due) do
          {invoice, Decimal.to_string(allocated), Decimal.to_string(balance_due)}
        else
          nil
        end
      else
        nil
      end
    end)
  end

  defp parse_allocation_amount(nil), do: Decimal.new(0)
  defp parse_allocation_amount(""), do: Decimal.new(0)

  defp parse_allocation_amount(str) when is_binary(str) do
    case Decimal.parse(str) do
      {decimal, _} -> decimal
      :error -> Decimal.new(0)
    end
  end

  defp parse_allocation_amount(%Decimal{} = d), do: d

  defp handle_save_result(result, socket, save_action) do
    case result do
      {:ok, payment} ->
        socket =
          socket
          |> assign(:submitting, false)
          |> assign(:form_mode, nil)
          |> assign(:form, nil)
          |> put_flash(
            :info,
            if(socket.assigns.form_mode == :new, do: "Payment recorded", else: "Payment updated")
          )

        redirect_to =
          case save_action do
            "save" -> socket.assigns.return_to || ~p"/payments?id=#{payment.id}"
            _close -> socket.assigns.return_to || ~p"/payments"
          end

        {:noreply, push_navigate(socket, to: redirect_to)}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, SettlementErrors.message(reason, "Failed to save payment"))}
    end
  end

  defp create_payment(
         tenant,
         params,
         allocations,
         deposit_account_id,
         actor,
         command_key,
         allocation_ids
       ) do
    amount = CanonicalUtils.to_decimal(params["amount"])
    occurred_at = Parsing.parse_date(params["occurred_at"], as: :datetime)

    allocation_list = allocation_payloads(allocations, allocation_ids)
    allocation_map = allocation_metadata(allocation_list)

    payload =
      %{
        "amount" => amount && Decimal.to_string(amount),
        "currency" => params["currency"],
        "status" => "completed",
        "payment_method" => Parsing.presence(params["payment_method"]),
        "occurred_at" => occurred_at && DateTime.to_iso8601(occurred_at),
        "customer_id" => Parsing.presence(params["customer_id"]),
        "deposit_to_account_id" => Parsing.presence(deposit_account_id),
        "reference_number" => Parsing.presence(params["reference_number"]),
        "allocations" => allocation_list,
        "metadata" => %{
          "allocations" => allocation_map,
          "reference_number" => Parsing.presence(params["reference_number"])
        }
      }
      |> maybe_put_header_invoice(allocation_list)
      |> ConnectionDefaults.put_api_connection_id(tenant)

    with {:ok, %{document_id: id}} <-
           PaymentWorkflow.process(tenant, payload,
             actor: actor,
             actor_provenance: form_provenance(:create, nil, command_key),
             atomic_payment_application?: true,
             quarantine?: false
           ) do
      Finance.get_canonical_payment(id, tenant: tenant.id, actor: actor)
    end
  end

  defp update_payment(
         tenant,
         payment,
         params,
         allocations,
         deposit_account_id,
         actor,
         command_key,
         allocation_ids
       ) do
    amount = CanonicalUtils.to_decimal(params["amount"])
    occurred_at = Parsing.parse_date(params["occurred_at"], as: :datetime)
    allocation_list = allocation_payloads(allocations, allocation_ids)
    allocation_map = allocation_metadata(allocation_list)

    with {:ok, latest_version} <-
           Document.get_latest_document_version(payment.id, tenant: tenant.id, actor: actor) do
      payload =
        payment
        |> PaymentApiParams.normalize_update_payload(latest_version.payload || %{}, %{
          "amount" => amount && Decimal.to_string(amount),
          "currency" => params["currency"],
          "payment_method" => Parsing.presence(params["payment_method"]),
          "occurred_at" => occurred_at && DateTime.to_iso8601(occurred_at),
          "customer_id" => Parsing.presence(params["customer_id"]),
          "deposit_account_id" => Parsing.presence(deposit_account_id),
          "deposit_to_account_id" => Parsing.presence(deposit_account_id),
          "reference_number" => Parsing.presence(params["reference_number"]),
          "allocations" => allocation_list,
          "metadata" => %{
            "allocations" => allocation_map,
            "reference_number" => Parsing.presence(params["reference_number"])
          }
        })
        |> maybe_put_header_invoice(allocation_list)
        |> ConnectionDefaults.put_api_connection_id(tenant)

      case PaymentWorkflow.process(tenant, payload,
             actor: actor,
             actor_provenance: form_provenance(:update, payment.id, command_key),
             atomic_payment_application?: true,
             quarantine?: false
           ) do
        {:ok, %{document_id: id}} ->
          Finance.get_canonical_payment(id, tenant: tenant.id, actor: actor)

        error ->
          error
      end
    end
  end

  defp allocation_payloads(allocations, allocation_ids) do
    allocations
    |> Enum.flat_map(fn {invoice_id, amount} ->
      allocation_payload(invoice_id, amount, allocation_ids)
    end)
    |> Enum.sort_by(& &1["invoice_id"])
  end

  defp allocation_payload(invoice_id, amount, allocation_ids) do
    with %Decimal{} = decimal <- CanonicalUtils.to_decimal(amount),
         true <- Decimal.gt?(decimal, 0) do
      [
        %{
          "invoice_id" => invoice_id,
          "amount" => Decimal.to_string(decimal)
        }
        |> maybe_put("allocation_id", Map.get(allocation_ids, invoice_id))
      ]
    else
      _not_positive -> []
    end
  end

  defp allocation_metadata(allocation_list) do
    Map.new(allocation_list, &{&1["invoice_id"], &1["amount"]})
  end

  defp maybe_put_header_invoice(payload, [%{"invoice_id" => invoice_id}]),
    do: Map.put(payload, "invoice_id", invoice_id)

  defp maybe_put_header_invoice(payload, _allocations), do: Map.delete(payload, "invoice_id")

  defp form_provenance(action, target_document_id, command_key) do
    DocumentFormHelpers.command_provenance(
      action,
      target_document_id,
      command_key,
      "payment:ui:form",
      "BackfillWeb.Canonical.PaymentLive.Form:#{action}"
    )
  end

  defp maybe_put(map_or_keyword, _key, nil), do: map_or_keyword
  defp maybe_put(map, key, value) when is_map(map), do: Map.put(map, key, value)
  defp maybe_put(keyword, key, value) when is_list(keyword), do: Keyword.put(keyword, key, value)
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BillPaymentLive.Form do
  @moduledoc """
  Form helpers and rendering for bill payment create flow inside the details pane.
  """
  require Ash.Query

  import Phoenix.Component, only: [assign: 3, to_form: 1]
  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, push_navigate: 2]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Ash.Query
  alias Backfill.Domains.Procurement
  alias Backfill.Finance.DirectoryList
  alias Backfill.Inbound.Finance.BillPaymentWorkflow
  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.Form1099Field
  alias BackfillWeb.SettlementErrors

  def default_form_data(currency) do
    %{
      "vendor_id" => "",
      "bill_id" => "",
      "amount" => "",
      "currency" => currency,
      "payment_method" => "",
      "form_1099_type" => "",
      "payment_date" => Date.to_iso8601(Date.utc_today())
    }
  end

  def prepare_new(socket, bill_id) do
    socket =
      socket
      |> assign(
        :form,
        to_form(default_form_data(socket.assigns.selected_tenant.functional_currency))
      )
      |> assign(:selected_bill, nil)
      |> assign(:submitting, false)

    if bill_id in [nil, ""] or not connected?(socket) do
      socket
    else
      prefill_from_bill(socket, bill_id)
    end
  end

  def load_bills(socket) do
    tenant = socket.assigns.tenant

    bills =
      Backfill.Resources.Finance.VendorBill
      |> Query.for_read(:read, %{}, actor: socket.assigns[:actor], tenant: tenant.id)
      |> Query.filter(approval_status in [:draft, :approved] and payment_status != :paid)
      |> Query.sort(bill_date: :desc)
      |> Query.limit(100)
      |> Ash.read!()

    assign(socket, :bills, bills)
  end

  def handle_validate(%{"payment" => params}, socket) do
    {:noreply, assign(socket, :form, to_form(params))}
  end

  def handle_save(%{"payment" => params} = all_params, socket) do
    socket = assign(socket, :submitting, true)

    case create_payment(
           socket.assigns.tenant,
           params,
           socket.assigns[:actor],
           socket.assigns.bill_payment_form_command_key
         ) do
      {:ok, payment} ->
        socket =
          socket
          |> assign(:submitting, false)
          |> put_flash(:success, "Payment recorded successfully")

        case all_params["save_action"] do
          "save" -> {:noreply, push_navigate(socket, to: ~p"/bill-payments/#{payment.id}")}
          _ -> {:noreply, push_navigate(socket, to: ~p"/bill-payments")}
        end

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, SettlementErrors.message(reason, "Failed to record payment"))}
    end
  end

  def handle_vendor_selected(%{id: vendor_id}, socket) do
    form_data = current_form_data(socket) |> Map.put("vendor_id", vendor_id || "")
    {:noreply, assign(socket, :form, to_form(form_data))}
  end

  def handle_bill_selected(%{id: bill_id}, socket) do
    socket =
      if bill_id in [nil, ""] do
        form_data = current_form_data(socket) |> Map.put("bill_id", "")

        socket
        |> assign(:selected_bill, nil)
        |> assign(:form, to_form(form_data))
      else
        case Enum.find(socket.assigns.bills, &(to_string(&1.id) == bill_id)) do
          nil ->
            socket

          bill ->
            form_data =
              socket
              |> current_form_data()
              |> Map.put("bill_id", to_string(bill.id))
              |> Map.put("amount", bill.total_amount && Decimal.to_string(bill.total_amount))
              |> Map.put("currency", bill.currency)
              |> Map.put("vendor_id", vendor_uuid(socket, bill.vendor_id))

            socket
            |> assign(:selected_bill, bill)
            |> assign(:form, to_form(form_data))
        end
      end

    {:noreply, socket}
  end

  def draft_totals(form) do
    amount = parse_decimal(form[:amount].value) || Decimal.new(0)

    %{
      "subtotal" => amount,
      "total" => amount
    }
  end

  defp prefill_from_bill(socket, bill_id) do
    case Procurement.get_canonical_vendor_bill(bill_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, bill} ->
        form_data =
          socket
          |> current_form_data()
          |> Map.put("bill_id", to_string(bill.id))
          |> Map.put("amount", bill.total_amount && Decimal.to_string(bill.total_amount))
          |> Map.put("currency", bill.currency)
          |> Map.put("vendor_id", vendor_uuid(socket, bill.vendor_id))

        socket
        |> assign(:selected_bill, bill)
        |> assign(:form, to_form(form_data))

      {:error, _} ->
        socket
    end
  end

  defp create_payment(tenant, params, actor, command_key) do
    amount = parse_decimal(params["amount"])
    payment_date = Parsing.parse_date(params["payment_date"])

    payload = %{
      "vendor_id" => blank_to_nil(params["vendor_id"]),
      "bill_id" => blank_to_nil(params["bill_id"]),
      "amount" => if(amount, do: Decimal.to_string(amount)),
      "currency" => params["currency"],
      "payment_date" => if(payment_date, do: Date.to_iso8601(payment_date)),
      "payment_method" => blank_to_nil(params["payment_method"]),
      "status" => "completed"
    }

    payload = Map.merge(payload, Form1099Field.attributes(params))

    provenance = [
      surface: :ui,
      action: :create,
      idempotency_scope: "bill_payment:ui:form",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.BillPaymentLive.Form:create"
    ]

    case BillPaymentWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        Procurement.get_canonical_bill_payment(id, tenant: tenant.id, actor: actor)

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, errors}

      {:error, {:processing_failed, %{reason: reason}}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp current_form_data(socket) do
    form = socket.assigns.form

    cond do
      is_map(form.params) and map_size(form.params) > 0 -> form.params
      is_map(form.source) -> form.source
      true -> default_form_data(socket.assigns.selected_tenant.functional_currency)
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp vendor_uuid(socket, reference) do
    case DirectoryList.selected_party(
           :bill_vendor,
           socket.assigns.tenant.id,
           socket.assigns.actor,
           reference
         ) do
      nil -> ""
      vendor -> vendor.id
    end
  end

  defp parse_decimal(nil), do: nil
  defp parse_decimal(""), do: nil

  defp parse_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, _rest} -> decimal
      :error -> nil
    end
  end

  defp parse_decimal(value), do: value
end

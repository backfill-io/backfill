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
  alias BackfillWeb.Canonical.PaymentLive.Invoices
  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.SettlementErrors

  # ============================================================================
  # Form Event Handlers
  # ============================================================================

  def select_customer(socket, customer_id) do
    params = Map.put(socket.assigns.form.source, "customer_id", customer_id)
    handle_validate(%{"payment" => params}, socket)
  end

  def handle_validate(%{"payment" => params}, socket) do
    params = put_dimensions(params, socket.assigns.payment_dimensions)
    customer_id = params["customer_id"] || ""

    changed? =
      customer_id != socket.assigns.selected_customer_id or
        params["currency"] != socket.assigns.form[:currency].value

    socket =
      socket |> assign(:form, to_form(params)) |> assign(:selected_customer_id, customer_id)

    if changed? do
      {:noreply,
       socket
       |> assign(:allocations, %{})
       |> assign(:explicit_invoice_id, nil)
       |> Invoices.load_page()}
    else
      {:noreply, socket}
    end
  end

  def handle_save(%{"payment" => params} = all_params, socket) do
    case validate_payment(socket.assigns, params) do
      :ok ->
        params = put_dimensions(params, socket.assigns.payment_dimensions)
        save_payment(socket, params, all_params["save_action"])

      {:unavailable, ids} ->
        {:noreply, assign(socket, :unavailable_invoice_ids, ids)}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp put_dimensions(params, fields) do
    values = params["dimensions"]

    dimensions =
      for field <- fields,
          is_map(values),
          value <- [values[field.key]],
          is_binary(value) or is_boolean(value) or is_number(value),
          into: %{},
          do: {field.key, to_string(value)}

    Map.put(params, "dimensions", dimensions)
  end

  defp validate_payment(assigns, params) do
    cond do
      assigns.unresolved_allocations? ->
        {:error, "Cannot save because an existing invoice allocation could not be resolved."}

      match?(%{source_system: "bank_transaction"}, assigns[:selected_payment]) and
          is_nil(Parsing.presence(params["customer_id"])) ->
        {:error, "Select a customer for this bank payment."}

      assigns.deposit_account_id in [nil, ""] ->
        {:error, "Deposit account is required"}

      params["amount"] in [nil, ""] ->
        {:error, "Amount is required"}

      true ->
        Invoices.validate(assigns, params)
    end
  end

  defp save_payment(socket, params, save_action) do
    allocations = socket.assigns.allocations
    deposit_account_id = socket.assigns.deposit_account_id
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

    handle_save_result(result, socket, save_action)
  end

  def handle_toggle_invoice(%{"invoice-id" => id}, socket) do
    case Enum.find(socket.assigns.customer_invoices, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      invoice ->
        amount =
          if Map.has_key?(socket.assigns.allocations, id),
            do: "",
            else: Decimal.to_string(invoice.available)

        update_allocation(socket, id, amount)
    end
  end

  def handle_update_allocation(%{"invoice-id" => id, "value" => value}, socket) do
    if Enum.any?(socket.assigns.customer_invoices, &(&1.id == id)) do
      update_allocation(socket, id, value)
    else
      {:noreply, socket}
    end
  end

  defp update_allocation(socket, id, value) do
    allocations = socket.assigns.allocations

    allocations =
      with {:ok, amount} <- Decimal.cast(value),
           true <- Decimal.positive?(amount) and not Decimal.inf?(amount) do
        Map.put(allocations, id, Decimal.to_string(amount))
      else
        _ -> Map.delete(allocations, id)
      end

    amount = Decimal.to_string(total_allocated(allocations))
    form = to_form(Map.put(socket.assigns.form.source, "amount", amount))

    {:noreply, socket |> assign(:allocations, allocations) |> assign(:form, form)}
  end

  def handle_auto_apply(_params, socket) do
    amount = CanonicalUtils.to_decimal(socket.assigns.form[:amount].value) || Decimal.new(0)

    {:noreply,
     socket
     |> assign(:unavailable_invoice_ids, [])
     |> assign(:allocations, Invoices.auto_apply(socket.assigns, amount))}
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
            "save" -> socket.assigns.return_to || ~p"/payments/#{payment.id}"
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
        "dimensions" => params["dimensions"],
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
          "dimensions" =>
            merge_dimensions(latest_version.payload["dimensions"] || %{}, params["dimensions"]),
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

  # HTML inputs submit strings. Keep unchanged API values in their original JSON types.
  defp merge_dimensions(existing, submitted) do
    Map.merge(existing, submitted, fn
      _key, old, value when is_boolean(old) or is_number(old) ->
        if to_string(old) == value, do: old, else: value

      _key, _old, value ->
        value
    end)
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

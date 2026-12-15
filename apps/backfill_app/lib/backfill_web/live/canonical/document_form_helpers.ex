# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.Canonical.DocumentFormHelpers do
  @moduledoc """
  Shared handler and helper functions for canonical document LiveViews.

  ## Usage

  Handler functions (return `{:noreply, socket}`) are called via delegation:

      alias BackfillWeb.Live.Canonical.DocumentFormHelpers

      def handle_info({"item_selected", payload}, socket),
        do: DocumentFormHelpers.handle_item_selected(payload, socket)

  Helper functions are imported:

      import BackfillWeb.Live.Canonical.DocumentFormHelpers,
        only: [load_dimensions: 1, load_customer: 3, get_customer_name: 2, format_date: 1]
  """

  import Phoenix.Component, only: [assign: 2, assign: 3, to_form: 1]

  alias Backfill.{Actor, TokenSalts}
  alias Backfill.Dimension.Settings
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Ledger
  alias Backfill.Money.Currency
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Helpers.DimensionLoader
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.DocumentFormTotals

  @workflow_line_passthrough_fields ~w(
    sku discount_amount tax_code taxable_amount tax_rate tax_amount tax_status
    tax_exempt_reason account_id
  )
  @amount_includes_tax_values %{true => true, false => false, "true" => true, "false" => false}

  @doc "Returns capability-constrained currency choices for a LiveView or component assign map."
  def currency_options(assigns, historical) when is_map(assigns) do
    tenant =
      Map.get(assigns, :selected_tenant) ||
        Map.get(assigns, :tenant) ||
        Map.get(assigns, :current_tenant)

    case tenant do
      %{functional_currency: _currency, currency_capability: _capability} ->
        Currency.options(tenant, historical)

      _tenant ->
        case Currency.normalize_code(historical) do
          {:ok, code} -> [{code, code}]
          {:error, _error} -> []
        end
    end
  end

  # ============================================================================
  # Handler Functions (return {:noreply, socket})
  # ============================================================================

  @doc """
  Handles item selection from a SearchableSelect for line items.

  Options:
    - `:overwrite_description` - when `false`, only sets description if blank (default: `true`)
    - `:overwrite_rate` - when `true`, replaces existing rate even if user typed one (default: `false`)
  """
  def handle_item_selected(payload, socket, opts \\ [])

  def handle_item_selected(%{id: item_id, transaction_id: index_str}, socket, opts) do
    index = String.to_integer(index_str)

    socket =
      if item_id && item_id != "" do
        item = Enum.find(socket.assigns.items, &(&1.id == item_id))

        if item do
          line_items =
            socket.assigns.line_items
            |> List.update_at(index, &apply_item_to_line(&1, item, opts))
            |> LineItemsEditor.ensure_trailing_empty_line()

          assign(socket, :line_items, line_items)
        else
          socket
        end
      else
        line_items =
          List.update_at(socket.assigns.line_items, index, fn line ->
            line
            |> Map.put("item_id", nil)
            |> maybe_set_account(nil, Keyword.get(opts, :account_field))
          end)

        assign(socket, :line_items, line_items)
      end

    {:noreply, socket}
  end

  @doc """
  Applies an `Item`'s fields (id, description, unit_price) to a form line map.

  Shared by `handle_item_selected/3` (user picks an existing item) and
  item-creation flows so both paths prefill the same fields.

  Options:
    - `:overwrite_description` - default `true`
    - `:overwrite_rate` - default `false` (never clobber a user-typed rate)
  """
  def apply_item_to_line(line, item, opts \\ []) do
    overwrite_description = Keyword.get(opts, :overwrite_description, true)
    overwrite_rate = Keyword.get(opts, :overwrite_rate, false)
    account_field = Keyword.get(opts, :account_field)

    line
    |> Map.put("item_id", item.id)
    |> maybe_set_description(item, overwrite_description)
    |> maybe_set_rate(item, overwrite_rate)
    |> maybe_set_account(item, account_field)
  end

  defp maybe_set_account(line, _item, nil), do: line

  defp maybe_set_account(line, nil, _account_field),
    do: Map.put(line, "account_id", nil)

  defp maybe_set_account(line, item, account_field),
    do: Map.put(line, "account_id", Map.get(item, account_field))

  defp maybe_set_description(line, item, true = _overwrite) do
    Map.put(line, "description", item.description || item.name)
  end

  defp maybe_set_description(line, item, false = _overwrite) do
    if (line["description"] || "") == "" do
      Map.put(line, "description", item.description || item.name)
    else
      line
    end
  end

  defp maybe_set_rate(line, %{unit_price: nil}, _overwrite), do: line
  defp maybe_set_rate(line, %{unit_price: %Decimal{} = price}, true), do: put_rate(line, price)

  defp maybe_set_rate(line, %{unit_price: %Decimal{} = price}, false) do
    if blank_rate?(line["rate"]), do: put_rate(line, price), else: line
  end

  defp maybe_set_rate(line, _item, _overwrite), do: line

  defp put_rate(line, %Decimal{} = price), do: Map.put(line, "rate", Decimal.to_string(price))

  defp blank_rate?(nil), do: true
  defp blank_rate?(""), do: true
  defp blank_rate?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_rate?(_), do: false

  defguard is_dimension_selection(event)
           when event in ~w(header_class_selected header_location_selected line_class_selected line_location_selected)

  def select_dimension("header_class_selected", %{id: id}, socket),
    do: {:noreply, assign(socket, :dimension_class, Parsing.presence(id))}

  def select_dimension("header_location_selected", %{id: id}, socket),
    do: {:noreply, assign(socket, :dimension_location, Parsing.presence(id))}

  def select_dimension(event, %{id: id, transaction_id: index}, socket)
      when event in ["line_class_selected", "line_location_selected"] do
    field = if event == "line_class_selected", do: "class", else: "location"

    lines =
      List.update_at(socket.assigns.line_items, String.to_integer(index), fn line ->
        dimensions = Map.get(line, "dimensions", %{})

        dimensions =
          if id == "", do: Map.delete(dimensions, field), else: Map.put(dimensions, field, id)

        Map.put(line, "dimensions", dimensions)
      end)

    {:noreply, assign(socket, :line_items, lines)}
  end

  @doc "Handles customer selection from a form SearchableSelect."
  def handle_form_customer_selected(%{id: id}, socket) do
    {:noreply, put_form_field(socket, "customer_id", id || "")}
  end

  @doc "Handles vendor selection from a form SearchableSelect."
  def handle_form_vendor_selected(%{id: id}, socket) do
    {:noreply, put_form_field(socket, "vendor_id", id || "")}
  end

  @doc "Opens the shared party creator pane from a SearchableSelect add-new action."
  def open_party_creator(payload, socket) do
    PartyCreatorPane.open(socket,
      party_type: payload.party_type,
      context: payload,
      default_name: Map.get(payload, :search, "")
    )

    {:noreply, socket}
  end

  # ============================================================================
  # Helper Functions (for import)
  # ============================================================================

  @doc "Restore the signed command only for the same actor, tenant, editor action and selected document."
  @recovery_forms [
    bill_payment_form_command:
      {:bill_payment_form_command_key, :bill_payment_form_command_token, "Bill payment"},
    credit_memo_form_command:
      {:credit_form_command_key, :credit_form_command_token, "Credit memo"},
    deposit_form_command: {:deposit_form_command_key, :deposit_form_command_token, "Deposit"},
    invoice_form_command: {:invoice_command_key, :invoice_command_token, "Invoice"},
    payment_form_command: {:payment_form_command_key, :payment_form_command_token, "Payment"},
    refund_receipt_form_command:
      {:refund_receipt_form_command_key, :refund_receipt_form_command_token, "Refund receipt"},
    sales_receipt_form_command:
      {:sales_receipt_form_command_key, :sales_receipt_form_command_token, "Sales receipt"},
    vendor_bill_form_command:
      {:vendor_bill_form_command_key, :vendor_bill_form_command_token, "Vendor bill"},
    vendor_credit_form_command:
      {:credit_form_command_key, :credit_form_command_token, "Vendor credit"}
  ]

  def assign_form_command(socket, target_id, salt) do
    {key_assign, token_assign, _label} = Keyword.fetch!(@recovery_forms, salt)
    assigns = socket.assigns

    assign(
      socket,
      token_assign,
      sign_form_command(
        assigns,
        assigns.selected_tenant.id,
        target_id,
        Map.fetch!(assigns, key_assign),
        salt
      )
    )
  end

  def command_provenance(action, id, key, scope, executor) do
    [
      surface: :ui,
      action: action,
      target_document_id: id,
      idempotency_scope: scope,
      idempotency_key: key,
      correlation_id: key,
      executor_id: executor
    ]
    |> Enum.reject(fn {_field, value} -> is_nil(value) end)
  end

  def recover_form(socket, params, salt, validate) do
    {key_assign, token_assign, label} = Keyword.fetch!(@recovery_forms, salt)
    token = params["_#{salt}"]

    case recover_command(socket, token, TokenSalts.salt!(salt), key_assign, token_assign) do
      {:ok, recovered} ->
        validate.(params, recovered)

      :error when salt == :invoice_form_command ->
        socket
        |> assign(:errors, %{base: "Invoice form session could not be recovered"})
        |> reject_form_recovery(label)

      :error ->
        reject_form_recovery(socket, label)
    end
  end

  def recover_command(_socket, token, _salt, _key_assign, _token_assign)
      when not is_binary(token), do: :error

  def recover_command(socket, token, salt, key_assign, token_assign) do
    assigns = socket.assigns

    expected = %{
      "action" => Atom.to_string(assigns.live_action),
      "actor_id" => Actor.user_id(assigns[:actor]),
      "target_document_id" => assigns[:selected_id],
      "tenant_id" => assigns.tenant.id
    }

    with {:ok, %{"command_key" => key} = claims} <-
           Phoenix.Token.verify(BackfillWeb.Endpoint, salt, token, max_age: 86_400),
         true <- Map.delete(claims, "command_key") == expected,
         {:ok, _uuid} <- Ecto.UUID.cast(key) do
      {:ok, socket |> assign(key_assign, key) |> assign(token_assign, token)}
    else
      _ -> :error
    end
  end

  def reject_form_recovery(socket, document_name) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       "#{document_name} form session could not be recovered. Reload and try again."
     )}
  end

  def sign_form_command(assigns, tenant_id, target_id, key, salt) do
    claims = %{
      "action" => Atom.to_string(assigns.live_action),
      "actor_id" => Actor.user_id(assigns[:actor]),
      "command_key" => key,
      "target_document_id" => target_id,
      "tenant_id" => tenant_id
    }

    Phoenix.Token.sign(BackfillWeb.Endpoint, TokenSalts.salt!(salt), claims)
  end

  @doc "Starts a fresh command when a patch opens a different credit editor."
  def prepare_credit_editor(socket, target_id, salt) do
    assigns = socket.assigns
    action = assigns.live_action

    if action in [:new, :edit] and {action, target_id} != {assigns.form_mode, assigns.selected_id} do
      key = Ecto.UUID.generate()

      socket
      |> assign(:credit_form_command_key, key)
      |> assign(
        :credit_form_command_token,
        sign_form_command(assigns, assigns.tenant.id, target_id, key, salt)
      )
      |> assign(:dimension_class, nil)
      |> assign(:dimension_location, nil)
      |> assign(:line_column_picker_open, false)
      |> DocumentFormTotals.reset()
    else
      socket
    end
  end

  @doc "Reads current editor choices when a connected new or edit route opens."
  def load_editor_options(socket, loader) do
    if Phoenix.LiveView.connected?(socket) and socket.assigns.live_action in [:new, :edit],
      do: loader.(socket),
      else: socket
  end

  def load_item_and_dimension_options(socket),
    do: socket |> load_active_items() |> load_dimensions()

  @doc "Returns the header dimensions in canonical document payload format."
  def header_dimensions(%{dimension_class: class, dimension_location: location}) do
    Map.new(
      for {key, value} <- [{"class", class}, {"location", location}], value, do: {key, value}
    )
  end

  def header_dimensions(_assigns), do: %{}

  @doc "Loads the current tenant's active catalog for document editors."
  def load_active_items(socket) do
    items =
      Finance.list_canonical_items!(
        query: [filter: [active: true], sort: [name: :asc]],
        tenant: socket.assigns.tenant.id,
        actor: socket.assigns[:actor]
      )

    assign(socket, :items, items)
  end

  @doc "Loads classes, locations, and dimension settings for a tenant."
  def load_dimensions(socket) do
    socket |> refresh_dimension_options() |> assign(dimension_class: nil, dimension_location: nil)
  end

  def refresh_dimension_options(socket) do
    tenant = socket.assigns.tenant

    {classes, locations} =
      DimensionLoader.load_classes_and_locations(tenant, actor: socket.assigns[:actor])

    socket
    |> assign(:classes, classes)
    |> assign(:locations, locations)
    |> assign(:dimensions_per_line, Settings.per_line?(tenant))
  end

  @doc "Loads a customer by ID using the Finance domain."
  def load_customer(nil, _tenant_id, _actor), do: nil
  def load_customer("", _tenant_id, _actor), do: nil

  def load_customer(customer_id, tenant_id, actor) do
    case Finance.get_canonical_customer(customer_id, tenant: tenant_id, actor: actor) do
      {:ok, customer} -> customer
      _ -> nil
    end
  end

  def load_vendor(id, _tenant_id, _actor) when id in [nil, ""], do: nil

  def load_vendor(id, tenant_id, actor) do
    case Ledger.get_canonical_vendor(id, tenant: tenant_id, actor: actor) do
      {:ok, vendor} -> vendor
      _ -> nil
    end
  end

  @doc "Resolves a customer display name from a record with `:customer_id` and a list of customers."
  def get_customer_name(%{customer_id: id}, customers), do: party_name(id, customers)
  def get_customer_name(_, _), do: "-"
  def get_vendor_name(%{vendor_id: id}, vendors), do: party_name(id, vendors)
  def get_vendor_name(_, _), do: "-"

  defp party_name(id, parties) when is_binary(id) do
    case Enum.find(parties, &(&1.id == id)) do
      nil -> Formatting.truncate_id(id)
      party -> party.name || Formatting.truncate_id(id)
    end
  end

  defp party_name(_, _), do: "-"

  @doc "Formats a date for display. Returns `\"-\"` for nil."
  def format_date(nil), do: "-"
  def format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d, %Y")
  def format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  def format_date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  def format_date(_), do: "-"

  @doc "Convert the grid's hidden tax flag to a boolean, preserving an unset value."
  def amount_includes_tax(line),
    do: Map.get(@amount_includes_tax_values, line["amount_includes_tax"])

  @doc "Builds priced product line attributes for versioned quote and order forms."
  def product_lines(lines, currency, build_line) do
    lines
    |> DocumentFormTotals.normalize_line_taxes(nil)
    |> Enum.with_index(1)
    |> Enum.map(fn {line, idx} ->
      attrs = %{
        line_number: idx,
        line_ref: "line_#{idx}",
        line_type: :product,
        description: line["description"],
        amount: LineItemsEditor.calculate_line_amount(line),
        currency: currency,
        quantity: LineItemsEditor.parse_decimal(line["quantity"], Decimal.new(1)),
        unit_amount: LineItemsEditor.parse_decimal(line["rate"]),
        sku: line["sku"],
        product_id: line["item_id"],
        discount_amount: LineItemsEditor.parse_decimal(line["discount_amount"]),
        tax_code: line["tax_code"],
        taxable_amount: LineItemsEditor.parse_decimal(line["taxable_amount"]),
        tax_rate: LineItemsEditor.parse_decimal(line["tax_rate"]),
        tax_amount: LineItemsEditor.parse_decimal(line["tax_amount"]),
        tax_status: line["tax_status"],
        tax_exempt_reason: line["tax_exempt_reason"],
        amount_includes_tax: amount_includes_tax(line) || false,
        tax_details: line["tax_details"] || [],
        metadata: %{}
      }

      build_line.(attrs, line)
    end)
  end

  def order_header(params, lines) do
    %{
      document_number: Parsing.presence(params["document_number"]),
      currency: params["currency"],
      issued_at: midnight_utc(params["issued_at"]),
      total_amount:
        Parsing.parse_decimal(params["total_amount"]) || LineItemsEditor.calculate_total(lines)
    }
  end

  def midnight_utc(value), do: Parsing.parse_date(value, as: :datetime)

  def order_payload(params, lines, assigns) do
    header = order_header(params, lines)

    %{
      "document_number" => header.document_number,
      "currency" => header.currency,
      "issued_at" => header.issued_at && DateTime.to_iso8601(header.issued_at),
      "total_amount" => header.total_amount && Decimal.to_string(header.total_amount),
      "source_system" => "manual",
      "status" => "draft",
      "lines" => build_workflow_line_payloads(lines),
      "dimensions" => header_dimensions(assigns)
    }
  end

  @doc """
  Builds generic workflow payload line maps from UI line-item params.

  These maps match the canonical `payload.lines` contract used by
  quote-like document workflows.
  """
  def build_workflow_line_payloads(lines, identity \\ :line_ref) do
    lines
    |> DocumentFormTotals.normalize_line_taxes(nil)
    |> Enum.with_index(1)
    |> Enum.map(fn {line, idx} ->
      passthrough =
        line
        |> Map.take(@workflow_line_passthrough_fields)
        |> Map.new(fn {key, value} -> {key, Parsing.presence(value)} end)

      %{
        "line_type" => "product",
        "description" => Parsing.presence(line["description"]),
        "amount" => decimal_to_string(LineItemsEditor.calculate_line_amount(line)),
        "quantity" =>
          decimal_to_string(LineItemsEditor.parse_decimal(line["quantity"], Decimal.new(1))),
        "unit_amount" =>
          decimal_to_string(LineItemsEditor.parse_decimal(line["unit_amount"] || line["rate"])),
        "product_id" => Parsing.presence(line["item_id"] || line["product_id"]),
        "amount_includes_tax" => amount_includes_tax(line),
        "tax_details" =>
          if(is_list(line["tax_details"]) and line["tax_details"] != [],
            do: line["tax_details"]
          ),
        "dimensions" =>
          if(is_map(line["dimensions"]) and map_size(line["dimensions"]) > 0,
            do: line["dimensions"]
          )
      }
      |> Map.merge(workflow_line_identity(identity, line, idx))
      |> Map.merge(passthrough)
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
    end)
  end

  defp workflow_line_identity(:line_ref, _line, index), do: %{"line_ref" => "line_#{index}"}

  defp workflow_line_identity(:line_key, line, _index),
    do: %{"line_key" => Map.fetch!(line, "line_key")}

  defp workflow_line_identity(:credit_line, line, _index),
    do: Map.take(line, ["line_key", "line_ref"])

  @doc "Updates a `to_form/1`-backed map form field in-place."
  def put_form_field(socket, field, value) do
    current =
      cond do
        is_map(socket.assigns.form.source) -> socket.assigns.form.source
        is_map(socket.assigns.form.params) -> socket.assigns.form.params
        true -> %{}
      end

    assign(socket, :form, to_form(Map.put(current, field, value)))
  end

  defp decimal_to_string(nil), do: nil
  defp decimal_to_string(%Decimal{} = value), do: Decimal.to_string(value)
  defp decimal_to_string(value), do: to_string(value)
end

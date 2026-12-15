# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditLive.FromBill do
  @moduledoc "Prepares a credit against one authorized bill, with optional itemized amounts."

  import Phoenix.Component, only: [assign: 2, to_form: 1]
  import BackfillWeb.Helpers.ListPage.Parsing, only: [parse_decimal: 1, presence: 1]

  alias Backfill.ApprovalSettings
  alias Backfill.Domains.{Document, Platform, Procurement}
  alias Backfill.Finance.DirectoryList
  alias Backfill.Money.Currency
  alias Backfill.NavVisibility
  alias Backfill.Permissions
  alias Backfill.Policies.AccountResolver
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Live.Canonical.{DocumentEditor, DocumentFormHelpers, DocumentLineItems}

  def step(currency),
    do: Currency.minor_units_to_major!(1, currency) |> Decimal.to_string(:normal)

  def eligible?(bill, tenant, actor) do
    bill.approval_status == :approved and bill.payment_status in [nil, :unpaid, :partially_paid] and
      Decimal.positive?(balance(bill)) and match?({:ok, _}, Currency.exponent(bill.currency)) and
      NavVisibility.visible?(tenant.nav_visibility, "vendor_credits") and
      Permissions.permitted_in_tenant?(actor, tenant.id, "finance:write")
  end

  defp balance(bill),
    do: bill.amount_remaining || Decimal.sub(bill.total_amount, bill.amount_paid || 0)

  def open(socket, id) do
    %{tenant: tenant, actor: actor, items: items} = socket.assigns
    opts = [tenant: tenant.id, actor: actor]

    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, bill} <- Procurement.get_canonical_vendor_bill(id, opts),
         true <- eligible?(bill, tenant, actor),
         %{name: name} <- DocumentFormHelpers.load_vendor(bill.vendor_id, tenant.id, actor),
         {:ok, detail} <- Document.load_document_detail(id, %{include_related?: false}, opts) do
      accounts = DirectoryList.active_accounts!(tenant.id, actor)
      lines = credit_lines(detail, accounts, items)
      simple = simple_line(lines)

      source = %{
        bill: bill,
        vendor_name: name,
        balance: balance(bill),
        dimensions: detail.payload["dimensions"] || %{},
        simple: simple,
        account_name:
          simple && Enum.find_value(accounts, &(&1.id == simple["account_id"] && &1.name)),
        draft?: ApprovalSettings.requires_approval?(tenant, "finance.vendor_credit")
      }

      {:ok,
       assign(socket,
         bill_credit: source,
         selected_id: bill.id,
         form: to_form(%{"amount" => "", "description" => "", "currency" => bill.currency}),
         account_options: AccountOptions.hierarchical_account_options(accounts),
         line_items: DocumentLineItems.identify_lines(lines),
         detailed_credit?: is_nil(simple),
         credit_error: nil
       )}
    else
      _ -> :error
    end
  end

  # Carry the bill's accounting choices forward without copying prices, quantities,
  # discounts or calculated tax from the original purchase into a partial credit.
  def credit_lines(detail, accounts, items) do
    slots = Map.new(accounts, &{&1.slot, &1.id})
    active = MapSet.new(accounts, & &1.id)
    by_source = for item <- items, item.source_id, into: %{}, do: {item.source_id, item}
    item_cache = Map.merge(by_source, Map.new(items, &{&1.id, &1}))
    rows = source_lines(detail)

    Enum.map(if(rows == [], do: [%{}], else: rows), fn line ->
      item = item_cache[line["item_id"]]
      account = line_account(line, slots, item_cache)

      LineItemsEditor.initial_line_item()
      |> Map.merge(Map.take(line, ~w(description dimensions)))
      |> Map.put("item_id", item && item.id)
      |> Map.put("account_id", if(MapSet.member?(active, account), do: account))
    end)
  end

  defp source_lines(%{lines: [], payload: payload}) do
    for line <- payload["lines"] || payload["line_items"] || [],
        expense?(line["line_type"], line["metadata"]) do
      DocumentLineItems.to_form_line_from_payload(line) |> Map.put("line_type", line["line_type"])
    end
  end

  defp source_lines(%{lines: lines}) do
    for line <- lines, expense?(line.line_type, line.dimensions["metadata"]) do
      DocumentLineItems.to_form_line_from_document_line(line, :accounting)
      |> Map.put("line_type", line.line_type)
    end
  end

  defp expense?(type, metadata) do
    metadata["calculation_owned"] != true and
      type in [nil, "expense", "inventory", "item", "line_item", "product", "service", "shipping"]
  end

  defp line_account(line, slots, items) do
    {role, slot} =
      case line["line_type"] do
        "inventory" -> {:asset, "inventory"}
        "shipping" -> {:expense, "shipping_cost"}
        _ -> {:expense, "expense"}
      end

    # An unavailable product may have used a different account when the bill posted.
    # Ask the user to choose instead of silently substituting the expense default.
    fallback =
      if line["item_id"] in [nil, ""] or Map.has_key?(items, line["item_id"]),
        do: slots[slot] || slots["expense"]

    AccountResolver.resolve(line, role, fallback, item_cache: items)
  end

  def simple_line(lines) do
    case Enum.uniq_by(lines, &Map.take(&1, ~w(account_id dimensions))) do
      [%{"account_id" => id} = line] when is_binary(id) and id != "" ->
        Map.take(line, ~w(account_id dimensions))

      _ ->
        nil
    end
  end

  def validate(socket, %{"vendor_credit" => params} = all) do
    fields = Map.merge(socket.assigns.form.params, Map.take(params, ~w(amount description)))
    socket = assign(socket, form: to_form(fields), credit_error: nil)

    cond do
      not socket.assigns.detailed_credit? and params["mode"] != "detailed" ->
        {:noreply, socket}

      valid_numbers?(all["lines"]) ->
        socket
        |> assign(detailed_credit?: true)
        |> DocumentEditor.validate_lines(all, &DocumentLineItems.identify_lines/1)

      true ->
        {:noreply, assign(socket, credit_error: "Check the numbers in the credit lines.")}
    end
  end

  def toggle(%{assigns: %{bill_credit: %{simple: nil}}} = socket), do: socket

  def toggle(socket) do
    %{detailed_credit?: detailed?, line_items: lines, form: form} = socket.assigns

    if detailed? do
      total = LineItemsEditor.calculate_total(lines)
      value = if Decimal.positive?(total), do: Decimal.to_string(total, :normal), else: ""

      socket
      |> DocumentFormHelpers.put_form_field("amount", value)
      |> assign(detailed_credit?: false, credit_error: nil)
    else
      lines =
        case Enum.reject(lines, &LineItemsEditor.line_blank?/1) do
          [line] -> [Map.put(line, "amount", form[:amount].value)]
          _ -> lines
        end

      assign(socket, detailed_credit?: true, line_items: lines, credit_error: nil)
    end
  end

  def remaining(%{bill_credit: %{draft?: true}}), do: nil

  def remaining(assigns) do
    amount =
      if assigns.detailed_credit?,
        do: LineItemsEditor.calculate_total(assigns.line_items),
        else: parse_decimal(assigns.form[:amount].value)

    if check_amount(amount, assigns.bill_credit) == :ok,
      do: Decimal.sub(assigns.bill_credit.balance, amount)
  end

  def command(assigns, %{"vendor_credit" => params} = all) do
    source = assigns.bill_credit
    reason = presence(params["description"])

    with {:ok, lines} <- submitted_lines(assigns, all, reason),
         total = LineItemsEditor.calculate_total(lines),
         :ok <- check_amount(total, source),
         {:ok, bill} <- current_bill(assigns, source) do
      date = Date.to_iso8601(Date.utc_today())

      payload = %{
        "credit_id" => "manual-#{assigns.credit_form_command_key}",
        "vendor_id" => bill.vendor_id,
        "vendor_name" => source.vendor_name,
        "bill_id" => bill.id,
        "subsidiary_id" => bill.subsidiary_id,
        "applied_document_currency" => bill.currency,
        "currency" => bill.currency,
        "approval_status" => if(source.draft?, do: "draft", else: "approved"),
        "credit_date" => date,
        "document_date" => date,
        "effective_date" => date,
        "description" => reason,
        "total_amount" => Decimal.to_string(total, :normal),
        "dimensions" => source.dimensions,
        "lines" => DocumentFormHelpers.build_workflow_line_payloads(lines, :credit_line)
      }

      {:ok, payload, if(source.draft?, do: [], else: [apply_to_bill: bill])}
    end
  end

  defp current_bill(%{tenant: tenant, actor: actor}, source) do
    opts = [tenant: tenant.id, actor: actor]

    with {:ok, current} <- Platform.get_tenant(tenant.id, opts),
         true <-
           ApprovalSettings.requires_approval?(current, "finance.vendor_credit") == source.draft?,
         {:ok, bill} <- Procurement.get_canonical_vendor_bill(source.bill.id, opts),
         true <- bill.updated_at == source.bill.updated_at and eligible?(bill, current, actor) do
      {:ok, bill}
    else
      _ ->
        {:error,
         "The bill or approval settings have changed. Reopen the bill before creating a credit."}
    end
  end

  defp submitted_lines(%{detailed_credit?: false, bill_credit: source}, params, reason) do
    amount = parse_decimal(params["vendor_credit"]["amount"])

    with :ok <- check_amount(amount, source) do
      value = Decimal.to_string(amount, :normal)

      line =
        Map.merge(source.simple, %{
          "line_key" => "adjustment",
          "line_ref" => "adjustment",
          "description" => reason,
          "quantity" => "1",
          "rate" => value,
          "amount" => value
        })

      {:ok, [line]}
    end
  end

  defp submitted_lines(assigns, params, _reason) do
    accounts = MapSet.new(assigns.account_options, & &1.id)

    with true <- valid_numbers?(params["lines"]),
         lines = DocumentEditor.submitted_lines(params),
         :ok <- check_lines(lines, accounts, assigns.bill_credit) do
      {:ok, lines |> Enum.reject(&unused?/1) |> DocumentLineItems.identify_lines()}
    else
      false -> {:error, "Check the numbers in the credit lines."}
      error -> error
    end
  end

  defp unused?(line), do: line["amount"] in [nil, ""] and line["rate"] in [nil, ""]

  # Validate before the grid's permissive quantity × rate calculation.
  defp valid_numbers?(lines) when is_map(lines) do
    Enum.all?(lines, fn {index, line} ->
      String.match?(index, ~r/^\d+$/) and is_map(line) and
        Enum.all?(
          ~w(amount quantity rate discount_amount tax_amount tax_rate taxable_amount),
          &valid_number?(line[&1])
        )
    end)
  end

  defp valid_numbers?(_lines), do: false
  defp valid_number?(value) when value in [nil, ""], do: true

  defp valid_number?(value),
    do: is_binary(value) and match?(%Decimal{sign: 1}, parse_decimal(value))

  defp check_lines(lines, accounts, source) do
    lines
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _} -> unused?(line) end)
    |> Enum.reduce_while(:ok, fn {line, index}, _ ->
      with true <- MapSet.member?(accounts, line["account_id"]),
           :ok <- check_amount(parse_decimal(line["amount"]), source) do
        {:cont, :ok}
      else
        false -> {:halt, {:error, "Choose an active account for line #{index}."}}
        {:error, message} -> {:halt, {:error, "Line #{index} · #{message}"}}
      end
    end)
  end

  defp check_amount(nil, _), do: {:error, "Enter a valid credit amount."}

  defp check_amount(amount, %{bill: bill, balance: balance}) do
    cond do
      not Decimal.positive?(amount) ->
        {:error, "Enter a credit amount greater than zero."}

      Decimal.gt?(amount, balance) ->
        {:error,
         "The credit cannot exceed the balance due of #{Formatting.format_currency(balance, bill.currency)}."}

      not Decimal.equal?(amount, Currency.round!(amount, bill.currency)) ->
        {:error,
         "Use at most #{Currency.exponent!(bill.currency)} decimal places for #{bill.currency}."}

      true ->
        :ok
    end
  end
end

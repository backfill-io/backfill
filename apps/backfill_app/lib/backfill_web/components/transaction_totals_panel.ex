# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.TransactionTotalsPanel do
  @moduledoc """
  Shared totals summary for draft and persisted transaction calculations.

  The panel prefers host-computed calculation totals when available and falls
  back to native document amounts otherwise. This keeps create, edit, preview,
  and detail screens aligned while preserving recorded calculation details.
  """
  use Phoenix.Component

  alias BackfillWeb.Helpers.Formatting

  @row_specs [
    %{key: "subtotal", label: "Subtotal", sign: :normal},
    %{key: "discount", label: "Discount", sign: :subtract},
    %{key: "shipping", label: "Shipping", sign: :normal},
    %{key: "tax", label: "Tax", sign: :normal},
    %{key: "fee", label: "Fees", sign: :normal},
    %{key: "duty", label: "Duties", sign: :normal},
    %{key: "withholding", label: "Withholding", sign: :subtract},
    %{key: "rounding", label: "Rounding", sign: :normal},
    %{key: "total", label: "Total amount", sign: :normal}
  ]

  @type_order Enum.with_index(~w(discount shipping tax fee duty withholding rounding))
              |> Map.new()

  @doc """
  Layout shell for transaction forms that keeps the totals panel in a sticky
  right rail on larger screens while stacking naturally on smaller viewports.
  """
  attr(:class, :string, default: nil)
  slot(:main, required: true)
  slot(:rail, required: true)

  def totals_form_layout(assigns) do
    ~H"""
    <div class={["grid gap-6 xl:grid-cols-[minmax(0,1fr)_20rem] xl:items-start", @class]}>
      <div class="min-w-0 space-y-6">
        {render_slot(@main)}
      </div>

      <div class="min-w-0 xl:sticky xl:top-4 xl:self-start">
        {render_slot(@rail)}
      </div>
    </div>
    """
  end

  attr(:id, :string, default: nil)
  attr(:title, :string, default: "Totals")
  attr(:variant, :atom, default: :form, values: [:form, :preview, :details])
  attr(:currency, :string, default: nil)
  attr(:line_items, :list, default: [])
  attr(:calculation, :map, default: nil)
  attr(:fallback_totals, :map, default: %{})
  attr(:status, :atom, default: :idle)
  attr(:stale, :boolean, default: false)
  attr(:show_recalculate, :boolean, default: false)
  attr(:show_recalculate_button, :boolean, default: nil)
  attr(:recalculate_event, :string, default: "recalculate")

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def transaction_totals_panel(assigns) do
    calculation = normalize_calculation(assigns.calculation)

    totals =
      resolve_totals(
        calculation,
        assigns.fallback_totals,
        assigns.line_items,
        assigns.currency,
        assigns.stale
      )

    currency = totals["currency"] || assigns.currency
    accepted_components = Map.get(calculation || %{}, "acceptedComponents", [])

    line_tax_detail_rows =
      assigns.line_items
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {line, index} ->
        line_label = fetch_value(line, ["description", "line_ref"]) || "Line #{index}"

        case fetch_value(line, ["tax_details"]) do
          details when is_list(details) ->
            Enum.map(details, fn detail ->
              label =
                fetch_value(detail, [
                  "tax_name",
                  "jurisdiction_name",
                  "tax_code",
                  "tax_detail_ref"
                ]) || "Tax detail"

              context =
                [
                  line_label,
                  fetch_value(detail, ["jurisdiction_name", "jurisdiction_code"]),
                  fetch_value(detail, ["provider_key", "provider"]),
                  fetch_value(detail, ["tax_type"])
                ]
                |> Enum.reject(&(&1 in [nil, ""]))
                |> Enum.join(" | ")

              %{
                label: label,
                context: context,
                amount: fetch_value(detail, ["tax_amount", "amount"])
              }
            end)

          _ ->
            []
        end
      end)

    assigns =
      assigns
      |> assign(:calculation, calculation)
      |> assign(:totals, totals)
      |> assign(:currency, currency)
      |> assign(:accepted_components, accepted_components)
      |> assign(:component_groups, component_groups(accepted_components))
      |> assign(:rows, visible_rows(totals, accepted_components, calculation))
      |> assign(:warnings, Map.get(calculation || %{}, "warnings", []))
      |> assign(:conflicts, Map.get(calculation || %{}, "conflicts", []))
      |> assign(:errors, Map.get(calculation || %{}, "errors", []))
      |> assign(:line_tax_detail_rows, line_tax_detail_rows)

    ~H"""
    <div id={@id} class={panel_classes(@variant)}>
      <div :if={@variant != :preview} class={header_classes(@variant)}>
        <div class="min-w-0">
          <h2 class={title_classes(@variant)}>{@title}</h2>
          <p
            :if={subtitle(@variant, @status, @stale, @calculation)}
            class={subtitle_classes(@variant)}
          >
            {subtitle(@variant, @status, @stale, @calculation)}
          </p>
        </div>
        <button
          :if={show_recalculate_button?(@show_recalculate_button, @show_recalculate)}
          type="button"
          id={dom_id(@id, "recalculate")}
          phx-click={@recalculate_event}
          class="rounded bg-base-200 px-3 py-2 text-sm font-medium transition hover:bg-base-300"
        >
          Recalculate
        </button>
      </div>

      <div class={body_classes(@variant)}>
        <div class={rows_container_classes(@variant)}>
          <div
            :for={row <- @rows}
            id={dom_id(@id, row.key)}
            class={[
              "flex items-center justify-between gap-4",
              row.key == "total" && total_row_classes(@variant),
              row.key != "total" && regular_row_classes(@variant)
            ]}
          >
            <span class={label_classes(@variant, row.key)}>{row.label}</span>
            <span class={value_classes(@variant, row.key)}>
              {display_row_amount(row, @totals, @currency)}
            </span>
          </div>
        </div>

        <div :if={show_component_details?(@variant, @component_groups)} class="mt-4 space-y-3">
          <div :for={{type, components} <- @component_groups} class="space-y-2">
            <p class={detail_heading_classes(@variant)}>{component_group_label(type)}</p>
            <div class="space-y-2">
              <div
                :for={component <- components}
                class={detail_row_classes(@variant)}
              >
                <div class="min-w-0">
                  <p class={detail_label_classes(@variant)}>
                    {component["label"] || component["id"]}
                  </p>
                  <p :if={component_provider(component)} class={detail_provider_classes(@variant)}>
                    {component_provider(component)}
                  </p>
                </div>
                <p class={detail_value_classes(@variant)}>
                  {display_component_amount(component, @currency)}
                </p>
              </div>
            </div>
          </div>
        </div>

        <div :if={@variant != :preview && @line_tax_detail_rows != []} class="mt-4 space-y-3">
          <p class={detail_heading_classes(@variant)}>Line tax details</p>
          <div class="space-y-2">
            <div :for={detail <- @line_tax_detail_rows} class={detail_row_classes(@variant)}>
              <div class="min-w-0">
                <p class={detail_label_classes(@variant)}>{detail.label}</p>
                <p :if={detail.context != ""} class={detail_provider_classes(@variant)}>
                  {detail.context}
                </p>
              </div>
              <p class={detail_value_classes(@variant)}>
                {format_amount(detail.amount, @currency)}
              </p>
            </div>
          </div>
        </div>

        <div
          :if={@warnings != [] || @conflicts != [] || @errors != []}
          class="mt-4 space-y-2"
        >
          <p
            :for={warning <- @warnings}
            class={message_classes(@variant, :warning)}
          >
            {warning["message"]}
          </p>
          <p
            :for={conflict <- @conflicts}
            class={message_classes(@variant, :error)}
          >
            {conflict["message"]}
          </p>
          <p
            :for={error <- @errors}
            class={message_classes(@variant, :error)}
          >
            {error["message"]}
          </p>
        </div>
      </div>
    </div>
    """
  end

  defp normalize_calculation(nil), do: nil

  defp normalize_calculation(calculation) when is_map(calculation) do
    # Live recalculation results use camelCase keys, while persisted payload
    # metadata is stored in snake_case. The panel accepts both so preview and
    # saved-record rendering stay on the same contract.
    %{
      "totals" => fetch_map(calculation, ["totals"], %{}),
      "acceptedComponents" =>
        fetch_list(calculation, ["acceptedComponents", "accepted_components"], []),
      "rejectedComponents" =>
        fetch_list(calculation, ["rejectedComponents", "rejected_components"], []),
      "conflicts" => fetch_list(calculation, ["conflicts"], []),
      "warnings" => fetch_list(calculation, ["warnings"], []),
      "errors" => fetch_list(calculation, ["errors"], []),
      "shippingOptions" => fetch_list(calculation, ["shippingOptions", "shipping_options"], []),
      "hooksExecuted" => fetch_value(calculation, ["hooksExecuted", "hooks_executed"]),
      "availableProviders" =>
        fetch_map(calculation, ["availableProviders", "available_providers"], %{})
    }
  end

  defp resolve_totals(_calculation, fallback_totals, line_items, currency, true) do
    fallback_subtotal = subtotal_from_lines(line_items)
    fallback_tax = tax_from_lines(line_items)
    normalize_totals(fallback_totals, currency, fallback_subtotal, fallback_tax)
  end

  defp resolve_totals(calculation, fallback_totals, line_items, currency, false) do
    fallback_subtotal = subtotal_from_lines(line_items)
    fallback_tax = tax_from_lines(line_items)

    case calculation do
      %{"totals" => totals} when is_map(totals) and totals != %{} ->
        normalize_totals(totals, currency, fallback_subtotal, fallback_tax)

      _ ->
        fallback_totals
        |> normalize_totals(currency, fallback_subtotal, fallback_tax)
        |> reconcile_subtotal(line_items)
    end
  end

  # Some canonical documents normalize an omitted subtotal to zero. Only use
  # the lines when they reconcile exactly with the recorded total and charges.
  defp reconcile_subtotal(totals, line_items) do
    with true <- Decimal.eq?(totals["subtotal"], 0),
         line_subtotal = recorded_subtotal(line_items),
         false <- Decimal.eq?(line_subtotal, 0),
         true <- Decimal.eq?(adjusted_total(line_subtotal, totals), totals["total"]) do
      Map.put(totals, "subtotal", decimal_to_string(line_subtotal))
    else
      _ -> totals
    end
  end

  defp recorded_subtotal(line_items) do
    Enum.reduce(line_items, Decimal.new(0), fn line, sum ->
      if fetch_value(line, ["line_type"]) in [nil, "line_item", "product", "service"] do
        Decimal.add(sum, fetch_decimal(line, ["amount"]) || 0)
      else
        sum
      end
    end)
  end

  defp adjusted_total(subtotal, totals) do
    Enum.reduce(@row_specs, subtotal, fn
      %{key: key}, amount when key in ["subtotal", "total"] -> amount
      %{key: key, sign: :subtract}, amount -> Decimal.sub(amount, totals[key])
      %{key: key}, amount -> Decimal.add(amount, totals[key])
    end)
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp normalize_totals(totals, currency, fallback_subtotal, fallback_tax) when is_map(totals) do
    currency = fetch_value(totals, ["currency"]) || currency
    subtotal = fetch_decimal(totals, ["subtotal"]) || fallback_subtotal
    tax = fetch_decimal(totals, ["tax"]) || fallback_tax || Decimal.new(0)
    total = fetch_decimal(totals, ["total"]) || Decimal.add(subtotal, tax)

    %{
      "currency" => currency,
      "subtotal" => decimal_to_string(subtotal),
      "discount" => decimal_to_string(fetch_decimal(totals, ["discount"]) || Decimal.new(0)),
      "shipping" => decimal_to_string(fetch_decimal(totals, ["shipping"]) || Decimal.new(0)),
      "tax" => decimal_to_string(tax),
      "fee" => decimal_to_string(fetch_decimal(totals, ["fee"]) || Decimal.new(0)),
      "duty" => decimal_to_string(fetch_decimal(totals, ["duty"]) || Decimal.new(0)),
      "withholding" =>
        decimal_to_string(fetch_decimal(totals, ["withholding"]) || Decimal.new(0)),
      "rounding" => decimal_to_string(fetch_decimal(totals, ["rounding"]) || Decimal.new(0)),
      "total" => decimal_to_string(total)
    }
  end

  defp visible_rows(totals, components, calculation) do
    Enum.filter(@row_specs, fn row ->
      row_visible?(row, totals, components, calculation)
    end)
  end

  defp row_visible?(%{key: key}, _totals, _components, _calculation)
       when key in ["subtotal", "total"],
       do: true

  defp row_visible?(%{key: key}, totals, components, _calculation) do
    amount = fetch_decimal(totals, [key]) || Decimal.new(0)
    Decimal.compare(amount, Decimal.new(0)) != :eq or Enum.any?(components, &(&1["type"] == key))
  end

  defp display_row_amount(%{sign: :subtract, key: key}, totals, currency) do
    amount = fetch_decimal(totals, [key]) || Decimal.new(0)

    if Decimal.compare(amount, Decimal.new(0)) == :eq do
      format_amount(amount, currency)
    else
      "-" <> format_amount(amount, currency)
    end
  end

  defp display_row_amount(%{key: key}, totals, currency) do
    format_amount(fetch_decimal(totals, [key]) || Decimal.new(0), currency)
  end

  defp display_component_amount(component, currency) do
    amount = parse_decimal(component["amount"]) || Decimal.new(0)

    if component["type"] in ["discount", "withholding"] and
         Decimal.compare(amount, Decimal.new(0)) != :eq do
      "-" <> format_amount(amount, currency)
    else
      format_amount(amount, currency)
    end
  end

  defp component_groups([]), do: []

  defp component_groups(components) do
    components
    |> Enum.group_by(& &1["type"])
    |> Enum.sort_by(fn {type, _components} -> Map.get(@type_order, type, 999) end)
  end

  defp component_group_label("shipping"), do: "Shipping providers"
  defp component_group_label("tax"), do: "Tax providers"
  defp component_group_label("discount"), do: "Discount providers"
  defp component_group_label("fee"), do: "Fee providers"
  defp component_group_label("duty"), do: "Duty providers"
  defp component_group_label("withholding"), do: "Withholding providers"
  defp component_group_label("rounding"), do: "Rounding adjustments"
  defp component_group_label(_type), do: "Provider breakdown"

  defp component_provider(component) do
    component["provider"] || component["namespace"]
  end

  defp show_recalculate_button?(override, _fallback) when is_boolean(override), do: override
  defp show_recalculate_button?(_override, fallback), do: fallback

  defp subtitle(:preview, _status, _stale, _calculation), do: nil
  defp subtitle(:details, _status, _stale, _calculation), do: nil

  defp subtitle(_variant, _status, true, _calculation), do: "Totals need recalculation."

  defp subtitle(_variant, :ready, false, _calculation),
    do: "Totals are calculated for this transaction."

  defp subtitle(_variant, :error, false, _calculation),
    do: "Calculation needs attention before save."

  defp subtitle(_variant, _status, false, %{"acceptedComponents" => components})
       when is_list(components) and components != [] do
    "Saved totals include provider adjustments."
  end

  defp subtitle(_variant, _status, false, _calculation),
    do: "Showing native subtotal and total amounts."

  defp panel_classes(:preview), do: "ml-auto w-72"

  defp panel_classes(_variant),
    do: "overflow-hidden rounded-lg border border-neutral bg-base-200/50"

  defp header_classes(_variant),
    do: "flex items-start justify-between gap-4 border-b border-neutral bg-base-200/50 px-4 py-3"

  defp body_classes(:preview), do: nil
  defp body_classes(_variant), do: "px-4 pb-3"

  defp title_classes(:preview), do: "sr-only"
  defp title_classes(_variant), do: "text-sm font-medium text-base-content"

  defp subtitle_classes(:preview), do: "hidden"
  defp subtitle_classes(_variant), do: "mt-1 text-xs text-base-content/60"

  defp rows_container_classes(:preview), do: "space-y-0"
  defp rows_container_classes(_variant), do: "mt-2 space-y-0"

  defp regular_row_classes(:preview), do: "border-b border-gray-100 py-2"
  defp regular_row_classes(_variant), do: "border-b border-base-300 py-3"

  defp total_row_classes(:preview), do: "border-t-2 border-gray-200 py-3"
  defp total_row_classes(_variant), do: "border-t-2 border-base-300 pb-1 pt-3"

  defp label_classes(:preview, "total"), do: "font-semibold text-gray-700"
  defp label_classes(:preview, _key), do: "text-sm text-gray-500"
  defp label_classes(_variant, "total"), do: "font-semibold text-base-content"
  defp label_classes(_variant, _key), do: "text-sm text-base-content/70"

  defp value_classes(:preview, "total"), do: "text-lg font-semibold text-gray-900"
  defp value_classes(:preview, _key), do: "text-sm text-gray-900"
  defp value_classes(_variant, "total"), do: "text-lg font-semibold text-base-content"
  defp value_classes(_variant, _key), do: "text-sm font-medium text-base-content"

  defp detail_heading_classes(:preview),
    do: "pt-2 text-xs font-semibold uppercase tracking-wide text-gray-500"

  defp detail_heading_classes(_variant),
    do: "pt-2 text-xs font-semibold uppercase tracking-wide text-base-content/60"

  defp detail_row_classes(:preview),
    do: "flex items-start justify-between gap-4 border-b border-gray-100 pb-2"

  defp detail_row_classes(_variant),
    do: "flex items-start justify-between gap-4 border-b border-base-300 pb-2"

  defp detail_label_classes(:preview), do: "text-sm text-gray-700"
  defp detail_label_classes(_variant), do: "text-sm text-base-content"

  defp detail_provider_classes(:preview), do: "text-xs text-gray-500"
  defp detail_provider_classes(_variant), do: "text-xs text-base-content/60"

  defp detail_value_classes(:preview), do: "text-sm font-medium text-gray-900"
  defp detail_value_classes(_variant), do: "text-sm font-medium text-base-content"

  defp message_classes(:preview, :warning), do: "pt-2 text-xs text-amber-700"
  defp message_classes(:preview, :error), do: "pt-2 text-xs text-red-700"
  defp message_classes(_variant, :warning), do: "text-sm text-warning"
  defp message_classes(_variant, :error), do: "text-sm text-error"

  defp show_component_details?(:preview, _component_groups), do: false
  defp show_component_details?(_variant, []), do: false
  defp show_component_details?(_variant, _component_groups), do: true

  defp subtotal_from_lines(line_items) do
    Enum.reduce(line_items, Decimal.new(0), fn line, acc ->
      Decimal.add(acc, line_amount(line))
    end)
  end

  defp line_amount(line) when is_map(line) do
    case parse_decimal(fetch_value(line, ["amount"])) do
      %Decimal{} = amount ->
        if Decimal.compare(amount, Decimal.new(0)) == :eq do
          quantity = parse_decimal(fetch_value(line, ["quantity"])) || Decimal.new(1)

          rate =
            parse_decimal(fetch_value(line, ["rate", "unit_price", "unit_amount"])) ||
              Decimal.new(0)

          Decimal.mult(quantity, rate)
        else
          amount
        end

      _ ->
        quantity = parse_decimal(fetch_value(line, ["quantity"])) || Decimal.new(1)

        rate =
          parse_decimal(fetch_value(line, ["rate", "unit_price", "unit_amount"])) ||
            Decimal.new(0)

        Decimal.mult(quantity, rate)
    end
  end

  defp line_amount(_line), do: Decimal.new(0)

  defp tax_from_lines(line_items) do
    Enum.reduce(line_items, Decimal.new(0), fn line, acc ->
      Decimal.add(acc, line_tax_amount(line))
    end)
  end

  defp line_tax_amount(line) when is_map(line) do
    status = fetch_value(line, ["tax_status"])
    tax_details = fetch_value(line, ["tax_details"])
    tax_rate = parse_decimal(fetch_value(line, ["tax_rate"])) || Decimal.new(0)

    if status in ["exempt", "zero_rated", "reverse_charge", "not_applicable"] do
      Decimal.new(0)
    else
      cond do
        is_list(tax_details) and tax_details != [] ->
          Enum.reduce(tax_details, Decimal.new(0), fn detail, acc ->
            Decimal.add(
              acc,
              parse_decimal(fetch_value(detail, ["tax_amount", "amount"])) || Decimal.new(0)
            )
          end)

        amount = parse_decimal(fetch_value(line, ["tax_amount"])) ->
          amount

        Decimal.compare(tax_rate, Decimal.new(0)) == :eq ->
          Decimal.new(0)

        true ->
          basis =
            parse_decimal(fetch_value(line, ["taxable_amount"])) ||
              line_amount(line)

          Decimal.mult(basis, tax_rate)
      end
    end
  end

  defp line_tax_amount(_line), do: Decimal.new(0)

  defp fetch_decimal(map, keys) do
    map
    |> fetch_value(keys)
    |> parse_decimal()
  end

  defp fetch_map(map, keys, default) do
    case fetch_value(map, keys) do
      value when is_map(value) -> value
      _ -> default
    end
  end

  defp fetch_list(map, keys, default) do
    case fetch_value(map, keys) do
      value when is_list(value) -> value
      _ -> default
    end
  end

  defp fetch_value(map, keys) when is_map(map) and is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} ->
          value

        :error when is_binary(key) ->
          atom_key =
            Enum.find(Map.keys(map), fn
              existing when is_atom(existing) -> Atom.to_string(existing) == key
              _other -> false
            end)

          if atom_key, do: Map.get(map, atom_key)

        :error ->
          nil
      end
    end)
  end

  defp fetch_value(_map, _keys), do: nil

  defp parse_decimal(nil), do: nil
  defp parse_decimal(""), do: nil
  defp parse_decimal(%Decimal{} = value), do: value
  defp parse_decimal(value) when is_integer(value), do: Decimal.new(value)
  defp parse_decimal(value) when is_float(value), do: Decimal.from_float(value)

  defp parse_decimal(value) when is_binary(value) do
    cleaned = String.replace(value, ",", "")

    case Decimal.parse(cleaned) do
      {decimal, ""} -> decimal
      {decimal, _rest} -> decimal
      :error -> nil
    end
  end

  defp parse_decimal(_value), do: nil

  defp decimal_to_string(%Decimal{} = decimal), do: Decimal.to_string(decimal, :normal)

  defp format_amount(value, currency) do
    Formatting.format_currency(parse_decimal(value) || Decimal.new(0), currency)
  end

  defp dom_id(nil, _suffix), do: nil
  defp dom_id(base, suffix), do: "#{base}-#{suffix}"
end

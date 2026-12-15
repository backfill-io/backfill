# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.Canonical.DocumentLineItems do
  @moduledoc """
  Shared helpers for loading canonical document line items for detail and edit views.

  These helpers prefer normalized `document_lines` rows and fall back to the
  latest canonical version payload when needed.
  """

  alias Backfill.Domains.Document
  alias Backfill.Provenance.InvoiceLineIdentity
  alias Backfill.Resources.DocumentLine
  alias Backfill.Resources.Finance.Expense
  alias BackfillWeb.Components.LineItemsEditor

  @default_payload_keys ["lines", "line_items"]
  @form_passthrough_fields ~w(
    sku tax_code tax_status tax_exempt_reason amount_includes_tax account_id
    account_code expense_account_id expense_account_code
  )
  @form_decimal_fields ~w(discount_amount taxable_amount tax_rate tax_amount)
  @detail_passthrough_fields ~w(
    tax_code tax_amount taxable_amount tax_rate tax_status tax_exempt_reason
    amount_includes_tax tax_details account_id
  )
  @line_dimension_keys ~w(class location)

  @doc "Preserve stable line keys through the grid's hidden id field, including provider-supplied references."
  def identify_lines(lines) do
    Enum.map(lines, fn line ->
      reference = stable_reference(line["line_ref"])

      key =
        stable_reference(line["line_key"]) || stable_reference(line["id"]) || reference ||
          Ecto.UUID.generate()

      Map.merge(line, %{"id" => key, "line_key" => key, "line_ref" => reference || key})
    end)
  end

  defp stable_reference(value) do
    key = InvoiceLineIdentity.normalize_key(value)
    unless InvoiceLineIdentity.unstable_ui_key?(key), do: key
  end

  def for_detail(%{lines: [], payload: payload}) do
    payload
    |> payload_lines([])
    |> Enum.map(&to_detail_line_from_payload/1)
  end

  def for_detail(%{lines: lines}), do: Enum.map(lines, &to_detail_line_from_document_line/1)

  def load_for_edit(document_id, tenant_id, opts) do
    read_opts = [tenant: tenant_id, actor: Keyword.fetch!(opts, :actor)]
    detail = Document.load_document_detail!(document_id, %{include_related?: false}, read_opts)

    case form_lines(detail, read_opts, opts) do
      [] -> [Keyword.get(opts, :empty_line_fun, fn -> %{} end).()]
      lines -> lines
    end
  end

  @doc "Read the same version for header dimensions and editable lines, with fresh line identities."
  def load_for_duplicate(document_id, read_opts) do
    with {:ok, detail} <-
           Document.load_document_detail(document_id, %{include_related?: false}, read_opts) do
      lines =
        detail
        |> form_lines(read_opts, dimension_keys: :all)
        |> Enum.map(&duplicate_line/1)

      {:ok, lines, detail.payload["dimensions"] || %{}}
    end
  end

  defp form_lines(%{latest_version: nil}, _read_opts, _opts), do: []

  defp form_lines(%{lines: [], latest_version: version}, read_opts, opts) do
    version
    |> version_lines(version.document_id, read_opts, opts)
    |> Enum.reject(&calculation_owned_payload_line?/1)
    |> Enum.map(&to_form_line_from_payload/1)
  end

  defp form_lines(%{lines: lines}, _read_opts, opts) do
    dimension_keys = Keyword.get(opts, :dimension_keys, @line_dimension_keys)

    lines
    |> Enum.reject(&calculation_owned_document_line?/1)
    |> Enum.map(&to_form_line_from_document_line(&1, dimension_keys))
  end

  defp duplicate_line(line) do
    line
    |> Map.drop(~w(line_key line_ref source_line_ref))
    |> Map.put("id", Ecto.UUID.generate())
    |> Map.update!("dimensions", &DocumentLine.accounting_dimensions/1)
  end

  @doc "Use an editable amount when the original only has a document total."
  def header_line(%Expense{} = expense) do
    %{
      "id" => Ash.UUID.generate(),
      "line_number" => 1,
      "amount" => expense.amount && Decimal.to_string(expense.amount),
      "description" => expense.description || "",
      "expense_account_id" => expense.expense_account_id,
      "expense_account_code" => expense.expense_account_code,
      "tax_amount" => expense.tax_amount && Decimal.to_string(expense.tax_amount),
      "dimensions" => %{}
    }
  end

  def header_line(source) do
    total = source.total_amount || Map.get(source, :amount)

    LineItemsEditor.initial_line_item()
    |> Map.put("id", Ecto.UUID.generate())
    |> Map.put("amount", to_string(total))
    |> Map.put("description", Map.get(source, :description) || "")
  end

  defp calculation_owned_payload_line?(line) do
    get_in(line, ["metadata", "calculation_owned"]) == true
  end

  defp calculation_owned_document_line?(line) do
    get_in(line.dimensions || %{}, ["metadata", "calculation_owned"]) == true
  end

  def to_form_line_from_document_line(line, dimension_keys \\ @line_dimension_keys) do
    dims = line.dimensions || %{}

    %{
      "line_key" => line.line_key || dims["line_key"],
      "line_ref" => dims["line_ref"],
      "source_line_ref" => dims["source_line_ref"],
      "item_id" => dims["product_id"],
      "description" => line.description || "",
      "quantity" => to_string(line.quantity || "1"),
      "rate" => to_string(dims["unit_amount"] || ""),
      "amount" => to_string(line.amount || ""),
      "tax_details" => dims["tax_details"] || [],
      "dimensions" => editor_dimensions(dims, dimension_keys)
    }
    |> Map.merge(Map.take(dims, @form_passthrough_fields))
    |> Map.merge(Map.new(@form_decimal_fields, &{&1, to_string(Map.get(dims, &1, ""))}))
  end

  defp editor_dimensions(dims, :all), do: dims
  defp editor_dimensions(dims, :accounting), do: DocumentLine.accounting_dimensions(dims)
  defp editor_dimensions(dims, keys), do: Map.take(dims, keys)

  def to_form_line_from_payload(line) do
    line =
      %{
        "description" => "",
        "quantity" => "1",
        "amount" => "",
        "tax_details" => [],
        "dimensions" => %{}
      }
      |> Map.merge(Map.reject(line, fn {_key, value} -> is_nil(value) end))

    %{
      "line_key" => line["line_key"] || line["line_ref"] || line["source_line_ref"],
      "line_ref" => line["line_ref"],
      "source_line_ref" => line["source_line_ref"],
      "item_id" =>
        Enum.find_value(["item_id", "product_id"], &line[&1]) ||
          get_in(line, ["metadata", "item_id"]),
      "description" => line["description"],
      "quantity" => to_string(line["quantity"]),
      "rate" => to_string(Enum.find_value(["unit_amount", "unit_price"], "", &line[&1])),
      "amount" => to_string(line["amount"]),
      "tax_details" => line["tax_details"],
      "dimensions" => line["dimensions"]
    }
    |> Map.merge(Map.take(line["dimensions"] || %{}, ~w(account_id expense_account_id)))
    |> Map.merge(Map.take(line, @form_passthrough_fields))
    |> Map.merge(Map.new(@form_decimal_fields, &{&1, to_string(Map.get(line, &1, ""))}))
  end

  def to_detail_line_from_document_line(line) do
    dims = line.dimensions || %{}

    %{
      "line_key" => line.line_key || dims["line_key"],
      "line_type" => Map.get(line, :line_type),
      "line_ref" => dims["line_ref"],
      "source_line_ref" => dims["source_line_ref"],
      "description" => line.description,
      "quantity" => line.quantity && Decimal.to_string(line.quantity),
      "unit_amount" => dims["unit_amount"],
      "amount" => line.amount && Decimal.to_string(line.amount),
      "product_id" => dims["product_id"],
      "tax_details" => dims["tax_details"] || [],
      "dimensions" => Map.take(dims, @line_dimension_keys)
    }
    |> Map.merge(Map.take(dims, @detail_passthrough_fields))
  end

  def to_detail_line_from_payload(line) do
    %{
      "line_key" => line["line_key"] || line["line_ref"] || line["source_line_ref"],
      "line_type" => line["line_type"],
      "line_ref" => line["line_ref"],
      "source_line_ref" => line["source_line_ref"],
      "description" => line["description"],
      "quantity" => line["quantity"] && to_string(line["quantity"]),
      "unit_amount" => line["unit_amount"] || line["unit_price"],
      "amount" => line["amount"] && to_string(line["amount"]),
      "product_id" => line["product_id"] || line["item_id"],
      "tax_details" => line["tax_details"] || [],
      "dimensions" => line["dimensions"] || %{}
    }
    |> Map.merge(Map.take(line, @detail_passthrough_fields))
  end

  # Older PO approvals store only a header. Only inherit lines when both line fields are absent.
  defp version_lines(
         %{
           document_type: "finance.purchase_order",
           payload: %{"status" => "approved"} = payload,
           parent_version_id: parent
         },
         document_id,
         read_opts,
         opts
       )
       when not is_nil(parent) and not is_map_key(payload, "lines") and
              not is_map_key(payload, "line_items") do
    query = [filter: [id: parent], select: [:payload]]

    case Document.list_document_versions(document_id, [query: query] ++ read_opts) do
      {:ok, [previous]} -> payload_lines(previous.payload || %{}, opts)
      _ -> []
    end
  end

  defp version_lines(version, _id, _read_opts, opts),
    do: payload_lines(version.payload || %{}, opts)

  defp payload_lines(payload, opts) do
    payload_keys = Keyword.get(opts, :payload_keys, @default_payload_keys)

    Enum.find_value(payload_keys, [], fn key ->
      case Map.get(payload, key) do
        lines when is_list(lines) and lines != [] -> lines
        _ -> nil
      end
    end) || []
  end
end

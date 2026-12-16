# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Audit.RecordLinks do
  @moduledoc """
  Builds UI record links from audit log metadata.

  Audit logs are append-only and metadata is intentionally generic, so this
  module keeps the small vocabulary that maps common audit ID fields to
  Backfill app paths.
  """

  alias Backfill.Platform.AppRoutes

  @metadata_id_resource_types %{
    "account_id" => "account",
    "bank_account_id" => "bank_account",
    "bank_transaction_id" => "bank_transaction",
    "bill_payment_id" => "bill_payment",
    "credit_memo_id" => "credit_memo",
    "customer_id" => "customer",
    "deposit_id" => "deposit",
    "expense_id" => "expense",
    "invoice_id" => "invoice",
    "item_id" => "item",
    "journal_entry_id" => "journal_entry",
    "payment_id" => "payment",
    "payout_id" => "payout",
    "purchase_order_id" => "purchase_order",
    "quote_id" => "quote",
    "refund_receipt_id" => "refund_receipt",
    "sales_order_id" => "sales_order",
    "sales_receipt_id" => "sales_receipt",
    "transaction_id" => "bank_transaction",
    "transfer_id" => "bank_transfer",
    "vendor_bill_id" => "vendor_bill",
    "vendor_credit_id" => "vendor_credit",
    "vendor_id" => "vendor"
  }

  @doc "Returns metadata fields that should be shown in the audit detail table."
  def metadata_display_data(%{"changes" => changes}) when is_map(changes), do: changes
  def metadata_display_data(%{changes: changes}) when is_map(changes), do: changes

  def metadata_display_data(metadata) when is_map(metadata) do
    Map.drop(metadata, ["record_links", :record_links])
  end

  def metadata_display_data(_), do: %{}

  @doc "Returns normalized record links persisted on an audit event."
  def related_record_links(%{metadata: metadata}) when is_map(metadata) do
    metadata
    |> map_value("record_links")
    |> List.wrap()
    |> Enum.map(&normalize_record_link/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(&{&1["resource_type"], &1["resource_id"], &1["path"]})
  end

  def related_record_links(_), do: []

  @doc "Builds a link for a scalar metadata ID value when its key maps to a resource."
  def metadata_record_link(meta_key, value, event) when is_binary(value) do
    key = to_string(meta_key)

    with true <- uuid?(value),
         resource_type when is_binary(resource_type) <- metadata_key_resource_type(key, event),
         path when is_binary(path) <- record_path(resource_type, value, event.metadata) do
      %{
        "label" => resource_label(resource_type),
        "path" => path,
        "resource_id" => value,
        "resource_type" => resource_type
      }
    else
      _ -> nil
    end
  end

  def metadata_record_link(_, _, _), do: nil

  @doc "Builds a normalized record-link map for an explicit resource type and ID."
  def record_link(resource_type, id, context \\ %{}) do
    case record_path(resource_type, id, context) do
      path when is_binary(path) ->
        %{
          "label" => resource_label(resource_type),
          "path" => path,
          "resource_id" => id,
          "resource_type" => resource_type
        }

      _ ->
        nil
    end
  end

  @doc "Returns an app-relative path for a resource type and ID."
  def record_path(resource_type, id, context)
      when is_binary(resource_type) and is_binary(id) do
    params =
      case {resource_type, bank_account_id_from_context(context)} do
        {"bank_transaction", account_id} when is_binary(account_id) ->
          %{id: id, account_id: account_id}

        {"bank_transaction", _} ->
          nil

        _ ->
          %{id: id}
      end

    with params when is_map(params) <- params,
         {:ok, path} <- AppRoutes.path(resource_type, params) do
      path
    else
      _ -> nil
    end
  end

  def record_path(_, _, _), do: nil

  @doc "Returns a compact display label for a normalized record-link map."
  def record_link_label(%{"label" => label, "resource_id" => id})
      when is_binary(label) and is_binary(id),
      do: "#{label} #{short_record_id(id)}"

  def record_link_label(%{"label" => label}) when is_binary(label), do: label
  def record_link_label(_), do: "Record"

  @doc "Humanizes an audit resource type for record-link labels."
  def resource_label(type) when is_binary(type) do
    type
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def resource_label(_), do: "Record"

  defp normalize_record_link(link) when is_map(link) do
    resource_type = map_value(link, "resource_type")
    resource_id = map_value(link, "resource_id")
    stored_path = map_value(link, "path")

    # Older append-only audit records contain the journal entry query URL.
    path =
      if resource_type == "journal_entry" and stored_path == "/ledger?entry=#{resource_id}" do
        record_path(resource_type, resource_id, link)
      else
        stored_path || record_path(resource_type, resource_id, link)
      end

    label = map_value(link, "label") || resource_label(resource_type)

    if is_binary(resource_type) and is_binary(resource_id) and is_binary(path) do
      %{
        "label" => label,
        "path" => path,
        "resource_id" => resource_id,
        "resource_type" => resource_type
      }
    end
  end

  defp normalize_record_link(_), do: nil

  defp metadata_key_resource_type("id", %{resource_type: resource_type})
       when is_binary(resource_type) and resource_type != "mcp_tool_call",
       do: resource_type

  defp metadata_key_resource_type("resource_id", %{metadata: metadata}) when is_map(metadata),
    do: map_value(metadata, "resource_type")

  defp metadata_key_resource_type("deleted_id", _event), do: nil

  defp metadata_key_resource_type(key, _event),
    do: Map.get(@metadata_id_resource_types, key)

  defp bank_account_id_from_context(context) when is_map(context) do
    arguments = map_value(context, "arguments")

    map_value(context, "account_id") ||
      map_value(context, "bank_account_id") ||
      if(is_map(arguments), do: map_value(arguments, "bank_account_id"))
  end

  defp bank_account_id_from_context(_), do: nil

  defp short_record_id(id) when is_binary(id), do: String.slice(id, 0..7) <> ".."
  defp short_record_id(id), do: to_string(id)

  defp map_value(map, key) when is_map(map) and is_binary(key) do
    Map.get(map, key) || map_atom_value(map, key)
  end

  defp map_value(_, _), do: nil

  defp map_atom_value(map, "account_id"), do: Map.get(map, :account_id)
  defp map_atom_value(map, "arguments"), do: Map.get(map, :arguments)
  defp map_atom_value(map, "bank_account_id"), do: Map.get(map, :bank_account_id)
  defp map_atom_value(map, "label"), do: Map.get(map, :label)
  defp map_atom_value(map, "path"), do: Map.get(map, :path)
  defp map_atom_value(map, "record_links"), do: Map.get(map, :record_links)
  defp map_atom_value(map, "resource_id"), do: Map.get(map, :resource_id)
  defp map_atom_value(map, "resource_type"), do: Map.get(map, :resource_type)
  defp map_atom_value(_, _), do: nil

  defp uuid?(value) when is_binary(value), do: match?({:ok, _}, Ecto.UUID.cast(value))
  defp uuid?(_), do: false
end

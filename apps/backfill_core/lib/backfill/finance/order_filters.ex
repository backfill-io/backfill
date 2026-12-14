# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.OrderFilters do
  @moduledoc """
  Filter names for quotes, purchase orders and sales orders.

  Each field has a public URL key and a legacy saved key. IDs use their
  public name as the query key and their legacy name as the list assign.
  Both lists and datasets prefer a non-empty public key on conflicts.
  """

  @common [
    search: {"q", "search"},
    status: {"status", "status_filter"},
    source: {"source", "source_filter"},
    date_from: {"from", "date_from"},
    date_to: {"to", "date_to"}
  ]

  defp fields(:quotes), do: [{:approval_status, {"approval", "approval_status"}} | @common]
  defp fields(scope) when scope in [:purchase_orders, :sales_orders], do: @common

  def ids(:quotes), do: [customer_id: :customer_filter, import_job_id: :import_job_id]
  def ids(:purchase_orders), do: [vendor_id: :vendor_filter, import_job_id: :import_job_id]
  def ids(:sales_orders), do: []

  def spec(scope) do
    %{
      scope: scope,
      fields: for({key, {url, _}} <- fields(scope), do: {key, url}),
      ids: ids(scope),
      aliases: Map.new(keys(scope), fn {_, {url, legacy}} -> {legacy, url} end)
    }
  end

  defp keys(scope) do
    fields(scope) ++
      Enum.map(ids(scope), fn {id, name} -> {id, {Atom.to_string(id), Atom.to_string(name)}} end)
  end

  @doc "Decode a saved view into the same atom-keyed filters as a list query."
  def from_saved(scope, params) do
    Map.new(keys(scope), fn {key, {url, legacy}} ->
      # Keep malformed IDs (including false) so the query can fail closed.
      value = Enum.find([params[url], params[legacy]], &(&1 not in [nil, ""]))
      {key, value}
    end)
  end
end

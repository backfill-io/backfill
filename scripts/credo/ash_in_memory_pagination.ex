# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Credo.Warning.AshInMemoryPagination do
  use Credo.Check,
    base_priority: :high,
    explanations: [check: "Paging an unbounded Ash result in memory fetches every matching row."]

  alias Backfill.Harness.{AshCalls, AshFlow}

  @impl true
  def run(source_file, params) do
    ctx = Context.build(source_file, params, __MODULE__)

    findings =
      AshCalls.per_module(SourceFile.ast(source_file), fn expressions ->
        AshFlow.findings(expressions, &value/3)
      end)

    for {line, name} <- findings do
      format_issue(ctx,
        line_no: line,
        trigger: Atom.to_string(name),
        message:
          "This page is sliced from an unbounded Ash read. Apply paging and sorting to the read."
      )
    end
  end

  defp value(Enum, :drop, [:rows, _]), do: :dropped_rows
  defp value(Enum, :take, [:dropped_rows, _]), do: {:unknown, :report}
  defp value(Enum, :slice, [:rows | _]), do: {:unknown, :report}

  defp value(Enum, fun, [:rows | _]) when fun in [:filter, :reject, :sort, :sort_by, :map],
    do: :rows

  defp value(Ash, :load!, [:rows | _]), do: :rows
  defp value(Ash, :load, [:rows | _]), do: {:ok, :rows}
  defp value(Ash.Query, :limit, [_, n]) when not is_nil(n), do: :bounded
  defp value(Ash.Query, :limit, [_, nil]), do: :unknown

  defp value(Ash.Query, :unset, [:bounded, keys]) do
    if :limit in List.wrap(keys), do: :unknown, else: :bounded
  end

  defp value(Ash.Query, _, [:bounded | _]), do: :bounded

  defp value(module, name, args) do
    if AshCalls.list_read?(module, name) and unbounded?(module, args) do
      if String.ends_with?(Atom.to_string(name), "!"), do: :rows, else: {:ok, :rows}
    else
      AshFlow.keyword_call(module, name, args)
    end
  end

  defp unbounded?(Ash, [query]), do: query != :bounded

  defp unbounded?(_module, args) do
    opts = List.last(args)
    opts != :unknown and :bounded not in args and not bounded_opts?(opts)
  end

  defp bounded_opts?(opts) when is_list(opts) do
    query = opts[:query]

    opts[:page] not in [nil, false] or opts[:limit] != nil or query in [:unknown, :bounded] or
      (is_list(query) and Keyword.get(query, :limit) != nil)
  end

  defp bounded_opts?(_), do: false
end

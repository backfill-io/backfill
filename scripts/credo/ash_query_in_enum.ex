# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Credo.Warning.AshQueryInEnum do
  use Credo.Check,
    base_priority: :high,
    explanations: [
      check: "Reading through Ash for each element adds a database round trip per row."
    ]

  alias Backfill.Harness.AshCalls

  @impl true
  def run(source_file, params) do
    ctx = Context.build(source_file, params, __MODULE__)
    source_file |> SourceFile.ast() |> AshCalls.per_module(&issues(&1, ctx))
  end

  defp issues(expressions, ctx) do
    defs = AshCalls.definitions(expressions)
    helpers = for {key, body} <- defs, reads?(body, MapSet.new()), into: MapSet.new(), do: key

    for {_, body} <- defs,
        {{:., _, [Enum, name]}, meta, args} <- Macro.prewalker(body),
        {name, length(args)} in [{:map, 2}, {:reduce, 2}, {:reduce, 3}],
        callback = List.last(args),
        reads?(callback, helpers) do
      format_issue(ctx,
        line_no: meta[:line],
        trigger: Atom.to_string(name),
        message: "Ash read inside Enum.#{name}. Batch the read or load a relationship aggregate."
      )
    end
  end

  defp reads?(ast, helpers), do: Enum.any?(Macro.prewalker(ast), &read?(&1, helpers))

  defp read?({{:., _, [module, name]}, _, _}, _) when is_atom(module),
    do: AshCalls.read?(module, name)

  defp read?({:&, _, [{:/, _, [{name, _, _}, arity]}]}, helpers),
    do: MapSet.member?(helpers, {name, arity})

  defp read?({name, _, args}, helpers) when is_atom(name) and is_list(args),
    do: MapSet.member?(helpers, {name, length(args)})

  defp read?(_, _), do: false
end

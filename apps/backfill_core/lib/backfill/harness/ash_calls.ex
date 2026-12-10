# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.AshCalls do
  @moduledoc "Static call recognition shared by the banking Credo checks and BF002."

  @reads ~w(read read_one get load count aggregate exists exists? sum min max avg first list)
  @writes ~w(create update destroy bulk_create bulk_update bulk_destroy)

  def read?(Ash, name), do: plain_name(name) in @reads

  def read?(module, name) do
    domain?(module) and String.starts_with?(Atom.to_string(name), ["get_", "list_"])
  end

  def list_read?(Ash, name), do: name in [:read, :read!]

  def list_read?(module, name),
    do: domain?(module) and String.starts_with?(Atom.to_string(name), "list_")

  def mutation?(module, name), do: module == Ash and plain_name(name) in @writes

  defp plain_name(name), do: name |> Atom.to_string() |> String.trim_trailing("!")

  defp domain?(module),
    do: String.starts_with?(Atom.to_string(module), "Elixir.Backfill.Domains.")

  @doc "Visits each module separately with pipes expanded and remote call aliases resolved."
  def per_module(ast, fun) when is_function(fun, 1),
    do: per_module(ast, fn _module, expressions -> fun.(expressions) end)

  def per_module(ast, fun), do: modules(normalize(ast, %{}), fun)

  defp modules({:defmodule, _, [module, [do: body]]}, fun) do
    {nested, expressions} = Enum.split_with(block(body), &match?({:defmodule, _, _}, &1))
    fun.(module, expressions) ++ Enum.flat_map(nested, &modules(&1, fun))
  end

  defp modules({:__block__, _, exprs}, fun), do: Enum.flat_map(exprs, &modules(&1, fun))
  defp modules(_, _), do: []

  defp block({:__block__, _, expressions}), do: expressions
  defp block(expression), do: [expression]

  def definitions(expressions) do
    for {key, _, body} <- function_clauses(expressions), do: {key, body}
  end

  def function_clauses(expressions) do
    for {kind, _, [head, clauses]} <- expressions,
        kind in [:def, :defp],
        {name, _, args} <- [unguard(head)],
        is_atom(name),
        is_list(args) or is_nil(args),
        is_list(clauses),
        {:ok, body} <- [Keyword.fetch(clauses, :do)],
        do: {{name, length(args || [])}, head, function_body(body, clauses)}
  end

  defp function_body(body, [_do]), do: body
  defp function_body(_body, clauses), do: {:try, [], [clauses]}

  defp unguard({:when, _, [head | _]}), do: head
  defp unguard(head), do: head

  defp normalize({:quote, _, [[do: _]]}, _aliases), do: nil

  defp normalize({:__block__, meta, expressions}, aliases) do
    {expressions, _} =
      Enum.map_reduce(expressions, aliases, fn expr, scope ->
        {normalize(expr, scope), add_alias(expr, scope)}
      end)

    {:__block__, meta, expressions}
  end

  defp normalize({:|>, _, [value, {name, meta, args}]}, aliases) when is_list(args),
    do: normalize({name, meta, [value | args]}, aliases)

  defp normalize({:__aliases__, _, [first | rest]}, aliases) when is_atom(first),
    do: Module.concat([Map.get(aliases, first, first) | rest])

  defp normalize({op, meta, args}, aliases) when is_list(args),
    do: {normalize(op, aliases), meta, Enum.map(args, &normalize(&1, aliases))}

  defp normalize({key, value}, aliases), do: {normalize(key, aliases), normalize(value, aliases)}
  defp normalize(list, aliases) when is_list(list), do: Enum.map(list, &normalize(&1, aliases))
  defp normalize(other, _aliases), do: other

  defp add_alias(
         {:alias, _, [{{:., _, [{:__aliases__, _, [first | _]} = prefix, :{}]}, _, children}]},
         aliases
       )
       when is_atom(first) do
    Enum.reduce(children, aliases, fn {:__aliases__, _, parts}, acc ->
      Map.put(acc, List.last(parts), Module.concat([normalize(prefix, aliases) | parts]))
    end)
  end

  defp add_alias({:alias, _, [{:__aliases__, _, [first | _] = parts} = path | opts]}, aliases)
       when is_atom(first) do
    short =
      case opts do
        [[as: {:__aliases__, _, [name]}]] -> name
        _ -> List.last(parts)
      end

    Map.put(aliases, short, normalize(path, aliases))
  end

  defp add_alias(_, aliases), do: aliases
end

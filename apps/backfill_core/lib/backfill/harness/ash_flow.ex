# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.AshFlow do
  @moduledoc """
  Follows local bindings in quoted code without evaluating application functions.
  A check supplies the return value and optional finding for remote calls.
  Unsupported expressions have the value :unknown.
  """

  alias Backfill.Harness.AshCalls

  def findings(expressions, check) do
    for {line, name, _, _} <- call_sites(expressions, check), do: {line, name}
  end

  def call_sites(expressions, check) do
    defs = AshCalls.function_clauses(expressions)
    context = %{vars: %{}, helpers: %{}, check: check, head: nil}

    helpers =
      defs
      |> Enum.group_by(&elem(&1, 0), fn {_, _, body} -> elem(walk(body, context, []), 0) end)
      |> Map.new(fn {key, values} -> {key, common(values)} end)

    Enum.flat_map(defs, fn {_, head, body} ->
      {_, issues} = walk(body, %{context | helpers: helpers, head: head}, [])
      Enum.reverse(issues)
    end)
  end

  defp walk({:__block__, _, expressions}, ctx, issues),
    do: sequence(expressions, ctx, issues)

  defp walk({:with, _, args}, ctx, issues) do
    {clauses, [branches]} = Enum.split(args, -1)
    {_, issues} = walk(branches[:else], ctx, issues)
    sequence(clauses ++ [branches[:do]], ctx, issues)
  end

  defp walk({:case, _, [subject, [do: clauses]]}, ctx, issues) do
    {value, issues} = walk(subject, ctx, issues)
    {values, issues} = Enum.map_reduce(clauses, issues, &clause(&1, [value], ctx, &2))
    {case_value(values), issues}
  end

  defp walk({:->, _, [patterns, _]} = ast, ctx, issues),
    do: clause(ast, List.duplicate(:unknown, length(patterns)), ctx, issues)

  defp walk({{:., _, [module, name]}, meta, args} = call, ctx, issues) when is_atom(module) do
    {values, issues} = Enum.map_reduce(args, issues, &walk(&1, ctx, &2))

    case ctx.check.(module, name, values) do
      {value, :report} -> {value, [{meta[:line], name, ctx.head, call} | issues]}
      value -> {value, issues}
    end
  end

  defp walk({{:., _, receiver}, _, args}, ctx, issues) do
    {_, issues} = Enum.map_reduce(receiver ++ args, issues, &walk(&1, ctx, &2))
    {:unknown, issues}
  end

  defp walk({name, _, scope}, ctx, issues) when is_atom(name) and is_atom(scope),
    do: {Map.get(ctx.vars, name, :unknown), issues}

  defp walk({name, _, args}, ctx, issues) when is_list(args) do
    {_, issues} = Enum.map_reduce(args, issues, &walk(&1, ctx, &2))
    {Map.get(ctx.helpers, {name, length(args)}, :unknown), issues}
  end

  defp walk({left, right}, ctx, issues) do
    {left, issues} = walk(left, ctx, issues)
    {right, issues} = walk(right, ctx, issues)
    {{left, right}, issues}
  end

  defp walk(list, ctx, issues) when is_list(list),
    do: Enum.map_reduce(list, issues, &walk(&1, ctx, &2))

  defp walk(literal, _ctx, issues), do: {literal, issues}

  defp sequence(expressions, ctx, issues) do
    {result, _ctx, issues} = Enum.reduce(expressions, {:unknown, ctx, issues}, &step/2)
    {result, issues}
  end

  defp step({op, _, [pattern, rhs]}, {_, ctx, issues}) when op in [:=, :<-] do
    {value, issues} = walk(rhs, ctx, issues)
    {value, bind(ctx, pattern, value), issues}
  end

  defp step(expr, {_, ctx, issues}) do
    {value, issues} = walk(expr, ctx, issues)
    {value, ctx, issues}
  end

  defp clause({:->, _, [patterns, body]}, values, ctx, issues) do
    ctx =
      Enum.zip_reduce(patterns, values, ctx, fn pattern, value, ctx ->
        bind(ctx, pattern, value)
      end)

    walk(body, ctx, issues)
  end

  defp bind(ctx, {name, _, scope}, value) when is_atom(name) and is_atom(scope),
    do: put_in(ctx, [:vars, name], value)

  # Pins, guards and bitstring size/type expressions read existing bindings.
  defp bind(ctx, {:^, _, _}, _), do: ctx
  defp bind(ctx, {:"::", _, [pattern, _spec]}, value), do: bind(ctx, pattern, value)

  defp bind(ctx, {:when, _, [pattern, _guard]}, value), do: bind(ctx, pattern, value)
  defp bind(ctx, {:when, _, args}, _), do: bind(ctx, Enum.drop(args, -1), :unknown)

  defp bind(ctx, {:=, _, [left, right]}, value),
    do: ctx |> bind(left, value) |> bind(right, value)

  defp bind(ctx, {left, right}, {a, b}), do: ctx |> bind(left, a) |> bind(right, b)
  defp bind(ctx, {left, right}, _), do: ctx |> bind(left, :unknown) |> bind(right, :unknown)
  defp bind(ctx, {_op, _, args}, _) when is_list(args), do: bind(ctx, args, :unknown)

  defp bind(ctx, patterns, _) when is_list(patterns),
    do: Enum.reduce(patterns, ctx, &bind(&2, &1, :unknown))

  defp bind(ctx, _, _), do: ctx

  # A failed list read commonly falls back to [] in a case expression.
  defp case_value(values) do
    if :rows in values and Enum.all?(values, &(&1 in [:rows, []])),
      do: :rows,
      else: common(values)
  end

  defp common([]), do: :unknown

  defp common([value | rest]), do: if(Enum.all?(rest, &(&1 == value)), do: value, else: :unknown)

  def keyword_call(Keyword, :merge, [left, right]) when is_list(left) and is_list(right) do
    if Keyword.keyword?(left) and Keyword.keyword?(right),
      do: Keyword.merge(left, right),
      else: :unknown
  end

  def keyword_call(Keyword, :put, [opts, key, value]) when is_list(opts) and is_atom(key) do
    if Keyword.keyword?(opts), do: Keyword.put(opts, key, value), else: :unknown
  end

  def keyword_call(Keyword, :merge, [:unknown, right]) when is_list(right), do: right
  def keyword_call(Keyword, :put, [:unknown, key, value]) when is_atom(key), do: [{key, value}]

  def keyword_call(_, _, _), do: :unknown
end

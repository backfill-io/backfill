# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.Rules.MissingActorInWeb do
  @moduledoc "BF002 checks actor propagation on web-layer Ash operations and domain reads."

  @behaviour Backfill.Harness.Rule

  alias Backfill.Harness.{AshCalls, AshFlow, Finding}

  @impl true
  def id, do: "BF002"

  @impl true
  def description, do: "Ash operation in web layer without actor:"

  @impl true
  def severity, do: :warning

  @impl true
  def check(file, contents) do
    case Code.string_to_quoted_with_comments(contents, emit_warnings: false) do
      {:ok, ast, comments} -> findings(file, ast, comments)
      {:error, _} -> []
    end
  end

  defp findings(file, ast, comments) do
    exemptions =
      for %{line: line, previous_eol_count: before, text: "# system operation" <> _} <- comments,
          into: MapSet.new(),
          do: if(before == 0, do: line, else: line + 1)

    AshCalls.per_module(ast, fn module, expressions ->
      for {line, name, head, call} <- AshFlow.call_sites(expressions, &value/3),
          line not in exemptions do
        %Finding{
          rule: id(),
          severity: severity(),
          file: file,
          line: line,
          baseline_key:
            Jason.encode!([file, Macro.to_string(module), expression(head), expression(call)]),
          message: "Could not verify actor: on web-layer Ash operation #{name}",
          suggestion: "Pass the acting user's actor to this call or its query/changeset."
        }
      end
    end)
  end

  defp expression(ast) do
    ast
    |> Macro.prewalk(fn
      {form, meta, args} -> {form, Keyword.take(meta, [:no_parens]), args}
      other -> other
    end)
    |> Macro.to_string()
  end

  defp value(module, :set_actor, [_, nil]) when module in [Ash.Query, Ash.Changeset], do: :unknown

  defp value(module, :set_actor, [_, actor])
       when module in [Ash.Query, Ash.Changeset] and not is_nil(actor),
       do: :actor_scoped

  defp value(module, name, args) when module in [Ash.Query, Ash.Changeset] do
    if List.first(args) == :actor_scoped or
         (name in [:for_read, :for_create, :for_update, :for_destroy] and actor?(Enum.at(args, 3))) do
      :actor_scoped
    else
      :unknown
    end
  end

  defp value(module, name, args) do
    if AshCalls.read?(module, name) or AshCalls.mutation?(module, name) do
      opts = options(module, name, args)

      if actor?(opts) or (List.first(args) == :actor_scoped and not explicit_actor?(opts)),
        do: :unknown,
        else: {:unknown, :report}
    else
      AshFlow.keyword_call(module, name, args)
    end
  end

  # The load spec and bulk action input can themselves be keyword lists.
  defp options(Ash, name, args)
       when name in [:load, :load!, :get, :get!, :aggregate, :aggregate!],
       do: Enum.at(args, 2)

  defp options(Ash, name, args)
       when name in [
              :bulk_create,
              :bulk_create!,
              :bulk_update,
              :bulk_update!,
              :bulk_destroy,
              :bulk_destroy!
            ],
       do: Enum.at(args, 3)

  defp options(Ash, _, [_]), do: nil
  defp options(_, _, args), do: List.last(args)

  defp explicit_actor?(opts), do: is_list(opts) and Keyword.has_key?(opts, :actor)
  defp actor?(opts), do: explicit_actor?(opts) and Keyword.get(opts, :actor) != nil
end

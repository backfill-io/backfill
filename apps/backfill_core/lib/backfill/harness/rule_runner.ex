# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.RuleRunner do
  @moduledoc """
  Runs harness rules against files and collects findings.
  """

  alias Backfill.Harness.{BF002Baseline, Diff, Finding}

  @all_rules [
    Backfill.Harness.Rules.AuthorizeFalseInWeb,
    Backfill.Harness.Rules.MissingActorInWeb,
    Backfill.Harness.Rules.GlPostingBypass,
    Backfill.Harness.Rules.AccountCodeLookup,
    Backfill.Harness.Rules.FloatMoney,
    Backfill.Harness.Rules.RawSqlWithoutTenant,
    Backfill.Harness.Rules.WebhookSignature,
    Backfill.Harness.Rules.ResourceMissingRls,
    Backfill.Harness.Rules.PutTenantWithoutTransaction,
    Backfill.Harness.Rules.DisconnectedMountQuery,
    Backfill.Harness.Rules.PubsubSubscribeWithoutConnected,
    Backfill.Harness.Rules.ObanArgsAtomKeys,
    Backfill.Harness.Rules.ApiControllerHelperDrift,
    Backfill.Harness.Rules.WebLayerHelperDrift,
    Backfill.Harness.Rules.LocalNormalizationHelperDrift
  ]

  @rule_ids Enum.map(@all_rules, & &1.id())
  @duplicate_rule_ids @rule_ids -- Enum.uniq(@rule_ids)

  if @duplicate_rule_ids != [] do
    raise "duplicate harness rule IDs: #{Enum.join(@duplicate_rule_ids, ", ")}"
  end

  @doc false
  @spec rule_ids() :: [String.t()]
  def rule_ids, do: @rule_ids

  @doc """
  Run rules against an explicit list of files.

  Options:
  - `:only` — list of rule IDs to run (e.g., `["BF001", "BF003"]`)
  - `:severity` — minimum severity to return (`:warning` or `:error`)
  - `:exclude_baseline` — omit existing BF002 call sites from the results
  - `:repo_root` — override repo root for file resolution (used by tests)
  """
  @spec run([String.t()], keyword()) :: [Finding.t()]
  def run(files, opts \\ []) do
    rules = filter_rules(opts)

    files
    |> Enum.filter(&String.ends_with?(&1, ".ex"))
    |> Enum.flat_map(fn file ->
      contents = read_file(file, opts)
      run_rules_on_file(rules, file, contents)
    end)
    |> filter_severity(opts)
    |> sort_findings()
    |> exclude_baseline(opts)
  end

  @doc """
  Run rules against all `.ex` files in the repo.
  """
  @spec run_all(keyword()) :: [Finding.t()]
  def run_all(opts \\ []) do
    {:ok, root} = Diff.repo_root()

    files =
      Path.join(root, "apps/**/*.ex")
      |> Path.wildcard()
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.reject(&excluded_path?/1)

    run(files, Keyword.put_new(opts, :repo_root, root))
  end

  defp filter_rules(opts) do
    case Keyword.get(opts, :only) do
      nil -> @all_rules
      ids -> Enum.filter(@all_rules, fn rule -> rule.id() in ids end)
    end
  end

  defp exclude_baseline(findings, opts) do
    if opts[:exclude_baseline], do: BF002Baseline.new_findings(findings), else: findings
  end

  defp run_rules_on_file(rules, file, contents) do
    ignored = ignored_rules(contents)

    for rule <- rules,
        rule_applies?(rule, file),
        rule.id() not in ignored,
        finding <- rule.check(file, contents),
        do: finding
  end

  defp rule_applies?(Backfill.Harness.Rules.AuthorizeFalseInWeb, file),
    do: web_layer_file?(file)

  defp rule_applies?(Backfill.Harness.Rules.MissingActorInWeb, file),
    do: web_layer_file?(file)

  defp rule_applies?(Backfill.Harness.Rules.DisconnectedMountQuery, file),
    do: live_view_file?(file)

  defp rule_applies?(Backfill.Harness.Rules.PubsubSubscribeWithoutConnected, file),
    do: live_view_file?(file)

  defp rule_applies?(Backfill.Harness.Rules.WebhookSignature, file),
    do: webhook_controller_file?(file)

  defp rule_applies?(Backfill.Harness.Rules.ResourceMissingRls, file),
    do: resource_file?(file)

  defp rule_applies?(_rule, _file), do: true

  defp live_view_file?(path) do
    String.contains?(path, "/live/") and String.ends_with?(path, ".ex")
  end

  defp web_layer_file?(path) do
    String.contains?(path, "/backfill_web/") and
      (String.contains?(path, "/live/") or
         String.contains?(path, "/controllers/") or
         String.contains?(path, "/mcp/") or
         String.contains?(path, "/helpers/"))
  end

  defp webhook_controller_file?(path) do
    filename = Path.basename(path)

    String.contains?(path, "/controllers/") and
      (filename == "webhook_controller.ex" or
         String.ends_with?(filename, "_webhook_controller.ex"))
  end

  defp resource_file?(path) do
    String.contains?(path, "/resources/") and String.ends_with?(path, ".ex")
  end

  defp excluded_path?(path) do
    String.contains?(path, "/tmp/") or
      String.contains?(path, "/harness/") or
      String.contains?(path, "/test/")
  end

  defp ignored_rules(contents) do
    if String.contains?(contents, "harness:ignore") do
      for line <- String.split(contents, "\n"),
          [_, ids] <- [Regex.run(~r/#\s*harness:ignore\s+(.+)/, line)],
          id <- String.split(ids),
          do: id
    else
      []
    end
  end

  defp read_file(file, opts) do
    root =
      case Keyword.get(opts, :repo_root) do
        nil ->
          {:ok, r} = Diff.repo_root()
          r

        r ->
          r
      end

    full_path = Path.join(root, file)

    case File.read(full_path) do
      {:ok, contents} -> contents
      {:error, _} -> ""
    end
  end

  defp filter_severity(findings, opts) do
    case Keyword.get(opts, :severity) do
      :error -> Enum.filter(findings, &(&1.severity == :error))
      _ -> findings
    end
  end

  defp sort_findings(findings) do
    Enum.sort_by(findings, fn f ->
      {severity_order(f.severity), f.file, f.line}
    end)
  end

  defp severity_order(:error), do: 0
  defp severity_order(:warning), do: 1
end

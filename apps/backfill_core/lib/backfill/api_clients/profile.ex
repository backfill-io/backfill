# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.ApiClients.Profile do
  @moduledoc "Route access and maximum grants for a tenant API credential."
  import Ecto.Changeset

  @summary ~w(reports:summary finance:activity)
  @private @summary ++ ["proposals:write"]
  @detailed ~w(finance:read reports:read banking:read proposals:write)
  @operator ~w(finance:read reports:read banking:read receivables:write receivables:approve journals:create banking:categorize banking:apply_payment proposals:write)

  @doc """
  The narrowest profile that can use every chosen grant.

  People choose what a key can see and do. The profile only records which API
  routes that choice needs, so nobody has to pick one.
  """
  def for_scopes(scopes) do
    cond do
      scopes == ["proposals:write"] -> "submission"
      "reports:summary" in scopes -> "private_agent"
      scopes -- @detailed == [] -> "detailed_agent"
      scopes -- @operator == [] -> "operator"
      true -> "legacy"
    end
  end

  def validate(changeset) do
    profile = get_field(changeset, :profile)
    scopes = get_field(changeset, :scopes)

    cond do
      changed?(changeset, :profile) and changeset.data.id != nil ->
        add_error(changeset, :profile, "issue a new key to change its purpose")

      not valid?(profile, scopes) ->
        add_error(changeset, :scopes, "choose grants compatible with this purpose")

      profile != "legacy" and changeset.data.id != nil and scopes -- changeset.data.scopes != [] ->
        add_error(changeset, :scopes, "issue a new key for additional grants")

      true ->
        changeset
    end
  end

  # Previously issued empty keys authenticate with no grants. Changesets
  # still require a nonempty list for issuance and updates.
  def valid?("legacy", scopes) when is_list(scopes),
    do: Enum.all?(scopes, &is_binary/1) and not Enum.any?(@summary, &(&1 in scopes))

  def valid?("private_agent", scopes) when is_list(scopes),
    do: "reports:summary" in scopes and scopes -- @private == []

  def valid?("detailed_agent", scopes) when is_list(scopes),
    do: "finance:read" in scopes and scopes -- @detailed == []

  def valid?("submission", scopes), do: scopes == ["proposals:write"]

  def valid?("operator", scopes) when is_list(scopes),
    do:
      "finance:read" in scopes and scopes -- @operator == [] and
        ("banking:apply_payment" not in scopes or "banking:read" in scopes)

  def valid?(_, _), do: false

  # New routes are inaccessible to private and submission keys unless the
  # router explicitly classifies them. The controller also checks exact grants.
  def allows?(_, :access), do: true
  def allows?("private_agent", surface), do: surface in [:summary, :proposal]
  def allows?("submission", surface), do: surface == :proposal

  def allows?(profile, surface),
    do: profile in ["legacy", "operator", "detailed_agent"] and surface != :summary
end

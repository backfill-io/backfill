# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Checks.HasPermission do
  @moduledoc """
  Ash policy check that verifies the actor has a specific permission.

  Uses the `Backfill.Permissions` module to check if the actor's role
  grants the required permission.

  ## Usage

  In an Ash resource policy:

      policies do
        policy action_type(:read) do
          authorize_if({Backfill.Checks.HasPermission, permission: "finance:read"})
        end

        policy action_type([:create, :update, :destroy]) do
          authorize_if({Backfill.Checks.HasPermission, permission: "finance:write"})
        end
      end

  ## Permission Format

  Permissions follow the pattern "domain:action":
  - `finance:read` - Read access to finance resources
  - `finance:write` - Write access to finance resources
  - `reports:read` - Read access to reports
  - `team:write` - Manage team members

  Admins have `*` which grants all permissions.

  ## Options

  - `:permission` (required) - The permission string to check
  """

  use Ash.Policy.SimpleCheck

  alias Backfill.Permissions

  @impl true
  def describe(opts) do
    permission = Keyword.fetch!(opts, :permission)
    "actor has permission: #{permission}"
  end

  @impl true
  def match?(nil, _context, _opts), do: false

  def match?(%{is_system_admin: true}, _context, _opts), do: true

  def match?(actor, context, opts) do
    permission = Keyword.fetch!(opts, :permission)

    Permissions.has_permission?(actor, permission) or
      Backfill.BookkeepingAccess.permits?(actor, context, permission)
  end
end

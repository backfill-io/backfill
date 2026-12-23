# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.AuditLog do
  @moduledoc """
  Ash resource for tenant-level audit logs.

  Records all meaningful actions performed by users, the system, or API clients
  within a tenant. This table is append-only and immutable at the database level.

  ## Actor Types

  - `"user"` - Action performed by an authenticated user
  - `"system"` - Action performed by background jobs or automated processes
  - `"api"` - Action performed via API client authentication

  ## Action Naming Convention

  Actions use dot-notation: `{resource_type}.{action_name}`

  Examples:
  - `"invoice.create"` - Invoice created
  - `"tenant_user.create_invite"` - Team member invited
  - `"settings.updated"` - Tenant settings changed
  """
  use Ash.Resource,
    domain: Backfill.Domains.Platform,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Backfill.Audit.Redaction

  postgres do
    table("audit_logs")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
    global?(true)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :tenant_id, :uuid do
      allow_nil?(false)
    end

    attribute :actor_type, :string do
      allow_nil?(false)
    end

    attribute :actor_id, :uuid do
      allow_nil?(true)
    end

    attribute :actor_label, :string do
      allow_nil?(true)
    end

    attribute :action, :string do
      allow_nil?(false)
    end

    attribute :resource_type, :string do
      allow_nil?(true)
    end

    attribute :resource_id, :uuid do
      allow_nil?(true)
    end

    attribute :summary, :string do
      allow_nil?(false)
    end

    attribute :metadata, :map do
      default(%{})
    end

    attribute :ip_address, :string do
      allow_nil?(true)
    end

    create_timestamp(:inserted_at, type: :utc_datetime_usec)
  end

  # Historical events are immutable. Apply the same protection to all read
  # actions, including the activity timeline and the tenant audit log.
  preparations do
    prepare(fn query, _context ->
      Ash.Query.after_action(query, fn _query, logs ->
        {:ok, Enum.map(logs, &Redaction.event/1)}
      end)
    end)
  end

  actions do
    defaults([:read])

    create :create do
      primary?(true)

      accept([
        :tenant_id,
        :actor_type,
        :actor_id,
        :actor_label,
        :action,
        :resource_type,
        :resource_id,
        :summary,
        :metadata,
        :ip_address
      ])

      # Cover direct writes and jobs enqueued by earlier notifier versions.
      change(fn changeset, _context ->
        Ash.Changeset.update_change(changeset, :metadata, &Redaction.metadata/1)
      end)
    end

    read :list_for_tenant do
      argument(:action_filter, :string, allow_nil?: true)
      argument(:resource_type_filter, :string, allow_nil?: true)
      argument(:actor_id_filter, :uuid, allow_nil?: true)

      filter(
        expr(
          (is_nil(^arg(:action_filter)) or contains(action, ^arg(:action_filter))) and
            (is_nil(^arg(:resource_type_filter)) or
               resource_type == ^arg(:resource_type_filter)) and
            (is_nil(^arg(:actor_id_filter)) or actor_id == ^arg(:actor_id_filter))
        )
      )
    end

    read :list_for_resource do
      argument(:resource_type, :string, allow_nil?: false)
      argument(:resource_id, :uuid, allow_nil?: false)

      filter(
        expr(
          resource_type == ^arg(:resource_type) and
            resource_id == ^arg(:resource_id)
        )
      )

      prepare(fn query, _context ->
        query
        |> Ash.Query.sort(inserted_at: :desc)
      end)
    end
  end
end

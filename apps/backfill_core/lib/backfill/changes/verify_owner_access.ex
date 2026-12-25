# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Changes.VerifyOwnerAccess do
  @moduledoc """
  Ash change that verifies the actor can access the owning record of an attachment.

  Used on Attachment create/destroy actions to delegate authorization to the
  owning record's resource policies rather than duplicating them on Attachment.

  ## Write check (create/destroy)

  Two-step verification:
  1. `Ash.get/3` with actor — exercises the owning resource's read policies
     (tenant check, domain permission). If the actor can't even see the record,
     the attachment operation is denied.
  2. `Permissions.has_permission?/2` — checks that the actor has the owning
     resource's write permission (e.g., `finance:write` for invoices).

  This is necessary because `Ash.get` with actor only exercises read policies,
  not write policies.

  ## Options

  - `:mode` — `:write` (default) or `:read`. Write mode checks both read access
    and write permission. Read mode only checks read access.
  """
  use Ash.Resource.Change

  alias Backfill.Attachments.RecordTypes
  alias Backfill.Permissions

  @impl true
  def change(changeset, opts, context) do
    mode = Keyword.get(opts, :mode, :write)

    Ash.Changeset.before_action(changeset, fn changeset ->
      actor = context.actor
      record_type = Ash.Changeset.get_attribute(changeset, :record_type)
      record_id = Ash.Changeset.get_attribute(changeset, :record_id)
      tenant = changeset.tenant

      # Invoice approval and attachment writes share the canonical head lock.
      # Locking only existing attachment rows would miss a concurrent upload.
      if record_type == "invoice" and is_binary(record_id) and is_binary(tenant) do
        Backfill.Repo.document_version_xact_lock(tenant, record_id)
      end

      # System admins bypass owner checks (they already bypass policies)
      if is_map(actor) and Map.get(actor, :is_system_admin) == true do
        changeset
      else
        verify_access(changeset, record_type, record_id, actor, tenant, mode)
      end
    end)
  end

  defp verify_access(changeset, record_type, record_id, actor, tenant, mode) do
    unless RecordTypes.valid_type?(record_type) do
      raise ArgumentError, "unknown record type: #{record_type}"
    end

    if is_nil(tenant) do
      Ash.Changeset.add_error(changeset,
        field: :tenant_id,
        message: "tenant context is required"
      )
    else
      {module, write_perm} = RecordTypes.resource_and_write_perm(record_type)

      case Ash.get(module, record_id, actor: actor, tenant: tenant) do
        {:ok, owner_record} ->
          verify_owner(changeset, record_type, owner_record, actor, mode, write_perm)

        {:error, _} ->
          Ash.Changeset.add_error(changeset,
            field: :record_id,
            message: "cannot access owning #{record_type} record"
          )
      end
    end
  end

  defp writable?(actor, owner, action, permission) do
    Permissions.has_permission?(actor, permission) or
      Backfill.BookkeepingAccess.attach?(actor, owner, action)
  end

  defp verify_owner(changeset, record_type, owner_record, actor, mode, write_perm) do
    tenant = changeset.tenant
    owner_tenant_id = Map.get(owner_record, :tenant_id)
    input_tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    cond do
      is_nil(owner_tenant_id) ->
        Ash.Changeset.add_error(changeset,
          field: :tenant_id,
          message: "owning #{record_type} record is missing tenant_id"
        )

      to_string(owner_tenant_id) != to_string(tenant) ->
        Ash.Changeset.add_error(changeset,
          field: :tenant_id,
          message: "tenant context does not match owning #{record_type} record"
        )

      not is_nil(input_tenant_id) and
          to_string(input_tenant_id) != to_string(owner_tenant_id) ->
        Ash.Changeset.add_error(changeset,
          field: :tenant_id,
          message: "tenant_id must match owning #{record_type} record"
        )

      mode == :write and not writable?(actor, owner_record, changeset.action.name, write_perm) ->
        Ash.Changeset.add_error(changeset,
          field: :record_id,
          message: "insufficient write permission on #{record_type}"
        )

      true ->
        Ash.Changeset.force_change_attribute(changeset, :tenant_id, owner_tenant_id)
    end
  end
end

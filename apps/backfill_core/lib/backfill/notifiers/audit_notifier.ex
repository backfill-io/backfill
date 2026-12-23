# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Notifiers.AuditNotifier do
  @moduledoc """
  Ash Notifier that automatically records audit events for resource mutations.

  When attached to an Ash resource via `notifiers: [Backfill.Notifiers.AuditNotifier]`,
  it captures all create, update, and destroy actions and records them as audit events.

  The notifier extracts actor information from the `Backfill.Actor` struct passed
  through Ash operations, derives the resource type from the module name, and
  builds a human-readable summary.

  ## Usage

      defmodule MyResource do
        use Ash.Resource,
          domain: ...,
          notifiers: [Backfill.Notifiers.AuditNotifier]

        # ...
      end

  ## Skipped Actions

  - Read actions (no mutation to audit)
  - Actions explicitly listed in `@skip_actions`
  """
  use Ash.Notifier

  alias Backfill.Documents.RecordDisplay
  alias Backfill.TaxIdPrivacy

  require Logger

  # Actions that should not generate audit events
  @skip_actions [:read]

  @impl true
  def notify(%Ash.Notifier.Notification{
        resource: resource,
        action: %{name: action_name, type: action_type},
        data: data,
        changeset: changeset,
        actor: actor
      }) do
    unless skip?(action_type, action_name) or skip_audit?(changeset) do
      tenant_id = extract_tenant_id(data)

      if tenant_id do
        {actor_type, actor_id, actor_label} = extract_actor(actor)
        resource_type = resource_type_from_module(resource)
        resource_id = extract_resource_id(data)
        ip_address = extract_ip_address(actor)

        metadata =
          action_type
          |> build_metadata(changeset, data)
          |> maybe_add_impersonation_context(actor)

        Backfill.Audit.log_async(%{
          tenant_id: tenant_id,
          actor_type: actor_type,
          actor_id: actor_id,
          actor_label: actor_label,
          action: "#{resource_type}.#{action_name}",
          resource_type: resource_type,
          resource_id: resource_id,
          summary: build_summary(actor_label, action_name, resource_type, data),
          metadata: metadata,
          ip_address: ip_address
        })
      end
    end

    :ok
  end

  def notify(_notification), do: :ok

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp skip?(:read, _), do: true
  defp skip?(_, action_name) when action_name in @skip_actions, do: true
  defp skip?(_, _), do: false

  defp skip_audit?(%Ash.Changeset{context: %{skip_audit: true}}), do: true
  defp skip_audit?(_), do: Process.get(:skip_audit) == true

  defp extract_tenant_id(%{tenant_id: tenant_id}) when is_binary(tenant_id), do: tenant_id
  defp extract_tenant_id(_), do: nil

  defp extract_resource_id(%{id: id}) when is_binary(id), do: id
  defp extract_resource_id(_), do: nil

  defp extract_ip_address(%Backfill.Actor{ip_address: ip}) when is_binary(ip), do: ip
  defp extract_ip_address(_), do: nil

  defp extract_actor(%Backfill.Actor{user: nil, is_system_admin: true}),
    do: {"system", nil, "System"}

  defp extract_actor(%Backfill.Actor{impersonator: %{id: id} = user}) do
    label = Map.get(user, :name) || Map.get(user, :email) || "User"
    {"user", id, label}
  end

  defp extract_actor(%Backfill.Actor{user: %{id: id} = user}) do
    label = Map.get(user, :name) || Map.get(user, :email) || "User"
    {"user", id, label}
  end

  defp extract_actor(%Backfill.Actor{user: nil, api_client_id: id, api_client_name: name})
       when is_binary(id),
       do: {"api_client", id, name || "API Client"}

  defp extract_actor(%Backfill.Actor{user: nil, tenant: _tenant}),
    do: {"api", nil, "API Client"}

  defp extract_actor(nil), do: {"system", nil, "System"}

  defp extract_actor(actor) do
    Logger.warning("Unknown actor type in audit notifier: #{inspect(actor)}")
    {"system", nil, "System"}
  end

  defp resource_type_from_module(module) do
    module
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end

  defp build_summary(actor_label, action_name, resource_type, data) do
    actor = actor_label || "System"
    action_verb = humanize_action(action_name)
    type = humanize_resource_type(resource_type)
    identifier = extract_display_id(data)

    if identifier do
      "#{actor} #{action_verb} #{type} #{identifier}"
    else
      "#{actor} #{action_verb} #{type}"
    end
  end

  defp humanize_action(:create), do: "created"
  defp humanize_action(:ingest), do: "created"
  defp humanize_action(:update), do: "updated"
  defp humanize_action(:destroy), do: "deleted"
  defp humanize_action(:create_invite), do: "invited"
  defp humanize_action(:accept_invite), do: "accepted invite for"

  defp humanize_action(action) when is_atom(action),
    do: action |> Atom.to_string() |> String.replace("_", " ")

  defp humanize_action(action) when is_binary(action), do: String.replace(action, "_", " ")

  defp humanize_resource_type(type) do
    type
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp extract_display_id(data) do
    # Audit summaries can outlive access to the record. Keep descriptive fallbacks
    # such as payment amounts and memos out of the audit trail.
    cond do
      name = Map.get(data, :name) -> name
      number = RecordDisplay.number(data) -> "##{number}"
      email = Map.get(data, :email) -> email
      email = Map.get(data, :invited_email) -> email
      reference = RecordDisplay.reference(data) -> reference
      id = Map.get(data, :id) -> String.slice(to_string(id), 0..7) <> ".."
      true -> nil
    end
  end

  defp build_metadata(:create, _changeset, data) do
    # For creates, store key identifying fields (not the full record)
    safe_fields = [
      :id,
      :name,
      :status,
      :source_system,
      :source_id,
      :email,
      :invoice_number,
      :receipt_number,
      :bill_number,
      :item_type,
      :type
    ]

    data
    |> safe_map_from_struct()
    |> Map.take(safe_fields)
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp build_metadata(:update, changeset, _data) do
    # For updates, capture changed attributes from the changeset
    changes = extract_changes(changeset)

    if map_size(changes) > 0 do
      %{changes: changes}
    else
      %{}
    end
  end

  defp build_metadata(:destroy, _changeset, data) do
    %{deleted_id: Map.get(data, :id)}
  end

  defp build_metadata(_, _, _), do: %{}

  defp maybe_add_impersonation_context(
         metadata,
         %Backfill.Actor{impersonator: %{id: admin_id} = admin, user: %{id: target_id} = target}
       ) do
    metadata
    |> Map.put(:impersonator_user_id, admin_id)
    |> Map.put(:impersonator_label, actor_label(admin))
    |> Map.put(:impersonated_user_id, target_id)
    |> Map.put(:impersonated_user_label, actor_label(target))
  end

  defp maybe_add_impersonation_context(metadata, _actor), do: metadata

  defp actor_label(%{name: name}) when is_binary(name) and name != "", do: name
  defp actor_label(%{email: email}) when is_binary(email) and email != "", do: email
  defp actor_label(_user), do: "User"

  defp extract_changes(%Ash.Changeset{} = cs) do
    cs.resource
    |> Ash.Resource.Info.attributes()
    |> Enum.reduce(%{}, fn attr, acc ->
      if attr.name not in [:updated_at, :inserted_at] do
        case {attr.sensitive?, Ash.Changeset.fetch_change(cs, attr.name)} do
          {true, {:ok, _new_value}} ->
            Map.put(acc, attr.name, %{redacted: true})

          {false, {:ok, new_value}} ->
            Map.put(acc, attr.name, %{
              from: inspect_value(Map.get(cs.data, attr.name)),
              to: inspect_value(new_value)
            })

          {_, :error} ->
            acc
        end
      else
        acc
      end
    end)
  rescue
    _ -> %{}
  end

  defp extract_changes(_), do: %{}

  defp inspect_value(%Decimal{} = d), do: Decimal.to_string(d)
  defp inspect_value(v) when is_binary(v), do: v
  defp inspect_value(v) when is_number(v), do: v
  defp inspect_value(v) when is_boolean(v), do: v
  defp inspect_value(v) when is_atom(v), do: Atom.to_string(v)
  # Remove identifiers while we still have the original map keys. inspect/1
  # turns nested metadata into opaque strings and can truncate long values.
  defp inspect_value(v), do: inspect(TaxIdPrivacy.without_identifiers(v))

  defp safe_map_from_struct(%{__struct__: _} = struct) do
    try do
      Map.from_struct(struct)
    rescue
      _ -> %{}
    end
  end

  defp safe_map_from_struct(map) when is_map(map), do: map
  defp safe_map_from_struct(_), do: %{}
end

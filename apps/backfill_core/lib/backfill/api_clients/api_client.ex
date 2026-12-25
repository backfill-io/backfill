# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.ApiClients.ApiClient do
  @moduledoc """
  Represents an API client credential that can push inbound documents.
  """
  use Ecto.Schema
  alias Backfill.ApiClients.Profile
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "api_clients" do
    field(:profile, :string, default: "legacy")
    field(:name, :string)
    field(:token_hash, :binary)
    field(:token_prefix, :string)
    field(:tenant_id, :binary_id)
    field(:scopes, {:array, :string}, default: [])
    field(:expires_at, :utc_datetime_usec)
    field(:revoked_at, :utc_datetime_usec)
    field(:last_used_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(api_client, attrs) do
    create_changeset(api_client, attrs)
  end

  def create_changeset(api_client, attrs) do
    api_client
    |> cast(attrs, [
      :profile,
      :name,
      :token_hash,
      :token_prefix,
      :tenant_id,
      :scopes,
      :expires_at,
      :last_used_at
    ])
    |> validate_required([:name, :token_hash, :token_prefix, :tenant_id])
    |> Profile.validate()
    |> validate_scopes_present()
    |> unique_constraint(:token_hash)
  end

  def update_changeset(api_client, attrs) do
    api_client
    |> cast(attrs, [:name, :scopes, :expires_at, :profile])
    |> validate_required([:name, :token_hash, :token_prefix, :tenant_id])
    |> Profile.validate()
    |> validate_scopes_present()
    |> unique_constraint(:token_hash)
  end

  def lifecycle_changeset(api_client, attrs) do
    cast(api_client, attrs, [:expires_at, :revoked_at, :last_used_at])
  end

  defp validate_scopes_present(changeset) do
    scopes = get_field(changeset, :scopes) || []

    if Enum.empty?(scopes) do
      add_error(changeset, :scopes, "must include at least one scope")
    else
      changeset
    end
  end
end

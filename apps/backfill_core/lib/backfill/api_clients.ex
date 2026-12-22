# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.ApiClients do
  @moduledoc """
  Manages API clients used for inbound ingestion authentication.
  """
  import Ecto.Query
  alias Backfill.ApiClients.ApiClient
  alias Backfill.ApiClients.IdempotencyRecord
  alias Backfill.ApiClients.Profile
  alias Backfill.Repo
  alias Backfill.Tenants

  @last_used_touch_interval_seconds 3600
  @default_expiry_days 365
  @idempotency_ttl_seconds 86_400

  @spec create_api_client(map()) :: {:ok, ApiClient.t()} | {:error, Ecto.Changeset.t()}
  def create_api_client(attrs) do
    tenant_id = attrs[:tenant_id] || attrs["tenant_id"]

    attrs = put_default_expiry(attrs)
    changeset = ApiClient.create_changeset(%ApiClient{}, attrs)

    if tenant_id do
      Repo.transact(fn ->
        Repo.put_tenant(tenant_id)
        Repo.insert(changeset)
      end)
    else
      Repo.insert(changeset)
    end
  end

  @spec get_by_token(String.t()) :: ApiClient.t() | nil
  def get_by_token(token) when is_binary(token) do
    hash = :crypto.hash(:sha256, token)
    now = DateTime.utc_now()

    # API token lookup is cross-tenant (we don't know the tenant yet).
    # Enable cross_tenant_lookup to bypass the tenant_isolation RLS policy.
    Repo.with_cross_tenant_lookup(fn ->
      ApiClient
      |> where([c], c.token_hash == ^hash)
      |> where([c], is_nil(c.revoked_at))
      |> where([c], is_nil(c.expires_at) or c.expires_at > ^now)
      |> Repo.one()
    end)
    |> verified_profile()
    |> touch_last_used(now)
    |> maybe_attach_tenant()
  end

  defp verified_profile(nil), do: nil

  defp verified_profile(client) do
    if Profile.valid?(client.profile, client.scopes), do: client
  end

  @spec list_for_tenant(String.t()) :: [ApiClient.t()]
  def list_for_tenant(tenant_id) when is_binary(tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      ApiClient
      |> where([c], c.tenant_id == ^tenant_id)
      |> order_by([c], desc: c.inserted_at)
      |> Repo.all()
    end)
  end

  @spec update_api_client(ApiClient.t(), map()) ::
          {:ok, ApiClient.t()} | {:error, Ecto.Changeset.t()}
  def update_api_client(%ApiClient{} = client, attrs) do
    Repo.transaction(fn ->
      Repo.put_tenant(client.tenant_id)

      # Never restore grants removed by another administrator's concurrent update.
      current =
        Repo.one!(
          from(c in ApiClient,
            where: c.id == ^client.id and c.tenant_id == ^client.tenant_id,
            lock: "FOR UPDATE"
          )
        )

      case current |> ApiClient.update_changeset(attrs) |> Repo.update() do
        {:ok, client} -> client
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @spec delete_api_client(ApiClient.t()) :: {:ok, ApiClient.t()} | {:error, Ecto.Changeset.t()}
  def delete_api_client(%ApiClient{} = client) do
    revoke_api_client(client)
  end

  @spec revoke_api_client(ApiClient.t()) :: {:ok, ApiClient.t()} | {:error, Ecto.Changeset.t()}
  def revoke_api_client(%ApiClient{} = client) do
    Repo.transaction(fn ->
      Repo.put_tenant(client.tenant_id)

      case client
           |> ApiClient.lifecycle_changeset(%{revoked_at: DateTime.utc_now()})
           |> Repo.update() do
        {:ok, client} -> client
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @spec get_api_client(String.t()) :: ApiClient.t() | nil
  def get_api_client(id) when is_binary(id) do
    ApiClient
    |> where([c], c.id == ^id)
    |> where([c], is_nil(c.revoked_at))
    |> Repo.one()
  end

  @spec get_api_client(String.t(), String.t()) :: ApiClient.t() | nil
  def get_api_client(id, tenant_id) when is_binary(id) and is_binary(tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      ApiClient
      |> where([c], c.id == ^id and c.tenant_id == ^tenant_id)
      |> where([c], is_nil(c.revoked_at))
      |> Repo.one()
    end)
  end

  @spec claim_idempotency_key(String.t(), String.t(), String.t(), map()) ::
          {:ok, {:started, IdempotencyRecord.t()} | {:replay, IdempotencyRecord.t()}}
          | {:error, :different_request | :in_progress}
  def claim_idempotency_key(tenant_id, api_client_id, key, request)
      when is_binary(tenant_id) and is_binary(api_client_id) and is_binary(key) and
             is_map(request) do
    now = DateTime.utc_now()
    key_hash = :crypto.hash(:sha256, key)
    request_hash = Map.fetch!(request, :request_hash)

    attrs = %{
      tenant_id: tenant_id,
      api_client_id: api_client_id,
      key_hash: key_hash,
      key_prefix: String.slice(key, 0, 16),
      request_hash: request_hash,
      method: Map.fetch!(request, :method),
      path: Map.fetch!(request, :path),
      query_string: Map.get(request, :query_string),
      status: "in_progress",
      expires_at: DateTime.add(now, @idempotency_ttl_seconds, :second)
    }

    Repo.transaction(fn ->
      Repo.put_tenant(tenant_id)
      delete_expired_idempotency_records(tenant_id, api_client_id, key_hash, now)

      case get_idempotency_record(tenant_id, api_client_id, key_hash) do
        nil ->
          insert_idempotency_record(attrs)

        record ->
          existing_idempotency_result(record, request_hash)
      end
    end)
    |> case do
      {:ok, {:conflict, reason}} -> {:error, reason}
      {:ok, result} -> {:ok, result}
      {:error, _reason} -> {:error, :in_progress}
    end
  end

  @spec complete_idempotency_record(IdempotencyRecord.t(), map()) ::
          {:ok, IdempotencyRecord.t() | nil} | {:error, Ecto.Changeset.t()}
  def complete_idempotency_record(%IdempotencyRecord{} = record, response)
      when is_map(response) do
    attrs = %{
      status: "completed",
      response_status: Map.fetch!(response, :status),
      response_body: Map.fetch!(response, :body),
      response_hash: :crypto.hash(:sha256, Map.fetch!(response, :body)),
      response_headers: Map.get(response, :headers, %{})
    }

    Repo.transaction(fn ->
      Repo.put_tenant(record.tenant_id)

      with %IdempotencyRecord{} = current <- Repo.get(IdempotencyRecord, record.id),
           {:ok, updated} <- current |> IdempotencyRecord.changeset(attrs) |> Repo.update() do
        updated
      else
        nil -> nil
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @spec delete_expired_idempotency_records(String.t(), DateTime.t()) :: non_neg_integer()
  def delete_expired_idempotency_records(tenant_id, now \\ DateTime.utc_now())
      when is_binary(tenant_id) do
    Repo.transaction(fn ->
      Repo.put_tenant(tenant_id)

      {deleted_count, _records} =
        IdempotencyRecord
        |> where(
          [record],
          record.tenant_id == ^tenant_id and record.expires_at < ^now
        )
        |> Repo.delete_all()

      deleted_count
    end)
    |> case do
      {:ok, deleted_count} -> deleted_count
      {:error, reason} -> raise "Failed to delete expired idempotency records: #{inspect(reason)}"
    end
  end

  @spec generate_token() :: %{token: String.t(), token_hash: binary(), token_prefix: String.t()}
  def generate_token do
    raw = "bf_live_" <> Base.encode64(:crypto.strong_rand_bytes(32), padding: false)
    hash = :crypto.hash(:sha256, raw)
    prefix = String.slice(raw, 0, 14) <> "..."
    %{token: raw, token_hash: hash, token_prefix: prefix}
  end

  defp maybe_attach_tenant(nil), do: nil

  defp maybe_attach_tenant(client) do
    tenant = Tenants.get_tenant!(client.tenant_id)
    Map.put(client, :tenant, tenant)
  end

  defp put_default_expiry(attrs) when is_map(attrs) do
    if Map.has_key?(attrs, :expires_at) or Map.has_key?(attrs, "expires_at") do
      attrs
    else
      field = if Map.has_key?(attrs, "tenant_id"), do: "expires_at", else: :expires_at
      Map.put(attrs, field, default_expires_at())
    end
  end

  defp default_expires_at do
    DateTime.utc_now()
    |> DateTime.add(@default_expiry_days * 86_400, :second)
    |> DateTime.truncate(:microsecond)
  end

  defp touch_last_used(nil, _now), do: nil

  defp touch_last_used(%ApiClient{} = client, now) do
    if touch_last_used?(client.last_used_at, now) do
      update_last_used(client, now)
    else
      client
    end
  end

  defp touch_last_used?(nil, _now), do: true

  defp touch_last_used?(last_used_at, now) do
    DateTime.diff(now, last_used_at, :second) >= @last_used_touch_interval_seconds
  end

  defp update_last_used(client, now) do
    Repo.transaction(fn ->
      Repo.put_tenant(client.tenant_id)

      client
      |> ApiClient.lifecycle_changeset(%{last_used_at: DateTime.truncate(now, :microsecond)})
      |> Repo.update()
      |> case do
        {:ok, updated} -> updated
        {:error, _changeset} -> client
      end
    end)
    |> case do
      {:ok, updated} -> updated
      {:error, _reason} -> client
    end
  end

  defp delete_expired_idempotency_records(tenant_id, api_client_id, key_hash, now) do
    IdempotencyRecord
    |> where(
      [record],
      record.tenant_id == ^tenant_id and record.api_client_id == ^api_client_id and
        record.key_hash == ^key_hash and record.expires_at <= ^now
    )
    |> Repo.delete_all()
  end

  defp insert_idempotency_record(attrs) do
    case %IdempotencyRecord{} |> IdempotencyRecord.changeset(attrs) |> Repo.insert() do
      {:ok, record} -> {:started, record}
      {:error, _changeset} -> Repo.rollback({:conflict, :in_progress})
    end
  end

  defp get_idempotency_record(tenant_id, api_client_id, key_hash) do
    IdempotencyRecord
    |> where(
      [record],
      record.tenant_id == ^tenant_id and record.api_client_id == ^api_client_id and
        record.key_hash == ^key_hash
    )
    |> Repo.one()
  end

  defp existing_idempotency_result(record, request_hash) do
    cond do
      record.request_hash != request_hash ->
        {:conflict, :different_request}

      record.status == "completed" ->
        {:replay, record}

      true ->
        {:conflict, :in_progress}
    end
  end
end

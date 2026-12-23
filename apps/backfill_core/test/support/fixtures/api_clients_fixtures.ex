# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.ApiClientsFixtures do
  @moduledoc false

  alias Backfill.ApiClients
  alias Backfill.ApiClients.ApiClient
  alias Backfill.Repo
  import Backfill.TenantsFixtures

  def trial_operator_reader(tenant) do
    api_client_fixture(%{
      tenant: tenant,
      name: "Trial chart and report reader",
      profile: "operator",
      scopes: ["finance:read", "reports:read"]
    })
  end

  def api_client_fixture(attrs \\ %{}) do
    tenant = Map.get(attrs, :tenant) || tenant_fixture()

    scopes =
      Map.get(attrs, :scopes, [
        "finance:read",
        "finance:write",
        "ledger:write",
        "reports:read",
        "connectors:read",
        "banking:read",
        "banking:write"
      ])

    token_data = ApiClients.generate_token()
    create_attrs = Map.take(attrs, [:expires_at, :profile])
    lifecycle_attrs = Map.take(attrs, [:revoked_at, :last_used_at])

    {:ok, client} =
      ApiClients.create_api_client(
        Map.merge(
          %{
            name: Map.get(attrs, :name, "Test Client"),
            token_hash: token_data.token_hash,
            token_prefix: token_data.token_prefix,
            tenant_id: tenant.id,
            scopes: scopes
          },
          create_attrs
        )
      )

    client = apply_lifecycle_attrs(client, lifecycle_attrs)

    client
    |> Map.put(:tenant, tenant)
    |> Map.put(:token, token_data.token)
  end

  defp apply_lifecycle_attrs(client, attrs) when attrs == %{}, do: client

  defp apply_lifecycle_attrs(client, attrs) do
    Repo.put_tenant(client.tenant_id)

    client
    |> ApiClient.lifecycle_changeset(attrs)
    |> Repo.update!()
  end
end

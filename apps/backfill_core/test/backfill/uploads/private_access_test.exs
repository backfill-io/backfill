# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Uploads.PrivateAccessTest do
  use Backfill.DataCase, async: true

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Domains.Import

  setup do
    {_user, tenant, _membership, owner} = AccountsFixtures.admin_fixture()
    {_peer, _, _, peer} = AccountsFixtures.admin_fixture(%{tenant: tenant})

    private =
      Import.create_upload!(
        %{
          tenant_id: tenant.id,
          filename: "private-evidence.pdf",
          meta: %{"purpose" => "assistant", "user_id" => owner.user.id}
        },
        actor: owner,
        tenant: tenant.id
      )

    company =
      Import.create_upload!(%{tenant_id: tenant.id, filename: "company-evidence.pdf"},
        actor: owner,
        tenant: tenant.id
      )

    %{tenant: tenant, owner: owner, peer: peer, private: private, company: company}
  end

  test "list, search, direct reads and updates isolate private uploads even from another admin",
       ctx do
    assert {:ok, files} =
             Import.list_uploads(nil, nil, %{}, actor: ctx.peer, tenant: ctx.tenant.id)

    assert Enum.map(files, & &1.id) == [ctx.company.id]

    assert {:ok, []} =
             Import.search_uploads("private-evidence", actor: ctx.peer, tenant: ctx.tenant.id)

    assert {:error, _} = Import.get_upload(ctx.private.id, actor: ctx.peer, tenant: ctx.tenant.id)

    assert {:error, _} =
             Import.soft_delete_upload(ctx.private, actor: ctx.peer, tenant: ctx.tenant.id)

    assert {:error, _} =
             Import.mark_upload_uploaded(ctx.private, %{storage_path: "replacement"},
               actor: ctx.peer,
               tenant: ctx.tenant.id
             )

    assert {:ok, private} =
             Import.get_upload(ctx.private.id, actor: ctx.owner, tenant: ctx.tenant.id)

    assert private.status == :pending

    assert {:ok, %{status: :deleted}} =
             Import.soft_delete_upload(private, actor: ctx.owner, tenant: ctx.tenant.id)

    assert {:ok, _} =
             Import.soft_delete_upload(ctx.company, actor: ctx.peer, tenant: ctx.tenant.id)
  end

  test "API actors and other tenants cannot read private files", ctx do
    api_actor = Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write"])
    {_user, other_tenant, _membership, outsider} = AccountsFixtures.admin_fixture()

    for {actor, tenant_id} <- [
          {api_actor, ctx.tenant.id},
          {outsider, ctx.tenant.id},
          {ctx.owner, other_tenant.id}
        ] do
      assert {:error, _} = Import.get_upload(ctx.private.id, actor: actor, tenant: tenant_id)
      assert {:error, _} = Import.soft_delete_upload(ctx.private, actor: actor, tenant: tenant_id)
    end

    assert {:ok, _} = Import.get_upload(ctx.company.id, actor: api_actor, tenant: ctx.tenant.id)
  end

  test "only the evidence staging action can mark a file as proposal evidence", ctx do
    actor = Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write"])
    opts = [actor: actor, tenant: ctx.tenant.id]

    for meta <- [
          %{"purpose" => "financial_proposal"},
          %{purpose: "financial_proposal"},
          %{purpose: :financial_proposal}
        ] do
      assert {:error, _} =
               Import.create_upload(
                 %{tenant_id: ctx.tenant.id, filename: "forged.pdf", meta: meta},
                 opts
               )

      assert {:error, _} = Import.mark_upload_failed(ctx.company, %{meta: meta}, opts)

      assert {:error, _} =
               Import.mark_document_extraction_committed(ctx.company, %{meta: meta}, opts)
    end

    assert {:ok, %{status: :pending, meta: %{}}} = Import.get_upload(ctx.company.id, opts)
  end

  test "private ownership cannot be forged, reassigned or removed", ctx do
    assert {:error, _} =
             Import.create_upload(
               %{
                 tenant_id: ctx.tenant.id,
                 filename: "forged.pdf",
                 meta: %{"purpose" => "assistant", "user_id" => ctx.owner.user.id}
               },
               actor: ctx.peer,
               tenant: ctx.tenant.id
             )

    for meta <- [%{}, %{"purpose" => "assistant", "user_id" => ctx.peer.user.id}] do
      assert {:error, _} =
               Import.mark_upload_failed(ctx.private, %{meta: meta},
                 actor: ctx.owner,
                 tenant: ctx.tenant.id
               )
    end

    assert {:ok, _} =
             Import.mark_upload_failed(
               ctx.private,
               %{meta: Map.put(ctx.private.meta, "error", "safe code")},
               actor: ctx.owner,
               tenant: ctx.tenant.id
             )
  end
end

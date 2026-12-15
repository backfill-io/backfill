# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.PrivateUploadAuthorizationTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.Accounts.Authentication
  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Assistant
  alias Backfill.Assistant.Attachments
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Finance, Import, Platform}
  alias Backfill.TenantsFixtures
  alias Backfill.TokenSalts
  alias Backfill.Uploads
  alias BackfillWeb.StorageDownloadController

  setup do
    root = Path.join(System.tmp_dir!(), "backfill-private-upload-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)

    previous =
      Map.new(
        [:storage_backend, :local_storage_path],
        &{&1, Application.fetch_env(:backfill_core, &1)}
      )

    Application.put_env(:backfill_core, :storage_backend, :local)
    Application.put_env(:backfill_core, :local_storage_path, root)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:backfill_core, key, value)
        {key, :error} -> Application.delete_env(:backfill_core, key)
      end)

      File.rm_rf!(root)
    end)

    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    tenant =
      Platform.update_tenant_admin_settings!(tenant, %{assistant_enabled: true},
        tenant: tenant.id,
        authorize?: false
      )

    {_owner, _, _, owner} = AccountsFixtures.admin_fixture(%{tenant: tenant})
    {_member, _, _, member} = AccountsFixtures.member_fixture(%{tenant: tenant})

    {viewer, _, membership} =
      AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant, role: :viewer})

    viewer = Actor.new(viewer, tenant, membership)
    bytes = "%PDF-1.4\nSynthetic private assistant evidence.\n%%EOF\n"
    input_path = Path.join(root, "input.pdf")
    File.write!(input_path, bytes)
    assert {:ok, attachment} = Attachments.store(owner, input_path, "private-owner-evidence.pdf")
    private = Import.get_upload!(attachment["id"], Assistant.opts(owner))

    company =
      Uploads.create_session!(
        tenant,
        %{filename: "company-evidence.pdf", content_type: "application/pdf"},
        actor: owner
      )

    company = Uploads.store_blob!(tenant, company, "company bytes", actor: owner)

    %{
      tenant: tenant,
      owner: owner,
      member: member,
      viewer: viewer,
      private: private,
      attachment: attachment,
      company: company,
      bytes: bytes
    }
  end

  test "other members cannot list, search, open, download or delete private uploads", ctx do
    for actor <- [ctx.viewer, ctx.member] do
      {conn, _token} = authenticated_conn(actor)
      {:ok, view, _} = live(conn, "/files")
      assert has_element?(view, "#files-table", ctx.company.filename)
      refute has_element?(view, "#files-table", ctx.private.filename)
      render_click(view, "download_file", %{"id" => ctx.private.id})
      refute_redirected(view)
      render_click(view, "delete_file", %{"id" => ctx.private.id})
      render_click(view, "toggle_select", %{"id" => ctx.private.id})
      render_click(view, "confirm_bulk_action", %{"action" => "delete"})
      assert Import.get_upload!(ctx.private.id, Assistant.opts(ctx.owner)).status == :uploaded

      {:ok, detail, _} = live(conn, "/files/#{ctx.private.id}")
      refute has_element?(detail, "button[phx-click=download_file]")
      assert is_nil(StorageDownloadController.upload_preview_url(ctx.private.id, actor))
      assert {:error, _} = Attachments.blocks(actor, [ctx.attachment])

      {:ok, palette, _} =
        live_isolated(conn, BackfillWeb.CommandPaletteLive,
          session: %{
            "user_token" => get_session(conn, :user_token),
            "current_tenant_id" => ctx.tenant.id
          }
        )

      render_hook(palette, "open", %{})
      render_hook(palette, "search", %{"query" => "evidence"})
      refute has_element?(palette, "[role=option]", ctx.private.filename)
      assert has_element?(palette, "[role=option]", ctx.company.filename)
    end
  end

  test "private URLs require owner session, current membership and new ownership binding", ctx do
    {owner_conn, token} = authenticated_conn(ctx.owner)
    {peer_conn, _} = authenticated_conn(ctx.viewer)
    {_user, _, _, outsider} = AccountsFixtures.admin_fixture()
    {foreign_conn, _} = authenticated_conn(outsider)
    url = StorageDownloadController.upload_preview_url(ctx.private.id, ctx.owner)

    assert response(get(owner_conn, url), 200) == ctx.bytes

    for conn <- [build_conn(), peer_conn, foreign_conn] do
      assert response(get(conn, url), 403) == "Invalid download link"
    end

    legacy_token =
      Phoenix.Token.sign(BackfillWeb.Endpoint, TokenSalts.salt!(:storage_download), %{
        upload_id: ctx.private.id,
        tenant_id: ctx.tenant.id
      })

    legacy_url = "/downloads/uploads?token=#{legacy_token}"
    assert response(get(owner_conn, legacy_url), 403) == "Invalid download link"
    assert response(get(build_conn(), legacy_url), 403) == "Invalid download link"
    assert is_nil(StorageDownloadController.upload_preview_url(ctx.private.id, outsider))

    Authentication.delete_session_token(token)
    assert response(get(owner_conn, url), 403) == "Invalid download link"

    {owner_conn, _} = authenticated_conn(ctx.owner)
    Platform.destroy_tenant_user!(ctx.owner.tenant_user, tenant: ctx.tenant.id, authorize?: false)
    assert response(get(owner_conn, url), 403) == "Invalid download link"
  end

  test "owner access and company-file capabilities remain usable, with deletion revocation",
       ctx do
    {conn, _} = authenticated_conn(ctx.owner)
    {:ok, view, _} = live(conn, "/files/#{ctx.private.id}")
    assert has_element?(view, "#files-table", ctx.private.filename)
    render_click(view, "download_file", %{"id" => ctx.private.id})
    {url, _} = assert_redirect(view)
    assert response(get(conn, url), 200) == ctx.bytes

    company_url = StorageDownloadController.upload_preview_url(ctx.company.id, ctx.viewer)
    assert response(get(build_conn(), company_url), 200) == "company bytes"

    {:ok, view, _} = live(conn, "/files")
    render_click(view, "toggle_select", %{"id" => ctx.private.id})
    render_click(view, "confirm_bulk_action", %{"action" => "delete"})
    assert Import.get_upload!(ctx.private.id, Assistant.opts(ctx.owner)).status == :deleted
    assert response(get(conn, url), 404) == "File not found"
  end

  test "shared proposal evidence is readable only through its exact authorized binding", ctx do
    conversation =
      Store.create_conversation!(
        %{tenant_id: ctx.tenant.id, title: "Evidence"},
        Assistant.opts(ctx.owner)
      )

    message =
      Store.create_message!(
        %{tenant_id: ctx.tenant.id, conversation_id: conversation.id, role: :assistant},
        Assistant.opts(ctx.owner)
      )

    proposal =
      Finance.create_proposal!(
        %{
          tenant_id: ctx.tenant.id,
          conversation_id: conversation.id,
          message_id: message.id,
          command_key: Ecto.UUID.generate(),
          kind: :invoice,
          payload: %{},
          digest: "synthetic",
          evidence: %{"attachments" => [ctx.attachment]}
        },
        Assistant.opts(ctx.owner)
      )

    {conn, _} = authenticated_conn(ctx.viewer)
    url = "/assistant/evidence/#{proposal.id}/#{ctx.private.id}"
    assert response(get(conn, url), 200) == ctx.bytes

    assert response(get(conn, "/assistant/evidence/#{proposal.id}/#{ctx.company.id}"), 404) ==
             "File unavailable"

    assert response(
             get(conn, "/assistant/evidence/#{Ecto.UUID.generate()}/#{ctx.private.id}"),
             404
           ) == "File unavailable"

    {_user, _, _, outsider} = AccountsFixtures.admin_fixture()
    {foreign_conn, _} = authenticated_conn(outsider)
    assert response(get(foreign_conn, url), 404) == "File unavailable"
    assert is_nil(StorageDownloadController.upload_preview_url(ctx.private.id, ctx.viewer))
  end

  defp authenticated_conn(actor) do
    token = Authentication.generate_session_token(actor.user)

    {init_test_session(build_conn(), %{user_token: token, current_tenant_id: actor.tenant.id}),
     token}
  end
end

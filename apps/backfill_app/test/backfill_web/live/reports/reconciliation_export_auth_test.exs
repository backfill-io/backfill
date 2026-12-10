# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.ReconciliationExportAuthTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Backfill.Accounts.{Authentication, UserToken}
  alias Backfill.AccountsFixtures
  alias Backfill.Domains.Platform
  alias Backfill.Ledger.Reports.Export
  alias Backfill.{Repo, TokenSalts}

  setup %{conn: conn} do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture()
    token = Authentication.generate_session_token(user)
    conn = init_test_session(conn, %{"user_token" => token, "current_tenant_id" => tenant.id})

    %{conn: conn, user: user, tenant: tenant, membership: membership, token: token}
  end

  test "removing the session token before export clears access", ctx do
    view = open_statement(ctx.conn, ctx.tenant)
    Authentication.delete_session_token(ctx.token)
    assert_export_denied(view)
  end

  test "a native session that expires while the report is open cannot export", ctx do
    view = open_statement(ctx.conn, ctx.tenant)

    from(t in UserToken, where: t.user_id == ^ctx.user.id and t.context == "session")
    |> Repo.update_all(set: [inserted_at: DateTime.add(DateTime.utc_now(:second), -31, :day)])

    assert_export_denied(view)
  end

  test "removing the selected membership before export clears access", ctx do
    view = open_statement(ctx.conn, ctx.tenant)
    Platform.destroy_tenant_user!(ctx.membership, tenant: ctx.tenant.id, authorize?: false)
    assert_export_denied(view)
  end

  test "an impersonated report uses the target's membership and rechecks the administrator",
       ctx do
    admin = ctx.user |> Ecto.Changeset.change(is_system_admin: true) |> Repo.update!()
    {target, tenant, _membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :viewer})

    grant =
      Phoenix.Token.sign(BackfillWeb.Endpoint, TokenSalts.salt!(:impersonation), %{
        admin_id: admin.id,
        target_id: target.id,
        tenant_id: tenant.id
      })

    view = ctx.conn |> put_session(:impersonation_token, grant) |> open_statement(tenant)
    view |> element("button[phx-click=export_pdf]") |> render_click()
    assert_push_event(view, "download_url", %{url: url})
    export_id = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    path = Export.pdf_file_path_for_export(tenant.id, export_id)
    assert path
    on_exit(fn -> File.rm(path) end)

    admin |> Ecto.Changeset.change(is_system_admin: false) |> Repo.update!()
    assert_export_denied(view)
  end

  defp open_statement(conn, tenant) do
    account = bank_account!(tenant)
    statement = completed_reconciliation!(tenant, account)
    {:ok, view, _html} = live(conn, ~p"/reports/reconciliation/#{statement.id}")
    assert has_element?(view, "#reconciliation-report", account.name)
    view
  end

  defp assert_export_denied(view) do
    view |> element("button[phx-click=export_pdf]") |> render_click()
    flash = assert_redirect(view, "/reports/reconciliation")
    assert flash["error"] == "Reconciliation not found"
    refute_push_event(view, "download_url", _)
  end
end

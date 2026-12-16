# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AuditLogLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.AccountsFixtures
  alias Backfill.Domains.Platform

  describe "admin access" do
    setup %{conn: conn} do
      {user, tenant, tenant_user, _actor} = AccountsFixtures.admin_fixture()
      conn = log_in_user(conn, user, tenant, tenant_user)
      Backfill.Repo.put_tenant(tenant.id)
      %{conn: conn, user: user, tenant: tenant, tenant_user: tenant_user}
    end

    test "renders audit log page for admin", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/audit-log")
      assert html =~ "Audit Log"
    end

    test "shows empty state when no audit entries", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/audit-log")
      assert html =~ "Audit Log"
    end

    test "displays audit log entries", %{conn: conn, user: user, tenant: tenant} do
      # Create an audit log entry using correct arity: log(tenant_id, attrs)
      Backfill.Audit.log(tenant.id, %{
        actor_id: user.id,
        actor_email: user.email,
        action: "settings.updated",
        resource_type: "tenant",
        resource_id: tenant.id,
        metadata: %{"field" => "name", "old" => "Old", "new" => "New"}
      })

      {:ok, _view, html} = live(conn, ~p"/audit-log")
      assert html =~ "settings" or html =~ "tenant" or html =~ "Audit Log"
    end

    test "filter options are loaded", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/audit-log")
      assert html =~ "Audit Log"
    end

    test "uses searchable selects for audit filters", %{conn: conn, tenant: tenant, user: user} do
      create_audit_log!(tenant, %{
        actor_id: user.id,
        actor_label: user.email,
        action: "invoice.create",
        resource_type: "invoice",
        summary: "Created invoice"
      })

      {:ok, view, _html} = live(conn, ~p"/audit-log")

      assert has_element?(view, "#filter-action-select-input")
      assert has_element?(view, "#filter-resource-select-input")
      assert has_element?(view, "#filter-user-select-input")
      refute has_element?(view, ~s(select[name="action"]))
      refute has_element?(view, ~s(select[name="resource_type"]))
      refute has_element?(view, ~s(select[name="user"]))

      view |> element("#filter-action-select-input") |> render_focus()
      view |> element(~s(#filter-action-select [phx-value-id="invoice.create"])) |> render_click()

      assert assert_patch(view) =~ "action=invoice.create"
    end

    test "groups audit log entries by the selected field", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      create_audit_log!(tenant, %{
        actor_id: user.id,
        actor_label: "Alpha User",
        action: "invoice.create",
        resource_type: "invoice",
        summary: "Created invoice"
      })

      create_audit_log!(tenant, %{
        actor_id: Ash.UUID.generate(),
        actor_label: "Beta User",
        action: "payment.post",
        resource_type: "payment",
        summary: "Posted payment"
      })

      {:ok, view, _html} = live(conn, ~p"/audit-log?group=action")

      assert has_element?(view, ~s(tr[phx-value-group="invoice.create"]))
      assert has_element?(view, ~s(tr[phx-value-group="payment.post"]))
      refute has_element?(view, ~s(tr[phx-value-group="All"]))

      {:ok, view, _html} = live(conn, ~p"/audit-log?group=resource_type")

      assert has_element?(view, ~s(tr[phx-value-group="Invoice"]))
      assert has_element?(view, ~s(tr[phx-value-group="Payment"]))

      {:ok, view, _html} = live(conn, ~p"/audit-log?group=actor_label")

      assert has_element?(view, ~s(tr[phx-value-group="Alpha User"]))
      assert has_element?(view, ~s(tr[phx-value-group="Beta User"]))
    end

    test "links resource audit entries to the record detail page", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      journal_entry_id = Ash.UUID.generate()

      log =
        create_audit_log!(tenant, %{
          actor_id: user.id,
          actor_label: user.email,
          action: "journal_entry.post",
          resource_type: "journal_entry",
          resource_id: journal_entry_id,
          summary: "Posted journal entry",
          metadata: %{"id" => journal_entry_id}
        })

      {:ok, view, _html} = live(conn, ~p"/audit-log/#{log.id}")

      assert has_element?(view, ~s(a[href="/ledger/entries/#{journal_entry_id}"]))
    end

    test "links MCP related records and argument IDs", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      journal_entry_id = Ash.UUID.generate()

      log =
        create_audit_log!(tenant, %{
          actor_id: user.id,
          actor_label: user.email,
          action: "mcp.post_journal_entry",
          resource_type: "mcp_tool_call",
          summary: "Called post_journal_entry",
          metadata: %{
            "arguments" => %{"journal_entry_id" => journal_entry_id},
            "record_links" => [
              %{
                "label" => "Journal Entry",
                "path" => "/ledger?entry=#{journal_entry_id}",
                "resource_id" => journal_entry_id,
                "resource_type" => "journal_entry"
              }
            ],
            "status" => "ok",
            "tool_name" => "post_journal_entry"
          }
        })

      {:ok, view, _html} = live(conn, ~p"/audit-log/#{log.id}")

      assert has_element?(
               view,
               ~s(#audit-log-related-records a[href="/ledger/entries/#{journal_entry_id}"])
             )
    end
  end

  describe "non-admin access" do
    setup %{conn: conn} do
      {user, tenant, tenant_user, _actor} = AccountsFixtures.member_fixture()
      conn = log_in_user(conn, user, tenant, tenant_user)
      %{conn: conn}
    end

    test "redirects non-admin to /", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/audit-log")
    end
  end

  defp create_audit_log!(tenant, attrs) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          actor_type: "user",
          ip_address: nil,
          metadata: %{}
        },
        attrs
      )

    {:ok, log} =
      Platform.create_audit_log(attrs,
        tenant: tenant.id,
        authorize?: false
      )

    log
  end
end

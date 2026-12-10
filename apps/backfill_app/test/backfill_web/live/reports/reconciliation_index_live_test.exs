# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.ReconciliationIndexLiveTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias BackfillWeb.ReportsLive.ReconciliationIndex
  alias Phoenix.LiveView.Socket

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "reconciliation index" do
    test "renders page with report tabs", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/reports/reconciliation")
      assert html =~ "Financial Reports"
    end

    test "shows empty state when no reconciliations", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/reports/reconciliation")
      assert html =~ "No completed reconciliations yet"
      assert html =~ "text-center"
      assert html =~ "max-w-sm"
    end
  end

  describe "completed reports" do
    setup %{tenant: tenant} do
      gl_account = gl_account!(tenant)
      bank = bank_account!(tenant, %{gl_account_id: gl_account.id})
      bank_report = completed_reconciliation!(tenant, bank)
      gl_report = completed_reconciliation!(tenant, gl_account)

      %{gl_account: gl_account, bank: bank, gl_report: gl_report, bank_report: bank_report}
    end

    test "the page lists this tenant's completed reports newest first with their account names",
         context do
      %{conn: conn, tenant: tenant, gl_account: gl_account, bank: bank} = context

      reconciliation!(tenant, bank, %{
        statement_start_date: ~D[2026-02-01],
        statement_end_date: ~D[2026-02-28]
      })

      other = Backfill.TenantsFixtures.tenant_fixture()
      completed_reconciliation!(other, gl_account!(other))

      {:ok, view, _html} = live(conn, ~p"/reports/reconciliation")

      account_names =
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#reconciliation-index tbody tr td:first-child")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert account_names == [gl_account.name, bank.name]
      assert has_element?(view, ~s(tr[phx-click*="#{context.gl_report.id}"]))
      assert has_element?(view, ~s(tr[phx-click*="#{context.bank_report.id}"]))
    end

    test "finance-only reads keep GL reports and denied reads clear previously visible rows",
         %{tenant: tenant, gl_report: gl_report, bank_report: bank_report, conn: conn} do
      socket = %Socket{
        transport_pid: self(),
        assigns: %{__changed__: %{}, tenant: tenant, actor: conn.assigns.actor}
      }

      {:noreply, socket} = ReconciliationIndex.handle_params(%{}, "", socket)
      assert Enum.map(socket.assigns.reconciliations, & &1.id) == [gl_report.id, bank_report.id]

      finance_actor = Actor.for_api_client(tenant, scopes: ["finance:read"])
      scoped = Phoenix.Component.assign(socket, :actor, finance_actor)
      {:noreply, scoped} = ReconciliationIndex.handle_params(%{}, "", scoped)
      assert [%{id: id, gl_account: %{name: _}}] = scoped.assigns.reconciliations
      assert id == gl_report.id

      for actor <- [
            nil,
            Actor.for_api_client(tenant, scopes: ["banking:read"]),
            Actor.for_api_client(%{id: Ecto.UUID.generate()},
              scopes: ["banking:read", "finance:read"]
            )
          ] do
        denied = Phoenix.Component.assign(socket, :actor, actor)
        {:noreply, denied} = ReconciliationIndex.handle_params(%{}, "", denied)
        assert denied.assigns.reconciliations == []
      end
    end
  end
end

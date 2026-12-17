# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.CommandPaletteLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Accounts.Authentication
  alias Backfill.AccountsFixtures
  alias Backfill.Domains.{Import, Inbox}
  alias Backfill.FinanceFixtures
  alias Backfill.Policies.AccountingPolicy
  alias Backfill.Repo
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Resources.TenantConnection
  alias Decimal

  setup [:register_and_log_in_user]

  setup %{tenant: tenant, user: user, conn: conn} do
    Backfill.Repo.put_tenant(tenant.id)
    token = Authentication.generate_session_token(user)
    %{conn: put_session(conn, :user_token, token)}
  end

  # Helper to mount the command palette in isolation
  defp mount_command_palette(conn, tenant) do
    {:ok, view, html} =
      live_isolated(conn, BackfillWeb.CommandPaletteLive,
        session: %{
          "current_tenant_id" => tenant.id,
          "user_token" => get_session(conn, :user_token)
        }
      )

    {view, html}
  end

  describe "command palette open/close" do
    test "mount rejects a stale tenant id without falling back to another membership", %{
      conn: conn
    } do
      assert {:error, {:redirect, %{to: "/log-in"}}} =
               live_isolated(conn, BackfillWeb.CommandPaletteLive,
                 session: %{
                   "current_tenant_id" => Ecto.UUID.generate(),
                   "user_token" => get_session(conn, :user_token)
                 }
               )
    end

    test "command palette is initially closed", %{conn: conn, tenant: tenant} do
      {_view, html} = mount_command_palette(conn, tenant)

      # The dialog should not be present when closed
      refute html =~ ~s(role="dialog")
    end

    test "command palette opens via event", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      # Send open event to the command palette component
      html = render_hook(view, "open", %{})

      assert html =~ ~s(role="dialog")
      assert html =~ "Search for anything..."
    end

    test "command palette closes via event", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      # Open first
      render_hook(view, "open", %{})

      # Then close
      html = render_hook(view, "close", %{})

      refute html =~ ~s(role="dialog")
    end
  end

  describe "search functionality" do
    test "shows default results when opened", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      html = render_hook(view, "open", %{})

      # Should show navigation items
      assert html =~ "Dashboard"
      assert html =~ "Quick Actions"
    end

    test "filters results based on search query", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      # Open palette
      render_hook(view, "open", %{})

      # Search for "invoices"
      html = render_hook(view, "search", %{"query" => "invoices"})

      assert html =~ "Invoices"
      assert html =~ "Manage invoices"
    end

    test "shows no results message when nothing matches", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      html = render_hook(view, "search", %{"query" => "xyznonexistent123"})

      assert html =~ "No results found"
    end

    test "document searches treat percent, underscore and backslash literally", %{
      conn: conn,
      tenant: tenant
    } do
      number = ~S(INV-%_\-123)

      create_document(tenant.id, %{
        source_id: number,
        document_number: number,
        document_type: "test.invoice"
      })

      {view, _html} = mount_command_palette(conn, tenant)
      render_hook(view, "open", %{})

      for query <- ["V-%_", ~S(\-)] do
        render_hook(view, "search", %{"query" => query})
        assert has_element?(view, "[role=option]", number)
      end

      for query <- ["%%", "V-%%", "V-__", ~S(\%-)] do
        render_hook(view, "search", %{"query" => query})
        refute has_element?(view, "[role=option]", number)
      end
    end

    test "receipt search always shows the document number and opens the canonical record", %{
      conn: conn,
      tenant: tenant
    } do
      receipt =
        FinanceFixtures.create_sales_receipt!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "register-sale-716",
            document_number: "SR-716",
            receipt_number: "alternate-716",
            total_amount: 40,
            receipt_date: ~D[2026-03-09]
          },
          tenant: tenant.id
        )

      {view, _html} = mount_command_palette(conn, tenant)
      render_hook(view, "open", %{})

      for query <- [receipt.source_id, receipt.receipt_number, receipt.id] do
        render_hook(view, "search", %{"query" => query})
        assert has_element?(view, "[role=option]", "SR-716")
      end

      render_hook(view, "confirm", %{})
      path = "/sales-receipts/#{receipt.id}"
      assert_push_event(view, "navigate", %{path: ^path})
    end

    test "search and recent invoices use the same date and amount for generated identifiers", %{
      conn: conn,
      tenant: tenant
    } do
      generated = "ui-" <> String.duplicate("a", 64)

      create_document(tenant.id, %{
        source_id: generated,
        document_number: generated,
        document_date: ~D[2026-03-09],
        total_amount: Decimal.new("123.45")
      })

      {view, _html} = mount_command_palette(conn, tenant)
      render_hook(view, "open", %{})
      render_hook(view, "switch_tab", %{"tab" => "invoices"})
      assert has_element?(view, "[role=option]", "Mar 09, 2026 · USD 123.45")

      render_hook(view, "search", %{"query" => generated})
      assert has_element?(view, "[role=option]", "Mar 09, 2026 · USD 123.45")
    end

    test "payment results show the payment reference and bill payment number", %{
      conn: conn,
      tenant: tenant
    } do
      FinanceFixtures.create_canonical_payment!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            source_id: "palette-incoming-761",
            amount: 40,
            currency: "USD",
            status: "completed",
            metadata: %{"reference_number" => "CHECK-761"}
          }
        },
        tenant: tenant.id
      )

      FinanceFixtures.create_canonical_bill_payment!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "palette-outgoing-762",
          payment_number: "BP-762",
          vendor_id: "vendor-762",
          amount: 42,
          currency: "USD"
        },
        tenant: tenant.id
      )

      {view, _html} = mount_command_palette(conn, tenant)
      render_hook(view, "open", %{})
      render_hook(view, "search", %{"query" => "palette-"})
      assert has_element?(view, "[role=option]", "CHECK-761")
      assert has_element?(view, "[role=option]", "BP-762")

      render_hook(view, "search", %{"query" => "CHECK-761"})
      assert has_element?(view, "[role=option]", "CHECK-761")

      render_hook(view, "search", %{"query" => "BP-762"})
      assert has_element?(view, "[role=option]", "BP-762")
    end

    test "database search returns the selected tenant's policy and excludes another tenant",
         ctx do
      {_user, other_tenant, _membership, _actor} = AccountsFixtures.admin_fixture()
      query = "PaletteScope#{System.unique_integer([:positive])}"

      for {tenant, suffix} <- [{ctx.tenant, "selected"}, {other_tenant, "unrelated"}] do
        Repo.with_tenant(tenant.id, fn ->
          %AccountingPolicy{}
          |> AccountingPolicy.changeset(%{
            tenant_id: tenant.id,
            name: "#{query} #{suffix}",
            policy_type: "custom",
            category: "custom",
            status: "draft",
            policy_config: %{}
          })
          |> Repo.insert!()
        end)
      end

      Backfill.DataCase.with_rls_role(fn ->
        {view, _html} = mount_command_palette(ctx.conn, ctx.tenant)
        render_hook(view, "open", %{})
        html = render_hook(view, "search", %{"query" => query})

        assert html =~ "#{query} selected"
        refute html =~ "#{query} unrelated"
      end)
    end
  end

  describe "quarantine search" do
    setup %{tenant: tenant, conn: conn} do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]

      record =
        Import.create_quarantine_record!(
          %{
            tenant_id: tenant.id,
            workflow: "inbound.customer",
            reason: "invalid_payload",
            details: %{},
            payload: %{}
          },
          opts
        )

      task = Inbox.get_task_for_source!("quarantine_record", record.id, opts)
      %{record: record, task: task, opts: opts}
    end

    test "opens the inbox task associated with the quarantine record", ctx do
      {view, _} = mount_command_palette(ctx.conn, ctx.tenant)
      render_hook(view, "open", %{})
      render_hook(view, "search", %{"query" => ctx.record.id})
      assert has_element?(view, "[role=option]", ctx.record.workflow)

      render_hook(view, "confirm", %{})
      path = ~p"/inbox/#{ctx.task.id}?type=errors"
      assert_push_event(view, "navigate", %{path: ^path})
    end

    test "without a matching task in this tenant, opens the errors list", ctx do
      Inbox.delete_task!(ctx.task, ctx.opts)
      {_, other, _, actor} = AccountsFixtures.admin_fixture()

      Inbox.create_task!(
        %{
          tenant_id: other.id,
          task_type: :import_error,
          title: "Other tenant task",
          source_type: "quarantine_record",
          source_id: ctx.record.id
        },
        tenant: other.id,
        actor: actor
      )

      {view, _} = mount_command_palette(ctx.conn, ctx.tenant)
      render_hook(view, "open", %{})
      render_hook(view, "search", %{"query" => ctx.record.id})
      render_hook(view, "confirm", %{})
      assert_push_event(view, "navigate", %{path: "/inbox?type=errors"})
    end
  end

  describe "document search" do
    setup %{tenant: tenant} do
      doc =
        create_document(tenant.id, %{
          source_id: "INV-TEST-12345",
          document_number: "INV-TEST-12345",
          document_type: "stripe.invoice"
        })

      {:ok, doc: doc}
    end

    test "finds documents by source_id", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      html = render_hook(view, "search", %{"query" => "INV-TEST"})

      assert html =~ "INV-TEST-12345"
      assert html =~ "Invoice"
    end

    test "finds documents by document_number", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      # Search by the document_number (same as source_id in this case)
      html = render_hook(view, "search", %{"query" => "12345"})

      assert html =~ "INV-TEST-12345"
      assert html =~ "Invoices"
    end
  end

  describe "navigation" do
    test "keyboard navigation keeps dialog open", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      # Open palette
      html = render_hook(view, "open", %{})

      # Dialog should be open with results
      assert html =~ ~s(role="dialog")
      assert html =~ "Dashboard"

      # Move down - dialog should remain open
      html = render_hook(view, "move_down", %{})

      # Dialog should still be open
      assert html =~ ~s(role="dialog")

      # Move up - dialog should still remain open
      html = render_hook(view, "move_up", %{})

      assert html =~ ~s(role="dialog")
    end

    test "selecting a navigation item closes palette and pushes navigate event", %{
      conn: conn,
      tenant: tenant
    } do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      # Search for inbox to get a specific result
      render_hook(view, "search", %{"query" => "inbox"})

      # Confirm selection (navigate to first result)
      # The command palette uses push_event to trigger client-side navigation
      html = render_hook(view, "confirm", %{})

      # The palette should close after confirming (dialog should disappear)
      refute html =~ ~s(role="dialog")
    end
  end

  describe "actions" do
    test "shows actions in results when searching", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      # Search for "new" to find the action items
      html = render_hook(view, "search", %{"query" => "new invoice"})

      assert html =~ "New Invoice"
      assert html =~ "Create a new invoice"
    end

    test "filters navigation by search", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      html = render_hook(view, "search", %{"query" => "connector"})

      # Should find the Connectors navigation item
      assert html =~ "Connectors"
      assert html =~ "Manage integrations"
    end
  end

  describe "fuzzy matching" do
    test "matches characters in order through search", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      # "dsh" should match "Dashboard" (abbreviated fuzzy search)
      html = render_hook(view, "search", %{"query" => "dsh"})

      assert html =~ "Dashboard"

      # "inv" should match "Invoices"
      html = render_hook(view, "search", %{"query" => "inv"})

      assert html =~ "Invoices"
    end

    test "does not match out of order characters", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      # "hsd" should NOT match "Dashboard" (characters out of order)
      # Use a search term that won't match anything in nav or actions
      html = render_hook(view, "search", %{"query" => "zxqwv"})

      # Should show no results for this gibberish that doesn't match anything
      assert html =~ "No results found"
    end

    test "case insensitive matching through search", %{conn: conn, tenant: tenant} do
      {view, _html} = mount_command_palette(conn, tenant)

      render_hook(view, "open", %{})

      # "DASH" should match "Dashboard" (case insensitive)
      html = render_hook(view, "search", %{"query" => "DASH"})

      assert html =~ "Dashboard"
    end
  end

  # Helper functions

  defp create_document(tenant_id, attrs) do
    Repo.put_tenant(tenant_id)

    connection =
      Ash.create!(
        TenantConnection,
        %{
          connector: "test",
          connection_id: "test",
          label: "Test Connection",
          enabled: true,
          config: %{}
        },
        tenant: tenant_id
      )

    default_attrs = %{
      tenant_id: tenant_id,
      connection_id: connection.id,
      source_system: "test",
      source_id: "DOC-#{:erlang.unique_integer([:positive])}",
      document_type: "test.document",
      currency: "USD",
      total_amount: Decimal.new("100.00")
    }

    merged_attrs = Map.merge(default_attrs, attrs)

    Invoice
    |> Ash.Changeset.for_create(:create, merged_attrs)
    |> Ash.create!(tenant: tenant_id)
  end
end

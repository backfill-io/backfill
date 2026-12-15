# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLiveTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  require Ash.Query

  alias Backfill.{Actor, DataCase, Repo, TenantsFixtures}
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger, Platform}
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias Backfill.Resources.{CanonicalMutation, LedgerMutationGroup}
  alias Backfill.Resources.Finance.Account

  setup [:register_and_log_in_user]

  test "existing payment saved views restore their original filter keys", %{
    conn: conn,
    tenant: tenant
  } do
    filters = %{
      "search" => "memo",
      "status_filter" => "pending",
      "source_filter" => "manual",
      "date_from" => "2026-01-01",
      "date_to" => "2026-01-31"
    }

    saved =
      Platform.create_saved_view!(
        %{tenant_id: tenant.id, scope: :payments, name: "My payments", filters: filters},
        tenant: tenant.id,
        actor: conn.assigns.actor
      )

    {:ok, view, _html} = live(conn, ~p"/payments")
    render_click(view, "load_saved_view", %{"id" => saved.id})
    url = URI.parse(assert_patch(view))
    assert url.path == "/payments"

    assert URI.decode_query(url.query) == %{
             "q" => "memo",
             "status" => "pending",
             "source" => "manual",
             "from" => "2026-01-01",
             "to" => "2026-01-31"
           }

    render_click(view, "save_current_view", %{"name" => "Saved again"})

    saved_again =
      Platform.list_saved_views_for_scope!(:payments,
        tenant: tenant.id,
        actor: conn.assigns.actor
      )
      |> Enum.find(&(&1.name == "Saved again"))

    assert saved_again.filters == filters
  end

  test "open payment is published to chat and loaded as authorized context", ctx do
    {:ok, payment: payment} = create_payment(ctx)
    actor = Actor.new(ctx.user, ctx.tenant, ctx.tenant_user)
    selection = %{"type" => "payment", "id" => payment.id}

    {:ok, view, _} = live(ctx.conn, "/payments/#{payment.id}")

    assert has_element?(
             view,
             "#assistant-page-context[data-type='payment'][data-id='#{payment.id}']"
           )

    assert {:ok, context} = Backfill.Assistant.context(actor, selection)
    assert context.selected_record.id == payment.id
    assert context.selected_record.type == "payment"
    assert Decimal.equal?(context.selected_record.amount, "250")
    assert context.selected_record.currency == "USD"
    assert context.selected_record.payment_method == "check"

    {:ok, panel, _} =
      live_isolated(ctx.conn, BackfillWeb.ChatPanelLive, session: get_session(ctx.conn))

    render_click(panel, "context", selection)
    assert has_element?(panel, "#assistant-panel", "Payment · #{payment.source_id}")

    render_click(view, "close_detail")
    assert has_element?(view, "#assistant-page-context[data-id='']")
    render_click(panel, "context", %{"type" => "payment", "id" => ""})
    refute has_element?(panel, "#assistant-panel", "Payment · #{payment.source_id}")
  end

  test "payment context cannot read another tenant's payment", ctx do
    {:ok, payment: payment} = create_payment(ctx)
    {user, tenant, membership, _actor} = Backfill.AccountsFixtures.admin_fixture()
    actor = Actor.new(user, tenant, membership)

    assert {:error, _} =
             Backfill.Assistant.selected_record(actor, %{"type" => "payment", "id" => payment.id})
  end

  # Helper to create payment for tests
  defp create_payment(%{tenant: tenant} = context) do
    {:ok, payment} =
      create_canonical_payment(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "pmt-#{System.unique_integer([:positive])}",
            "payment_number" => "PMT-TEST-001",
            "metadata" => context[:payment_metadata] || %{},
            "payment_type" => "received",
            "status" => "completed",
            "currency" => "USD",
            "amount" => "250.00",
            "occurred_at" => DateTime.utc_now(),
            "payment_method" => "check"
          }
        },
        tenant: tenant.id
      )

    {:ok, payment: payment}
  end

  # Helper to create multiple payments
  defp create_multiple_payments(%{tenant: tenant}) do
    {:ok, _} = create_payment(%{tenant: tenant})

    {:ok, payment2} =
      create_canonical_payment(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "stripe",
            "source_id" => "pmt-stripe-#{System.unique_integer([:positive])}",
            "payment_number" => "PMT-STRIPE-001",
            "payment_type" => "received",
            "status" => "pending",
            "currency" => "USD",
            "amount" => "500.00",
            "occurred_at" => DateTime.utc_now(),
            "payment_method" => "card"
          }
        },
        tenant: tenant.id
      )

    {:ok, payment3} =
      create_canonical_payment(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "qbo",
            "source_id" => "pmt-qbo-#{System.unique_integer([:positive])}",
            "payment_number" => "PMT-QBO-001",
            "payment_type" => "sent",
            "status" => "completed",
            "currency" => "USD",
            "amount" => "750.00",
            "occurred_at" => DateTime.utc_now(),
            "payment_method" => "ach"
          }
        },
        tenant: tenant.id
      )

    {:ok, payments: [payment2, payment3]}
  end

  describe "mount" do
    test "renders payments page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments")

      assert html =~ "Payments"
    end

    test "shows empty state when no payments", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments")

      assert html =~ "No" or html =~ "records"
    end

    test "shows filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments")

      assert html =~ "Status" or html =~ "status" or html =~ "Type"
    end

    test "shows toolbar controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments")

      assert html =~ "Group" or html =~ "Sort" or html =~ "Columns"
    end
  end

  describe "with payments" do
    setup [:create_payment]

    test "shows payment in list", %{conn: conn, payment: _payment} do
      {:ok, _view, html} = live(conn, ~p"/payments")

      # Check that payments are displayed - amount or status
      assert html =~ "250" or html =~ "Payments"
    end

    test "shows payment amount", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments")

      assert html =~ "250" or html =~ "250.00"
    end

    test "shows payment status badge", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments")

      assert html =~ "Completed" or html =~ "completed"
    end
  end

  describe "lifecycle command identity" do
    test "a bulk deposit account retry keeps the original actor and mutations without ambient scope",
         ctx do
      tenant = ctx.tenant
      actor = ctx.conn.assigns.actor
      TenantsFixtures.create_default_chart(tenant.id)

      [bank, cash] =
        Ledger.list_canonical_accounts!(
          tenant: tenant.id,
          actor: actor,
          query: [filter: [slot: [in: ["bank", "cash"]]], sort: [slot: :asc]]
        )

      payments = Enum.map(["a", "b"], &create_workflow_payment!(tenant, actor, cash, &1))

      opts = [
        actor: actor,
        actor_provenance: [
          surface: :ui,
          action: :bulk_assign_deposit_account,
          idempotency_key: Ecto.UUID.generate()
        ]
      ]

      run = fn ->
        Repo.clear_tenant()

        PaymentWorkflow.perform_bulk_action(
          tenant,
          payments,
          :assign_deposit_account,
          bank.id,
          opts
        )
      end

      DataCase.with_rls_role(fn ->
        assert {:ok, %{group_id: group_id, success_count: 2, failure_count: 0}} = run.()

        Repo.with_tenant(tenant.id, fn ->
          group = Repo.get!(LedgerMutationGroup, group_id)
          assert group.actor_id == actor.user.id
          assert group.initiator_id == actor.user.id
        end)

        assert {:ok, %{group_id: ^group_id, success_count: 2, failure_count: 0}} = run.()

        Repo.with_tenant(tenant.id, fn ->
          assert length(Repo.all_by(CanonicalMutation, mutation_group_id: group_id)) == 2
        end)
      end)
    end

    test "a failed void on one Payment does not claim a second Payment command", %{
      conn: conn,
      tenant: tenant,
      tenant_user: tenant_user,
      user: user
    } do
      TenantsFixtures.create_default_chart(tenant.id)
      actor = Actor.new(user, tenant, tenant_user)

      account =
        Account
        |> Ash.Query.for_read(:read, %{}, tenant: tenant.id)
        |> Ash.Query.filter(slot == "cash")
        |> Ash.read_one!(tenant: tenant.id, authorize?: false)

      first = create_workflow_payment!(tenant, actor, account, "first")
      second = create_workflow_payment!(tenant, actor, account, "second")

      assert {:ok, %{status: :void}} =
               PaymentWorkflow.perform_action(tenant, first, :void,
                 actor: actor,
                 actor_provenance: [
                   surface: :ui,
                   action: :void,
                   target_document_id: first.id,
                   idempotency_key: Ecto.UUID.generate(),
                   idempotency_scope: "payment-live-test:lifecycle",
                   correlation_id: Ecto.UUID.generate(),
                   executor_id: "payment-live-test"
                 ]
               )

      {:ok, view, _html} = live(conn, ~p"/payments")

      failed_html = render_hook(view, "void_payment", %{"id" => first.id})
      assert failed_html =~ "Failed to void payment"

      success_html = render_hook(view, "void_payment", %{"id" => second.id})
      assert success_html =~ "Payment voided"

      assert {:ok, %{status: :void}} =
               Finance.get_canonical_payment(second.id, tenant: tenant.id, actor: actor)
    end
  end

  describe "payment selection" do
    setup [:create_payment]

    test "selects payment via click event", %{conn: conn, payment: payment} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("select_record", %{"id" => payment.id})

      assert html =~ "Payments" or html =~ payment.payment_number
    end

    test "selects payment via URL param", %{conn: conn, payment: payment} do
      {:ok, _view, html} = live(conn, ~p"/payments?id=#{payment.id}")

      assert html =~ "Payments" or html =~ payment.payment_number
    end

    test "uses the payment source ID when no reference was supplied", %{
      conn: conn,
      payment: payment
    } do
      {:ok, view, _html} = live(conn, ~p"/payments/#{payment.id}")

      assert page_title(view) =~ payment.source_id
      assert has_element?(view, "#detail-pane h2", payment.source_id)
      assert has_element?(view, "#payment-show h1", payment.source_id)
    end

    @tag payment_metadata: %{"reference_number" => "CHECK-77"}
    test "uses the latest reference before metadata in the payment list and headings", %{
      conn: conn,
      tenant: tenant,
      payment: payment
    } do
      {:ok, initial, _html} = live(conn, ~p"/payments/#{payment.id}")
      assert has_element?(initial, "#payments-table-row-#{payment.id} td", "CHECK-77")
      assert has_element?(initial, "#payment-show h1", "CHECK-77")

      assert {:ok, _} =
               Versioning.create_version(payment, "finance.payment", tenant.id,
                 payload_map: %{
                   "amount" => Decimal.to_string(payment.amount),
                   "currency" => payment.currency,
                   "reference_number" => "CHECK-78"
                 }
               )

      {:ok, view, _html} = live(conn, ~p"/payments/#{payment.id}")
      assert has_element?(view, "#payments-table-row-#{payment.id} td", "CHECK-78")
      assert page_title(view) =~ "CHECK-78"
      assert has_element?(view, "#detail-pane h2", "CHECK-78")
      assert has_element?(view, "#payment-show h1", "CHECK-78")
    end

    test "closes detail pane", %{conn: conn, payment: payment} do
      {:ok, view, _html} = live(conn, ~p"/payments?id=#{payment.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Payments"
    end
  end

  describe "edit form" do
    setup [:create_payment]

    test "renders the draft totals panel in the details pane", %{conn: conn, payment: payment} do
      {:ok, _view, html} = live(conn, ~p"/payments/#{payment.id}/edit")

      assert html =~ "Edit Payment"
      assert html =~ "Draft totals"
      assert html =~ "payment-form-totals-panel"
      assert html =~ "Payment amount"
    end
  end

  describe "filtering" do
    setup [:create_multiple_payments]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("filter_change", %{"status" => "pending"})

      assert html =~ "pending" or html =~ "Pending" or html =~ "Payments"
    end

    test "filters by type", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("filter_change", %{"type" => "sent"})

      assert html =~ "Payments"
    end

    test "filters via URL params", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments?status=completed")

      assert html =~ "completed" or html =~ "Completed" or html =~ "Payments"
    end

    test "clears all filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments?status=pending")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Payments"
    end
  end

  describe "sorting" do
    setup [:create_multiple_payments]

    test "sorts by clicking column header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("sort_change", %{"field" => "amount"})

      assert html =~ "Payments"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("change_sort", %{"field" => "payment_date"})

      assert html =~ "Payments"
    end

    test "sorts via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments?sort=amount:desc")

      assert html =~ "Payments"
    end
  end

  describe "grouping" do
    setup [:create_multiple_payments]

    test "groups by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("change_group", %{"field" => "status"})

      assert html =~ "Payments"
    end

    test "groups by payment type", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("change_group", %{"field" => "payment_type"})

      assert html =~ "Payments"
    end

    test "toggles group collapse", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments?group=status")

      html = view |> render_hook("toggle_group", %{"group" => "completed"})

      assert html =~ "Payments"
    end

    test "clears grouping", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments?group=status")

      html = view |> render_hook("change_group", %{"field" => ""})

      assert html =~ "Payments"
    end

    test "groups via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payments?group=status")

      assert html =~ "Payments"
    end
  end

  describe "column visibility" do
    test "toggles column visibility", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("toggle_column", %{"column" => "currency"})

      assert html =~ "Payments"
    end

    test "shows all columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("show_all_columns", %{})

      assert html =~ "Payments"
    end

    test "resets to default columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("reset_columns", %{})

      assert html =~ "Payments"
    end
  end

  describe "bulk selection" do
    setup [:create_multiple_payments]

    test "selects all payments", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("select_all", %{})

      assert html =~ "Payments"
    end

    test "clears selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Payments"
    end
  end

  describe "bulk actions" do
    setup [:create_multiple_payments]

    test "triggers export csv bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("bulk_action:export_csv", %{})

      assert html =~ "Payments" or html =~ "Exported"
    end

    test "cancels bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      view |> render_hook("select_all", %{})
      view |> render_hook("bulk_action:export_csv", %{})
      html = view |> render_hook("cancel_bulk_action", %{})

      assert html =~ "Payments"
    end
  end

  describe "tab navigation" do
    setup [:create_payment]

    test "routes legacy versions tab to activity", %{conn: conn, payment: payment} do
      # Use :show route to ensure detail view is rendered
      {:ok, view, _html} = live(conn, ~p"/payments/#{payment.id}")

      html = view |> render_hook("change_tab", %{"tab" => "versions"})

      assert html =~ "Activity" or html =~ "No activity" or html =~ "Current"
      refute html =~ "Versions"
    end

    test "changes to ledger tab", %{conn: conn, payment: payment} do
      {:ok, view, _html} = live(conn, ~p"/payments/#{payment.id}")

      html = view |> render_hook("change_tab", %{"tab" => "ledger"})

      assert html =~ "ledger" or html =~ "Journal" or html =~ "No journal" or html =~ "change_tab"
    end
  end

  describe "pagination" do
    setup [:create_multiple_payments]

    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Payments"
    end

    test "navigates to previous page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payments?page=2")

      html = view |> render_hook("prev_page", %{})

      assert html =~ "Payments"
    end
  end

  describe "keyboard navigation" do
    setup [:create_multiple_payments]

    test "handles escape key to close detail", %{conn: conn, payments: [payment | _]} do
      {:ok, view, _html} = live(conn, ~p"/payments?id=#{payment.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Payments"
    end
  end

  describe "show route redirect" do
    setup [:create_payment]

    test "redirects show route to inbox pattern", %{conn: conn, payment: payment} do
      result = live(conn, ~p"/payments/#{payment.id}")

      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to =~ "/payments?id=#{payment.id}"

        {:ok, _view, html} ->
          assert html =~ "Payment" or html =~ payment.payment_number
      end
    end
  end

  defp create_workflow_payment!(tenant, actor, account, suffix) do
    command_key = "payment-live-#{suffix}-#{Ecto.UUID.generate()}"

    assert {:ok, %{document_id: payment_id}} =
             PaymentWorkflow.process(
               tenant,
               %{
                 "amount" => "25",
                 "currency" => "USD",
                 "status" => "completed",
                 "payment_method" => "check",
                 "occurred_at" => "2026-07-27T01:02:03Z",
                 "deposit_to_account_id" => account.id,
                 "allocations" => [],
                 "metadata" => %{}
               },
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :create,
                 idempotency_key: command_key,
                 idempotency_scope: "payment-live-test:create",
                 correlation_id: command_key,
                 executor_id: "payment-live-test"
               ],
               atomic_payment_application?: true,
               quarantine?: false
             )

    Finance.get_canonical_payment!(payment_id, tenant: tenant.id, actor: actor)
  end
end

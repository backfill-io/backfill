# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditLiveTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.VendorCreditWorkflow
  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Provenance.Specs.VendorCredit, as: VendorCreditSpec

  @mutation_skip if GlMutationRegistry.registered_spec?(VendorCreditSpec),
                   do: false,
                   else: "VendorCredit provenance spec is unregistered"

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.TenantsFixtures.create_default_chart(tenant.id)
    :ok
  end

  defp create_vendor(%{tenant: tenant}) do
    {:ok, vendor} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "vendor-#{System.unique_integer([:positive])}",
          name: "Test Vendor",
          email: "vendor@example.com"
        },
        tenant: tenant.id
      )

    {:ok, vendor: vendor}
  end

  defp create_test_vendor_credit(%{tenant: tenant, conn: conn}) do
    {:ok, vendor: vendor} = create_vendor(%{tenant: tenant})

    attrs = %{
      tenant_id: tenant.id,
      vendor_id: vendor.id,
      vendor_name: vendor.name,
      document_number: "VC-TEST-001",
      currency: "USD",
      total_amount: Decimal.new("500.00"),
      credit_date: Date.utc_today(),
      description: "Test vendor credit"
    }

    credit =
      if GlMutationRegistry.registered_spec?(VendorCreditSpec) do
        command_key = Ecto.UUID.generate()

        {:ok, result} =
          VendorCreditWorkflow.process(
            tenant,
            %{
              "credit_id" => "vendor-credit-live-#{System.unique_integer([:positive])}",
              "source_system" => "test",
              "vendor_id" => vendor.id,
              "vendor_name" => vendor.name,
              "document_number" => "VC-TEST-001",
              "currency" => "USD",
              "total_amount" => "500",
              "credit_date" => Date.to_iso8601(Date.utc_today()),
              "description" => "Test vendor credit",
              "status" => "draft",
              "approval_status" => "draft",
              "lines" => []
            },
            actor: conn.assigns.actor,
            actor_provenance: [
              surface: :ui,
              action: :create,
              idempotency_key: command_key,
              correlation_id: command_key,
              executor_id: "VendorCreditLiveTest:create"
            ],
            quarantine?: false
          )

        Procurement.get_canonical_vendor_credit!(result.document_id,
          tenant: tenant.id,
          actor: conn.assigns.actor
        )
      else
        {:ok, credit} =
          create_vendor_credit(attrs,
            tenant: tenant.id,
            authorize?: false
          )

        credit
      end

    {:ok, vendor_credit: credit, vendor: vendor}
  end

  defp create_multiple_vendor_credits(%{tenant: tenant, conn: conn}) do
    {:ok, vendor_credit: _credit, vendor: _vendor} =
      create_test_vendor_credit(%{tenant: tenant, conn: conn})

    {:ok, vendor2} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "vendor-qbo-#{System.unique_integer([:positive])}",
          name: "QBO Vendor",
          email: "qbo-vendor@example.com"
        },
        tenant: tenant.id
      )

    {:ok, credit2} =
      create_vendor_credit(
        %{
          tenant_id: tenant.id,
          vendor_id: vendor2.id,
          vendor_name: vendor2.name,
          document_number: "VC-QBO-001",
          currency: "USD",
          total_amount: Decimal.new("750.00"),
          credit_date: Date.utc_today()
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, credit3} =
      create_vendor_credit(
        %{
          tenant_id: tenant.id,
          vendor_name: "API Vendor",
          document_number: "VC-API-001",
          currency: "USD",
          total_amount: Decimal.new("250.00"),
          credit_date: Date.utc_today()
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, credits: [credit2, credit3]}
  end

  def track_options(_, _, %{source: table}, receiver)
      when table in ["finance_items", "finance_accounts", "finance_classes", "finance_locations"],
      do: send(receiver, {:editor_query, self(), table})

  def track_options(_, _, _, _), do: :ok

  describe "mount" do
    test "loads editor options on each form visit", %{conn: conn} do
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:backfill, :repo, :query],
          &__MODULE__.track_options/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, view, _html} = live(conn, ~p"/vendor-credits")
      pid = view.pid
      refute_received {:editor_query, ^pid, _}

      view |> element(~s(a[href="/vendor-credits/new"])) |> render_click()
      assert_patch(view, ~p"/vendor-credits/new")

      [token] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input[name='_vendor_credit_form_command']")
        |> LazyHTML.attribute("value")

      assert {:ok, %{"action" => "new", "target_document_id" => nil}} =
               Phoenix.Token.verify(
                 BackfillWeb.Endpoint,
                 Backfill.TokenSalts.salt!(:vendor_credit_form_command),
                 token,
                 max_age: 60
               )

      assert_received {:editor_query, ^pid, "finance_items"}
      assert_received {:editor_query, ^pid, "finance_accounts"}
      assert_received {:editor_query, ^pid, "finance_classes"}
      assert_received {:editor_query, ^pid, "finance_locations"}

      view |> element(~s(button[phx-click="close_detail"]), "Cancel") |> render_click()
      assert URI.parse(assert_patch(view)).path == ~p"/vendor-credits"
      view |> element(~s(a[href="/vendor-credits/new"])) |> render_click()
      assert_patch(view, ~p"/vendor-credits/new")
      assert_received {:editor_query, ^pid, "finance_items"}
      assert_received {:editor_query, ^pid, "finance_classes"}
      assert_received {:editor_query, ^pid, "finance_locations"}
    end

    test "renders vendor credits page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits")

      assert html =~ "Vendor Credit" or html =~ "vendor-credit" or html =~ "vendor_credit"
    end

    test "shows empty state when no credits", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits")

      assert html =~ "Vendor Credit" or html =~ "No"
    end

    test "shows filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits")

      assert html =~ "Status" or html =~ "status"
    end
  end

  describe "new form" do
    setup [:create_vendor]

    test "renders new vendor credit form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits/new")

      assert html =~ "Vendor Credit" or html =~ "New"
    end

    test "loads vendor options without error", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits/new")

      # Should render without crashing — this catches field access errors
      # like the company_name bug
      assert html =~ "vendor" or html =~ "Vendor"
    end
  end

  describe "with vendor credits" do
    setup [:create_test_vendor_credit]

    test "shows vendor credit in list", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits")

      assert html =~ "VC-TEST-001" or html =~ "500.00" or html =~ "500"
    end

    test "shows vendor name in list", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits")

      assert html =~ vendor.name
    end

    test "shows credit amount", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits")

      assert html =~ "500" or html =~ "500.00"
    end
  end

  describe "selection" do
    setup [:create_test_vendor_credit]

    test "selects vendor credit via hook", %{conn: conn, vendor_credit: credit} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits")

      html = view |> render_hook("select_record", %{"id" => credit.id})
      assert URI.parse(assert_patch(view)).path == ~p"/vendor-credits/#{credit.id}"

      assert html =~ "VC-TEST-001" or html =~ "500"
      assert has_element?(view, "#vendor-credit-detail-totals-panel", "Totals")
    end

    test "selects vendor credit via the detail route", %{conn: conn, vendor_credit: credit} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{credit.id}")

      assert has_element?(view, "#assistant-page-context[data-id='#{credit.id}']")
    end

    test "closes detail pane", %{conn: conn, vendor_credit: credit} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{credit.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Vendor Credit"
    end
  end

  describe "filtering" do
    setup [:create_multiple_vendor_credits]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits")

      html = view |> render_hook("filter_change", %{"status" => "draft"})

      assert html =~ "Vendor Credit"
    end

    test "clears filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits?status=draft")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Vendor Credit"
    end
  end

  describe "sorting" do
    setup [:create_multiple_vendor_credits]

    test "sorts by column", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits")

      html = view |> render_hook("sort_change", %{"field" => "total_amount"})

      assert html =~ "Vendor Credit"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits")

      html = view |> render_hook("change_sort", %{"field" => "credit_date"})

      assert html =~ "Vendor Credit"
    end
  end

  describe "tab navigation" do
    setup [:create_test_vendor_credit]

    test "changes to activity tab", %{conn: conn, vendor_credit: credit} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{credit.id}")

      html = view |> render_hook("change_tab", %{"tab" => "activity"})

      assert html =~ "Vendor Credit" or html =~ "Activity" or html =~ "activity"
    end
  end

  describe "edit form" do
    setup [:create_test_vendor_credit]

    test "renders edit form without error", %{conn: conn, vendor_credit: credit} do
      {:ok, _view, html} = live(conn, ~p"/vendor-credits/#{credit.id}/edit")

      assert html =~ "Vendor Credit" or html =~ "VC-TEST-001"
    end
  end

  describe "approval workflow" do
    setup [:create_test_vendor_credit]

    test "shows submit button for draft vendor credit", %{conn: conn, vendor_credit: credit} do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{credit.id}")

      html = render(view)
      assert html =~ "Submit" or html =~ "Post"
    end

    @tag skip: @mutation_skip
    test "submit transitions draft to pending_approval", %{
      conn: conn,
      tenant: tenant,
      vendor_credit: credit
    } do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{credit.id}")

      html = view |> element("button[phx-click=submit_vendor_credit]") |> render_click()
      assert html =~ "submitted" or html =~ "posted" or html =~ "Pending"

      {:ok, updated} =
        Procurement.get_canonical_vendor_credit(credit.id, tenant: tenant.id, authorize?: false)

      assert updated.approval_status in [:pending_approval, :approved]
    end

    @tag skip: @mutation_skip
    test "shows approve/reject buttons for pending credit", %{
      conn: conn,
      tenant: tenant,
      vendor_credit: credit
    } do
      {:ok, submitted} = submit_fixture(tenant, conn.assigns.actor, credit)

      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{submitted.id}")

      html = render(view)
      assert html =~ "Approve"
      assert html =~ "Reject"
    end

    @tag skip: @mutation_skip
    test "approve transitions pending to approved", %{
      conn: conn,
      tenant: tenant,
      vendor_credit: credit
    } do
      {:ok, submitted} = submit_fixture(tenant, conn.assigns.actor, credit)

      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{submitted.id}")

      html = render_click(view, "approve_vendor_credit", %{"id" => submitted.id})
      assert html =~ "approved" or html =~ "Approved"

      {:ok, updated} =
        Procurement.get_canonical_vendor_credit(credit.id, tenant: tenant.id, authorize?: false)

      assert updated.approval_status == :approved
    end

    @tag skip: @mutation_skip
    test "reject transitions pending to rejected", %{
      conn: conn,
      tenant: tenant,
      vendor_credit: credit
    } do
      {:ok, submitted} = submit_fixture(tenant, conn.assigns.actor, credit)

      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{submitted.id}")

      html = render_click(view, "reject_vendor_credit", %{"id" => submitted.id})
      assert html =~ "rejected" or html =~ "Rejected"

      {:ok, updated} =
        Procurement.get_canonical_vendor_credit(credit.id, tenant: tenant.id, authorize?: false)

      assert updated.approval_status == :rejected
    end

    test "Apply to Bills link hidden for non-approved credits", %{
      conn: conn,
      vendor_credit: credit
    } do
      {:ok, view, _html} = live(conn, ~p"/vendor-credits/#{credit.id}")

      html = render(view)
      refute html =~ "Apply to Bills"
    end
  end

  defp submit_fixture(tenant, actor, credit) do
    if GlMutationRegistry.registered_spec?(VendorCreditSpec) do
      command_key = Ecto.UUID.generate()

      VendorCreditWorkflow.perform_action(
        tenant,
        credit,
        :submit,
        actor: actor,
        actor_provenance: [
          surface: :ui,
          action: :submit,
          target_document_id: credit.id,
          idempotency_key: command_key,
          correlation_id: command_key,
          executor_id: "VendorCreditLiveTest:submit"
        ]
      )
    else
      Procurement.submit_vendor_credit(credit, tenant: tenant.id, authorize?: false)
    end
  end
end

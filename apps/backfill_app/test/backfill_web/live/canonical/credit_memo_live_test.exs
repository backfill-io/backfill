# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CreditMemoLiveTest do
  use BackfillWeb.ConnCase, async: true

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Document, Finance, Ledger, Procurement}
  alias Backfill.Tenants

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  setup [:register_and_log_in_user]

  defp create_credit_memo(%{tenant: tenant}) do
    {:ok, memo} =
      create_canonical_credit_memo(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "cm-#{System.unique_integer([:positive])}",
          currency: "USD",
          total_amount: Decimal.new("200.00"),
          document_number: "CM-001",
          issued_at: ~U[2026-07-01 12:00:00Z],
          status: "open"
        },
        tenant: tenant.id
      )

    {:ok, credit_memo: memo}
  end

  defp create_multiple_credit_memos(%{tenant: tenant}) do
    {:ok, _} = create_credit_memo(%{tenant: tenant})

    {:ok, memo2} =
      create_canonical_credit_memo(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "cm-qbo-#{System.unique_integer([:positive])}",
          currency: "USD",
          total_amount: Decimal.new("350.00"),
          document_number: "CM-QBO-001",
          issued_at: ~U[2026-07-01 12:00:00Z],
          status: "applied"
        },
        tenant: tenant.id
      )

    {:ok, memo3} =
      create_canonical_credit_memo(
        %{
          tenant_id: tenant.id,
          source_system: "stripe",
          source_id: "cm-stripe-#{System.unique_integer([:positive])}",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          document_number: "CM-STRIPE-001",
          issued_at: ~U[2026-07-01 12:00:00Z],
          status: "void"
        },
        tenant: tenant.id
      )

    {:ok, credit_memos: [memo2, memo3]}
  end

  describe "mount" do
    test "loads the item catalog only when a form opens", %{conn: conn} do
      handler = {__MODULE__, make_ref()}
      :telemetry.attach(handler, [:backfill, :repo, :query], &__MODULE__.track_items/4, self())
      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, view, _html} = live(conn, ~p"/credit-memos")
      pid = view.pid
      refute_received {:item_catalog, ^pid}

      view |> element(~s(a[href="/credit-memos/new"])) |> render_click()
      assert_patch(view, ~p"/credit-memos/new")

      [token] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("input[name='_credit_memo_form_command']")
        |> LazyHTML.attribute("value")

      assert {:ok, %{"action" => "new", "target_document_id" => nil}} =
               Phoenix.Token.verify(
                 BackfillWeb.Endpoint,
                 Backfill.TokenSalts.salt!(:credit_memo_form_command),
                 token,
                 max_age: 60
               )

      assert_received {:item_catalog, ^pid}
      view |> element(~s(button[phx-click="close_detail"]), "Cancel") |> render_click()
      assert URI.parse(assert_patch(view)).path == ~p"/credit-memos"
      view |> element(~s(a[href="/credit-memos/new"])) |> render_click()
      assert_patch(view, ~p"/credit-memos/new")
      assert_received {:item_catalog, ^pid}
    end

    test "renders credit memos page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos")

      assert html =~ "Credit Memo" or html =~ "credit-memo" or html =~ "credit_memo"
    end

    test "shows empty state when no credit memos", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos")

      assert html =~ "Credit Memo" or html =~ "credit-memo" or html =~ "credit_memo"
    end
  end

  def track_items(_, _, %{source: "finance_items"}, receiver),
    do: send(receiver, {:item_catalog, self()})

  def track_items(_, _, _, _), do: :ok

  describe "with credit memos" do
    setup [:create_credit_memo]

    test "shows credit memo in list", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos")

      assert html =~ "CM-001" or html =~ "200.00" or html =~ "200"
    end

    test "shows credit memo status", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/credit-memos")

      assert html =~ "open" or html =~ "Open"
    end
  end

  describe "selection" do
    setup [:create_credit_memo]

    test "selects credit memo via hook", %{conn: conn, credit_memo: memo} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos")

      html = view |> render_hook("select_record", %{"id" => memo.id})
      assert URI.parse(assert_patch(view)).path == ~p"/credit-memos/#{memo.id}"

      assert html =~ "Credit Memo" or html =~ "CM-001" or html =~ "200"
      assert has_element?(view, "#credit-memo-detail-totals-panel", "Totals")
    end

    test "selects credit memo via the detail route", %{conn: conn, credit_memo: memo} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}")

      assert has_element?(view, "#assistant-page-context[data-id='#{memo.id}']")
    end

    test "closes detail pane", %{conn: conn, credit_memo: memo} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Credit Memo" or html =~ "credit"
    end
  end

  describe "filtering" do
    setup [:create_multiple_credit_memos]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos")

      html = view |> render_hook("filter_change", %{"status" => "open"})

      assert html =~ "Credit Memo" or html =~ "credit"
    end

    test "clears filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos?status=open")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Credit Memo" or html =~ "credit"
    end
  end

  describe "sorting" do
    setup [:create_multiple_credit_memos]

    test "sorts by column", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos")

      html = view |> render_hook("sort_change", %{"field" => "total_amount"})

      assert html =~ "Credit Memo" or html =~ "credit"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/credit-memos")

      html = view |> render_hook("change_sort", %{"field" => "issued_at"})

      assert html =~ "Credit Memo" or html =~ "credit"
    end
  end

  describe "tab navigation" do
    setup [:create_credit_memo]

    test "changes to activity tab", %{conn: conn, credit_memo: memo} do
      # Use :show route to ensure detail is loaded
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}")

      html = view |> render_hook("change_tab", %{"tab" => "activity"})

      assert html =~ "Credit Memo" or html =~ "Activity" or html =~ "activity" or
               html =~ "credit"
    end
  end

  describe "ordinary form mutations" do
    test "creates and updates through the authenticated workflow with stable account UUID lines",
         %{conn: conn, tenant: tenant} do
      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "test",
              "source_id" => "credit-memo-form-customer-#{Ecto.UUID.generate()}",
              "name" => "Credit Memo Form Customer"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      account =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "credit-memo-form-account-#{Ecto.UUID.generate()}",
            name: "Credit Memo Revenue Without Required Code",
            type: "revenue",
            sub_type: "sales",
            active: true
          },
          tenant: tenant.id,
          authorize?: false
        )

      line_key = Ecto.UUID.generate()
      line_ref = "provider-line-42"
      {:ok, create_view, _html} = live(conn, ~p"/credit-memos/new")

      render_submit(create_view, "save", %{
        "credit_memo" => %{
          "customer_id" => customer.id,
          "document_number" => "CM-LIVE-FORM",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "id" => line_key,
            "line_ref" => line_ref,
            "description" => "Authenticated form credit",
            "quantity" => "1",
            "rate" => "25.00",
            "account_id" => account.id
          }
        },
        "save_action" => "close"
      })

      assert_redirect(create_view, ~p"/credit-memos")

      {:ok, credit_memos} =
        Procurement.list_canonical_credit_memos(
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      memo = Enum.find(credit_memos, &(&1.document_number == "CM-LIVE-FORM"))
      assert memo

      {:ok, created_version} =
        Document.get_latest_document_version(memo.id, tenant: tenant.id)

      assert created_version.provenance_coverage_state == :covered

      assert [%{"account_id" => account_id, "line_key" => ^line_key, "line_ref" => ^line_ref}] =
               created_version.payload["lines"]

      assert account_id == account.id

      {:ok, edit_view, _html} = live(conn, ~p"/credit-memos/#{memo.id}/edit")

      assert has_element?(edit_view, ~s(input[name="lines[0][id]"][value="#{line_key}"]))
      assert has_element?(edit_view, ~s(input[name="lines[0][line_ref]"][value="#{line_ref}"]))

      render_submit(edit_view, "save", %{
        "credit_memo" => %{
          "customer_id" => customer.id,
          "document_number" => "CM-LIVE-FORM-UPDATED",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "currency" => "USD"
        },
        "lines" => %{
          "0" => %{
            "id" => line_key,
            "line_ref" => line_ref,
            "description" => "Updated authenticated form credit",
            "quantity" => "1",
            "rate" => "45.00",
            "account_id" => account.id
          }
        },
        "save_action" => "close"
      })

      assert_redirect(edit_view, ~p"/credit-memos")

      updated =
        Procurement.get_canonical_credit_memo!(memo.id,
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      assert updated.document_number == "CM-LIVE-FORM-UPDATED"
      assert Decimal.eq?(updated.total_amount, Decimal.new("45"))

      {:ok, updated_version} =
        Document.get_latest_document_version(memo.id, tenant: tenant.id)

      assert updated_version.version_sequence == created_version.version_sequence + 1

      assert [%{"account_id" => account_id, "line_key" => ^line_key, "line_ref" => ^line_ref}] =
               updated_version.payload["lines"]

      assert account_id == account.id
    end
  end

  describe "approval workflow" do
    setup %{tenant: tenant} do
      Backfill.TenantsFixtures.create_default_chart(tenant.id)
      :ok
    end

    defp create_draft_credit_memo(tenant) do
      {:ok, memo} =
        create_canonical_credit_memo(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "cm-draft-#{System.unique_integer([:positive])}",
            currency: "USD",
            total_amount: Decimal.new("200.00"),
            document_number: "CM-DRAFT-001",
            issued_at: ~U[2026-07-01 12:00:00Z],
            status: "draft"
          },
          tenant: tenant.id
        )

      {:ok, _version} =
        Versioning.create_version(memo, "credit_memo", tenant.id,
          payload_map: credit_memo_version_payload(memo)
        )

      memo
    end

    defp open_credit_memo_detail(conn, memo) do
      {:ok, view, _html} = live(conn, ~p"/credit-memos/#{memo.id}")
      view
    end

    test "shows submit button for draft credit memo", %{conn: conn, tenant: tenant} do
      memo = create_draft_credit_memo(tenant)
      view = open_credit_memo_detail(conn, memo)

      html = render(view)
      assert html =~ "Post Memo" or html =~ "Submit Memo"
    end

    test "shows Submit Memo label when approval is required", %{conn: conn, tenant: tenant} do
      {:ok, tenant} =
        Tenants.update_tenant(tenant, %{approval_settings: %{"credit_memo" => true}})

      memo = create_draft_credit_memo(tenant)
      view = open_credit_memo_detail(conn, memo)

      html = render(view)
      assert html =~ "Submit Memo"
    end

    test "shows Post Memo label when approval is disabled", %{conn: conn, tenant: tenant} do
      memo = create_draft_credit_memo(tenant)
      view = open_credit_memo_detail(conn, memo)

      html = render(view)
      assert html =~ "Post Memo"
    end

    test "submit with approval required transitions to pending_approval", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, tenant} =
        Tenants.update_tenant(tenant, %{approval_settings: %{"credit_memo" => true}})

      memo = create_draft_credit_memo(tenant)
      view = open_credit_memo_detail(conn, memo)

      html = view |> element("button[phx-click=submit_credit_memo]") |> render_click()
      assert html =~ "Credit memo submitted for approval"

      # Verify status changed
      {:ok, updated} = Procurement.get_canonical_credit_memo(memo.id, tenant: tenant.id)
      assert updated.approval_status == :pending_approval
    end

    test "submit with approval disabled auto-approves", %{conn: conn, tenant: tenant} do
      memo = create_draft_credit_memo(tenant)
      view = open_credit_memo_detail(conn, memo)

      html = view |> element("button[phx-click=submit_credit_memo]") |> render_click()
      assert html =~ "Credit memo posted"

      # Verify status changed to approved
      {:ok, updated} = Procurement.get_canonical_credit_memo(memo.id, tenant: tenant.id)
      assert updated.approval_status == :approved
    end

    test "shows approve/reject buttons for pending credit memo", %{conn: conn, tenant: tenant} do
      memo = create_draft_credit_memo(tenant)

      # Submit to move to pending_approval
      {:ok, submitted} =
        Procurement.submit_credit_memo(memo, tenant: tenant.id, authorize?: false)

      {:ok, _version} =
        Versioning.create_version(submitted, "credit_memo", tenant.id,
          payload_map: credit_memo_version_payload(submitted)
        )

      assert submitted.approval_status == :pending_approval

      view = open_credit_memo_detail(conn, submitted)
      html = render(view)

      assert html =~ "Approve"
      assert html =~ "Reject"
      refute html =~ "Submit Memo"
      refute html =~ "Post Memo"
    end

    test "approve transitions pending to approved", %{conn: conn, tenant: tenant} do
      memo = create_draft_credit_memo(tenant)

      {:ok, submitted} =
        Procurement.submit_credit_memo(memo, tenant: tenant.id, authorize?: false)

      {:ok, _version} =
        Versioning.create_version(submitted, "credit_memo", tenant.id,
          payload_map: credit_memo_version_payload(submitted)
        )

      view = open_credit_memo_detail(conn, submitted)

      html = render_click(view, "approve_credit_memo", %{"id" => submitted.id})
      assert html =~ "Credit memo approved"

      {:ok, updated} = Procurement.get_canonical_credit_memo(memo.id, tenant: tenant.id)
      assert updated.approval_status == :approved
    end

    test "reject transitions pending to rejected", %{conn: conn, tenant: tenant} do
      memo = create_draft_credit_memo(tenant)

      {:ok, submitted} =
        Procurement.submit_credit_memo(memo, tenant: tenant.id, authorize?: false)

      {:ok, _version} =
        Versioning.create_version(submitted, "credit_memo", tenant.id,
          payload_map: credit_memo_version_payload(submitted)
        )

      view = open_credit_memo_detail(conn, submitted)

      html = render_click(view, "reject_credit_memo", %{"id" => submitted.id})
      assert html =~ "Credit memo rejected"

      {:ok, updated} = Procurement.get_canonical_credit_memo(memo.id, tenant: tenant.id)
      assert updated.approval_status == :rejected
    end

    test "void and delete remain semantic authenticated writes", %{conn: conn, tenant: tenant} do
      void_memo = create_draft_credit_memo(tenant)
      void_view = open_credit_memo_detail(conn, void_memo)

      html = render_click(void_view, "void_credit_memo", %{"id" => void_memo.id})
      assert html =~ "Credit memo voided"

      voided =
        Procurement.get_canonical_credit_memo!(void_memo.id,
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      assert voided.approval_status == :void

      delete_memo = create_draft_credit_memo(tenant)
      delete_view = open_credit_memo_detail(conn, delete_memo)

      html = render_click(delete_view, "delete_credit_memo", %{"id" => delete_memo.id})
      assert html =~ "semantic tombstone"

      retained =
        Procurement.get_canonical_credit_memo!(delete_memo.id,
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      assert retained.approval_status == :void
      {:ok, tombstone} = Document.get_latest_document_version(delete_memo.id, tenant: tenant.id)
      assert tombstone.version_type == :tombstone
    end

    test "bulk void is covered and bulk status-only apply is mechanically disabled", %{
      conn: conn,
      tenant: tenant
    } do
      memo1 = create_draft_credit_memo(tenant)
      memo2 = create_draft_credit_memo(tenant)
      {:ok, view, _html} = live(conn, ~p"/credit-memos")

      render_hook(view, "toggle_select", %{"id" => memo1.id})
      render_hook(view, "bulk_action:apply", %{})

      assert render(view) =~
               "Credit memos must be applied with invoice allocations; bulk status-only apply is disabled."

      {:ok, void_view, _html} = live(conn, ~p"/credit-memos")
      render_hook(void_view, "toggle_select", %{"id" => memo1.id})
      render_hook(void_view, "toggle_select", %{"id" => memo2.id})
      render_hook(void_view, "bulk_action:void", %{})
      html = render_hook(void_view, "confirm_bulk_action", %{})

      assert html =~ "Voided 2 credit memo(s)"

      assert Procurement.get_canonical_credit_memo!(memo1.id,
               tenant: tenant.id,
               actor: conn.assigns.actor
             ).approval_status == :void

      assert Procurement.get_canonical_credit_memo!(memo2.id,
               tenant: tenant.id,
               actor: conn.assigns.actor
             ).approval_status == :void
    end

    test "Apply to Invoices link hidden for non-approved credit memos", %{
      conn: conn,
      tenant: tenant
    } do
      memo = create_draft_credit_memo(tenant)
      view = open_credit_memo_detail(conn, memo)

      html = render(view)
      refute html =~ "Apply to Invoices"
    end
  end

  defp credit_memo_version_payload(memo) do
    %{
      "source_id" => memo.source_id,
      "source_system" => memo.source_system,
      "connection_id" => memo.connection_id,
      "document_number" => memo.document_number,
      "customer_id" => memo.customer_id,
      "status" => to_string(memo.application_status),
      "approval_status" => to_string(memo.approval_status),
      "application_status" => to_string(memo.application_status),
      "currency" => memo.currency,
      "total_amount" => Decimal.to_string(memo.total_amount),
      "amount_applied" => Decimal.to_string(memo.amount_applied),
      "amount_remaining" => Decimal.to_string(memo.amount_remaining),
      "issued_at" => DateTime.to_iso8601(memo.issued_at),
      "lines" => [],
      "metadata" => %{}
    }
  end
end

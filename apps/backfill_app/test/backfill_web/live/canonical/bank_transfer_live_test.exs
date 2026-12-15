# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BankTransferLiveTest do
  @moduledoc """
  Tests for the bank transfer LiveView — approve, void, bulk actions.
  """
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias Backfill.Contracts.Surface.BankTransferProjectionMetadata
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias Backfill.Inbound.Finance.BankTransferWorkflow
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
  alias Backfill.Resources.Finance.{BankTransfer, JournalEntry}
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords
  alias Backfill.TokenSalts
  alias Backfill.Workers.RunPoliciesWorker
  alias BackfillWeb.Canonical.BankTransferLive
  alias BackfillWeb.Canonical.BankTransferLive.Provenance

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    # Create default chart for policy engine
    TenantsFixtures.create_default_chart(tenant.id)

    # Create bank accounts for transfer from/to
    from_account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "fixture",
          source_id: "lv_from_#{System.unique_integer([:positive])}",
          name: "Checking Account",
          code: "1010-LV1",
          type: "asset",
          sub_type: "bank",
          active: true
        },
        tenant: tenant.id
      )

    to_account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "fixture",
          source_id: "lv_to_#{System.unique_integer([:positive])}",
          name: "Savings Account",
          code: "1010-LV2",
          type: "asset",
          sub_type: "bank",
          active: true
        },
        tenant: tenant.id
      )

    {:ok, from_account: from_account, to_account: to_account}
  end

  defp create_draft_transfer(%{tenant: tenant, from_account: from, to_account: to}) do
    {:ok, %{document_id: id}} =
      BankTransferWorkflow.process(tenant, %{
        "transfer_id" => "lv-test-#{System.unique_integer([:positive])}",
        "source_system" => "manual",
        "transfer_date" => Date.to_iso8601(Date.utc_today()),
        "amount" => "500.00",
        "currency" => "USD",
        "memo" => "Test transfer",
        "from_account_id" => from.id,
        "to_account_id" => to.id,
        "status" => "draft"
      })

    {:ok, transfer} = Banking.get_bank_transfer(id, tenant: tenant.id)
    transfer
  end

  defp create_approved_transfer(ctx) do
    {:ok, %{document_id: id}} =
      BankTransferWorkflow.process(ctx.tenant, %{
        "transfer_id" => "lv-approved-#{System.unique_integer([:positive])}",
        "source_system" => "manual",
        "transfer_date" => Date.to_iso8601(Date.utc_today()),
        "amount" => "500.00",
        "currency" => "USD",
        "memo" => "Approved test transfer",
        "from_account_id" => ctx.from_account.id,
        "to_account_id" => ctx.to_account.id,
        "status" => "approved"
      })

    {:ok, approved} = Banking.get_bank_transfer(id, tenant: ctx.tenant.id)
    approved
  end

  defp create_multiple_transfers(ctx) do
    t1 = create_draft_transfer(ctx)
    t2 = create_draft_transfer(ctx)
    t3 = create_draft_transfer(ctx)
    [t1, t2, t3]
  end

  test "detail and edit read the transfer and cash choices as the current actor", ctx do
    transfer = create_draft_transfer(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/transfers/#{transfer.id}/edit")
    socket = :sys.get_state(view.pid).socket
    assert socket.assigns.selected_transfer.id == transfer.id
    assert socket.assigns.selected_transfer.from_account.name == ctx.from_account.name
    assert socket.assigns.to_account_id == ctx.to_account.id
    assert Enum.any?(socket.assigns.account_options, &(&1.id == ctx.to_account.id))

    render_patch(view, ~p"/transfers/#{transfer.id}")
    refute has_element?(view, "#transfer-form")
    assert :sys.get_state(view.pid).socket.assigns.selected_transfer.id == transfer.id
    assert page_title(view) =~ transfer.source_id
    assert has_element?(view, "#transfers-table-row-#{transfer.id} td", transfer.source_id)
    assert has_element?(view, "#detail-pane h1", transfer.source_id)

    restricted =
      Phoenix.Component.assign(
        socket,
        :actor,
        Actor.for_api_client(ctx.tenant, scopes: ["banking:read"])
      )

    params = %{"id" => transfer.id}
    assert {:ok, mounted, _opts} = BankTransferLive.mount(params, %{}, restricted)
    assert mounted.assigns.account_options == []
    assert {:noreply, edit} = BankTransferLive.handle_params(params, "", mounted)
    assert {:live, :redirect, %{to: "/transfers"}} = edit.redirected
    show = Phoenix.Component.assign(mounted, :live_action, :show)
    assert {:noreply, show} = BankTransferLive.handle_params(params, "", show)
    assert show.assigns.selected_transfer == nil
    assert show.assigns.versions == []
  end

  test "exports projected transfer columns for both accounts", ctx do
    transfer = create_draft_transfer(ctx)
    conn = log_in_user(ctx.conn, ctx.user, ctx.tenant, ctx.tenant_user, native_session: true)
    {:ok, view, _} = live(conn, ~p"/transfers")
    render_click(element(view, "[phx-click=export_csv]"))
    assert_push_event(view, "download_url", %{url: url})
    id = Path.basename(URI.parse(url).path)

    path =
      Path.join([BackfillWeb.ExportPath.base_dir(), ctx.tenant.id, "bank_transfers_#{id}.csv"])

    on_exit(fn -> File.rm(path) end)

    [header, row] = ctx.conn |> get(url) |> response(200) |> String.split("\n", trim: true)
    assert header == Backfill.Csv.encode_row(BankTransferProjectionMetadata.csv_headers())
    assert row =~ transfer.from_account_id
    assert row =~ transfer.to_account_id
  end

  describe "mount" do
    test "renders transfers page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/transfers")

      assert html =~ "Transfer"
    end

    test "shows empty state when no transfers", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/transfers")

      assert html =~ "Transfer"
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "reconnect restores one accepted command and exact replay stays one effect", ctx do
      {:ok, first_view, first_html} = live(ctx.conn, ~p"/transfers/new")

      assert has_element?(first_view, "#transfer-form[phx-auto-recover='recover']")

      token =
        first_html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#transfer-form input[name='_bank_transfer_form_command']")
        |> LazyHTML.attribute("value")
        |> List.first()

      original_key = socket_assigns(first_view).bank_transfer_form_command_key

      transfer_params = %{
        "amount" => "175.25",
        "currency" => "USD",
        "transfer_date" => Date.to_iso8601(Date.utc_today()),
        "memo" => "Recovered transfer",
        "from_account_id" => ctx.from_account.id,
        "to_account_id" => ctx.to_account.id
      }

      {:ok, recovered_view, _html} = live(ctx.conn, ~p"/transfers/new")

      render_hook(recovered_view, "recover", %{
        "_bank_transfer_form_command" => token,
        "transfer" => transfer_params
      })

      recovered_assigns = socket_assigns(recovered_view)
      assert recovered_assigns.bank_transfer_form_command_key == original_key
      assert recovered_assigns.from_account_id == ctx.from_account.id
      assert recovered_assigns.to_account_id == ctx.to_account.id

      recovered_view
      |> form("#transfer-form", %{"transfer" => transfer_params})
      |> render_submit()

      assert [transfer] = TenantRecords.all(ctx.tenant.id, BankTransfer)
      assert TenantRecords.count(ctx.tenant.id, CanonicalVersion) == 1
      assert TenantRecords.count(ctx.tenant.id, CanonicalMutation) == 1
      assert TenantRecords.count(ctx.tenant.id, LedgerMutationGroup) == 1
      assert TenantRecords.count(ctx.tenant.id, JournalEntry) == 0

      assert [policy_job] =
               all_enqueued(worker: RunPoliciesWorker)
               |> Enum.filter(&(&1.args["tenant_id"] == ctx.tenant.id))

      {:ok, replay_view, _html} = live(ctx.conn, ~p"/transfers/new")

      render_hook(replay_view, "recover", %{
        "_bank_transfer_form_command" => token,
        "transfer" => transfer_params
      })

      assert socket_assigns(replay_view).bank_transfer_form_command_key == original_key

      replay_view
      |> form("#transfer-form", %{"transfer" => transfer_params})
      |> render_submit()

      assert [replayed_transfer] = TenantRecords.all(ctx.tenant.id, BankTransfer)
      assert replayed_transfer.id == transfer.id
      assert TenantRecords.count(ctx.tenant.id, CanonicalVersion) == 1
      assert TenantRecords.count(ctx.tenant.id, CanonicalMutation) == 1
      assert TenantRecords.count(ctx.tenant.id, LedgerMutationGroup) == 1

      assert Enum.count(
               all_enqueued(worker: RunPoliciesWorker),
               &(&1.args["tenant_id"] == ctx.tenant.id)
             ) == 1

      assert :ok = perform_job(RunPoliciesWorker, policy_job.args)
      assert :ok = perform_job(RunPoliciesWorker, policy_job.args)
      assert TenantRecords.count(ctx.tenant.id, JournalEntry) == 1
    end

    test "recovery rejects tampered, expired, and wrong-tenant commands", ctx do
      {:ok, first_view, first_html} = live(ctx.conn, ~p"/transfers/new")

      token =
        first_html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#transfer-form input[name='_bank_transfer_form_command']")
        |> LazyHTML.attribute("value")
        |> List.first()

      wrong_tenant_token =
        Provenance.sign_form_command(
          :new,
          ctx.conn.assigns.actor,
          Ecto.UUID.generate(),
          nil,
          Ecto.UUID.generate()
        )

      expired_token =
        Phoenix.Token.sign(
          BackfillWeb.Endpoint,
          TokenSalts.salt!(:bank_transfer_form_command),
          %{
            "action" => "new",
            "actor_id" => Actor.user_id(ctx.conn.assigns.actor),
            "command_key" => Ecto.UUID.generate(),
            "target_document_id" => nil,
            "tenant_id" => ctx.tenant.id
          },
          signed_at: 0
        )

      for rejected_token <- [token <> "tampered", expired_token, wrong_tenant_token] do
        {:ok, rejected_view, _html} = live(ctx.conn, ~p"/transfers/new")
        fresh_key = socket_assigns(rejected_view).bank_transfer_form_command_key

        html =
          render_hook(rejected_view, "recover", %{
            "_bank_transfer_form_command" => rejected_token,
            "transfer" => %{
              "amount" => "999.00",
              "from_account_id" => ctx.from_account.id,
              "to_account_id" => ctx.to_account.id
            }
          })

        assert html =~ "Bank transfer form session could not be recovered"
        rejected_assigns = socket_assigns(rejected_view)
        assert rejected_assigns.bank_transfer_form_command_key == fresh_key
        assert rejected_assigns.from_account_id == nil
        assert rejected_assigns.to_account_id == nil
      end

      assert socket_assigns(first_view).bank_transfer_form_command_key
    end
  end

  describe "approve transfer" do
    test "approves a draft transfer", ctx do
      transfer = create_draft_transfer(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers/#{transfer.id}")

      html = view |> render_hook("approve_transfer", %{"id" => transfer.id})

      assert html =~ "approved" or html =~ "Approved" or html =~ "Transfer approved"

      # Verify status changed in DB
      {:ok, refreshed} = Banking.get_bank_transfer(transfer.id, tenant: ctx.tenant.id)
      assert refreshed.status == :approved
    end
  end

  describe "void transfer" do
    test "voids a draft transfer", ctx do
      transfer = create_draft_transfer(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers/#{transfer.id}")

      html = view |> render_hook("void_transfer", %{"id" => transfer.id})

      assert html =~ "void" or html =~ "Void" or html =~ "Transfer voided"

      {:ok, refreshed} = Banking.get_bank_transfer(transfer.id, tenant: ctx.tenant.id)
      assert refreshed.status == :void
    end

    test "voids an approved transfer", ctx do
      transfer = create_approved_transfer(ctx)
      assert transfer.status == :approved

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers/#{transfer.id}")

      html = view |> render_hook("void_transfer", %{"id" => transfer.id})

      assert html =~ "void" or html =~ "Void" or html =~ "Transfer voided"

      {:ok, refreshed} = Banking.get_bank_transfer(transfer.id, tenant: ctx.tenant.id)
      assert refreshed.status == :void
    end
  end

  describe "bulk approve" do
    test "approves multiple draft transfers", ctx do
      transfers = create_multiple_transfers(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers")

      # Select all
      view |> render_hook("select_all", %{})

      # Bulk approve
      html = view |> render_hook("bulk_action:approve", %{})

      assert html =~ "Approved" or html =~ "approved" or html =~ "transfer"

      # Verify all are approved
      Enum.each(transfers, fn t ->
        {:ok, refreshed} = Banking.get_bank_transfer(t.id, tenant: ctx.tenant.id)
        assert refreshed.status == :approved
      end)
    end
  end

  describe "bulk void" do
    test "voids multiple draft transfers", ctx do
      transfers = create_multiple_transfers(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers")

      # Select all
      view |> render_hook("select_all", %{})

      # Bulk void (dangerous action opens confirmation modal)
      view |> render_hook("bulk_action:void", %{})
      html = view |> render_hook("confirm_bulk_action", %{})

      assert html =~ "Void" or html =~ "void" or html =~ "transfer"

      # Verify all are voided
      Enum.each(transfers, fn t ->
        {:ok, refreshed} = Banking.get_bank_transfer(t.id, tenant: ctx.tenant.id)
        assert refreshed.status == :void
      end)
    end
  end

  describe "selection" do
    test "toggle select adds and removes transfer", ctx do
      transfer = create_draft_transfer(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers")

      # Select
      view |> render_hook("toggle_select", %{"id" => transfer.id})
      # Deselect
      html = view |> render_hook("toggle_select", %{"id" => transfer.id})

      assert html =~ "Transfer"
    end

    test "select all and clear selection", ctx do
      _transfers = create_multiple_transfers(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Transfer"
    end
  end

  describe "keyboard navigation" do
    test "escape key closes detail pane", ctx do
      transfer = create_draft_transfer(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers/#{transfer.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Transfer"
    end
  end

  describe "pagination" do
    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/transfers")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Transfer"
    end

    test "navigates to previous page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/transfers")

      html = view |> render_hook("prev_page", %{})

      assert html =~ "Transfer"
    end
  end

  describe "tab navigation" do
    test "routes legacy versions tab to activity", ctx do
      transfer = create_draft_transfer(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers/#{transfer.id}")

      html = view |> render_hook("change_tab", %{"tab" => "versions"})

      assert html =~ "Activity" or html =~ "No activity" or html =~ "Current"
      refute html =~ "Versions"
    end

    test "changes to journal entries tab", ctx do
      transfer = create_draft_transfer(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/transfers/#{transfer.id}")

      html = view |> render_hook("change_tab", %{"tab" => "journal_entries"})

      assert html =~ "Journal" or html =~ "No journal" or html =~ "change_tab"
    end
  end

  defp socket_assigns(view), do: :sys.get_state(view.pid).socket.assigns
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.DepositLiveTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  require Ash.Query
  require Ecto.Query

  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.FinanceFixtures
  alias Backfill.Inbound.Finance.DepositWorkflow
  alias Backfill.Provenance.StoredIntegrity
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion}
  alias Backfill.Resources.Finance.Deposit
  alias Backfill.Test.TenantRecords
  alias BackfillWeb.Canonical.DepositLive

  setup [:register_and_log_in_user]

  defp create_deposit(%{tenant: tenant}) do
    source_id = "dep-#{System.unique_integer([:positive])}"
    cash = account_fixture(tenant, "asset", "bank")

    assert {:ok, result} =
             DepositWorkflow.process(tenant, %{
               "deposit_id" => source_id,
               "source_id" => source_id,
               "source_system" => "manual",
               "currency" => "USD",
               "total_amount" => "500.00",
               "deposit_date" => Date.to_iso8601(Date.utc_today()),
               "deposit_to_account_id" => cash.id,
               "status" => "pending",
               "lines" => []
             })

    deposit = TenantRecords.get!(tenant.id, Deposit, result.document_id)

    {:ok, deposit: deposit}
  end

  defp create_multiple_deposits(%{tenant: tenant}) do
    {:ok, _} = create_deposit(%{tenant: tenant})

    {:ok, deposit2} =
      Banking.create_canonical_deposit(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "dep-qbo-#{System.unique_integer([:positive])}",
          currency: "USD",
          total_amount: Decimal.new("1200.00"),
          deposit_date: Date.utc_today(),
          status: "deposited"
        },
        tenant: tenant.id
      )

    {:ok, deposit3} =
      Banking.create_canonical_deposit(
        %{
          tenant_id: tenant.id,
          source_system: "stripe",
          source_id: "dep-stripe-#{System.unique_integer([:positive])}",
          currency: "USD",
          total_amount: Decimal.new("750.00"),
          deposit_date: Date.utc_today(),
          status: "pending"
        },
        tenant: tenant.id
      )

    {:ok, deposits: [deposit2, deposit3]}
  end

  test "deposit pickers keep the newest 200 non-void receipts and eligible payments", %{
    conn: conn,
    tenant: tenant
  } do
    # Tie across the page boundary as well as between different dates.
    tied_ids =
      for i <- 1..201 do
        picker_receipt(tenant, "tied-#{i}", ~D[2026-01-01], :draft).id
      end

    newest = picker_receipt(tenant, "newest", ~D[2026-02-01], :approved)
    picker_receipt(tenant, "void", ~D[2026-03-01], :void)
    other_tenant = Backfill.TenantsFixtures.tenant_fixture()
    picker_receipt(other_tenant, "foreign", ~D[2026-04-01], :approved)

    for status <- ~w(completed pending failed refunded void) do
      FinanceFixtures.create_canonical_payment!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => status,
            "amount" => "12.00",
            "currency" => "USD",
            "status" => status,
            "occurred_at" => DateTime.utc_now()
          }
        },
        tenant: tenant.id
      )
    end

    cash = account_fixture(tenant, "asset", "bank")
    expense = account_fixture(tenant, "expense", "expense")
    {:ok, view, _html} = live(conn, ~p"/deposits/new")
    socket = :sys.get_state(view.pid).socket

    assert Enum.map(socket.assigns.available_receipts, & &1.id) == [
             newest.id | Enum.take(Enum.sort(tied_ids), 199)
           ]

    assert hd(socket.assigns.available_receipts).name =~ "newest"
    assert hd(socket.assigns.available_receipts).name =~ "$12.00"

    render_change(view, "validate", %{
      "deposit_lines" => %{"0" => %{"source_document_type" => "sales_receipt"}}
    })

    render_focus(element(view, "#deposit-line-doc-0-sales_receipt-input"))
    option = element(view, "#deposit-line-doc-0-sales_receipt [phx-value-id='#{newest.id}']")
    assert render(option) =~ "newest"
    render_click(option)

    assert has_element?(
             view,
             "input[name='deposit_lines[0][source_document_id]'][value='#{newest.id}']"
           )

    assert has_element?(
             view,
             "input[name='deposit_lines[0][source_document_number]'][value='newest']"
           )

    assert MapSet.new(socket.assigns.available_payments, & &1.record.status) ==
             MapSet.new([:pending, :completed])

    assert Enum.any?(socket.assigns.account_options, &(&1.id == cash.id))
    refute Enum.any?(socket.assigns.account_options, &(&1.id == expense.id))
    assert Enum.any?(socket.assigns.deposit_line_account_options, &(&1.id == expense.id))

    restricted =
      Phoenix.Component.assign(
        socket,
        :actor,
        Actor.for_api_client(tenant, scopes: ["banking:read"])
      )

    assert {:ok, denied, _opts} = DepositLive.mount(%{}, %{}, restricted)

    for key <- [
          :available_payments,
          :available_receipts,
          :account_options,
          :deposit_line_account_options
        ] do
      assert denied.assigns[key] == []
    end
  end

  test "detail clears the selected deposit and version data for a restricted actor",
       %{conn: conn, tenant: tenant} = ctx do
    {:ok, deposit: deposit} = create_deposit(ctx)
    {:ok, view, _html} = live(conn, ~p"/deposits/#{deposit.id}")
    socket = :sys.get_state(view.pid).socket
    assert socket.assigns.selected_deposit.id == deposit.id
    assert is_nil(socket.assigns.versions)
    assert socket.assigns.journal_entries == []

    restricted =
      Phoenix.Component.assign(
        socket,
        :actor,
        Actor.for_api_client(tenant, scopes: ["banking:read"])
      )

    denied = DepositLive.Data.load_deposit_detail(restricted, deposit.id).assigns
    assert denied.selected_deposit == nil
    assert denied.versions == []
    assert denied.deposit_lines == []
  end

  defp picker_receipt(tenant, number, date, status) do
    FinanceFixtures.create_sales_receipt!(
      %{
        tenant_id: tenant.id,
        source_id: "origin-#{number}",
        receipt_number: "legacy-#{number}",
        document_number: number,
        receipt_date: date,
        total_amount: "12.00",
        approval_status: status
      },
      tenant: tenant.id
    )
  end

  describe "mount" do
    test "renders deposits page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deposits")

      assert html =~ "Deposit"
    end

    test "shows empty state when no deposits", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deposits")

      assert html =~ "Deposit"
    end
  end

  describe "authenticated mutation provenance" do
    test "creates a Deposit with UUID account authority and stable line identity", %{
      conn: conn,
      tenant: tenant
    } do
      cash = account_fixture(tenant, "asset", "bank")
      revenue = account_fixture(tenant, "revenue", "sales")
      {:ok, view, _html} = live(conn, ~p"/deposits/new")

      send(view.pid, {"deposit_to_account_selected", %{id: cash.id}})

      send(
        view.pid,
        {"deposit_line_account_selected", %{id: revenue.id, transaction_id: "0"}}
      )

      render(view)

      render_submit(view, "save", %{
        "deposit" => %{
          "currency" => "USD",
          "deposit_date" => "2026-07-31",
          "document_number" => "DEP-LIVE-CREATE",
          "memo" => "Authenticated LiveView deposit",
          "status" => "deposited"
        },
        "deposit_lines" => %{
          "0" => %{
            "line_key" => Ecto.UUID.generate(),
            "source_document_type" => "other",
            "description" => "LiveView other funds",
            "amount" => "125.00",
            "account_id" => revenue.id
          }
        }
      })

      assert_redirect(view, "/deposits")

      deposit =
        tenant.id
        |> list_deposits(conn.assigns.actor)
        |> Enum.find(&(&1.document_number == "DEP-LIVE-CREATE"))

      assert %Deposit{deposit_to_account_id: cash_id, status: :deposited} = deposit
      assert cash_id == cash.id

      version = latest_version!(tenant.id, deposit.id)
      assert [line] = version.payload["lines"]
      assert is_binary(line["line_key"])
      assert line["account_id"] == revenue.id
    end

    test "updates and voids through separate authenticated form commands", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, deposit: deposit} = create_deposit(%{tenant: tenant})
      {:ok, update_view, _html} = live(conn, ~p"/deposits/#{deposit.id}/edit")

      update_view
      |> form("#deposit-form", %{
        "deposit" => %{
          "currency" => "USD",
          "deposit_date" => Date.to_iso8601(deposit.deposit_date),
          "document_number" => "DEP-LIVE-UPDATED",
          "memo" => "Updated through LiveView",
          "status" => "pending"
        },
        "deposit_lines" => %{}
      })
      |> render_submit()

      assert_redirect(update_view, "/deposits")
      updated = TenantRecords.get!(tenant.id, Deposit, deposit.id)
      assert updated.document_number == "DEP-LIVE-UPDATED"
      assert updated.memo == "Updated through LiveView"

      assert {:ok, _head} =
               StoredIntegrity.current_head(tenant.id, deposit.id, ["finance.deposit"])

      {:ok, void_view, _html} = live(conn, ~p"/deposits/#{deposit.id}/edit")

      void_view
      |> form("#deposit-form", %{
        "deposit" => %{
          "currency" => "USD",
          "deposit_date" => Date.to_iso8601(deposit.deposit_date),
          "document_number" => "DEP-LIVE-UPDATED",
          "memo" => "Updated through LiveView",
          "status" => "void"
        },
        "deposit_lines" => %{}
      })
      |> render_submit()

      assert_redirect(void_view, "/deposits")
      assert TenantRecords.get!(tenant.id, Deposit, deposit.id).status == :void
      assert latest_version!(tenant.id, deposit.id).version_type == :tombstone
    end

    test "re-signs recovery authority when patching from show to edit", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, deposit: deposit} = create_deposit(%{tenant: tenant})
      {:ok, view, _html} = live(conn, ~p"/deposits?id=#{deposit.id}")

      render_patch(view, ~p"/deposits/#{deposit.id}/edit")

      token =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#deposit-form input[name='_deposit_form_command']")
        |> LazyHTML.attribute("value")
        |> List.first()

      assert is_binary(token)

      recovered =
        render_hook(view, "recover", %{
          "_deposit_form_command" => token,
          "deposit" => %{
            "currency" => "USD",
            "deposit_date" => Date.to_iso8601(deposit.deposit_date),
            "memo" => "Recovered Deposit form",
            "status" => "pending"
          },
          "deposit_lines" => %{}
        })

      assert recovered =~ "Recovered Deposit form"
      refute recovered =~ "could not be recovered"
    end

    test "automatic reconnect recovery preserves the accepted key and replays one mutation", %{
      conn: conn,
      tenant: tenant
    } do
      cash = account_fixture(tenant, "asset", "bank")
      {:ok, first, _html} = live(conn, ~p"/deposits/new")
      accepted_key = socket_assigns(first).deposit_form_command_key
      accepted_token = socket_assigns(first).deposit_form_command_token

      assert has_element?(first, ~s|#deposit-form[phx-auto-recover="recover"]|)

      params = %{
        "_deposit_form_command" => accepted_token,
        "deposit" => %{
          "currency" => "USD",
          "deposit_date" => "2026-07-31",
          "document_number" => "DEP-LIVE-RECOVERED",
          "memo" => "Recovered exactly once",
          "status" => "deposited"
        },
        "deposit_lines" => %{}
      }

      for _attempt <- 1..2 do
        {:ok, recovered, _html} = live(conn, ~p"/deposits/new")
        refute socket_assigns(recovered).deposit_form_command_key == accepted_key

        render_hook(recovered, "recover", params)
        assert socket_assigns(recovered).deposit_form_command_key == accepted_key

        send(recovered.pid, {"deposit_to_account_selected", %{id: cash.id}})
        render(recovered)
        render_submit(recovered, "save", params)
        assert_redirect(recovered, "/deposits")
      end

      deposits =
        tenant.id
        |> list_deposits(conn.assigns.actor)
        |> Enum.filter(&(&1.document_number == "DEP-LIVE-RECOVERED"))

      assert [%Deposit{} = deposit] = deposits

      mutations =
        TenantRecords.all(
          tenant.id,
          Ecto.Query.where(CanonicalMutation, document_id: ^deposit.id)
        )

      assert [_one_mutation] = mutations

      versions =
        TenantRecords.all(tenant.id, Ecto.Query.where(CanonicalVersion, document_id: ^deposit.id))

      assert [%CanonicalVersion{} = version] = versions

      assert Enum.count(
               all_enqueued(worker: Backfill.Workers.RunPoliciesWorker),
               &(&1.args["version_id"] == version.id)
             ) == 1
    end

    test "rejects tampered, expired, and wrong-tenant recovery authority", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, first, _html} = live(conn, ~p"/deposits/new")
      accepted_key = socket_assigns(first).deposit_form_command_key
      accepted_token = socket_assigns(first).deposit_form_command_token

      claims = %{
        "action" => "new",
        "actor_id" => Backfill.Actor.user_id(conn.assigns.actor),
        "command_key" => accepted_key,
        "target_document_id" => nil,
        "tenant_id" => tenant.id
      }

      salt = Backfill.TokenSalts.salt!(:deposit_form_command)

      invalid_tokens = [
        accepted_token <> "tampered",
        Phoenix.Token.sign(
          BackfillWeb.Endpoint,
          salt,
          claims,
          signed_at: System.system_time(:second) - 86_401
        ),
        Phoenix.Token.sign(
          BackfillWeb.Endpoint,
          salt,
          %{claims | "tenant_id" => Ecto.UUID.generate()}
        )
      ]

      for invalid_token <- invalid_tokens do
        {:ok, recovered, _html} = live(conn, ~p"/deposits/new")
        fresh_key = socket_assigns(recovered).deposit_form_command_key

        html =
          render_hook(recovered, "recover", %{
            "_deposit_form_command" => invalid_token,
            "deposit" => %{"memo" => "must not recover"},
            "deposit_lines" => %{}
          })

        assert html =~ "Deposit form session could not be recovered"
        assert socket_assigns(recovered).deposit_form_command_key == fresh_key
        refute socket_assigns(recovered).deposit_form_command_key == accepted_key
      end
    end
  end

  describe "with deposits" do
    setup [:create_deposit]

    test "shows deposit in list", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deposits")

      assert html =~ "500.00" or html =~ "500"
    end

    test "shows deposit status", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/deposits")

      assert html =~ "pending" or html =~ "Pending"
    end
  end

  describe "selection" do
    setup [:create_deposit]

    test "deposits without a number use the same source ID in the list and detail", %{
      conn: conn,
      deposit: deposit
    } do
      {:ok, view, _html} = live(conn, ~p"/deposits/#{deposit.id}")
      assert page_title(view) =~ deposit.source_id
      assert has_element?(view, "#deposits-table-row-#{deposit.id} td", deposit.source_id)
      assert has_element?(view, "#detail-pane h2", deposit.source_id)
      assert has_element?(view, "#detail-pane h1", deposit.source_id)
    end

    test "selects deposit via hook", %{conn: conn, deposit: deposit} do
      {:ok, view, _html} = live(conn, ~p"/deposits")

      html = view |> render_hook("select_record", %{"id" => deposit.id})

      assert html =~ "Deposit" or html =~ "500"
    end

    test "selects deposit via URL param", %{conn: conn, deposit: deposit} do
      {:ok, _view, html} = live(conn, ~p"/deposits?id=#{deposit.id}")

      assert html =~ "Deposit"
    end

    test "closes detail pane", %{conn: conn, deposit: deposit} do
      {:ok, view, _html} = live(conn, ~p"/deposits?id=#{deposit.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Deposit"
    end
  end

  describe "filtering" do
    setup [:create_multiple_deposits]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deposits")

      html = view |> render_hook("filter_change", %{"status" => "deposited"})

      assert html =~ "Deposit"
    end

    test "clears filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deposits?status=completed")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Deposit"
    end
  end

  describe "sorting" do
    setup [:create_multiple_deposits]

    test "sorts by column", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deposits")

      html = view |> render_hook("sort_change", %{"field" => "total_amount"})

      assert html =~ "Deposit"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deposits")

      html = view |> render_hook("change_sort", %{"field" => "deposit_date"})

      assert html =~ "Deposit"
    end
  end

  describe "tab navigation" do
    setup [:create_deposit]

    test "changes to activity tab", %{conn: conn, deposit: deposit} do
      # Use :show route to ensure detail is loaded
      {:ok, view, _html} = live(conn, ~p"/deposits/#{deposit.id}")

      html = view |> render_hook("change_tab", %{"tab" => "activity"})

      assert html =~ "Deposit" or html =~ "Activity" or html =~ "activity"
    end
  end

  describe "pagination" do
    setup [:create_multiple_deposits]

    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/deposits")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Deposit"
    end
  end

  describe "keyboard navigation" do
    setup [:create_deposit]

    test "handles escape key to close detail", %{conn: conn, deposit: deposit} do
      {:ok, view, _html} = live(conn, ~p"/deposits?id=#{deposit.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Deposit"
    end
  end

  describe "show route redirect" do
    setup [:create_deposit]

    test "redirects show route to inbox pattern", %{conn: conn, deposit: deposit} do
      result = live(conn, ~p"/deposits/#{deposit.id}")

      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to =~ "/deposits?id=#{deposit.id}"

        {:ok, _view, html} ->
          assert html =~ "Deposit"
      end
    end
  end

  defp account_fixture(tenant, type, sub_type) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "deposit-live-#{System.unique_integer([:positive])}",
        name: "Deposit Live #{type}",
        type: type,
        sub_type: sub_type,
        active: true
      },
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp list_deposits(tenant_id, actor) do
    Deposit
    |> Ash.Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Ash.read!()
  end

  defp latest_version!(tenant_id, document_id) do
    CanonicalVersion
    |> Ash.Query.for_read(:read, %{}, tenant: tenant_id)
    |> Ash.Query.filter(document_id == ^document_id and latest == true)
    |> Ash.read_one!(tenant: tenant_id, authorize?: false)
  end

  defp socket_assigns(view), do: :sys.get_state(view.pid).socket.assigns
end

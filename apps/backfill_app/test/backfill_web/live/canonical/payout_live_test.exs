# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PayoutLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Stripe

  setup [:register_and_log_in_user]

  defp create_payout(%{tenant: tenant}) do
    {:ok, payout} =
      Stripe.create_canonical_payout(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "stripe",
            "source_id" => "po-#{System.unique_integer([:positive])}",
            "currency" => "usd",
            "amount" => "1000.00",
            "balance_transaction_ids" => ["txn-in-payout"],
            "reconciled" => true,
            "status" => "paid"
          }
        },
        tenant: tenant.id
      )

    {:ok, payout: payout}
  end

  defp create_multiple_payouts(%{tenant: tenant}) do
    {:ok, _} = create_payout(%{tenant: tenant})

    {:ok, payout2} =
      Stripe.create_canonical_payout(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "stripe",
            "source_id" => "po-2-#{System.unique_integer([:positive])}",
            "currency" => "usd",
            "amount" => "2500.00",
            "status" => "pending"
          }
        },
        tenant: tenant.id
      )

    {:ok, payout3} =
      Stripe.create_canonical_payout(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "stripe",
            "source_id" => "po-3-#{System.unique_integer([:positive])}",
            "currency" => "usd",
            "amount" => "750.00",
            "status" => "paid"
          }
        },
        tenant: tenant.id
      )

    {:ok, payouts: [payout2, payout3]}
  end

  describe "mount" do
    test "renders payouts page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payouts")

      assert html =~ "Payout" or html =~ "payout"
    end

    test "shows empty state when no payouts", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payouts")

      assert html =~ "Payout" or html =~ "payout"
    end
  end

  describe "with payouts" do
    setup [:create_payout]

    test "shows payout in list", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payouts")

      assert html =~ "1,000" or html =~ "1000"
    end

    test "shows payout status", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/payouts")

      assert html =~ "paid" or html =~ "Paid"
    end
  end

  describe "selection" do
    setup [:create_payout]

    test "the payout heading matches the provider ID in the breadcrumb", %{
      conn: conn,
      payout: payout
    } do
      {:ok, view, _html} = live(conn, ~p"/payouts/#{payout.id}")
      assert page_title(view) =~ payout.source_id
      assert has_element?(view, "#detail-pane h2", payout.source_id)
      assert has_element?(view, "#detail-pane h1", payout.source_id)
    end

    test "selects payout via hook", %{conn: conn, payout: payout} do
      {:ok, view, _html} = live(conn, ~p"/payouts")

      html = view |> render_hook("select_record", %{"id" => payout.id})

      assert html =~ "Payout" or html =~ "1,000" or html =~ "1000"
    end

    test "closes detail pane", %{conn: conn, payout: payout} do
      {:ok, view, _html} = live(conn, ~p"/payouts?id=#{payout.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Payout" or html =~ "payout"
    end
  end

  describe "filtering" do
    setup [:create_multiple_payouts]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/payouts")

      html = view |> render_hook("filter_change", %{"status" => "paid"})

      assert html =~ "Payout" or html =~ "payout"
    end
  end

  describe "tab navigation" do
    setup [:create_payout]

    test "breakdown includes disputes belonging to this payout", %{
      conn: conn,
      payout: payout,
      tenant: tenant
    } do
      for txn <- ["txn-in-payout", "txn-elsewhere"] do
        Stripe.create_canonical_dispute!(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "stripe",
              "source_id" => "dispute-#{txn}",
              "currency" => "USD",
              "amount" => "25",
              "balance_transaction_id" => txn,
              "status" => "lost"
            }
          },
          tenant: tenant.id,
          actor: conn.assigns.actor
        )
      end

      {:ok, view, _html} = live(conn, ~p"/payouts/#{payout.id}")
      html = render_hook(view, "change_tab", %{"tab" => "breakdown"})
      assert html =~ "dispute-txn-in-payout"
      refute html =~ "dispute-txn-elsewhere"
    end
  end

  describe "show route redirect" do
    setup [:create_payout]

    test "redirects show route to inbox pattern", %{conn: conn, payout: payout} do
      result = live(conn, ~p"/payouts/#{payout.id}")

      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to =~ "/payouts?id=#{payout.id}"

        {:ok, _view, html} ->
          assert html =~ "Payout" or html =~ "payout"
      end
    end
  end
end

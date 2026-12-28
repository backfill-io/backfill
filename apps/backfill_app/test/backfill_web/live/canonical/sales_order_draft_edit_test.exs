# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesOrderDraftEditTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.AccountsFixtures
  alias Backfill.Documents.LinesPersistence
  alias Backfill.Domains.{Document, Procurement}
  alias BackfillWeb.Canonical.SalesOrderLive.Form

  setup [:register_and_log_in_user]

  setup %{tenant: tenant, conn: conn} do
    params = %{
      "document_number" => "SO-1",
      "status" => "draft",
      "currency" => "USD",
      "issued_at" => "2026-04-24"
    }

    line = %{"description" => "Service", "quantity" => "2", "rate" => "50.00"}
    {:ok, order} = Form.create_sales_order(tenant, params, [line], conn.assigns.actor)

    {:ok, order: order, opts: [tenant: tenant.id, actor: conn.assigns.actor]}
  end

  test "edits the existing draft and carries the original lines into the correction", %{
    conn: conn,
    order: order,
    opts: opts
  } do
    original = Document.get_latest_document_version!(order.id, opts)
    path = ~p"/sales-orders/#{order.id}"
    detail = open_order(conn, path)
    assert has_element?(detail, ~s(a[href="#{path}/edit"]), "Edit draft")

    edit = open_order(conn, path <> "/edit")
    assert has_element?(edit, ~s(#sales-order-draft input[value="SO-1"]))
    assert has_element?(edit, ~s(#sales-order-draft input[value="2026-04-24"]))

    edit
    |> form("#sales-order-draft",
      sales_order: %{document_number: "SO-2", issued_at: "2026-05-10"}
    )
    |> render_submit(%{"sales_order" => %{"status" => "open", "total_amount" => "125.00"}})

    assert_redirect(edit, path)
    assert [updated] = Procurement.list_canonical_sales_orders!(opts)
    assert updated.id == order.id
    assert updated.source_id == order.source_id
    assert updated.document_number == "SO-2"
    assert DateTime.to_date(updated.issued_at) == ~D[2026-05-10]
    assert updated.status == :draft
    assert updated.approval_status == :draft
    assert Decimal.equal?(updated.total_amount, order.total_amount)

    correction = Document.get_latest_document_version!(order.id, opts)
    assert correction.parent_version_id == original.id
    assert correction.payload["document_number"] == "SO-2"
    assert correction.payload["issued_at"] =~ "2026-05-10"
    assert correction.payload["lines"] == original.payload["lines"]
    assert Document.get_canonical_document_version!(original.id, opts).payload == original.payload

    assert {:ok, [line]} = LinesPersistence.load_lines_for_document(order.id, order.tenant_id)
    assert line.description == "Service"
    assert Decimal.equal?(line.amount, Decimal.new("100.00"))
  end

  test "creating an order with a previous number cannot replace a renamed draft", %{
    order: order,
    tenant: tenant,
    opts: opts
  } do
    Ash.update!(order, %{document_number: "SO-2"}, [action: :update] ++ opts)
    params = %{"document_number" => "SO-1", "currency" => "USD", "issued_at" => "2026-05-02"}
    line = %{"description" => "Other", "quantity" => "1", "rate" => "10.00"}

    assert {:error, _} = Form.create_sales_order(tenant, params, [line], opts[:actor])
    assert [saved] = Procurement.list_canonical_sales_orders!(opts)
    assert saved.id == order.id
    assert saved.document_number == "SO-2"
    assert Decimal.equal?(saved.total_amount, order.total_amount)
    assert [_] = Document.list_document_versions!(order.id, opts)

    assert {:ok, [%{description: "Service"}]} =
             LinesPersistence.load_lines_for_document(order.id, tenant.id)
  end

  test "a failed line rolls back manual creation so the same number can be retried", %{
    tenant: tenant,
    opts: opts,
    order: order
  } do
    params = %{"document_number" => "SO-RETRY", "currency" => "USD", "issued_at" => "2026-05-02"}
    line = %{"description" => "Service", "quantity" => "1", "rate" => "10.00"}
    invalid = %{line | "description" => %{"invalid" => "shape"}}

    assert {:error, _} = Form.create_sales_order(tenant, params, [invalid], opts[:actor])
    assert [existing] = Procurement.list_canonical_sales_orders!(opts)
    assert existing.id == order.id

    assert {:ok, retried} = Form.create_sales_order(tenant, params, [line], opts[:actor])
    assert retried.document_number == "SO-RETRY"
    assert [_] = Document.list_document_versions!(retried.id, opts)

    assert {:ok, [%{description: "Service"}]} =
             LinesPersistence.load_lines_for_document(retried.id, tenant.id)
  end

  test "preserves the time on a draft without a previous version", %{
    conn: conn,
    tenant: tenant,
    opts: opts
  } do
    order =
      Procurement.create_canonical_sales_order!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: Ecto.UUID.generate(),
          document_number: "SO-3",
          currency: "USD",
          total_amount: Decimal.new("25.00"),
          status: :draft,
          issued_at: ~U[2026-04-24 19:03:02.123456Z]
        },
        opts
      )

    edit = open_order(conn, "/sales-orders/#{order.id}/edit")
    edit |> form("#sales-order-draft", sales_order: %{issued_at: "2026-04-30"}) |> render_submit()
    assert_redirect(edit, ~p"/sales-orders/#{order.id}")

    updated = Procurement.get_canonical_sales_order!(order.id, opts)
    assert updated.issued_at == ~U[2026-04-30 19:03:02.123456Z]
    assert updated.source_id == order.source_id
    assert updated.document_number == order.document_number
    assert [version] = Document.list_document_versions!(order.id, opts)
    assert version.payload["issued_at"] == "2026-04-30T19:03:02.123456Z"
  end

  test "rejects a stale form without overwriting the newer draft", %{
    conn: conn,
    order: order,
    opts: opts
  } do
    path = "/sales-orders/#{order.id}/edit"
    first = open_order(conn, path)
    second = open_order(conn, path)

    submit_number(first, "SO-2")
    assert_redirect(first, ~p"/sales-orders/#{order.id}")
    assert submit_number(second, "SO-3") =~ "Could not save"
    assert Procurement.get_canonical_sales_order!(order.id, opts).document_number == "SO-2"
    assert length(Document.list_document_versions!(order.id, opts)) == 2
  end

  test "requires a draft in both the order and approval lifecycle", %{
    conn: conn,
    order: order,
    opts: opts
  } do
    for {status, approval_status} <- [{:open, :draft}, {:draft, :approved}] do
      edit = open_order(conn, "/sales-orders/#{order.id}/edit")

      Ash.update!(
        order,
        %{status: status, approval_status: approval_status},
        [action: :update] ++ opts
      )

      assert submit_number(edit, "SO-2") =~ "Could not save"

      locked = open_order(conn, "/sales-orders/#{order.id}/edit")
      refute has_element?(locked, "#sales-order-draft")
      assert Procurement.get_canonical_sales_order!(order.id, opts).document_number == "SO-1"

      current = Procurement.get_canonical_sales_order!(order.id, opts)
      Ash.update!(current, %{status: :draft, approval_status: :draft}, [action: :update] ++ opts)
    end

    assert [_] = Document.list_document_versions!(order.id, opts)
  end

  test "does not expose editing or duplication to a viewer or an unrelated tenant", %{
    tenant: tenant,
    order: order,
    opts: opts
  } do
    for attrs <- [%{role: :viewer, tenant: tenant}, %{}] do
      {user, company, membership} = AccountsFixtures.user_with_tenant_fixture(attrs)
      conn = log_in_user(build_conn(), user, company, membership)
      detail = open_order(conn, ~p"/sales-orders/#{order.id}")
      refute has_element?(detail, ~s(a[href*="duplicate_from="]))
      assert_duplicate_unavailable(conn, order.id)

      edit = open_order(conn, "/sales-orders/#{order.id}/edit")
      refute has_element?(edit, "#sales-order-draft")

      render_submit(edit, "save_draft", %{
        "sales_order" => %{"document_number" => "SO-2", "issued_at" => "2026-08-01"}
      })
    end

    assert Procurement.get_canonical_sales_order!(order.id, opts).document_number == "SO-1"
    assert [_] = Document.list_document_versions!(order.id, opts)
  end

  test "invalid and missing duplicate sources return to the list", %{conn: conn} do
    for id <- ["malformed", Ecto.UUID.generate()] do
      assert_duplicate_unavailable(conn, id)
    end
  end

  defp open_order(conn, path) do
    {:ok, view, _} = live(conn, path)
    # Shell navigation shares the sandbox connection with the next mount or write.
    render_async(view, 5_000)
    view
  end

  defp assert_duplicate_unavailable(conn, id) do
    assert {:error, {:live_redirect, %{to: "/sales-orders", flash: flash}}} =
             live(conn, ~p"/sales-orders/new?duplicate_from=#{id}")

    assert flash["error"] == "This record is unavailable to duplicate."
  end

  defp submit_number(edit, number) do
    edit |> form("#sales-order-draft", sales_order: %{document_number: number}) |> render_submit()
  end
end

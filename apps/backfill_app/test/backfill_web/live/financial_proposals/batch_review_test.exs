# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.BatchReviewTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.{AccountsFixtures, Actor, FinancialProposals}
  alias Backfill.Domains.{Finance, Inbox, Ledger}
  alias BackfillWeb.Test.SettlementFixtures

  @moduletag sandbox_isolation: "REPEATABLE READ", tmp_dir: true
  @pdf "%PDF-1.4\nSynthetic invoice\n%%EOF\n"
  @png <<137, 80, 78, 71, 13, 10, 26, 10, "Synthetic deposit">>

  setup %{conn: conn, tmp_dir: tmp_dir} do
    previous =
      Map.new(
        [:storage_backend, :local_storage_path],
        &{&1, Application.fetch_env(:backfill_core, &1)}
      )

    Application.put_env(:backfill_core, :storage_backend, :local)
    Application.put_env(:backfill_core, :local_storage_path, tmp_dir)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:backfill_core, key, value)
        {key, :error} -> Application.delete_env(:backfill_core, key)
      end)
    end)

    {user, tenant, membership, reviewer} = AccountsFixtures.member_fixture()
    ar = SettlementFixtures.receivables(reviewer)
    opts = FinancialProposals.opts(reviewer)
    [revenue] = Ledger.get_account_by_slot!("revenue", opts)

    client =
      Actor.for_api_client(tenant,
        api_client_id: Ecto.UUID.generate(),
        scopes: ["proposals:write"]
      )

    %{
      conn: log_in_user(conn, user, tenant, membership),
      reviewer: reviewer,
      opts: opts,
      ar: ar,
      revenue: revenue,
      client: client
    }
  end

  test "reviews a PDF and deposit together, imports before applying payment and leaves an exception open",
       ctx do
    invoice = issued_invoice(ctx)
    payment = deposit(ctx, %{"invoice_proposal_id" => invoice.id}, "85.00")
    exception = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "25.00")
    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")

    assert has_element?(view, "#inbox-table", "Batch november-deposits")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    refute has_element?(view, "button[phx-click=bulk_resolve]")
    view |> element("button[phx-click=review_selected]") |> render_click()

    assert has_element?(view, "#proposal-review", "Service customer")
    assert has_element?(view, "#proposal-review", "Issued 2026-11-01")
    assert has_element?(view, "#proposal-review", ctx.revenue.name)
    assert has_element?(view, "#proposal-review", "USD 85.00")
    assert has_element?(view, "#proposal-review", "Received 2026-11-13")
    assert has_element?(view, "#approve-selected", "Approve 3 proposals")
    assert_evidence(ctx.conn, view, invoice, @pdf)
    assert_evidence(ctx.conn, view, payment, @png)
    assert Finance.list_canonical_payments!(ctx.opts) == []
    assert Finance.get_proposal!(invoice.id, ctx.opts).status == :draft

    [token] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#approve-selected")
      |> LazyHTML.attribute("phx-value-token")

    view |> element("#leave-open-#{exception.id}") |> render_click()
    assert has_element?(view, "#approve-selected", "Approve 2 proposals")
    refute has_element?(view, "#leave-open-#{exception.id}")
    assert has_element?(view, "#proposal-review", "INV-15")
    render_click(view, "approve_selected", %{"token" => token})
    assert Finance.get_proposal!(invoice.id, ctx.opts).status == :draft

    view |> element("#approve-selected") |> render_click()
    refute has_element?(view, "#proposal-review")
    assert has_element?(view, "[role=alert]", "Approved 2 proposals")
    assert has_element?(view, "#inbox-table-row-#{exception.result["task_id"]}")
    assert Inbox.get_task!(exception.result["task_id"], ctx.opts).status == :open
    assert Finance.get_proposal!(exception.id, ctx.opts).status == :draft

    for proposal <- [invoice, payment] do
      assert Finance.get_proposal!(proposal.id, ctx.opts).approved_by_id == ctx.reviewer.user.id
      assert Inbox.get_task!(proposal.result["task_id"], ctx.opts).status == :resolved
    end

    saved = Finance.get_proposal!(invoice.id, ctx.opts)
    imported = Finance.get_canonical_invoice!(saved.result["document_id"], ctx.opts)
    assert imported.attachment_filename == "issued.pdf"
    assert imported.payment_status == :paid
    assert Decimal.equal?(imported.balance_due, "0")
    assert [recorded] = Finance.list_canonical_payments!(ctx.opts)
    assert recorded.invoice_id == imported.id
    assert Decimal.equal?(recorded.amount, "85")
  end

  test "the single Inbox review displays the issued invoice, source and final record", ctx do
    invoice = issued_invoice(ctx)
    {:ok, view, _} = live(ctx.conn, "/inbox/#{invoice.result["task_id"]}?type=drafts")
    card = "#inbox-detail-pane #proposal-#{invoice.id}"
    assert has_element?(view, card, "INV-15")
    assert has_element?(view, card, "Consulting")
    assert has_element?(view, "#{card} a", "issued.pdf")
    refute has_element?(view, "#inbox-detail-pane button[phx-click=resolve]")

    view |> element("#{card} button[phx-click=approve_proposal]") |> render_click()
    saved = Finance.get_proposal!(invoice.id, ctx.opts)
    assert saved.status == :complete
    assert has_element?(view, "#{card} a[href='/invoices/#{saved.result["document_id"]}']")
    refute has_element?(view, "#{card} button[phx-click=approve_proposal]")
  end

  test "a changed balance leaves that payment open and reports the independent success", ctx do
    stale = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "40.00")
    valid = deposit(ctx, %{"invoice_id" => ctx.ar.second}, "50.00")
    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    view |> element("button[phx-click=review_selected]") |> render_click()

    other = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "10.00")
    assert {:ok, _} = FinancialProposals.approve(ctx.reviewer, other.id, other.digest)
    view |> element("#approve-selected") |> render_click()

    assert has_element?(view, "#proposal-review-results", "1 approved · 1 failed")
    assert has_element?(view, "#proposal-error-#{stale.id} a", "INV-3")

    assert has_element?(
             view,
             "#proposal-error-#{stale.id}",
             FinancialProposals.error_message(:stale_proposal)
           )

    assert Inbox.get_task!(stale.result["task_id"], ctx.opts).status == :open
    assert Finance.get_proposal!(stale.id, ctx.opts).status == :draft
    assert Finance.get_proposal!(valid.id, ctx.opts).status == :complete

    assert Decimal.equal?(
             Finance.get_canonical_invoice!(ctx.ar.first, ctx.opts).balance_due,
             "90"
           )

    assert Decimal.equal?(
             Finance.get_canonical_invoice!(ctx.ar.second, ctx.opts).balance_due,
             "50"
           )
  end

  test "selecting only a linked payment leaves the invoice for separate approval", ctx do
    invoice = issued_invoice(ctx)
    payment = deposit(ctx, %{"invoice_proposal_id" => invoice.id}, "85.00")
    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table-row-#{payment.result["task_id"]} input") |> render_click()
    view |> element("button[phx-click=review_selected]") |> render_click()
    assert has_element?(view, "#approve-selected", "Approve 1 proposal")
    assert has_element?(view, "#proposal-review a[href='/assistant/review/#{invoice.id}']")
    refute has_element?(view, "#leave-open-#{invoice.id}")
    view |> element("#approve-selected") |> render_click()

    assert has_element?(
             view,
             "#proposal-error-#{payment.id}",
             FinancialProposals.error_message(:invoice_not_ready)
           )

    assert Finance.list_canonical_payments!(ctx.opts) == []

    for proposal <- [invoice, payment] do
      assert Finance.get_proposal!(proposal.id, ctx.opts).status == :draft
      assert Inbox.get_task!(proposal.result["task_id"], ctx.opts).status == :open
    end
  end

  test "manual drafts cannot enter the external approval flow", ctx do
    payment = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "40.00")
    manual_input = Map.put(payment.payload, "invoice_id", ctx.ar.second)

    assert {:ok, manual} =
             FinancialProposals.submit(ctx.reviewer, :record_payment, manual_input,
               idempotency_key: Ecto.UUID.generate()
             )

    assert [{_, {:error, :invalid_proposal}}] =
             FinancialProposals.approve_selected(ctx.reviewer, [{manual.id, manual.digest}])

    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    refute has_element?(view, "button[phx-click=review_selected]")
    render_click(view, "review_selected")
    refute has_element?(view, "#approve-selected")
    render_click(view, "approve_selected", %{"token" => Ecto.UUID.generate()})
    assert Finance.list_canonical_payments!(ctx.opts) == []
  end

  defp assert_evidence(conn, view, proposal, bytes) do
    [file] = proposal.evidence["attachments"]
    path = "/assistant/evidence/#{proposal.id}/#{file["id"]}"
    assert has_element?(view, "#proposal-review a[href='#{path}']", file["filename"])
    assert response(get(conn, path), 200) == bytes
  end

  defp issued_invoice(ctx) do
    input = %{
      "customer_id" => ctx.ar.customer,
      "document_number" => "INV-15",
      "document_date" => "2026-11-01",
      "due_date" => "2026-11-30",
      "currency" => "USD",
      "total_amount" => "85.00",
      "lines" => [
        %{"description" => "Consulting", "amount" => "85.00", "account_id" => ctx.revenue.id}
      ]
    }

    submit(ctx, "import_invoice", input, "issued.pdf", "application/pdf", @pdf)
  end

  defp deposit(ctx, target, amount) do
    input =
      Map.merge(target, %{
        "payment_date" => "2026-11-13",
        "deposit_account_id" => ctx.ar.cash,
        "currency" => "USD",
        "amount" => amount,
        "reference" => "Deposit #{amount}"
      })

    submit(ctx, "record_payment", input, "deposit.png", "image/png", @png)
  end

  defp submit(ctx, action, input, name, type, bytes) do
    command = %{
      "action" => action,
      "batch_id" => "november-deposits",
      "payload" => input,
      "evidence" => [
        %{"filename" => name, "content_type" => type, "base64_content" => Base.encode64(bytes)}
      ]
    }

    assert {:ok, %{"id" => id}} =
             FinancialProposals.submit_external(ctx.client, command, Ecto.UUID.generate())

    Finance.get_proposal!(id, ctx.opts)
  end
end

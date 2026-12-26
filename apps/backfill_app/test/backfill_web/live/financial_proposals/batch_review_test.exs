# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.BatchReviewTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.{AccountsFixtures, Actor, FinancialProposals, Tenants}
  alias Backfill.Domains.{Finance, Inbox, Ledger}
  alias Backfill.FinancialProposals.Workspace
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

  test "only invoice and payment reviewers can download API evidence", ctx do
    invoice = issued_invoice(ctx)
    payment = deposit(ctx, %{"invoice_proposal_id" => invoice.id}, "85.00")
    claim(ctx, [%{"action" => "include", "id" => invoice.id}])
    assert {:ok, _} = FinancialProposals.dismiss(ctx.reviewer, payment.id)

    readers =
      for role <- [:viewer, :accountant] do
        {user, tenant, membership, _} =
          AccountsFixtures.user_with_role_fixture(role, %{tenant: ctx.reviewer.tenant})

        log_in_user(build_conn(), user, tenant, membership)
      end

    for {proposal, bytes} <- [{invoice, @pdf}, {payment, @png}] do
      [file] = proposal.evidence["attachments"]
      path = "/assistant/evidence/#{proposal.id}/#{file["id"]}"
      assert response(get(ctx.conn, path), 200) == bytes

      for conn <- readers do
        assert response(get(conn, path), 404) == "File unavailable"
      end
    end
  end

  test "claimed submissions stay readable but approval moves to the reviewing batch", ctx do
    invoice = issued_invoice(ctx)
    payment = deposit(ctx, %{"invoice_proposal_id" => invoice.id}, "85.00")
    {:ok, stale, _} = live(ctx.conn, "/inbox/proposals/#{invoice.id}")
    selector = "#proposal-#{invoice.id} button[phx-click=approve_proposal]"
    assert has_element?(stale, selector, "Import invoice")

    changes = for p <- [invoice, payment], do: %{"action" => "include", "id" => p.id}
    claim(ctx, changes)
    stale |> element(selector) |> render_click()
    assert_batch_only(stale, invoice.id)

    for p <- [invoice, payment] do
      {:ok, view, _} = live(ctx.conn, "/inbox/proposals/#{p.id}")
      assert_batch_only(view, p.id)
      assert has_element?(view, "#proposal-#{p.id}", "Service customer")
      assert Finance.get_proposal!(p.id, ctx.opts).status == :draft
    end

    unclaimed = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "10.00")
    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    view |> element("button[phx-click=review_selected]") |> render_click()
    refute has_element?(view, "#approve-selected")
    assert render(view) =~ FinancialProposals.error_message(:workspace_required)

    assert {:ok, [_]} =
             FinancialProposals.preview_selected(ctx.reviewer, [unclaimed.result["task_id"]])
  end

  test "an operator's private invoice and journal offer review in the batch only", ctx do
    change = %{
      "action" => "import_invoice",
      "payload" => invoice_input(ctx),
      "evidence" => [
        %{
          "filename" => "issued.pdf",
          "content_type" => "application/pdf",
          "base64_content" => Base.encode64(@pdf)
        }
      ]
    }

    journal = %{
      "action" => "create_journal",
      "payload" => %{
        "entry_date" => "2026-11-01",
        "currency" => "USD",
        "lines" => [
          %{"account_id" => ctx.ar.cash, "debit_amount" => "20.00"},
          %{"account_id" => ctx.revenue.id, "credit_amount" => "20.00"}
        ]
      }
    }

    for item <- claim(ctx, [change, journal]).items do
      {:ok, view, _} = live(ctx.conn, "/inbox/proposals/#{item.id}")
      assert_batch_only(view, item.id)
      refute has_element?(view, "#journal-draft-editor")
    end
  end

  defp claim(ctx, changes) do
    {:ok, batch} = Workspace.create(ctx.reviewer, %{"title" => "Operator"}, "new")
    edit = %{"revision" => batch.revision, "changes" => changes}
    {:ok, saved} = Workspace.changes(ctx.reviewer, batch.id, edit, "claim")
    saved
  end

  defp assert_batch_only(view, id) do
    refute has_element?(view, "#proposal-#{id} button[phx-click=approve_proposal]")

    assert has_element?(
             view,
             "#proposal-#{id}",
             FinancialProposals.error_message(:workspace_required)
           )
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

  test "Inbox explains a missing invoice dimension and keeps the linked payment open", ctx do
    invoice = issued_invoice(ctx)
    payment = deposit(ctx, %{"invoice_proposal_id" => invoice.id}, "85.00")
    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    view |> element("button[phx-click=review_selected]") |> render_click()

    tenant_id = ctx.reviewer.tenant.id

    Ledger.create_dimension_definition!(
      %{tenant_id: tenant_id, key: "region", label: "Region", required_scopes: ["invoice"]},
      tenant: tenant_id,
      authorize?: false
    )

    view |> element("#approve-selected") |> render_click()

    assert has_element?(
             view,
             "#proposal-error-#{invoice.id}",
             FinancialProposals.error_message(:invalid_dimensions)
           )

    assert has_element?(
             view,
             "#proposal-error-#{payment.id}",
             FinancialProposals.error_message(:invoice_not_ready)
           )

    for proposal <- [invoice, payment] do
      assert Finance.get_proposal!(proposal.id, ctx.opts).status == :draft
      assert Inbox.get_task!(proposal.result["task_id"], ctx.opts).status == :open
    end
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

  test "the reviewer sees when an invoice or payment came without a file", ctx do
    invoice = submit_command(ctx, "import_invoice", invoice_input(ctx))
    payment = submit_command(ctx, "record_payment", deposit_input(ctx, invoice.id))

    for {proposal, hint} <- [{invoice, "your own records"}, {payment, "your bank account"}] do
      {:ok, view, _} = live(ctx.conn, "/inbox/#{proposal.result["task_id"]}?type=drafts")
      card = "#inbox-detail-pane #proposal-#{proposal.id}"
      assert has_element?(view, "#{card} [data-no-source-file]", "No file attached")
      assert has_element?(view, "#{card} [data-no-source-file]", hint)
    end

    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    view |> element("button[phx-click=review_selected]") |> render_click()
    assert has_element?(view, "#proposal-review [data-no-source-file]", "your bank account")
    view |> element("#approve-selected") |> render_click()
    assert Finance.get_proposal!(invoice.id, ctx.opts).status == :complete
    assert Finance.get_proposal!(payment.id, ctx.opts).status == :complete

    with_file =
      submit(
        ctx,
        "import_invoice",
        Map.put(invoice_input(ctx), "document_number", "INV-16"),
        "issued.pdf",
        "application/pdf",
        @pdf
      )

    {:ok, view, _} = live(ctx.conn, "/inbox/#{with_file.result["task_id"]}?type=drafts")
    refute has_element?(view, "[data-no-source-file]")
  end

  test "the reviewer sees the product, hours and rate on each invoice line", ctx do
    item =
      Finance.create_canonical_item!(
        %{
          tenant_id: ctx.reviewer.tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Design work",
            "item_type" => "service",
            "is_sold" => true,
            "is_purchased" => false,
            "revenue_account_id" => ctx.revenue.id
          }
        },
        ctx.opts
      )

    line = %{
      "item_id" => item.id,
      "description" => "Logo sketches",
      "quantity" => "3.4",
      "unit_price" => "25.00",
      "amount" => "85.00",
      "account_id" => ctx.revenue.id
    }

    input = Map.put(invoice_input(ctx), "lines", [line])
    invoice = submit_command(ctx, "import_invoice", input)
    link = "a[href='/items/#{item.id}']"

    {:ok, view, _} = live(ctx.conn, "/inbox/#{invoice.result["task_id"]}?type=drafts")
    card = "#inbox-detail-pane #proposal-#{invoice.id}"
    assert has_element?(view, "#{card} #{link}", "Design work")
    assert has_element?(view, "#{card} td", "3.4")
    view |> element("#{card} button[phx-click=approve_proposal]") |> render_click()

    saved = Finance.get_proposal!(invoice.id, ctx.opts)
    {:ok, view, _} = live(ctx.conn, "/invoices/#{saved.result["document_id"]}")
    assert has_element?(view, link, "Design work")
  end

  test "journal editor events cannot change or interrupt a payment review", ctx do
    payment = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "40.00")
    {:ok, view, _} = live(ctx.conn, "/inbox/proposals/#{payment.id}")
    review = with_target(view, "[id^='inbox-draft-review-#{payment.id}-']")

    for event <- ~w(add_line remove_line validate_form save_entry) do
      render_click(review, event, %{"index" => "0", "lines" => %{"0" => %{}}})
      assert has_element?(view, "#proposal-#{payment.id}", "Record payment")
      refute has_element?(view, "#journal-draft-editor")
    end

    assert Finance.get_proposal!(payment.id, ctx.opts).status == :draft
    assert Finance.list_canonical_payments!(ctx.opts) == []
  end

  test "a reviewer can record a receipt and see that journal approval is separate", ctx do
    payment = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "40.00")
    require_approval!(ctx)

    {:ok, view, _} = live(ctx.conn, "/inbox/proposals/#{payment.id}")
    card = "#proposal-#{payment.id}"
    assert has_element?(view, "#{card} [role=status]", "separately in Ledger Explorer")
    assert has_element?(view, "#{card} a", "deposit.png")
    assert Finance.list_canonical_payments!(ctx.opts) == []

    view
    |> element("#{card} button[phx-click=approve_proposal]", "Record payment")
    |> render_click()

    refute has_element?(view, "#{card} button[phx-click=approve_proposal]")
    assert has_element?(view, "#{card} [role=status]", "Payment recorded")
    assert Inbox.get_task!(payment.result["task_id"], ctx.opts).status == :resolved
    assert [recorded] = Finance.list_canonical_payments!(ctx.opts)
    assert recorded.invoice_id == ctx.ar.first
    assert Decimal.equal?(recorded.amount, "40")
  end

  test "bulk review imports an invoice awaiting approval and leaves its receipt open", ctx do
    invoice = issued_invoice(ctx)
    payment = deposit(ctx, %{"invoice_proposal_id" => invoice.id}, "85.00")
    require_approval!(ctx)
    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    view |> element("button[phx-click=review_selected]") |> render_click()
    assert has_element?(view, "#proposal-review", "journal drafts separately in Ledger Explorer")
    assert has_element?(view, "#approve-selected", "Approve 2 proposals")
    view |> element("#approve-selected") |> render_click()

    assert has_element?(view, "#proposal-review-results", "1 approved, 1 not approved")

    assert has_element?(
             view,
             "#proposal-error-#{payment.id}",
             FinancialProposals.error_message(:invoice_not_ready)
           )

    imported = Finance.get_proposal!(invoice.id, ctx.opts)
    assert imported.result["posting"] == "pending_approval"
    assert Inbox.get_task!(payment.result["task_id"], ctx.opts).status == :open
    assert Finance.list_canonical_payments!(ctx.opts) == []
  end

  test "a changed balance leaves that payment open and reports the independent success", ctx do
    stale = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "40.00")
    valid = deposit(ctx, %{"invoice_id" => ctx.ar.second}, "50.00")
    require_approval!(ctx)
    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    view |> element("#inbox-table input[phx-click=select_all]") |> render_click()
    view |> element("button[phx-click=review_selected]") |> render_click()

    other = deposit(ctx, %{"invoice_id" => ctx.ar.first}, "10.00")
    assert {:ok, _} = FinancialProposals.approve(ctx.reviewer, other.id, other.digest)
    view |> element("#approve-selected") |> render_click()

    assert has_element?(view, "#proposal-review-results", "1 approved, 1 not approved")
    assert has_element?(view, "#proposal-error-#{stale.id}", "INV-3")

    assert has_element?(
             view,
             "#proposal-error-#{stale.id} a[href^='/inbox/#{stale.result["task_id"]}']",
             "Open proposal"
           )

    assert has_element?(view, "#approved-proposals a[href^='/payments/']", "Payment for invoice")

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
    assert has_element?(view, "#proposal-review a[href='/inbox/proposals/#{invoice.id}']")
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

  defp require_approval!(ctx) do
    tenant = ctx.reviewer.tenant
    {_, _, _, admin} = AccountsFixtures.admin_fixture(%{tenant: tenant})

    assert {:ok, _} =
             Tenants.update_tenant(tenant, %{posting_mode: :require_approval}, actor: admin)
  end

  defp assert_evidence(conn, view, proposal, bytes) do
    [file] = proposal.evidence["attachments"]
    path = "/assistant/evidence/#{proposal.id}/#{file["id"]}"
    assert has_element?(view, "#proposal-review a[href='#{path}']", file["filename"])
    assert response(get(conn, path), 200) == bytes
  end

  defp issued_invoice(ctx) do
    submit(ctx, "import_invoice", invoice_input(ctx), "issued.pdf", "application/pdf", @pdf)
  end

  defp invoice_input(ctx) do
    %{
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

  defp deposit_input(ctx, invoice_id) do
    %{
      "invoice_proposal_id" => invoice_id,
      "payment_date" => "2026-11-13",
      "deposit_account_id" => ctx.ar.cash,
      "currency" => "USD",
      "amount" => "85.00"
    }
  end

  defp submit(ctx, action, input, name, type, bytes) do
    submit_command(ctx, action, input, %{
      "evidence" => [
        %{"filename" => name, "content_type" => type, "base64_content" => Base.encode64(bytes)}
      ]
    })
  end

  defp submit_command(ctx, action, input, evidence \\ %{}) do
    command =
      Map.merge(evidence, %{
        "action" => action,
        "batch_id" => "november-deposits",
        "payload" => input
      })

    assert {:ok, %{"id" => id}} =
             FinancialProposals.submit_external(ctx.client, command, Ecto.UUID.generate())

    Finance.get_proposal!(id, ctx.opts)
  end
end

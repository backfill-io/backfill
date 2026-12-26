# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLiveAllocationsTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Document, Finance, Ledger}
  alias Backfill.Finance.PaymentApplications
  alias Backfill.Platform.ConnectionDefaults
  alias BackfillWeb.Canonical.PaymentLive.Allocations

  setup [:register_and_log_in_user]

  setup %{tenant: tenant, conn: conn} do
    opts = [tenant: tenant.id, actor: conn.assigns.actor]
    %{customer: customer(tenant), opts: opts}
  end

  test "Record Payment finds invoice 201 after 200 invoices belonging to someone else", ctx do
    other = customer(ctx.tenant)
    for _ <- 1..200, do: invoice(ctx, %{customer_id: other.id})
    target = invoice(ctx, %{document_date: ~D[2026-05-02], balance_due: Decimal.new(17)})

    {:ok, view, _} = live(ctx.conn, ~p"/payments/new?invoice_id=#{target.id}")
    assert allocated?(view, target, "17")
    assert has_element?(view, ~s(#payment-form input[name="payment[amount]"][value="17"]))
    refute has_element?(view, "#payment-invoices-next")

    {:ok, view, _} = live(ctx.conn, ~p"/payments/new?customer_id=#{ctx.customer.id}")
    assert has_element?(view, "#payment-invoice-#{target.id}")
    refute has_element?(view, "#payment-invoices-next")
  end

  test "only eligible invoices appear and changing customer or currency clears applications",
       ctx do
    other = customer(ctx.tenant)
    other_invoice = invoice(ctx, %{customer_id: other.id})
    draft = invoice(ctx, %{approval_status: :draft})
    legacy = invoice(ctx, %{payment_status: nil})
    open = invoice(ctx, %{payment_status: :partially_paid, balance_due: Decimal.new(12)})
    foreign = invoice(ctx, %{currency: "EUR"})

    excluded = [
      foreign,
      other_invoice,
      invoice(ctx, %{balance_due: Decimal.new(0)}),
      invoice(ctx, %{balance_due: Decimal.new(-1)}),
      invoice(ctx, %{total_amount: Decimal.new(0)}),
      invoice(ctx, %{payment_status: :paid}),
      invoice(ctx, %{payment_status: :uncollectible}),
      invoice(ctx, %{approval_status: :void}),
      invoice(ctx, %{approval_status: :pending_approval}),
      invoice(ctx, %{approval_status: :rejected})
    ]

    {:ok, view, _} = live(ctx.conn, ~p"/payments/new?invoice_id=#{open.id}")
    assert allocated?(view, open, "12")
    assert has_element?(view, "#payment-invoice-#{draft.id}")
    assert has_element?(view, "#payment-invoice-#{legacy.id}")
    for invoice <- excluded, do: refute(has_element?(view, "#payment-invoice-#{invoice.id}"))

    validate(view, ctx.customer.id, "EUR", "12")
    refute has_element?(view, "#payment-invoices")
    validate(view, ctx.customer.id, "USD", "12")
    assert allocated?(view, open, "")
    toggle(view, draft)
    assert allocated?(view, draft, "25")

    send(view.pid, {"customer_selected", %{id: other.id}})
    assert has_element?(view, "#payment-invoice-#{other_invoice.id}")
    refute has_element?(view, "#payment-invoice-#{draft.id}")
    toggle(view, other_invoice)
    assert has_element?(view, ~s(#payment-form input[name="payment[amount]"][value="25"]))

    {:ok, foreign_view, _} = live(ctx.conn, ~p"/payments/new?invoice_id=#{foreign.id}")
    refute has_element?(foreign_view, "#payment-invoice-#{foreign.id}")
    refute has_element?(foreign_view, "#payment-invoices input[checked]")
  end

  test "clearing the customer on a bank payment leaves the receipt unchanged", ctx do
    payment = payment(ctx, %{"source_system" => "bank_transaction"})
    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    send(edit.pid, {"customer_selected", %{id: ""}})
    edit |> form("#payment-form") |> render_submit()

    assert has_element?(edit, "[role=alert]", "Select a customer for this bank payment")
    assert Finance.get_canonical_payment!(payment.id, ctx.opts).customer_id == ctx.customer.id
  end

  test "changing the customer on edit keeps boolean and numeric payment dimensions", ctx do
    for {key, type} <- [{"taxable", :boolean}, {"hours", :number}, {"units", :number}] do
      Ledger.create_dimension_definition!(
        %{
          tenant_id: ctx.tenant.id,
          key: key,
          label: String.capitalize(key),
          type: type,
          required_scopes: ["payment"]
        },
        ctx.opts
      )
    end

    dimensions = %{"taxable" => false, "hours" => 1.25, "units" => 0}
    Backfill.TenantsFixtures.create_default_chart(ctx.tenant.id)
    [cash] = Ledger.get_account_by_slot!("cash", ctx.opts)

    payment =
      payment(ctx, %{
        "source_system" => "api",
        "connection_id" => ConnectionDefaults.ensure_api_connection_id!(ctx.tenant),
        "deposit_to_account_id" => cash.id,
        "dimensions" => dimensions
      })

    other = customer(ctx.tenant)
    target = invoice(ctx, %{customer_id: other.id})

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    refute has_element?(edit, "#payment-invoice-#{target.id}")
    send(edit.pid, {"customer_selected", %{id: other.id}})
    assert has_element?(edit, "#payment-invoice-#{target.id}")
    assert has_element?(edit, ~s(#payment-dimension-taxable option[value="false"][selected]))
    assert has_element?(edit, ~s(#payment-dimension-hours[value="1.25"]))
    assert has_element?(edit, ~s(#payment-dimension-units[value="0"]))

    edit |> form("#payment-form") |> render_submit(%{"save_action" => "save"})
    assert_redirect(edit, ~p"/payments/#{payment.id}")
    {:ok, version} = Document.get_latest_document_version(payment.id, ctx.opts)
    assert version.payload["customer_id"] == other.id
    assert version.payload["dimensions"] === dimensions
  end

  test "the invoice read applies tenant and actor restrictions to exact and paged reads", ctx do
    invoice = invoice(ctx)
    {_, other_tenant, _, other_actor} = Backfill.AccountsFixtures.admin_fixture()
    args = %{customer_id: ctx.customer.id, functional_currency: "USD"}
    page = [offset: 0, limit: 1]

    assert %{results: [%{id: id}]} =
             Finance.list_payment_invoices!(args, [page: page] ++ ctx.opts)

    assert id == invoice.id

    assert %{results: []} =
             Finance.list_payment_invoices!(args,
               actor: other_actor,
               tenant: ctx.tenant.id,
               page: page
             )

    assert %{results: []} =
             Finance.list_payment_invoices!(args,
               actor: other_actor,
               tenant: other_tenant.id,
               page: page
             )

    other_invoice = invoice(%{ctx | tenant: other_tenant, customer: customer(other_tenant)})
    {:ok, view, _} = live(ctx.conn, ~p"/payments/new?invoice_id=#{other_invoice.id}")
    refute has_element?(view, "#payment-invoices")
  end

  test "stable pages retain selections and recheck off-page balances before saving", ctx do
    invoices = for _ <- 1..51, do: invoice(ctx)
    ordered = Enum.sort_by(invoices, & &1.id)
    first = hd(ordered)
    last = List.last(ordered)
    {:ok, view, _} = live(ctx.conn, ~p"/payments")
    track_invoice_reads(view.pid)
    render_patch(view, ~p"/payments/new")
    refute_received :invoice_read
    validate(view, ctx.customer.id, "USD", "")
    assert_received :invoice_read
    refute_received :invoice_read

    assert invoice_ids(view) == Enum.map(Enum.take(ordered, 50), & &1.id)
    toggle(view, first)
    next_page(view)
    assert invoice_ids(view) == [last.id]
    assert has_element?(view, "#payment-invoices-next[disabled]")
    render_hook(view, "toggle_invoice", %{"invoice-id" => first.id})
    render_hook(view, "toggle_invoice", %{"invoice-id" => last.id, "amount" => "999"})
    assert allocated?(view, last, "25")
    assert has_element?(view, ~s(#payment-form input[name="payment[amount]"][value="50"]))

    view |> element("#payment-invoices-previous") |> render_click()
    assert allocated?(view, first, "25")
    assert has_element?(view, "#payment-invoices-previous[disabled]")
    Finance.update_invoice!(last, %{balance_due: Decimal.new(10)}, ctx.opts)
    send(view.pid, {"deposit_account_selected", %{id: Ecto.UUID.generate()}})
    view |> form("#payment-form") |> render_submit()
    assert has_element?(view, "[role=alert]", "only 10 is due")
    assert Finance.list_canonical_payments!(ctx.opts) == []

    next_page(view)
    assert allocated?(view, last, "25")
    validate(view, ctx.customer.id, "EUR", "50")
    validate(view, ctx.customer.id, "USD", "50")
    assert allocated?(view, first, "")
    assert has_element?(view, "#payment-invoices-previous[disabled]")
  end

  test "auto-apply starts at the oldest date on any page and crosses 200 open invoices", ctx do
    older =
      for _ <- 1..200,
          do: invoice(ctx, %{document_date: ~D[2025-12-31], total_amount: Decimal.new(1)})

    first = Enum.min_by(older, & &1.id)
    target = invoice(ctx, %{document_date: ~D[2026-01-01]})
    undated = invoice(ctx, %{document_date: nil})
    {:ok, view, _} = live(ctx.conn, ~p"/payments/new?invoice_id=#{target.id}")
    assert allocated?(view, target, "25")
    assert allocated?(view, first, "")

    for _ <- 1..4, do: next_page(view)
    assert has_element?(view, "#payment-invoice-#{undated.id}")
    validate(view, ctx.customer.id, "USD", "200.5")
    view |> element("#payment-auto-apply") |> render_click()
    assert has_element?(view, "#payment-form nav", "201 selected")
    assert allocated?(view, undated, "")
    assert has_element?(view, "#payment-form-totals-panel", "$200.50")

    for _ <- 1..4, do: view |> element("#payment-invoices-previous") |> render_click()
    assert allocated?(view, first, "1")
    assert allocated?(view, target, "0.5")

    track_invoice_reads(view.pid)
    validate(view, ctx.customer.id, "USD", "0.25")
    view |> element("#payment-auto-apply") |> render_click()
    assert_received :invoice_read
    refute_received :invoice_read
    assert allocated?(view, first, "0.25")
    assert allocated?(view, target, "")
    assert has_element?(view, "#payment-form nav", "1 selected")
  end

  test "pending selections cannot release money that was never applied", ctx do
    partial = invoice(ctx, %{payment_status: :partially_paid, balance_due: Decimal.new(10)})
    newer = invoice(ctx, %{document_date: ~D[2026-06-01]})

    payment =
      payment(ctx, %{
        "status" => "pending",
        "allocations" => [
          %{"invoice_id" => partial.id, "allocation_id" => "prior", "amount" => "5"}
        ]
      })

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    assert allocated?(edit, partial, "5")
    assert has_element?(edit, ~s(#payment-invoice-#{partial.id} input[max="10"]))
    edit |> element("#payment-auto-apply") |> render_click()
    assert allocated?(edit, partial, "10")
    assert allocated?(edit, newer, "15")
  end

  test "a legacy link without an amount never preselects the whole invoice", ctx do
    target = invoice(ctx)
    payment = payment(ctx, %{"invoice_id" => target.id})
    edge(ctx, payment, target, "active", nil)

    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{payment.id}")
    refute has_element?(detail, "#payment-applied-invoices")

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    assert allocated?(edit, target, "")
    refute has_element?(edit, "#payment-invoices input[checked]")
  end

  test "historical applications on void invoices can be reduced but not increased", ctx do
    closed = invoice(ctx, %{approval_status: :void, document_date: ~D[2025-01-01]})
    open = invoice(ctx)
    payment = payment(ctx, %{})
    edge(ctx, payment, closed, "active")

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    assert allocated?(edit, closed, "5")
    assert has_element?(edit, ~s(#payment-invoice-#{closed.id} input[max="5"]))
    input = element(edit, "#payment-invoice-#{closed.id} input[type=number]")
    render_blur(input, %{"value" => "6"})
    send(edit.pid, {"deposit_account_selected", %{id: Ecto.UUID.generate()}})
    edit |> form("#payment-form") |> render_submit()
    assert has_element?(edit, "[role=alert]", "only 5 is due")
    render_blur(input, %{"value" => "3"})
    assert allocated?(edit, closed, "3")
    edit |> element("#payment-auto-apply") |> render_click()
    assert allocated?(edit, closed, "")
    assert allocated?(edit, open, "3")
  end

  test "an unavailable off-page selection can be removed without losing valid selections", ctx do
    first = invoice(ctx, %{document_date: ~D[2025-01-01]})
    for _ <- 1..49, do: invoice(ctx)
    last = invoice(ctx, %{document_date: ~D[2026-06-01]})
    {:ok, view, _} = live(ctx.conn, ~p"/payments/new?customer_id=#{ctx.customer.id}")
    toggle(view, first)
    next_page(view)
    toggle(view, last)
    view |> element("#payment-invoices-previous") |> render_click()
    Finance.update_invoice!(last, %{payment_status: :paid, balance_due: Decimal.new(0)}, ctx.opts)
    send(view.pid, {"deposit_account_selected", %{id: Ecto.UUID.generate()}})
    view |> form("#payment-form") |> render_submit()
    assert has_element?(view, "[role=alert]", "no longer eligible")
    view |> element("#payment-remove-unavailable") |> render_click()
    refute has_element?(view, "#payment-remove-unavailable")
    assert allocated?(view, first, "25")
    assert has_element?(view, ~s(#payment-form input[name="payment[amount]"][value="50"]))
    assert has_element?(view, "#payment-form-totals-panel", "$25.00")
  end

  test "editing prioritizes a paid invoice and restores this payment's own balance", ctx do
    for _ <- 1..51, do: invoice(ctx)

    paid =
      invoice(ctx, %{
        document_date: ~D[2026-06-01],
        payment_status: :paid,
        balance_due: Decimal.new(0)
      })

    payment = payment(ctx, %{})
    edge(ctx, payment, paid, "active")
    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    assert allocated?(edit, paid, "5")
    assert has_element?(edit, ~s(#payment-invoice-#{paid.id} input[max="5"]))
    toggle(edit, paid)
    next_page(edit)
    edit |> element("#payment-invoices-previous") |> render_click()
    assert allocated?(edit, paid, "")
    toggle(edit, paid)
    assert allocated?(edit, paid, "5")
  end

  test "auto-apply on edit uses only the remaining balance plus this payment's own allocation",
       ctx do
    partial = invoice(ctx, %{payment_status: :partially_paid, balance_due: Decimal.new(10)})
    newer = invoice(ctx, %{document_date: ~D[2026-06-01]})

    payment =
      payment(ctx, %{
        "allocations" => [
          %{"invoice_id" => partial.id, "allocation_id" => "prior", "amount" => "5"}
        ]
      })

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    assert allocated?(edit, partial, "5")
    edit |> element("#payment-auto-apply") |> render_click()
    assert allocated?(edit, partial, "15")
    assert allocated?(edit, newer, "10")
  end

  test "detail and edit resolve legacy source IDs in the payment connection and UUIDs exactly",
       ctx do
    connection_id = ConnectionDefaults.ensure_api_connection_id!(ctx.tenant)
    legacy = invoice(ctx, %{source_id: "sixteen-byte-ref", connection_id: connection_id})
    other = invoice(ctx, %{source_id: legacy.source_id})

    different_source =
      invoice(ctx, %{
        source_id: legacy.source_id,
        connection_id: connection_id,
        source_system: "other"
      })

    exact = invoice(ctx, %{source_system: "other"})
    shadow = invoice(ctx, %{source_id: exact.id, connection_id: connection_id})

    payment =
      payment(ctx, %{
        "connection_id" => connection_id,
        "metadata" => %{
          "allocations" => %{legacy.source_id => "10", String.upcase(exact.id) => "15"}
        }
      })

    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{payment.id}")
    assert linked?(detail, legacy)
    assert linked?(detail, exact)
    refute linked?(detail, other)
    refute linked?(detail, different_source)
    refute linked?(detail, shadow)

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    assert allocated?(edit, legacy, "10")
    assert allocated?(edit, exact, "15")
    refute allocated?(edit, other, "10")
    refute allocated?(edit, different_source, "10")
    refute allocated?(edit, shadow, "15")
  end

  test "missing UUIDs and source IDs outside the legacy scope stay unlinked and block a lossy edit",
       ctx do
    missing_id = Ecto.UUID.generate()
    shadow = invoice(ctx, %{source_id: missing_id})
    first = invoice(ctx, %{source_id: "ambiguous", source_system: "other"})
    second = invoice(ctx, %{source_id: "ambiguous", source_system: "another"})

    payment =
      payment(ctx, %{"metadata" => %{"allocations" => %{missing_id => "15", "ambiguous" => "10"}}})

    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{payment.id}")
    assert has_element?(detail, "#payment-applied-invoices", "Invoice unavailable")
    refute has_element?(detail, "#payment-applied-invoices", missing_id)
    assert has_element?(detail, "#payment-applied-invoices", "ambiguous")
    refute linked?(detail, shadow)
    refute linked?(detail, first)
    refute linked?(detail, second)

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")
    refute has_element?(edit, "#payment-form input[type=checkbox][checked]")
    edit |> form("#payment-form") |> render_submit()

    assert has_element?(
             edit,
             "[role=alert]",
             "an existing invoice allocation could not be resolved"
           )
  end

  test "unsupported allocation formats leave the balance unknown and block a lossy edit", ctx do
    legacy = %{"metadata" => %{"allocations" => [%{"invoice_id" => "old", "amount" => "10"}]}}
    receipt = payment(ctx, legacy)

    for payload <- [
          legacy,
          %{"allocations" => ["malformed"]},
          %{"allocations" => %{"old" => "10"}}
        ] do
      rows = Allocations.load(receipt, payload, [], ctx.opts)
      assert [%{invoice: nil, amount: nil}] = rows
      assert is_nil(PaymentApplications.unapplied(receipt, rows))
    end

    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{receipt.id}/edit")
    edit |> form("#payment-form") |> render_submit()

    assert has_element?(
             edit,
             "[role=alert]",
             "an existing invoice allocation could not be resolved"
           )
  end

  test "related payments use the reference entered on the payment form", ctx do
    invoice = invoice(ctx)
    source = "ui-" <> String.duplicate("b", 64)

    payment =
      payment(ctx, %{
        "source_system" => "ui",
        "source_id" => source,
        "reference_number" => "REF-123",
        "metadata" => %{"reference_number" => "REF-123"}
      })

    edge(ctx, payment, invoice, "active", "10")
    {:ok, view, _} = live(ctx.conn, ~p"/invoices/#{invoice.id}")
    link = "#detail-pane a[href='/payments/#{payment.id}']"
    assert has_element?(view, link, "Payment REF-123")
    assert has_element?(view, link, "$10.00 applied")
    assert has_element?(view, link, "$25.00 total")
    refute has_element?(view, link, source)

    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{payment.id}")
    assert has_element?(detail, "#payment-show", "REF-123")
    assert has_element?(detail, "#payment-show", "Manual")
    refute has_element?(detail, "#payment-show", source)
  end

  test "unapplied cash is visible on payments and reduces only the customer net balance", ctx do
    invoice(ctx, %{
      total_amount: Decimal.new(100),
      payment_status: :partially_paid,
      balance_due: Decimal.new("62.50")
    })

    receipt = payment(ctx, %{"amount" => "12.25"})

    {:ok, list, _} = live(ctx.conn, ~p"/payments")
    assert has_element?(list, "#payment-unapplied-#{receipt.id}", "$12.25 unapplied")
    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{receipt.id}")
    assert has_element?(detail, "#payment-unapplied", "$12.25")
    {:ok, customer, _} = live(ctx.conn, ~p"/customers/#{ctx.customer.id}")
    assert has_element?(customer, "#ar-balance-USD [data-balance=outstanding]", "$62.50")
    assert has_element?(customer, "#ar-balance-USD [data-balance=credits]", "$0.00")
    assert has_element?(customer, "#ar-balance-USD [data-balance=payments]", "$12.25")
    assert has_element?(customer, "#ar-balance-USD [data-balance=net]", "$50.25")
  end

  test "an empty allocation list overrides stale metadata but still respects settlements", ctx do
    target = invoice(ctx)

    receipt =
      payment(ctx, %{
        "allocations" => [],
        "metadata" => %{"allocations" => %{target.id => "25"}}
      })

    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{receipt.id}")
    refute linked?(detail, target)
    assert has_element?(detail, "#payment-unapplied", "$25.00")
    assert has_element?(detail, "#payment-unapplied-#{receipt.id}", "$25.00 unapplied")

    edge(ctx, receipt, target, "active", "10")
    {:ok, settled, _} = live(ctx.conn, ~p"/payments/#{receipt.id}")
    assert linked?(settled, target)
    assert has_element?(settled, "#payment-unapplied", "$15.00")
  end

  test "current settlements override the old invoice link when showing unused cash", ctx do
    previous = invoice(ctx)
    current = invoice(ctx)
    receipt = payment(ctx, %{"invoice_id" => previous.id})
    edge(ctx, receipt, previous, "withdrawn", "25")
    edge(ctx, receipt, current, "active", "10")

    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{receipt.id}")
    assert has_element?(detail, "#payment-unapplied", "$15.00")
    assert has_element?(detail, "#payment-unapplied-#{receipt.id}", "$15.00 unapplied")
    {:ok, customer, _} = live(ctx.conn, ~p"/customers/#{ctx.customer.id}")
    assert has_element?(customer, "#ar-balance-USD [data-balance=payments]", "$15.00")
  end

  test "active settlements supply amounts and allocation IDs in one invoice batch", ctx do
    invoices = for _ <- 1..5, do: invoice(ctx)
    withdrawn = invoice(ctx)
    payment = payment(ctx, %{"invoice_id" => withdrawn.id})
    edges = Enum.map(invoices, &edge(ctx, payment, &1, "active"))
    edges = [edge(ctx, payment, withdrawn, "withdrawn") | edges]

    track_invoice_reads()
    rows = Allocations.load(payment, %{}, edges, ctx.opts)
    assert_received :invoice_read
    refute_received :invoice_read
    assert Enum.map(rows, & &1.invoice.id) == Enum.map(invoices, & &1.id)
    assert Enum.all?(rows, &(&1.allocation_id == "allocation-#{&1.invoice.id}"))

    {:ok, detail, _} = live(ctx.conn, ~p"/payments/#{payment.id}")
    {:ok, edit, _} = live(ctx.conn, ~p"/payments/#{payment.id}/edit")

    for invoice <- invoices do
      assert linked?(detail, invoice)
      assert allocated?(edit, invoice, "5")
    end

    refute allocated?(edit, withdrawn, "5")
    assert Allocations.load(payment, %{}, [hd(edges)], ctx.opts) == []
  end

  test "metadata reads are batched and a legacy header uses the same lookup", ctx do
    invoices = for _ <- 1..6, do: invoice(ctx)
    [first | _] = invoices
    payment = payment(ctx, %{"invoice_id" => first.source_id})
    payload = %{"metadata" => %{"allocations" => Map.new(invoices, &{&1.source_id, "4"})}}

    track_invoice_reads()
    rows = Allocations.load(payment, payload, [], ctx.opts)
    assert_received :invoice_read
    refute_received :invoice_read
    assert Enum.sort(Enum.map(rows, & &1.invoice.id)) == Enum.sort(Enum.map(invoices, & &1.id))

    assert [%{invoice: invoice}] = Allocations.load(payment, %{}, [], ctx.opts)
    assert invoice.id == first.id
  end

  defp validate(view, customer_id, currency, amount) do
    render_change(view, "validate", %{
      "payment" => %{"customer_id" => customer_id, "currency" => currency, "amount" => amount}
    })
  end

  defp invoice_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#payment-invoices [phx-click=toggle_invoice]")
    |> LazyHTML.attribute("phx-value-invoice-id")
  end

  defp toggle(view, invoice) do
    view |> element("#payment-invoice-#{invoice.id} [phx-click=toggle_invoice]") |> render_click()
  end

  defp next_page(view), do: view |> element("#payment-invoices-next") |> render_click()

  defp linked?(view, invoice),
    do: has_element?(view, ~s(#payment-applied-invoices a[href="/invoices/#{invoice.id}"]))

  defp allocated?(view, invoice, amount),
    do:
      has_element?(
        view,
        ~s(#payment-form input[name="allocation_#{invoice.id}"][value="#{amount}"])
      )

  defp track_invoice_reads(pid \\ self()) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.track_invoices/4,
        {self(), pid}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def track_invoices(_, _, %{source: "finance_invoices"}, {receiver, pid}) when pid == self(),
    do: send(receiver, :invoice_read)

  def track_invoices(_, _, _, _), do: :ok

  defp customer(tenant) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "test",
          "source_id" => Ecto.UUID.generate(),
          "name" => "Payment Customer"
        }
      },
      tenant: tenant.id
    )
  end

  defp invoice(ctx, attrs \\ %{}) do
    create_canonical_invoice!(
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          customer_id: ctx.customer.id,
          source_system: "test",
          source_id: "inv-#{Ecto.UUID.generate()}",
          document_type: "invoice",
          approval_status: :approved,
          currency: "USD",
          total_amount: Decimal.new(25),
          document_date: ~D[2026-05-01]
        },
        attrs
      ),
      tenant: ctx.tenant.id
    )
  end

  defp payment(ctx, fields) do
    payload =
      Map.merge(
        %{
          "source_system" => "test",
          "source_id" => "payment-#{Ecto.UUID.generate()}",
          "customer_id" => ctx.customer.id,
          "currency" => "USD",
          "amount" => "25",
          "status" => "completed",
          "occurred_at" => "2026-05-02T00:00:00Z"
        },
        fields
      )

    payment =
      create_canonical_payment!(%{tenant_id: ctx.tenant.id, canonical: payload},
        tenant: ctx.tenant.id
      )

    {:ok, _} =
      Versioning.create_version(payment, "finance.payment", ctx.tenant.id, payload_map: payload)

    payment
  end

  defp edge(ctx, payment, invoice, status, amount \\ "5") do
    Document.create_document_edge!(
      %{
        tenant_id: ctx.tenant.id,
        source_document_type: "payment",
        source_document_id: payment.id,
        target_document_type: "invoice",
        target_document_id: invoice.id,
        edge_type: :settles,
        metadata: %{
          "application_status" => status,
          "allocation_id" => "allocation-#{invoice.id}",
          "amount" => amount
        }
      },
      ctx.opts
    )
  end
end

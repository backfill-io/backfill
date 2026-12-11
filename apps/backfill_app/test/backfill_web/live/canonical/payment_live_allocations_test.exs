# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLiveAllocationsTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Document, Finance}
  alias Backfill.Platform.ConnectionDefaults
  alias BackfillWeb.Canonical.PaymentLive.Allocations

  setup [:register_and_log_in_user]

  setup %{tenant: tenant, conn: conn} do
    opts = [tenant: tenant.id, actor: conn.assigns.actor]
    %{customer: customer(tenant), opts: opts}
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
    assert has_element?(detail, "#payment-applied-invoices", missing_id)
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

  defp linked?(view, invoice),
    do: has_element?(view, ~s(#payment-applied-invoices a[href="/invoices/#{invoice.id}"]))

  defp allocated?(view, invoice, amount),
    do:
      has_element?(
        view,
        ~s(#payment-form input[name="allocation_#{invoice.id}"][value="#{amount}"])
      )

  defp track_invoice_reads do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:backfill, :repo, :query], &__MODULE__.track_invoices/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def track_invoices(_, _, %{source: "finance_invoices"}, receiver) when receiver == self(),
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

  defp edge(ctx, payment, invoice, status) do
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
          "amount" => "5"
        }
      },
      ctx.opts
    )
  end
end

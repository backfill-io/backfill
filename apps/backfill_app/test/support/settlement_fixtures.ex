# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Test.SettlementFixtures do
  @moduledoc "Dated settlement commands and Activity rows from authenticated document views."

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.{InvoiceWorkflow, PaymentWorkflow}
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.TenantsFixtures

  @endpoint BackfillWeb.Endpoint

  def activity(conn, path) do
    {:ok, view, _html} = live(conn, path)
    view |> element("button[phx-value-tab=activity]") |> render_click()
    view
  end

  def row_texts(view, selector \\ "[data-version-id]") do
    rows = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

    Enum.map(rows, fn row ->
      row |> LazyHTML.text(separator: " ") |> String.replace(~r/\s+/, " ")
    end)
  end

  def command(actor, action, date, target \\ nil) do
    key = Ecto.UUID.generate()

    provenance = [
      surface: :ui,
      action: action,
      accepted_at: DateTime.new!(date, ~T[12:00:00.000000]),
      idempotency_key: key,
      correlation_id: key,
      executor_id: "#{__MODULE__}:#{action}"
    ]

    provenance =
      if target, do: Keyword.put(provenance, :target_document_id, target), else: provenance

    [actor: actor, actor_provenance: provenance, quarantine?: false, reactor_async?: false]
  end

  def receivables(actor, first_total \\ "100.00") do
    tenant = actor.tenant
    TenantsFixtures.create_default_chart(tenant.id)
    opts = [tenant: tenant.id, actor: actor]
    [cash] = Ledger.get_account_by_slot!("cash", opts)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => "service",
            "name" => "Service customer",
            "currency" => "USD"
          }
        },
        opts
      )

    %{
      customer: customer.id,
      cash: cash.id,
      first: invoice(actor, customer.id, "INV-3", first_total),
      second: invoice(actor, customer.id, "INV-4", "100.00")
    }
  end

  defp invoice(actor, customer, number, amount) do
    attrs =
      Map.merge(document(customer, number, amount, ~D[2026-11-01]), %{
        "invoice_id" => number,
        "connection_id" => ConnectionDefaults.ensure_api_connection_id!(actor.tenant),
        "metadata" => %{"document_number" => number},
        "amount_paid" => "0.00",
        "balance_due" => amount,
        "payment_status" => "unpaid",
        "status" => "approved"
      })

    opts = command(actor, :create, ~D[2026-11-01])
    {:ok, invoice} = InvoiceWorkflow.process(actor.tenant, attrs, opts)
    invoice.document_id
  end

  def document(customer, number, amount, date) do
    %{
      "document_number" => number,
      "customer_id" => customer,
      "currency" => "USD",
      "total_amount" => amount,
      "issued_at" => DateTime.to_iso8601(DateTime.new!(date, ~T[12:00:00.000000])),
      "document_date" => Date.to_iso8601(date),
      "effective_date" => Date.to_iso8601(date),
      "lines" => [
        %{
          "line_key" => "service",
          "line_ref" => "service",
          "description" => "Service",
          "amount" => amount,
          "quantity" => "1",
          "unit_amount" => amount
        }
      ]
    }
  end

  def payment(actor, ar, number, amount, allocations, date) do
    at = DateTime.to_iso8601(DateTime.new!(date, ~T[12:00:00.000000]))

    attrs = %{
      "payment_id" => number,
      "customer_id" => ar.customer,
      "deposit_to_account_id" => ar.cash,
      "currency" => "USD",
      "amount" => amount,
      "status" => "completed",
      "occurred_at" => at,
      "allocations" => Enum.map(allocations, &Map.put_new(&1, "allocated_at", at))
    }

    opts = [atomic_payment_application?: true] ++ command(actor, :create, date)
    {:ok, result} = PaymentWorkflow.process(actor.tenant, attrs, opts)
    Finance.get_canonical_payment!(result.document_id, tenant: actor.tenant.id, actor: actor)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Matching.InvoiceMatcherTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.Finance
  alias Backfill.FinanceFixtures
  alias Backfill.Matching.InvoiceMatcher
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()

    deposit = %BankTransaction{
      tenant_id: tenant.id,
      amount: Decimal.new("100"),
      posted_at: ~U[2026-06-10 12:00:00Z],
      description: "Payment from Acme"
    }

    %{tenant: tenant, deposit: deposit}
  end

  test "finance reader gets tenant invoices ranked using the loaded customer", %{
    tenant: tenant,
    deposit: deposit
  } do
    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{"source_system" => "test", "source_id" => "acme", "name" => "Acme"}
        },
        tenant: tenant.id
      )

    named = invoice!(tenant, customer.id)
    unnamed = invoice!(tenant, nil)
    invoice!(TenantsFixtures.tenant_fixture(), nil)

    reader = Actor.for_api_client(tenant, scopes: ["finance:read"])
    assert {:ok, [first, second]} = InvoiceMatcher.suggest_matches(deposit, tenant, actor: reader)
    assert first.invoice.id == named.id
    assert first.invoice.customer.id == customer.id
    assert first.match_reasons == [:customer_match, :recent_invoice, :exact_amount]
    assert first.confidence > second.confidence
    assert second.invoice.id == unnamed.id
  end

  test "invoice suggestions require finance read access", %{tenant: tenant, deposit: deposit} do
    actor = Actor.for_api_client(tenant, scopes: ["banking:read"])

    assert {:error, %Ash.Error.Forbidden{}} =
             InvoiceMatcher.suggest_matches(deposit, tenant, actor: actor)

    assert {:error, %Ash.Error.Forbidden{}} = InvoiceMatcher.suggest_matches(deposit, tenant)
  end

  defp invoice!(tenant, customer_id) do
    FinanceFixtures.create_canonical_invoice!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        document_type: "invoice",
        customer_id: customer_id,
        document_date: ~D[2026-06-09],
        total_amount: Decimal.new("100"),
        currency: "USD"
      },
      tenant: tenant.id
    )
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.PayoutReversalIngestTest do
  use Backfill.DataCase, async: true

  alias Backfill.Domains.Stripe
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.TenantsFixtures

  test "repeated canonical upserts preserve identity, trusted tenancy and optional field semantics" do
    tenant = TenantsFixtures.tenant_fixture()
    connection_id = ConnectionDefaults.ensure_api_connection_id!(tenant)

    base = %{
      "tenant_id" => Ash.UUID.generate(),
      "connection_id" => connection_id,
      "source_id" => "reversal-123",
      "reversal_type" => "payout_failure",
      "amount" => "10.50",
      "currency" => "USD"
    }

    upsert = fn canonical ->
      Stripe.create_canonical_payout_reversal!(%{tenant_id: tenant.id, canonical: canonical},
        tenant: tenant.id
      )
    end

    original = upsert.(Map.put(base, "failure_message", "First failure"))
    assert original.tenant_id == tenant.id
    assert original.failure_message == "First failure"
    assert original.source_system == "stripe"
    assert Decimal.equal?(original.amount, "10.50")
    assert original.status == :completed

    omitted = upsert.(base)
    assert omitted.id == original.id
    assert is_nil(omitted.failure_message)

    assert upsert.(Map.put(base, "failure_message", "Second failure")).failure_message ==
             "Second failure"

    cleared = upsert.(Map.put(base, "failure_message", nil))
    assert cleared.id == original.id
    assert is_nil(cleared.failure_message)
    assert cleared.metadata == %{}
  end
end

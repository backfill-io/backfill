# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Test.PolicyJournalFixtures do
  @moduledoc false

  alias Backfill.Domains.Ledger
  alias Backfill.Inbound.Finance.PaymentReactor
  alias Backfill.Policies.Engine
  alias Backfill.Resources.{CanonicalVersion, TenantConnection}

  def payment_draft!(tenant) do
    tenant |> payment_payload!() |> generate!(tenant)
  end

  def payment_payload!(tenant) do
    [bank] = Ledger.get_account_by_slot!("bank", tenant: tenant.id)

    connection =
      TenantConnection
      |> Ash.Changeset.for_create(:create, %{
        connector: "test",
        connection_id: Ecto.UUID.generate(),
        label: "Policy approval",
        enabled: true,
        config: %{}
      })
      |> Ash.create!(tenant: tenant.id)

    %{
      "payment_id" => Ecto.UUID.generate(),
      "customer_id" => "customer",
      "deposit_to_account_id" => bank.id,
      "amount" => "75.00",
      "currency" => "USD",
      "status" => "completed",
      "occurred_at" => "2026-01-15T12:00:00Z",
      "source_system" => "test",
      "connection_id" => connection.id
    }
  end

  def generate!(payload, tenant, reactor \\ PaymentReactor) do
    {:ok, result} = Reactor.run(reactor, %{tenant: tenant, payload: payload})
    version = Ash.get!(CanonicalVersion, result.document_version_id, tenant: tenant.id)
    {:ok, [{:ok, run}]} = Engine.run_for_canonical(version)
    Ledger.read_one_journal_entry!(run.journal_entry_id, tenant: tenant.id, load: [:lines])
  end
end

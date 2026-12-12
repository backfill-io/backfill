# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.JournalEntriesTest do
  use Backfill.DataCase, async: true

  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Ledger
  alias BackfillWeb.Helpers.ListPage.Events
  alias Phoenix.LiveView.Socket

  test "the ledger tab includes older versions and their accounts only for the selected document" do
    tenant = tenant_fixture()
    invoice = %{id: Ecto.UUID.generate(), document_date: ~D[2025-03-04]}
    account = account(tenant)
    first = create_entry(tenant, account, invoice, "100.00")
    second = create_entry(tenant, account, invoice, "110.00")
    other = %{invoice | id: Ecto.UUID.generate()}
    create_entry(tenant, account, other, "120.00")

    socket = %Socket{
      assigns: %{
        __changed__: %{},
        actor: Actor.for_api_client(tenant, scopes: ["finance:read"]),
        tenant: tenant,
        detail_record_key: :selected_invoice,
        selected_invoice: invoice,
        journal_entries: []
      }
    }

    assert {:noreply, overview} = Events.change_tab(socket, %{"tab" => "overview"})
    assert overview.assigns.journal_entries == []

    assert {:noreply, ledger} = Events.change_tab(overview, %{"tab" => "ledger"})
    assert ledger.assigns.active_tab == "ledger"
    entries = ledger.assigns.journal_entries
    assert Enum.sort(Enum.map(entries, & &1.id)) == Enum.sort([first.id, second.id])

    for entry <- entries do
      assert length(entry.lines) == 2
      assert Enum.all?(entry.lines, &(&1.account.id == account.id && &1.account.name == "Cash"))
    end

    for actor <- [
          Actor.for_api_client(tenant, scopes: ["banking:read"]),
          Actor.for_api_client(tenant_fixture(), scopes: ["finance:read"]),
          nil
        ] do
      denied = Phoenix.Component.assign(ledger, :actor, actor)
      assert {:noreply, result} = Events.change_tab(denied, %{"tab" => "ledger"})
      assert result.assigns.journal_entries == []
    end
  end

  defp account(tenant) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        name: "Cash",
        type: "asset",
        source_system: "manual",
        source_id: "test_cash_#{Ecto.UUID.generate()}",
        active: true
      },
      tenant: tenant.id
    )
  end

  defp create_entry(tenant, account, invoice, amount) do
    {:ok, version} =
      Versioning.create_version(invoice, "finance.invoice", tenant.id,
        payload_map: %{"total_amount" => amount}
      )

    line = %{tenant_id: tenant.id, account_id: account.id}

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        canonical_document_version_id: version.id,
        entry_date: invoice.document_date,
        status: :posted,
        memo: "Test entry",
        lines: [
          Map.merge(line, %{line_number: 1, debit_amount: Decimal.new(amount)}),
          Map.merge(line, %{line_number: 2, credit_amount: Decimal.new(amount)})
        ]
      },
      tenant: tenant.id
    )
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.JournalEntriesTabTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias BackfillWeb.Components.JournalEntriesTab

  describe "render/1" do
    test "renders empty state when no entries" do
      html = render_component(&JournalEntriesTab.render/1, entries: [])

      assert html =~ "No journal entries yet"
    end

    test "renders journal entry with lines" do
      entries = [
        %{
          id: "550e8400-e29b-41d4-a716-446655440000",
          entry_number: "JE-003",
          status: :posted,
          functional_currency: "USD",
          entry_date: ~D[2025-01-22],
          reverses_entry_id: nil,
          inserted_at: ~U[2025-01-22 10:00:00Z],
          lines: [
            %{
              account: %{name: "Cash", code: "1000"},
              account_code: "1000",
              debit_amount: Decimal.new("100.00"),
              credit_amount: nil,
              functional_debit_amount: Decimal.new("100.00"),
              functional_credit_amount: nil
            },
            %{
              account: %{name: "Revenue", code: "4000"},
              account_code: "4000",
              debit_amount: nil,
              credit_amount: Decimal.new("100.00"),
              functional_debit_amount: nil,
              functional_credit_amount: Decimal.new("100.00")
            }
          ]
        }
      ]

      html = render_component(&JournalEntriesTab.render/1, entries: entries)

      assert html =~ "Posted"
      assert html =~ "JE-003"
      refute html =~ "JE-550e8400"
      refute html =~ "JE-JE-"
      assert html =~ "Jan 22, 2025"
      assert html =~ "Cash"
      assert html =~ "Revenue"
      assert html =~ "$100.00"
    end

    test "renders draft status correctly" do
      entries = [
        %{
          id: "test-id",
          status: :draft,
          functional_currency: "USD",
          entry_date: ~D[2025-01-22],
          reverses_entry_id: nil,
          inserted_at: ~U[2025-01-22 10:00:00Z],
          lines: []
        }
      ]

      html = render_component(&JournalEntriesTab.render/1, entries: entries)
      assert html =~ "Draft"
    end

    test "uses the original and reversal entry numbers in a collapsed group" do
      original = %{
        id: Ecto.UUID.generate(),
        entry_number: "ORIGINAL-3",
        status: :reversed,
        entry_date: ~D[2025-01-22],
        reverses_entry_id: nil,
        inserted_at: ~U[2025-01-22 10:00:00Z],
        lines: []
      }

      reversal = %{
        id: Ecto.UUID.generate(),
        entry_number: "REV-3",
        reverses_entry_id: original.id
      }

      html = render_component(&JournalEntriesTab.render/1, entries: [original, reversal])

      assert html =~ "ORIGINAL-3"
      assert html =~ "REV-3"
    end

    test "falls back to the memo and date without an entry number or lines" do
      entries = [
        %{
          id: "test-id",
          source_id: "manual-je:" <> String.duplicate("b", 64),
          memo: "Month end accrual",
          status: :posted,
          functional_currency: "USD",
          entry_date: ~D[2025-01-22],
          reverses_entry_id: nil,
          inserted_at: ~U[2025-01-22 10:00:00Z],
          lines: nil
        }
      ]

      html = render_component(&JournalEntriesTab.render/1, entries: entries)
      assert html =~ "Month end accrual"
      assert html =~ "Jan 22, 2025"
      refute html =~ "manual-je:"
      refute html =~ "JE-test-id"
    end
  end
end

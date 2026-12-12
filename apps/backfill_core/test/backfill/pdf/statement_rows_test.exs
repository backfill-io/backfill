# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.StatementRowsTest do
  use ExUnit.Case, async: true

  alias Backfill.Ledger.Reports.IncomeStatement
  alias Backfill.PDF.Helpers
  alias Backfill.PDF.StatementRows

  test "unrelated roots with the same leaf name remain distinct" do
    rows =
      IncomeStatement.build_hierarchy([
        %{
          account_id: 1,
          parent_account_id: nil,
          account_name: "Retail:Sales",
          amount: Decimal.new(1)
        },
        %{
          account_id: 2,
          parent_account_id: nil,
          account_name: "Online:Sales",
          amount: Decimal.new(2)
        }
      ])

    markup = StatementRows.render(rows, "USD", 18)
    assert markup =~ Helpers.escape("Retail:Sales")
    assert markup =~ Helpers.escape("Online:Sales")
    refute markup =~ Helpers.escape("Sales")
  end

  test "headings, postings and subtotals use full root names and short descendant names" do
    rows =
      IncomeStatement.build_hierarchy([
        %{
          account_id: 1,
          parent_account_id: nil,
          account_name: "Current:Cash",
          balance: Decimal.new(1)
        },
        %{
          account_id: 2,
          parent_account_id: 1,
          account_name: "Current:Cash:Bank",
          balance: Decimal.new(2)
        },
        %{
          account_id: 3,
          parent_account_id: 2,
          account_name: "Current:Cash:Bank:Checking",
          balance: Decimal.new(3)
        }
      ])

    markup = StatementRows.render(rows, "USD", 24)
    assert length(:binary.matches(markup, Helpers.escape("Current:Cash"))) == 3
    assert markup =~ "Total for " <> Helpers.escape("Current:Cash")
    assert length(:binary.matches(markup, Helpers.escape("Bank"))) == 3
    assert markup =~ "Total for " <> Helpers.escape("Bank")
    assert markup =~ Helpers.escape("Checking")
    refute markup =~ "Current:Cash:Bank"
  end
end

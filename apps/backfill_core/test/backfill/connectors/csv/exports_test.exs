# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Connectors.Csv.ExportsTest do
  use ExUnit.Case, async: true

  alias Backfill.Connectors.Csv.Exports

  @tenant_id Ecto.UUID.generate()

  setup do
    base_dir = Path.join(System.tmp_dir!(), "exports_test_#{System.unique_integer([:positive])}")
    on_cleanup = fn -> File.rm_rf!(base_dir) end

    on_exit(on_cleanup)

    {:ok, base_dir: base_dir}
  end

  defp make_entry(attrs \\ %{}) do
    defaults = %{
      entry_date: ~D[2025-06-15],
      memo: "Test entry",
      lines: [
        %{
          account_code: "1000",
          debit_amount: Decimal.new("500.00"),
          credit_amount: nil,
          memo: "Debit line"
        },
        %{
          account_code: "2000",
          debit_amount: nil,
          credit_amount: Decimal.new("500.00"),
          memo: "Credit line"
        }
      ]
    }

    Map.merge(defaults, attrs)
  end

  describe "export_journal_entries!/3" do
    test "writes CSV file and returns {export_id, file_path, count}", %{base_dir: base_dir} do
      entry = make_entry()

      {export_id, file_path, count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      assert is_binary(export_id)
      assert count == 1
      assert String.starts_with?(file_path, base_dir)
      assert File.exists?(file_path)
    end

    test "CSV has correct headers", %{base_dir: base_dir} do
      entry = make_entry()

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      [header_line | _] = File.read!(file_path) |> String.split("\n")

      assert header_line ==
               "entry_date,memo,account_code,debit_amount,credit_amount,currency,functional_currency,primary_transaction_currency,currency_schema_version,currency_conversion_status,transaction_currency,transaction_debit_amount,transaction_credit_amount,line_functional_currency,functional_debit_amount,functional_credit_amount,exchange_rate,exchange_rate_date,exchange_rate_source,valuation_basis,description,class,location,project,cost_center,region,segment,channel"
    end

    test "CSV rows contain entry and line data", %{base_dir: base_dir} do
      entry = make_entry()

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      lines =
        File.read!(file_path)
        |> String.split("\n", trim: true)

      # header + 2 lines
      assert length(lines) == 3

      [_header, row1, row2] = lines
      assert row1 =~ "2025-06-15"
      assert row1 =~ "Test entry"
      assert row1 =~ "1000"
      assert row1 =~ "500.00"

      assert row2 =~ "2000"
    end

    test "handles multiple entries", %{base_dir: base_dir} do
      entries = [
        make_entry(%{memo: "Entry 1"}),
        make_entry(%{
          memo: "Entry 2",
          lines: [
            %{
              account_code: "3000",
              debit_amount: Decimal.new("100"),
              credit_amount: nil,
              memo: "Solo line"
            }
          ]
        })
      ]

      {_export_id, file_path, count} =
        Exports.export_journal_entries!(@tenant_id, entries, base_dir: base_dir)

      assert count == 2

      lines =
        File.read!(file_path)
        |> String.split("\n", trim: true)

      # header + 2 lines from entry 1 + 1 line from entry 2
      assert length(lines) == 4
    end

    test "handles empty entries list", %{base_dir: base_dir} do
      {_export_id, file_path, count} =
        Exports.export_journal_entries!(@tenant_id, [], base_dir: base_dir)

      assert count == 0
      assert File.exists?(file_path)

      content = File.read!(file_path)
      lines = String.split(content, "\n", trim: true)
      # Just the header
      assert length(lines) == 1
    end

    test "handles entry with no lines", %{base_dir: base_dir} do
      entry = make_entry(%{lines: []})

      {_export_id, file_path, count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      assert count == 1

      lines =
        File.read!(file_path)
        |> String.split("\n", trim: true)

      # Just the header, no data rows
      assert length(lines) == 1
    end

    test "can retain entries without lines while leaving all line fields blank", %{base_dir: dir} do
      entry = make_entry(%{lines: []})

      {_, path, 1} =
        Exports.export_journal_entries!(@tenant_id, [entry],
          base_dir: dir,
          include_empty_entries?: true
        )

      [header, row] = path |> File.read!() |> String.split("\n", trim: true)
      assert ["2025-06-15", "Test entry" | blanks] = String.split(row, ",")
      assert Enum.all?(blanks, &(&1 == ""))
      assert length(blanks) + 2 == length(String.split(header, ","))
    end

    test "accepts tenant as struct with :id", %{base_dir: base_dir} do
      tenant = %{id: @tenant_id, name: "Test Co"}

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(tenant, [make_entry()], base_dir: base_dir)

      assert file_path =~ @tenant_id
      assert File.exists?(file_path)
    end

    test "accepts custom file_name", %{base_dir: base_dir} do
      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [make_entry()],
          base_dir: base_dir,
          file_name: "custom_export.csv"
        )

      assert String.ends_with?(file_path, "custom_export.csv")
    end
  end

  describe "export_journal_entries!/3 with dimensions" do
    test "includes dimension values in CSV output", %{base_dir: base_dir} do
      entry =
        make_entry(%{
          lines: [
            %{
              account_code: "4000",
              debit_amount: Decimal.new("200"),
              credit_amount: nil,
              memo: "With dims",
              dimensions: %{
                "class" => "Sales",
                "location" => "NYC",
                "region" => "US-West"
              }
            }
          ]
        })

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      [_header, row] =
        File.read!(file_path)
        |> String.split("\n", trim: true)

      fields = String.split(row, ",")

      # Dimension columns start at index 21 after the currency-safe ledger columns.
      # Order: class, location, project, cost_center, region, segment, channel
      assert Enum.at(fields, 21) == "Sales"
      assert Enum.at(fields, 22) == "NYC"
      assert Enum.at(fields, 25) == "US-West"
    end

    test "handles missing dimensions gracefully", %{base_dir: base_dir} do
      entry =
        make_entry(%{
          lines: [
            %{
              account_code: "5000",
              debit_amount: Decimal.new("50"),
              credit_amount: nil,
              memo: "No dims"
            }
          ]
        })

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      [_header, row] =
        File.read!(file_path)
        |> String.split("\n", trim: true)

      fields = String.split(row, ",")
      # All seven dimension columns should be empty.
      dimension_fields = Enum.slice(fields, 21, 7)
      assert Enum.all?(dimension_fields, &(&1 == ""))
    end
  end

  describe "export_journal_entries!/3 CSV escaping" do
    test "escapes values containing commas", %{base_dir: base_dir} do
      entry = make_entry(%{memo: "Hello, World"})

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      content = File.read!(file_path)
      assert content =~ ~s("Hello, World")
    end

    test "escapes values containing double quotes", %{base_dir: base_dir} do
      entry = make_entry(%{memo: ~s(She said "hello")})

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      content = File.read!(file_path)
      assert content =~ ~s("She said ""hello""")
    end

    test "escapes values containing newlines", %{base_dir: base_dir} do
      entry = make_entry(%{memo: "Line1\nLine2"})

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      content = File.read!(file_path)
      assert content =~ ~s("Line1\nLine2")
    end
  end

  test "streams signed numbers without weakening formula protection for text", %{
    base_dir: base_dir
  } do
    entry =
      make_entry(%{
        memo: "=1+1",
        lines: [
          %{
            account_code: "-1000",
            debit_amount: Decimal.new("-20.50"),
            credit_amount: -2,
            exchange_rate: "-1+2",
            dimensions: %{"class" => "@note"}
          }
        ]
      })

    entries = Stream.map([entry, entry], & &1)
    {_, path, 2} = Exports.export_journal_entries!(@tenant_id, entries, base_dir: base_dir)
    [_header, first, second] = path |> File.read!() |> String.split("\n", trim: true)
    assert first == second
    assert first =~ "2025-06-15,'=1+1,'-1000,-20.50,-2,"
    assert first =~ ",'-1+2,"
    assert first =~ ",'@note,"

    txn = %{
      entry_date: ~D[2025-06-15],
      entry_number: "+123",
      entry_status: :posted,
      line_memo: "-note",
      credit_amount: Decimal.new("20"),
      transaction_currency: "USD",
      running_balance: Decimal.new("-20")
    }

    {_, path, 1} =
      Exports.export_account_register!(%{id: @tenant_id, functional_currency: "USD"}, [txn],
        base_dir: base_dir
      )

    assert File.read!(path) =~ "2025-06-15,'+123,'-note,posted,,20,-20,USD,USD,,20,-20\n"
  end

  test "skipping an empty register export leaves the previous file untouched", %{base_dir: dir} do
    opts = [base_dir: dir, file_name: "register.csv"]
    {_, path, 0} = Exports.export_account_register!(@tenant_id, [], opts)
    assert File.read!(path) =~ "running_balance"

    File.write!(path, "previous export")
    empty = Stream.filter([:excluded], fn _ -> false end)

    assert :empty =
             Exports.export_account_register!(@tenant_id, empty, [skip_empty?: true] ++ opts)

    assert File.read!(path) == "previous export"
    assert File.ls!(Path.dirname(path)) == ["register.csv"]
  end

  test "a failed stream publishes no partial file", %{base_dir: base_dir} do
    entries =
      Stream.map([make_entry(), :fail], fn
        :fail -> raise "stream interrupted"
        entry -> entry
      end)

    assert_raise RuntimeError, "stream interrupted", fn ->
      Exports.export_journal_entries!(@tenant_id, entries, base_dir: base_dir)
    end

    assert File.ls!(Path.join(base_dir, @tenant_id)) == []
  end

  describe "export_journal_entries!/3 nil handling" do
    test "handles nil amounts", %{base_dir: base_dir} do
      entry =
        make_entry(%{
          lines: [
            %{account_code: "1000", debit_amount: nil, credit_amount: nil, memo: nil}
          ]
        })

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      [_header, row] =
        File.read!(file_path)
        |> String.split("\n", trim: true)

      # Should not crash; nil amounts become empty strings
      fields = String.split(row, ",")
      assert Enum.at(fields, 3) == ""
      assert Enum.at(fields, 4) == ""
    end

    test "handles nil memo on entry", %{base_dir: base_dir} do
      entry = make_entry(%{memo: nil})

      {_export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [entry], base_dir: base_dir)

      assert File.exists?(file_path)
    end
  end

  describe "file_name_for_export_id/1" do
    test "returns expected filename" do
      export_id = "abc-123"
      assert Exports.file_name_for_export_id(export_id) == "journal_entries_export_abc-123.csv"
    end
  end

  describe "file_paths_for_export_id/3" do
    test "includes default base dir" do
      paths = Exports.file_paths_for_export_id(@tenant_id, "some-id")
      assert Enum.any?(paths, &String.starts_with?(&1, "/tmp/exports"))
    end

    test "includes custom base_dir when provided" do
      paths = Exports.file_paths_for_export_id(@tenant_id, "some-id", base_dir: "/custom/dir")
      assert Enum.any?(paths, &String.starts_with?(&1, "/custom/dir"))
    end

    test "deduplicates base dirs" do
      paths = Exports.file_paths_for_export_id(@tenant_id, "some-id", base_dir: "/tmp/exports")
      default_count = Enum.count(paths, &String.starts_with?(&1, "/tmp/exports"))
      assert default_count == 1
    end

    test "uses custom file_name when provided" do
      paths = Exports.file_paths_for_export_id(@tenant_id, "id", file_name: "my_file.csv")
      assert Enum.all?(paths, &String.ends_with?(&1, "my_file.csv"))
    end
  end

  describe "find_existing_file_path/3" do
    test "returns nil when no file exists" do
      assert is_nil(Exports.find_existing_file_path(@tenant_id, Ecto.UUID.generate()))
    end

    test "returns path when file exists", %{base_dir: base_dir} do
      # First create a file via export
      {export_id, file_path, _count} =
        Exports.export_journal_entries!(@tenant_id, [make_entry()], base_dir: base_dir)

      found = Exports.find_existing_file_path(@tenant_id, export_id, base_dir: base_dir)
      assert found == file_path
    end
  end
end

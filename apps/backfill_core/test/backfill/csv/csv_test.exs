# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.CsvTest do
  use ExUnit.Case, async: true

  alias Backfill.Csv

  describe "escape/1" do
    test "returns empty string for nil" do
      assert Csv.escape(nil) == ""
    end

    test "returns plain string unchanged" do
      assert Csv.escape("hello") == "hello"
    end

    test "wraps value containing comma in quotes" do
      assert Csv.escape("hello, world") == ~s("hello, world")
    end

    test "escapes and wraps value containing double quotes" do
      assert Csv.escape(~s(she said "hi")) == ~s("she said ""hi""")
    end

    test "wraps value containing newline in quotes" do
      assert Csv.escape("line1\nline2") == ~s("line1\nline2")
    end

    test "wraps value containing carriage return in quotes" do
      assert Csv.escape("line1\rline2") == ~s("line1\rline2")
    end

    test "handles value with multiple special characters" do
      assert Csv.escape("a,b\"c\nd") == ~s("a,b""c\nd")
    end

    test "converts integers to string" do
      assert Csv.escape(42) == "42"
    end

    test "converts atoms to string" do
      assert Csv.escape(:foo) == "foo"
    end

    test "converts Decimal to string" do
      assert Csv.escape(Decimal.new("123.45")) == "123.45"
    end

    test "returns empty string unchanged" do
      assert Csv.escape("") == ""
    end

    test "neutralizes strings that spreadsheet apps interpret as formulas" do
      assert Csv.escape("=cmd|' /C calc'!A0") == "'=cmd|' /C calc'!A0"
      assert Csv.escape("+SUM(A1:A2)") == "'+SUM(A1:A2)"

      assert Csv.escape("-HYPERLINK(\"https://example.com\")") ==
               "\"'-HYPERLINK(\"\"https://example.com\"\")\""

      assert Csv.escape("@HYPERLINK(\"https://example.com\")") ==
               "\"'@HYPERLINK(\"\"https://example.com\"\")\""

      assert Csv.escape("\t=SUM(A1:A2)") == "'\t=SUM(A1:A2)"
    end

    test "distinguishes calculated percentages from user text" do
      assert Csv.escape({:percent, Decimal.new("-12.5")}) == "-12.5%"
      assert Csv.escape("-12.5%") == "'-12.5%"
    end

    test "does not formula-neutralize non-binary numbers" do
      assert Csv.escape(-42) == "-42"
      assert Csv.escape(Decimal.new("-12.34")) == "-12.34"
    end
  end

  describe "encode_row/1" do
    test "joins values with commas" do
      assert Csv.encode_row(["a", "b", "c"]) == "a,b,c"
    end

    test "escapes values that need it" do
      assert Csv.encode_row(["hello", "world, ok", "done"]) == ~s(hello,"world, ok",done)
    end

    test "handles mixed types" do
      assert Csv.encode_row(["name", 42, nil, Decimal.new("9.99")]) == "name,42,,9.99"
    end

    test "handles empty list" do
      assert Csv.encode_row([]) == ""
    end

    test "handles single element" do
      assert Csv.encode_row(["only"]) == "only"
    end
  end

  describe "encode/2" do
    test "produces valid CSV iodata with headers and rows" do
      headers = ["name", "age", "city"]
      rows = [["Alice", "30", "NYC"], ["Bob", "25", "LA"]]

      result = Csv.encode(headers, rows) |> IO.iodata_to_binary()

      assert result == "name,age,city\nAlice,30,NYC\nBob,25,LA\n"
    end

    test "handles empty rows" do
      headers = ["col1", "col2"]
      rows = []

      result = Csv.encode(headers, rows) |> IO.iodata_to_binary()

      assert result == "col1,col2\n"
    end

    test "escapes values in rows" do
      headers = ["name", "desc"]
      rows = [["Alice", "hello, world"]]

      result = Csv.encode(headers, rows) |> IO.iodata_to_binary()

      assert result == ~s(name,desc\nAlice,"hello, world"\n)
    end
  end
end

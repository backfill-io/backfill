# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Quarantine.ErrorFormatterTest do
  use ExUnit.Case, async: true

  alias Backfill.Quarantine.ErrorFormatter

  @generic_error_message "An unexpected error occurred. Please retry or contact support if the issue persists."

  describe "summary/2" do
    test "retry messages omit rejected identifiers and retain other validation errors" do
      details = %{errors: %{"taxIds" => ["invalid 000000001"], "name" => ["is missing"]}}

      summary = ErrorFormatter.summary("invalid_payload", details)
      assert summary =~ "Name is missing"
      assert summary =~ "Protected Fields must be corrected at the source"
      refute summary =~ "000000001"

      assert ErrorFormatter.validation_messages(%{"errors" => %{"tin" => ["000000002"]}}) ==
               ["Protected Fields must be corrected at the source"]
    end

    test "uses sanitized details error before humanizing the reason" do
      assert ErrorFormatter.summary("processing_error", %{
               "error" => "Provider rejected the invoice total"
             }) == "Provider rejected the invoice total"

      assert ErrorFormatter.summary("processing_error", %{
               error: "Provider rejected the invoice total"
             }) == "Provider rejected the invoice total"
    end

    test "replaces inspect-style details error with generic copy" do
      assert ErrorFormatter.summary("processing_error", %{"error" => "%{reason: :bad_shape}"}) ==
               @generic_error_message

      assert ErrorFormatter.summary("processing_error", %{
               error: "** (FunctionClauseError) no function clause matching"
             }) == @generic_error_message
    end

    test "shows how many validation messages were hidden by the cap" do
      details = %{
        errors: %{
          invoice_id: [
            "error 1",
            "error 2",
            "error 3",
            "error 4",
            "error 5",
            "error 6",
            "error 7"
          ]
        }
      }

      assert ErrorFormatter.summary("invalid_payload", details) ==
               "Invoice ID error 1; Invoice ID error 2; Invoice ID error 3; Invoice ID error 4; Invoice ID error 5; … and 2 more"
    end
  end
end

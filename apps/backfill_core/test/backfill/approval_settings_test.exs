# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.ApprovalSettingsTest do
  use ExUnit.Case, async: true

  alias Backfill.ApprovalSettings

  # Stub tenant struct — only needs :approval_settings and :posting_mode
  defp tenant(opts) do
    %{
      approval_settings: Keyword.get(opts, :approval_settings, %{}),
      posting_mode: Keyword.get(opts, :posting_mode, :auto_post)
    }
  end

  describe "posting_mode_for/2" do
    test "returns :require_approval when per-type setting is true" do
      t = tenant(approval_settings: %{"invoice" => true})
      assert ApprovalSettings.posting_mode_for(t, "finance.invoice") == :require_approval
    end

    test "returns :auto_post when per-type setting is false" do
      t = tenant(approval_settings: %{"invoice" => false})
      assert ApprovalSettings.posting_mode_for(t, "finance.invoice") == :auto_post
    end

    test "falls back to tenant.posting_mode when no per-type setting" do
      t = tenant(posting_mode: :require_approval)
      assert ApprovalSettings.posting_mode_for(t, "finance.invoice") == :require_approval
    end

    test "defaults to :auto_post when no per-type setting and no posting_mode" do
      t = tenant(posting_mode: nil)
      assert ApprovalSettings.posting_mode_for(t, "finance.invoice") == :auto_post
    end

    test "per-type setting takes precedence over tenant posting_mode" do
      t = tenant(approval_settings: %{"expense" => false}, posting_mode: :require_approval)
      assert ApprovalSettings.posting_mode_for(t, "finance.expense") == :auto_post
    end

    test "handles nil approval_settings" do
      t = %{approval_settings: nil, posting_mode: :auto_post}
      assert ApprovalSettings.posting_mode_for(t, "finance.invoice") == :auto_post
    end

    test "returns :auto_post for unknown document type" do
      t = tenant(posting_mode: :require_approval)
      assert ApprovalSettings.posting_mode_for(t, "unknown.type") == :require_approval
    end

    test "resolves credit_memo type" do
      t = tenant(approval_settings: %{"credit_memo" => true})
      assert ApprovalSettings.posting_mode_for(t, "credit_memo") == :require_approval
    end

    test "resolves both prefixed and unprefixed document types" do
      for {prefixed, unprefixed, key} <- [
            {"finance.invoice", "invoice", "invoice"},
            {"finance.expense", "expense", "expense"},
            {"finance.vendor_bill", "vendor_bill", "vendor_bill"},
            {"finance.sales_receipt", "sales_receipt", "sales_receipt"},
            {"finance.credit_memo", "credit_memo", "credit_memo"}
          ] do
        t = tenant(approval_settings: %{key => true})
        assert ApprovalSettings.posting_mode_for(t, prefixed) == :require_approval
        assert ApprovalSettings.posting_mode_for(t, unprefixed) == :require_approval
      end
    end
  end

  describe "unapproved_document?/3" do
    test "customer receipt completion is independent of explicit document approval" do
      for type <- ["payment", "finance.payment"] do
        receipt = %{"status" => "completed"}
        refute ApprovalSettings.unapproved_document?(type, receipt, true)

        for status <- ["draft", "pending_approval", "rejected"] do
          pending = Map.put(receipt, "approval_status", status)
          assert ApprovalSettings.unapproved_document?(type, pending, true)
        end
      end
    end

    test "legacy document statuses and bill payment approvals still gate posting" do
      assert ApprovalSettings.unapproved_document?("invoice", %{"status" => "draft"}, true)
      refute ApprovalSettings.unapproved_document?("invoice", %{status: :approved}, true)
      refute ApprovalSettings.unapproved_document?("invoice", %{status: :draft}, false)
      refute ApprovalSettings.unapproved_document?("fx_revaluation", %{status: :draft}, true)

      bill = %{"status" => "completed", "approval_status" => "pending_approval"}
      assert ApprovalSettings.unapproved_document?("finance.bill_payment", bill, true)
    end
  end

  describe "requires_approval?/2" do
    test "returns true when posting mode is :require_approval" do
      t = tenant(approval_settings: %{"invoice" => true})
      assert ApprovalSettings.requires_approval?(t, "finance.invoice")
    end

    test "returns false when posting mode is :auto_post" do
      t = tenant(approval_settings: %{"invoice" => false})
      refute ApprovalSettings.requires_approval?(t, "finance.invoice")
    end
  end
end

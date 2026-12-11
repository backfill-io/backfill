# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.VendorBillMutationInventoryTest do
  use ExUnit.Case, async: true

  alias Backfill.Provenance.GlMutationRegistry
  alias BackfillWeb.ListConfigs.VendorBillListConfig

  @ordinary_rest [
    {"POST", "/v1/vendor_bills", :create},
    {"PUT", "/v1/vendor_bills/:id", :update},
    {"DELETE", "/v1/vendor_bills/:id", :delete},
    {"POST", "/v1/vendor_bills/:id/submit", :submit},
    {"POST", "/v1/vendor_bills/:id/approve", :approve},
    {"POST", "/v1/vendor_bills/:id/reject", :reject},
    {"POST", "/v1/vendor_bills/:id/void", :void}
  ]

  @nonordinary_dispositions [
    {:connector_ingestion, :removed_executable_runtime},
    {:connector_webhook, :removed_executable_runtime},
    {:opening_balance_execution, :covered_shared_opening_balance_lane},
    {:recurring_scheduler, :covered_authenticated_recurring_lane},
    {:recurring_instantiation, :covered_authenticated_recurring_lane},
    {:bill_matcher_payment_projection, :covered_authenticated_bank_lane},
    {:vendor_credit_application_projection, :covered_vendor_credit_application_lane},
    {:quarantine_replay, :legacy_unsupported_shared_replay_lane},
    {:testing_step_adapter, :nonproduction_harness},
    {:standalone_form_live, :removed}
  ]

  test "ordinary REST mutation routes are complete and use the authenticated API pipeline" do
    routes =
      BackfillWeb.Router
      |> Phoenix.Router.routes()
      |> Enum.filter(fn route ->
        route.path =~ "/v1/vendor_bills" and String.downcase(to_string(route.verb)) != "get"
      end)
      |> Enum.map(&{String.upcase(to_string(&1.verb)), &1.path, &1.plug_opts})
      |> Enum.sort()

    assert routes == Enum.sort(@ordinary_rest)

    router = File.read!("lib/backfill_web/router.ex")
    assert router =~ ~r|scope "/v1".*?pipe_through\(\[:api, :api_auth\]\).*?vendor_bills|s

    controller = File.read!("lib/backfill_web/controllers/api/vendor_bills/controller.ex")
    assert controller =~ "VendorBillWorkflow.process"
    refute controller =~ "VendorBillWorkflow.update("
    refute controller =~ "VendorBillWorkflow.submit("
    refute controller =~ "VendorBillWorkflow.approve("
    refute controller =~ "VendorBillWorkflow.reject("
    refute controller =~ "VendorBillWorkflow.void("
    refute controller =~ "VendorBillWorkflow.delete("
  end

  test "routed LiveView covers enabled ordinary forms and lifecycle with authenticated identity" do
    source = File.read!("lib/backfill_web/live/canonical/vendor_bill_live.ex")
    router = File.read!("lib/backfill_web/router.ex")

    assert router =~
             ~r|live_session :authenticated.*?live\("/vendor-bills".*?VendorBillLive|s

    for event <- ~w(save submit_bill approve_bill reject_bill void_bill) do
      assert source =~ ~s|handle_event("#{event}",|
    end

    assert source =~ "VendorBillWorkflow.process"

    assert source =~
             ~r/DocumentFormHelpers\.recover_form\(\s*socket,\s*params,\s*:vendor_bill_form_command,/

    editor = File.read!("lib/backfill_web/live/canonical/vendor_bill_live/editor_form.ex")
    assert editor =~ ~s(name="bill[vendor_id]")
    assert editor =~ ~s(on_select="vendor_selected")

    refute source =~ "VendorBillWorkflow.submit("
    refute source =~ "VendorBillWorkflow.approve("
    refute source =~ "VendorBillWorkflow.reject("
    refute source =~ "VendorBillWorkflow.void("
    refute source =~ "VendorBillWorkflow.update("

    assert Enum.map(VendorBillListConfig.bulk_actions(), & &1.id) == ["mark_paid"]
    assert source =~ "bulk status-only mark paid is disabled"
  end

  test "the inventory classifies indirect and retired vendor bill mutation paths" do
    recurring_worker =
      File.read!("../backfill_core/lib/backfill/workers/recurring_template_instantiate_worker.ex")

    recurring_inventory =
      File.read!("../backfill_core/lib/backfill/provenance/recurring_template_job_inventory.ex")

    opening_balance =
      File.read!("../backfill_core/lib/backfill/finance/opening_balance_service.ex")

    bill_matcher = File.read!("../backfill_core/lib/backfill/matching/bill_matcher.ex")

    vendor_credit =
      File.read!("../backfill_core/lib/backfill/finance/vendor_credit_application_service.ex")

    quarantine = File.read!("../backfill_core/lib/backfill/quarantine.ex")
    test_adapter = File.read!("../backfill_core/lib/backfill/testing/step_adapter.ex")

    assert @nonordinary_dispositions == [
             {:connector_ingestion, :removed_executable_runtime},
             {:connector_webhook, :removed_executable_runtime},
             {:opening_balance_execution, :covered_shared_opening_balance_lane},
             {:recurring_scheduler, :covered_authenticated_recurring_lane},
             {:recurring_instantiation, :covered_authenticated_recurring_lane},
             {:bill_matcher_payment_projection, :covered_authenticated_bank_lane},
             {:vendor_credit_application_projection, :covered_vendor_credit_application_lane},
             {:quarantine_replay, :legacy_unsupported_shared_replay_lane},
             {:testing_step_adapter, :nonproduction_harness},
             {:standalone_form_live, :removed}
           ]

    assert recurring_worker =~ "vendor_bill_legacy_unsupported"
    assert recurring_inventory =~ ~s|"execution_lane" => "vendor_bill_legacy_unsupported"|
    assert length(GlMutationRegistry.vendor_bill_recurring_hosts()) == 3

    refute File.exists?("../backfill_core/lib/backfill/platform/handlers.ex")
    assert opening_balance =~ "VendorBill"
    assert bill_matcher =~ "BankTransactionMutationService.apply_to_vendor_bill"
    refute bill_matcher =~ "update_payment_balance"
    assert vendor_credit =~ "@retired_error :legacy_vendor_credit_application_retired"
    assert vendor_credit =~ "def apply_credit"
    assert vendor_credit =~ "def unapply_credit"
    assert vendor_credit =~ "def get_applications"
    refute vendor_credit =~ "update_payment_balance"
    refute vendor_credit =~ "DocumentGraph.create_edge"
    assert quarantine =~ ~s|"vendor_bill" => Backfill.Inbound.Finance.VendorBillWorkflow|
    assert test_adapter =~ "VendorBillWorkflow.process"

    adapter = File.read!("../backfill_core/lib/backfill/provenance/adapters/vendor_bill.ex")
    assert adapter =~ "edge_authority\" => \"not_claimed"
    assert adapter =~ "separately classified hosts"
  end

  test "the obsolete standalone form LiveView remains unrouted and cannot be claimed" do
    router = File.read!("lib/backfill_web/router.ex")

    refute router =~ "Canonical.VendorBillFormLive"

    refute Code.ensure_loaded?(BackfillWeb.Canonical.VendorBillFormLive)
  end
end

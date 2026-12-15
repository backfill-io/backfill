# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.IngressRegistryTest do
  use ExUnit.Case, async: true

  alias Backfill.Provenance.IngressRegistry

  @repo_root Path.expand("../../../../..", __DIR__)

  test "every discovered provenance ingress belongs to a reviewed family" do
    assert :ok = IngressRegistry.audit(@repo_root)
  end

  test "only the reviewed cover-or-disable ingress hosts are covered" do
    entries = IngressRegistry.entries()

    assert Enum.filter(entries, &(&1.status == :covered)) == [
             IngressRegistry.fetch!(:operator_demo),
             IngressRegistry.fetch!(:assistant),
             IngressRegistry.fetch!(:financial_proposals),
             IngressRegistry.fetch!(:synthetic_scenario),
             IngressRegistry.fetch!(:live_view),
             IngressRegistry.fetch!(:document_review_approval),
             IngressRegistry.fetch!(:rest_api),
             IngressRegistry.fetch!(:payment_link_webhook),
             IngressRegistry.fetch!(:quarantine),
             IngressRegistry.fetch!(:bank_linked_document),
             IngressRegistry.fetch!(:recurring_template_invoice),
             IngressRegistry.fetch!(:recurring_template),
             IngressRegistry.fetch!(:opening_balance),
             IngressRegistry.fetch!(:tombstone),
             IngressRegistry.fetch!(:manual_journal),
             IngressRegistry.fetch!(:manual_fx),
             IngressRegistry.fetch!(:internal_automation)
           ]

    assert IngressRegistry.fetch!(:document_review_approval).production_disposition == :enabled
    assert IngressRegistry.fetch!(:payment_link_webhook).production_disposition == :enabled
    assert IngressRegistry.fetch!(:bank_linked_document).production_disposition == :enabled
    assert IngressRegistry.fetch!(:recurring_template_invoice).production_disposition == :enabled
    assert IngressRegistry.fetch!(:recurring_template).production_disposition == :enabled
    assert IngressRegistry.fetch!(:opening_balance).production_disposition == :enabled
    assert IngressRegistry.fetch!(:manual_journal).production_disposition == :enabled
    assert IngressRegistry.fetch!(:manual_fx).production_disposition == :enabled
    assert IngressRegistry.fetch!(:quarantine).status == :covered
    assert IngressRegistry.fetch!(:tombstone).status == :covered
    assert IngressRegistry.fetch!(:internal_automation).status == :covered

    for host <-
          ~w(connector_sync_expense connector_sync_job_backed connector_sync connector_webhook extension_sdk)a do
      assert IngressRegistry.fetch!(host).status == :disabled
      assert IngressRegistry.fetch!(host).production_disposition == :disabled
    end

    assert IngressRegistry.fetch!(:company_import).status == :disabled
    assert IngressRegistry.fetch!(:company_import).production_disposition == :disabled

    for entry <- entries do
      assert entry.status in [:covered, :legacy_unsupported, :not_implemented, :disabled]
      assert entry.production_disposition in [:enabled, :disabled, :non_production]

      if entry.status != :covered do
        assert is_binary(entry.reason) and entry.reason != ""
      end
    end
  end

  test "financial proposals cover invoice imports, journals and payments alongside assistant drafts" do
    assistant = IngressRegistry.fetch!(:assistant)

    assert assistant.production_disposition == :enabled
    assert assistant.residual_action_disposition == :disabled

    assert assistant.covered_resource_actions == %{invoice: [:create]}

    proposals = IngressRegistry.fetch!(:financial_proposals)
    assert proposals.production_disposition == :enabled
    assert proposals.residual_action_disposition == :disabled

    assert proposals.covered_resource_actions == %{
             invoice: [:create],
             journal_entry: [:create, :update_draft, :post],
             payment: [:apply]
           }
  end

  test "unknown ingress identifiers fail closed" do
    assert_raise KeyError, fn -> IngressRegistry.fetch!(:unreviewed_host) end
  end
end

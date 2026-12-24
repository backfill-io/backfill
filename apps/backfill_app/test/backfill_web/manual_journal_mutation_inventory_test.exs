# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ManualJournalMutationInventoryTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  @enabled_hosts %{
    "apps/backfill_app/lib/backfill_web/controllers/api/journal_entries/controller.ex" =>
      ~w(create update confirm update_memo delete)a,
    "apps/backfill_app/lib/backfill_web/live/ledger_explorer_live/data.ex" =>
      ~w(post update_memo delete_draft reverse)a,
    "apps/backfill_app/lib/backfill_web/live/ledger_explorer_live/entry_form.ex" =>
      ~w(create update_draft post)a,
    "apps/backfill_app/lib/backfill_web/live/inbox/document_review_handlers.ex" => [:create]
  }

  @reviewed_writers %{
    "apps/backfill_core/lib/backfill/provenance/adapters/manual_journal_entry.ex" =>
      :authenticated_manual_root_and_reverse_effects,
    "apps/backfill_core/lib/backfill/ledger/balance_adjustment.ex" =>
      :non_claimed_resource_command_derived_effect,
    "apps/backfill_core/lib/backfill/policies/engine.ex" => :policy_resource_derived_effect,
    "apps/backfill_core/lib/backfill/ledger/policy_journal_approval.ex" =>
      :human_approval_of_policy_effects,
    "apps/backfill_core/lib/backfill/workers/fx_revaluation_reversal_worker.ex" =>
      :system_adjustment_derived_effect
  }

  test "enabled UI and API routes stay behind their authenticated hosts" do
    router = source("apps/backfill_app/lib/backfill_web/router.ex")

    assert router =~ "live_session :authenticated"
    assert router =~ "live(\"/ledger\", LedgerExplorerLive"
    assert router =~ "live(\"/inbox\", InboxLive"
    assert router =~ "scope \"/v1\", BackfillWeb.Api"
    assert router =~ "pipe_through([:api, :api_auth])"
    assert router =~ "post(\"/journal_entries\", JournalEntries.Controller, :create)"
    assert router =~ "put(\"/journal_entries/:id\", JournalEntries.Controller, :update)"
    assert router =~ "delete(\"/journal_entries/:id\", JournalEntries.Controller, :delete)"
    assert router =~ "post(\"/journal_entries/:id/confirm\", JournalEntries.Controller, :confirm)"

    assert router =~
             "patch(\"/journal_entries/:id/memo\", JournalEntries.Controller, :update_memo)"
  end

  test "every enabled host uses the authenticated workflow and no direct ledger mutator" do
    Enum.each(@enabled_hosts, fn {path, actions} ->
      body = source(path)
      assert body =~ "JournalEntryWorkflow"

      Enum.each(actions, fn action ->
        assert body =~ Atom.to_string(action)
      end)

      refute body =~ "Ledger.create_journal_entry("
      refute body =~ "Ledger.post_journal_entry("
      refute body =~ "Ledger.update_journal_entry_memo("
      refute body =~ "Ledger.mark_reversed_journal_entry("
      refute body =~ "Ledger.delete_journal_entry("
    end)
  end

  test "reverse is one authenticated root with two adapter-owned derived effects" do
    adapter =
      source("apps/backfill_core/lib/backfill/provenance/adapters/manual_journal_entry.ex")

    codec = source("apps/backfill_core/lib/backfill/provenance/codecs/manual_journal_entry.ex")

    assert adapter =~ "defp run_semantic_action(tenant, document, :reverse"
    assert adapter =~ "ResourceWriter.create_adapter_document"
    assert adapter =~ ":mark_manual_reversed"
    assert codec =~ "create_reversal_journal_entry"
    assert codec =~ "mark_original_reversed"
    refute adapter =~ "ResourceAtomicCompanion"
  end

  test "inbox statement causation requires exact source evidence rather than similarity" do
    handler =
      source("apps/backfill_app/lib/backfill_web/live/inbox/document_review_handlers.ex")

    evidence =
      source("apps/backfill_core/lib/backfill/provenance/manual_journal_source_evidence.ex")

    assert handler =~ "ManualJournalSourceEvidence.build"
    assert handler =~ "source_evidence: source_evidence"
    assert evidence =~ "transaction_index"
    assert evidence =~ "transaction_digest"
    assert evidence =~ "target_locator"
    assert evidence =~ "FOR SHARE"

    assert evidence =~ "Dates, amounts, memo similarity"
    assert evidence =~ "chronology, and expected-base lineage are never accepted as substitutes"
  end

  test "all production JournalEntry writers have an explicit disposition" do
    discovered =
      [
        ~r/Ledger\.(?:create_journal_entry|post_journal_entry|update_journal_entry_memo|mark_reversed_journal_entry|delete_journal_entry)\(/,
        ~r/JournalEntry\s*\n\s*\|>\s*Ash\.Changeset\.for_create\(:create/,
        ~r/ResourceWriter\.create_adapter_document\(\s*JournalEntry/m
      ]
      |> Enum.flat_map(&files_matching/1)
      |> MapSet.new()

    assert discovered == MapSet.new(Map.keys(@reviewed_writers))

    assert @reviewed_writers["apps/backfill_core/lib/backfill/policies/engine.ex"] ==
             :policy_resource_derived_effect

    assert @reviewed_writers[
             "apps/backfill_core/lib/backfill/workers/fx_revaluation_reversal_worker.ex"
           ] == :system_adjustment_derived_effect

    assert @reviewed_writers["apps/backfill_core/lib/backfill/ledger/balance_adjustment.ex"] ==
             :non_claimed_resource_command_derived_effect
  end

  test "importer connector extension matcher automation tombstone and test harness non-claims are explicit" do
    production =
      Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex"))
      |> Enum.map_join("\n", &File.read!/1)

    assert production =~ "Backfill.Policies.Engine"
    assert production =~ "FxRevaluationReversalWorker"
    assert production =~ "BalanceAdjustment"
    refute production =~ "defmodule Backfill.Importers.JournalEntry"
    refute production =~ "defmodule Backfill.Connectors.JournalEntryWriter"
    refute production =~ "defmodule Backfill.Extensions.JournalEntryWriter"
    refute production =~ "defmodule Backfill.BankMatcher.JournalEntryWriter"

    test_adapter = source("apps/backfill_core/lib/backfill/testing/step_adapter.ex")
    assert test_adapter =~ "JournalEntryWorkflow.create"
    assert test_adapter =~ "Backfill.Testing.StepAdapter"
  end

  test "REST retry identity plus LiveView signed recovery are mandatory" do
    controller =
      source("apps/backfill_app/lib/backfill_web/controllers/api/journal_entries/controller.ex")

    form = source("apps/backfill_app/lib/backfill_web/live/ledger_explorer_live/entry_form.ex")
    live = source("apps/backfill_app/lib/backfill_web/live/ledger_explorer_live.ex")
    views = source("apps/backfill_app/lib/backfill_web/live/ledger_explorer_live/views.ex")

    assert controller =~ "idempotency-key"
    assert form =~ "TokenSalts.salt!(:journal_entry_form_command)"
    assert form =~ "Phoenix.Token.verify"
    assert form =~ ~s|"form_state_digest"|
    assert form =~ ~s|"expected_base"|
    assert form =~ "secure_digest_match?"
    assert form =~ "verify_form_command(socket, all_params"
    assert form =~ "handle_recover_form"
    assert live =~ ~s|handle_event("recover",|
    assert views =~ ~s|attr(:recover_event, :string, default: "recover")|
    assert views =~ ~s|phx-auto-recover={@recover_event}|
    assert views =~ ~S|name={"lines[#{index}][line_ref]"}|
  end

  defp files_matching(regex) do
    Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex"))
    |> Enum.filter(&(File.read!(&1) =~ regex))
    |> Enum.map(&Path.relative_to(&1, @root))
  end

  defp source(relative), do: File.read!(Path.join(@root, relative))
end

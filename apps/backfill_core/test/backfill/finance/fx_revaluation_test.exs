# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.FxRevaluationTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  @moduletag sandbox_isolation: "SERIALIZABLE"

  alias Ash.Resource.Info, as: ResourceInfo
  alias Backfill.AccountsFixtures
  alias Backfill.ApiClients
  alias Backfill.Domains.{Banking, Finance, Ledger, Platform}
  alias Backfill.Finance.{FxExposures, FxRevaluation, FxRevaluationOperator}
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Money.CurrencyCapability
  alias Backfill.Notifiers.AuditNotifier
  alias Backfill.Resources.Finance.{FxRevaluationRequest, JournalEntry}
  alias Backfill.Tenants
  alias Backfill.Workers.FxRevaluationReversalWorker

  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures

  setup do
    tenant = tenant_fixture(%{functional_currency: "USD", with_default_chart: true})
    enable_multi_currency!(tenant.id)
    tenant = Tenants.get_tenant!(tenant.id)
    accounts = Ledger.list_canonical_accounts!(authorize?: false, tenant: tenant.id)
    client = api_client_fixture(%{tenant: tenant})
    {:ok, operator} = FxRevaluationOperator.authenticate(client.token, tenant.id)

    {:ok,
     tenant: tenant,
     accounts: Map.new(accounts, &{&1.slot, &1}),
     client: client,
     operator: operator,
     command_key: "fx-test-#{System.unique_integer([:positive])}"}
  end

  test "preview reconciles AR, AP, and foreign bank exposures while excluding non-monetary accounts",
       %{tenant: tenant, accounts: accounts} do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-eur", "EUR")

    post_foreign_balance!(
      tenant.id,
      accounts["ap"],
      accounts["expense"],
      "bill-eur",
      "EUR",
      :credit
    )

    Banking.create_bank_account!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: "bank-eur",
        institution_name: "Test Bank",
        name: "EUR Account",
        account_type: "checking",
        currency: "EUR",
        gl_account_id: accounts["bank"].id
      },
      authorize?: false,
      tenant: tenant.id
    )

    post_foreign_balance!(
      tenant.id,
      accounts["bank"],
      accounts["owner_equity"],
      "bank-eur",
      "EUR"
    )

    post_foreign_balance!(
      tenant.id,
      accounts["inventory"],
      accounts["owner_equity"],
      "inventory-eur",
      "EUR"
    )

    rate!(tenant.id, "EUR", "USD", "1.20")

    assert {:ok, preview} = FxRevaluation.preview(tenant.id, ~D[2026-07-31])
    assert preview.unresolved == []

    assert Enum.sort(Enum.map(preview.resolved, & &1.exposure_type)) ==
             [:accounts_payable, :accounts_receivable, :bank]

    refute Enum.any?(preview.resolved, &(&1.account_id == accounts["inventory"].id))

    ar = Enum.find(preview.resolved, &(&1.exposure_type == :accounts_receivable))
    assert Decimal.equal?(ar.native_balance, "1000.00")
    assert Decimal.equal?(ar.functional_carrying_amount, "1100.00")
    assert Decimal.equal?(ar.remeasured_functional_amount, "1200.00")
    assert Decimal.equal?(ar.adjustment_amount, "100.00")

    ap = Enum.find(preview.resolved, &(&1.exposure_type == :accounts_payable))
    assert Decimal.equal?(ap.native_balance, "-1000.00")
    assert Decimal.equal?(ap.adjustment_amount, "-100.00")
  end

  test "canonical workflow posts idempotently, rejects changed authority, and reverses exactly",
       %{tenant: tenant, accounts: accounts, operator: operator, command_key: command_key} do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-post", "EUR")
    rate!(tenant.id, "EUR", "USD", "1.20")

    test_pid = self()

    enqueue = fn args, scheduled_at ->
      send(test_pid, {:reversal_job, args, scheduled_at})
      {:ok, %{id: Ecto.UUID.generate(), scheduled: true}}
    end

    assert {:ok, result} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert [run] = result.posted
    assert run.status == :posted
    assert run.reversal_date == ~D[2026-08-01]

    entry =
      run.journal_entry_id
      |> Ledger.read_one_journal_entry!(authorize?: false, tenant: tenant.id)
      |> Ash.load!(:lines, tenant: tenant.id)

    assert entry.status == :posted
    assert length(entry.lines) == 2

    exposure_line = Enum.find(entry.lines, &(&1.account_id == accounts["ar"].id))
    gain_line = Enum.find(entry.lines, &(&1.account_id == accounts["unrealized_fx_gain"].id))
    assert exposure_line.valuation_basis == :closing
    assert Decimal.equal?(exposure_line.functional_debit_amount, "100.00")
    assert Decimal.equal?(gain_line.functional_credit_amount, "100.00")

    assert {:ok, rerun} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert rerun.posted == []
    assert [unchanged] = rerun.unchanged
    assert unchanged.id == run.id
    assert length(Ledger.list_fx_revaluation_runs!(authorize?: false, tenant: tenant.id)) == 1

    rate!(tenant.id, "EUR", "USD", "1.25", "closing-rate-2")

    assert {:error, %{type: :fx_revaluation_authority_drift}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert_received {:reversal_job, reversal_args, scheduled_at}
    assert scheduled_at == ~U[2026-08-01 00:05:00Z]
    job = %Oban.Job{args: reversal_args}

    assert :ok = FxRevaluationReversalWorker.perform(job)
    assert :ok = FxRevaluationReversalWorker.perform(job)

    reversed =
      Ledger.get_fx_revaluation_run!(run.id, authorize?: false, tenant: tenant.id)

    assert reversed.status == :reversed

    reversal =
      reversed.reversal_journal_entry_id
      |> Ledger.read_one_journal_entry!(authorize?: false, tenant: tenant.id)
      |> Ash.load!(:lines, tenant: tenant.id)

    original =
      reversed.journal_entry_id
      |> Ledger.read_one_journal_entry!(authorize?: false, tenant: tenant.id)
      |> Ash.load!(:lines, tenant: tenant.id)

    Repo.with_tenant(tenant.id, fn ->
      assert Repo.aggregate(
               from(entry in Backfill.Resources.Finance.JournalEntry,
                 where: entry.tenant_id == ^tenant.id and entry.reverses_entry_id == ^original.id
               ),
               :count
             ) == 1
    end)

    assert reversal.entry_date == ~D[2026-08-01]

    reversed_balance =
      AccountBalance.balance_as_of_by_id(
        tenant.id,
        accounts["ar"].id,
        ~D[2026-08-01]
      )

    assert Decimal.equal?(reversed_balance.balance, "1100.00")

    Enum.each(original.lines, fn original_line ->
      reversal_line = Enum.find(reversal.lines, &(&1.line_number == original_line.line_number))
      assert reversal_line.exchange_rate == original_line.exchange_rate
      assert reversal_line.exchange_rate_metadata == original_line.exchange_rate_metadata
      assert reversal_line.metadata == original_line.metadata
      assert reversal_line.functional_debit_amount == original_line.functional_credit_amount
      assert reversal_line.functional_credit_amount == original_line.functional_debit_amount
    end)

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        entry_date: ~D[2026-08-02],
        status: :posted,
        currency: "EUR",
        primary_transaction_currency: "EUR",
        functional_currency: "USD",
        currency_schema_version: 1,
        currency_conversion_status: :complete,
        lines: [
          line(tenant.id, accounts["cash"].id, 1, :debit, "1000.00", "1300.00", "inv-post"),
          line(tenant.id, accounts["ar"].id, 2, :credit, "1000.00", "1100.00", "inv-post"),
          functional_line(tenant.id, accounts["realized_fx_gain"].id, 3, :credit, "200.00")
        ]
      },
      authorize?: false,
      tenant: tenant.id
    )

    assert FxExposures.list(tenant.id, ~D[2026-08-02], "USD") == []
  end

  test "posts AP remeasurement losses to the explicit unrealized loss slot", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(
      tenant.id,
      accounts["ap"],
      accounts["expense"],
      "bill-loss",
      "EUR",
      :credit
    )

    rate!(tenant.id, "EUR", "USD", "1.20")

    enqueue = fn _args, _scheduled_at -> {:ok, %{id: Ecto.UUID.generate(), scheduled: true}} end

    assert {:ok, result} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert [run] = result.posted

    entry =
      run.journal_entry_id
      |> Ledger.read_one_journal_entry!(authorize?: false, tenant: tenant.id)
      |> Ash.load!(:lines, tenant: tenant.id)

    loss = Enum.find(entry.lines, &(&1.account_id == accounts["unrealized_fx_loss"].id))
    assert Decimal.equal?(loss.functional_debit_amount, "100.00")
  end

  test "preview handles multiple currencies and no-change closing rates", %{
    tenant: tenant,
    accounts: accounts
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-eur-flat", "EUR")

    post_foreign_balance!(
      tenant.id,
      accounts["ar"],
      accounts["revenue"],
      "inv-jpy",
      "JPY",
      :debit,
      "1000",
      "9.00"
    )

    rate!(tenant.id, "EUR", "USD", "1.10")
    rate!(tenant.id, "JPY", "USD", "0.010")

    assert {:ok, preview} = FxRevaluation.preview(tenant.id, ~D[2026-07-31])
    assert Enum.sort(Enum.map(preview.resolved, & &1.transaction_currency)) == ["EUR", "JPY"]

    eur = Enum.find(preview.resolved, &(&1.transaction_currency == "EUR"))
    jpy = Enum.find(preview.resolved, &(&1.transaction_currency == "JPY"))
    assert Decimal.equal?(eur.adjustment_amount, "0.00")
    assert Decimal.equal?(jpy.remeasured_functional_amount, "10.00")
    assert Decimal.equal?(jpy.adjustment_amount, "1.00")
  end

  test "missing closing rates remain visible and a closed period blocks posting", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-missing", "EUR")

    assert {:ok, preview} = FxRevaluation.preview(tenant.id, ~D[2026-07-31])
    assert [%{status: :unresolved, error: :rate_unavailable}] = preview.unresolved

    {:ok, closed_tenant} =
      Tenants.set_closing_date(tenant, %{books_closed_through: ~D[2026-07-31]})

    assert {:error, %{type: :period_closed}} =
             post_fx(closed_tenant.id, ~D[2026-07-31], operator, command_key)
  end

  test "requires an exact closing rate for the period end", %{
    tenant: tenant,
    accounts: accounts
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-stale", "EUR")
    rate_on!(tenant.id, ~D[2026-07-30], "EUR", "USD", "1.20", "prior-day-closing")

    assert {:ok, preview} = FxRevaluation.preview(tenant.id, ~D[2026-07-31])
    assert [%{status: :unresolved, error: :stale_rate}] = preview.unresolved
  end

  test "schedules a mid-month revaluation reversal on the following day", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-mid", "EUR")
    rate_on!(tenant.id, ~D[2026-07-15], "EUR", "USD", "1.20", "mid-month-closing")
    test_pid = self()

    enqueue = fn args, scheduled_at ->
      send(test_pid, {:reversal_job, args, scheduled_at})
      {:ok, %{id: Ecto.UUID.generate(), scheduled: true}}
    end

    assert {:ok, %{posted: [run]}} =
             post_fx(tenant.id, ~D[2026-07-15], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert run.reversal_date == ~D[2026-07-16]
    assert_receive {:reversal_job, %{"reversal_date" => "2026-07-16"}, scheduled_at}
    assert scheduled_at == ~U[2026-07-16 00:05:00Z]
  end

  test "keeps approval-mode revaluations pending until the journal entry posts", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    tenant =
      Platform.update_tenant_admin_settings!(
        tenant,
        %{posting_mode: :require_approval},
        authorize?: false,
        tenant: tenant.id
      )

    post_foreign_balance!(
      tenant.id,
      accounts["ar"],
      accounts["revenue"],
      "inv-approval",
      "EUR"
    )

    rate!(tenant.id, "EUR", "USD", "1.20")
    enqueue = fn _args, _scheduled_at -> flunk("draft revaluation must not enqueue") end

    assert {:ok, %{posted: [], pending_approval: [run], failed: []}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert run.status == :pending_approval

    entry =
      Ledger.read_one_journal_entry!(run.journal_entry_id,
        authorize?: false,
        tenant: tenant.id
      )

    assert entry.status == :draft

    {_, _, _, reviewer} = AccountsFixtures.admin_fixture(%{tenant: tenant})
    assert {:error, :unsupported_workflow} = PolicyJournalApproval.review(reviewer, entry.id)

    assert {:error, :unsupported_workflow} =
             PolicyJournalApproval.approve(reviewer, entry.id, "unreviewed")

    assert Ledger.read_one_journal_entry!(entry.id, authorize?: false, tenant: tenant.id).status ==
             :draft

    assert [%{status: :pending_approval}] =
             Ledger.list_fx_revaluation_runs!(authorize?: false, tenant: tenant.id)

    refute_enqueued(worker: FxRevaluationReversalWorker, args: %{tenant_id: tenant.id})
  end

  test "rolls back the occurrence when reversal scheduling fails", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-queue", "EUR")
    rate!(tenant.id, "EUR", "USD", "1.20")
    enqueue = fn _args, _scheduled_at -> {:error, :queue_unavailable} end

    assert {:error, %{type: :fx_revaluation_write_failed}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert Ledger.list_fx_revaluation_runs!(authorize?: false, tenant: tenant.id) == []

    Repo.with_tenant(tenant.id, fn ->
      assert Repo.aggregate(
               from(version in Backfill.Resources.CanonicalVersion,
                 where:
                   version.tenant_id == ^tenant.id and version.document_type == "fx_revaluation"
               ),
               :count
             ) == 0
    end)
  end

  test "requires a live tenant-bound credential and rejects forged operator structs", %{
    tenant: tenant,
    client: client,
    operator: operator,
    command_key: command_key
  } do
    assert {:error, %{type: :fx_revaluation_operator_required}} =
             FxRevaluation.post(tenant.id, ~D[2026-07-31], command_key: command_key)

    forged = %{operator | credential_proof: :crypto.strong_rand_bytes(32)}

    assert {:error, %{type: :fx_revaluation_operator_credential_invalid}} =
             post_fx(tenant.id, ~D[2026-07-31], forged, command_key)

    Repo.with_tenant(tenant.id, fn ->
      assert Repo.aggregate(FxRevaluationRequest, :count, :id) == 0
    end)

    restricted = api_client_fixture(%{tenant: tenant, scopes: ["finance:read"]})

    assert {:error, %{type: :fx_revaluation_operator_forbidden}} =
             FxRevaluationOperator.authenticate(restricted.token, tenant.id)

    other_tenant = tenant_fixture()
    other_client = api_client_fixture(%{tenant: other_tenant})

    assert {:error, %{type: :fx_revaluation_operator_tenant_mismatch}} =
             FxRevaluationOperator.authenticate(other_client.token, tenant.id)

    assert {:ok, _revoked} = ApiClients.revoke_api_client(client)

    assert {:error, %{type: :fx_revaluation_operator_credential_invalid}} =
             FxRevaluationOperator.authenticate(client.token, tenant.id)
  end

  test "persists operator approval and exact input/output evidence without bearer material", %{
    tenant: tenant,
    accounts: accounts,
    client: client,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-evidence", "EUR")
    rate!(tenant.id, "EUR", "USD", "1.20")

    enqueue = fn _args, _scheduled_at -> {:ok, %{id: Ecto.UUID.generate()}} end

    assert {:ok, %{request: request, posted: [run]}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue,
               release_digest: "sha256:fx-evidence-release"
             )

    assert request.status == :completed
    assert request.api_client_id == client.id
    assert request.api_client_name == client.name
    assert request.api_client_scopes == Enum.sort(client.scopes)
    assert request.release_digest == "sha256:fx-evidence-release"
    assert request.requested_at == request.approved_at
    assert is_binary(request.command_digest)
    assert is_binary(request.config_digest)
    assert is_binary(request.authority_digest)
    assert is_binary(request.output_digest)
    assert request.source_evidence["operator"]["api_client_id"] == client.id
    assert request.source_evidence["period_end"] == "2026-07-31"

    assert [item] = request.source_evidence["items"]
    assert item["run_id"] == run.id
    assert item["source_evidence"]["account"]["id"] == accounts["ar"].id
    assert [_source_row] = item["source_evidence"]["source_rows"]
    assert [_rate_row] = item["source_evidence"]["rate_records"]
    assert item["generated_entry_digest"] == run.generated_entry_digest
    assert run.request_id == request.id
    assert run.authority_digest == item["authority_digest"]
    assert run.reversal_evidence_digest

    assert [effect] = request.output_evidence["effects"]
    assert effect["run_id"] == run.id
    assert effect["journal_entry_id"] == run.journal_entry_id
    assert effect["reversal_evidence"]["request_id"] == request.id

    persisted =
      Repo.with_tenant(tenant.id, fn -> Repo.get!(FxRevaluationRequest, request.id) end)

    serialized =
      Jason.encode!(%{source: persisted.source_evidence, output: persisted.output_evidence})

    refute serialized =~ client.token
    refute serialized =~ Base.encode16(client.token_hash, case: :lower)
    refute serialized =~ "token_hash"

    columns =
      Repo.query!(
        "SELECT column_name FROM information_schema.columns WHERE table_name = 'finance_fx_revaluation_requests' ORDER BY column_name",
        []
      ).rows
      |> List.flatten()

    refute Enum.any?(columns, &String.contains?(&1, "token"))

    assert AuditNotifier in ResourceInfo.notifiers(FxRevaluationRequest)

    request_audits =
      Enum.filter(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
        job.args["resource_id"] == request.id
      end)

    assert [%{args: audit_args}] = request_audits
    assert audit_args["action"] == "fx_revaluation_request.approve"
    assert audit_args["actor_type"] == "api_client"
    assert audit_args["actor_id"] == client.id
    assert audit_args["actor_label"] == client.name
  end

  test "rate and source-balance races preserve approval but roll back every financial effect", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-race", "EUR")
    rate!(tenant.id, "EUR", "USD", "1.20")

    rate_tamper = fn _request ->
      rate!(tenant.id, "EUR", "USD", "1.25", "changed-after-approval")
      :ok
    end

    assert {:error, %{type: :fx_revaluation_authority_drift}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               before_persist_fun: rate_tamper
             )

    assert [%{status: :approved}] =
             Ledger.list_fx_revaluation_requests!(authorize?: false, tenant: tenant.id)

    assert_no_fx_effects(tenant.id)

    balance_key = command_key <> "-balance"

    balance_tamper = fn _request ->
      post_foreign_balance!(
        tenant.id,
        accounts["ar"],
        accounts["revenue"],
        "inv-race",
        "EUR",
        :debit,
        "10.00",
        "11.00"
      )

      :ok
    end

    assert {:error, %{type: :fx_revaluation_authority_drift}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, balance_key,
               before_persist_fun: balance_tamper
             )

    assert_no_fx_effects(tenant.id)
  end

  test "period-close and rolling-release races fail before canonical or GL effects", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-close", "EUR")
    rate!(tenant.id, "EUR", "USD", "1.20")

    close_period = fn _request ->
      {:ok, _tenant} =
        Tenants.set_closing_date(tenant, %{books_closed_through: ~D[2026-07-31]})

      :ok
    end

    assert {:error, %{type: :period_closed}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               before_persist_fun: close_period
             )

    assert_no_fx_effects(tenant.id)

    {:ok, _reopened} = Tenants.set_closing_date(tenant, %{books_closed_through: nil})
    previous_release = System.get_env("BACKFILL_RELEASE_DIGEST")
    System.put_env("BACKFILL_RELEASE_DIGEST", "sha256:fx-release-one")

    on_exit(fn ->
      if previous_release,
        do: System.put_env("BACKFILL_RELEASE_DIGEST", previous_release),
        else: System.delete_env("BACKFILL_RELEASE_DIGEST")
    end)

    drift_release = fn _request ->
      System.put_env("BACKFILL_RELEASE_DIGEST", "sha256:fx-release-two")
      :ok
    end

    assert {:error, %{type: :fx_revaluation_authority_drift, changed_fields: changed}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key <> "-release",
               before_persist_fun: drift_release
             )

    assert :release_digest in changed
    assert_no_fx_effects(tenant.id)
  end

  test "request RLS and reversal causation reject cross-tenant and tampered replay", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-cause", "EUR")
    rate!(tenant.id, "EUR", "USD", "1.20")
    test_pid = self()

    enqueue = fn args, scheduled_at ->
      send(test_pid, {:reversal_job, args, scheduled_at})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    assert {:ok, %{request: request, posted: [run]}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert_received {:reversal_job, args, ~U[2026-08-01 00:05:00Z]}
    other_tenant = tenant_fixture()

    with_rls_role(fn ->
      Repo.with_tenant(other_tenant.id, fn ->
        refute Repo.get(FxRevaluationRequest, request.id)
      end)

      Repo.with_tenant(tenant.id, fn ->
        assert Repo.get!(FxRevaluationRequest, request.id).tenant_id == tenant.id
      end)
    end)

    tampered_source = Map.put(request.source_evidence, "tenant_id", other_tenant.id)

    Repo.with_tenant(tenant.id, fn ->
      assert {1, _} =
               Repo.update_all(
                 from(saved_request in FxRevaluationRequest,
                   where: saved_request.id == ^request.id
                 ),
                 set: [source_evidence: tampered_source]
               )
    end)

    assert {:error, %{type: :fx_revaluation_request_evidence_mismatch}} =
             FxRevaluationReversalWorker.perform(%Oban.Job{args: args})

    Repo.with_tenant(tenant.id, fn ->
      assert {1, _} =
               Repo.update_all(
                 from(saved_request in FxRevaluationRequest,
                   where: saved_request.id == ^request.id
                 ),
                 set: [source_evidence: request.source_evidence]
               )
    end)

    tampered = Map.put(args, "request_authority_digest", String.duplicate("0", 64))

    assert {:error, %{type: :fx_revaluation_reversal_causation_mismatch}} =
             FxRevaluationReversalWorker.perform(%Oban.Job{args: tampered})

    assert Ledger.get_fx_revaluation_run!(run.id, authorize?: false, tenant: tenant.id).status ==
             :posted

    Repo.with_tenant(tenant.id, fn ->
      assert Repo.aggregate(
               from(entry in JournalEntry,
                 where:
                   entry.tenant_id == ^tenant.id and
                     entry.reverses_entry_id == ^run.journal_entry_id
               ),
               :count
             ) == 0
    end)

    wrong_tenant = Map.put(args, "tenant_id", other_tenant.id)

    assert {:error, %{type: :fx_revaluation_request_missing}} =
             FxRevaluationReversalWorker.perform(%Oban.Job{args: wrong_tenant})

    assert :ok = FxRevaluationReversalWorker.perform(%Oban.Job{args: args})
    assert :ok = FxRevaluationReversalWorker.perform(%Oban.Job{args: args})

    Repo.with_tenant(tenant.id, fn ->
      assert Repo.aggregate(
               from(entry in JournalEntry,
                 where:
                   entry.tenant_id == ^tenant.id and
                     entry.reverses_entry_id == ^run.journal_entry_id
               ),
               :count
             ) == 1
    end)
  end

  test "a closed reversal period leaves the originating run and journal posted", %{
    tenant: tenant,
    accounts: accounts,
    operator: operator,
    command_key: command_key
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-rev-close", "EUR")
    rate!(tenant.id, "EUR", "USD", "1.20")
    test_pid = self()

    enqueue = fn args, _scheduled_at ->
      send(test_pid, {:reversal_args, args})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    assert {:ok, %{posted: [run]}} =
             post_fx(tenant.id, ~D[2026-07-31], operator, command_key,
               reversal_enqueue_fun: enqueue
             )

    assert_received {:reversal_args, args}
    {:ok, _tenant} = Tenants.set_closing_date(tenant, %{books_closed_through: ~D[2026-08-01]})

    assert {:error, %{type: :period_closed}} =
             FxRevaluationReversalWorker.perform(%Oban.Job{args: args})

    persisted_run = Ledger.get_fx_revaluation_run!(run.id, authorize?: false, tenant: tenant.id)

    original =
      Ledger.read_one_journal_entry!(run.journal_entry_id, authorize?: false, tenant: tenant.id)

    assert persisted_run.status == :posted
    assert original.status == :posted
    assert persisted_run.reversal_journal_entry_id == nil
  end

  test "exposure query reconciles a partial settlement and clears after final settlement", %{
    tenant: tenant,
    accounts: accounts
  } do
    post_foreign_balance!(tenant.id, accounts["ar"], accounts["revenue"], "inv-settled", "EUR")

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        entry_date: ~D[2026-07-20],
        status: :posted,
        currency: "EUR",
        primary_transaction_currency: "EUR",
        functional_currency: "USD",
        currency_schema_version: 1,
        currency_conversion_status: :complete,
        lines: [
          line(tenant.id, accounts["cash"].id, 1, :debit, "400.00", "480.00", "inv-settled"),
          line(tenant.id, accounts["ar"].id, 2, :credit, "400.00", "440.00", "inv-settled"),
          functional_line(tenant.id, accounts["realized_fx_gain"].id, 3, :credit, "40.00")
        ]
      },
      authorize?: false,
      tenant: tenant.id
    )

    assert [partial] = FxExposures.list(tenant.id, ~D[2026-07-31], "USD")
    assert Decimal.equal?(partial.native_balance, "600.00")
    assert Decimal.equal?(partial.functional_carrying_amount, "660.00")

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        entry_date: ~D[2026-07-25],
        status: :posted,
        currency: "EUR",
        primary_transaction_currency: "EUR",
        functional_currency: "USD",
        currency_schema_version: 1,
        currency_conversion_status: :complete,
        lines: [
          line(tenant.id, accounts["cash"].id, 1, :debit, "600.00", "720.00", "inv-settled"),
          line(tenant.id, accounts["ar"].id, 2, :credit, "600.00", "660.00", "inv-settled"),
          functional_line(tenant.id, accounts["realized_fx_gain"].id, 3, :credit, "60.00")
        ]
      },
      authorize?: false,
      tenant: tenant.id
    )

    assert FxExposures.list(tenant.id, ~D[2026-07-31], "USD") == []
  end

  defp post_foreign_balance!(
         tenant_id,
         monetary,
         offset,
         reference,
         currency,
         side \\ :debit,
         native \\ "1000.00",
         functional \\ "1100.00"
       ) do
    opposite = if side == :debit, do: :credit, else: :debit

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        entry_date: ~D[2026-07-10],
        status: :posted,
        currency: currency,
        primary_transaction_currency: currency,
        functional_currency: "USD",
        currency_schema_version: 1,
        currency_conversion_status: :complete,
        lines: [
          line(tenant_id, monetary.id, 1, side, native, functional, reference, currency),
          line(tenant_id, offset.id, 2, opposite, native, functional, reference, currency)
        ]
      },
      authorize?: false,
      tenant: tenant_id
    )
  end

  defp post_fx(tenant_id, period_end, operator, command_key, opts \\ []) do
    FxRevaluation.post(
      tenant_id,
      period_end,
      Keyword.merge([operator: operator, command_key: command_key], opts)
    )
  end

  defp assert_no_fx_effects(tenant_id) do
    assert Ledger.list_fx_revaluation_runs!(authorize?: false, tenant: tenant_id) == []

    Repo.with_tenant(tenant_id, fn ->
      assert Repo.aggregate(
               from(version in Backfill.Resources.CanonicalVersion,
                 where:
                   version.tenant_id == ^tenant_id and version.document_type == "fx_revaluation"
               ),
               :count
             ) == 0
    end)

    Repo.with_tenant(tenant_id, fn ->
      assert Repo.aggregate(
               from(entry in JournalEntry,
                 where: entry.tenant_id == ^tenant_id and entry.source_system == "fx_revaluation"
               ),
               :count
             ) == 0
    end)
  end

  defp line(
         tenant_id,
         account_id,
         line_number,
         side,
         native,
         functional,
         reference,
         currency \\ "EUR"
       ) do
    %{
      tenant_id: tenant_id,
      account_id: account_id,
      line_number: line_number,
      transaction_currency: currency,
      functional_currency: "USD",
      exchange_rate: Decimal.new("1.10"),
      exchange_rate_date: ~D[2026-07-10],
      exchange_rate_source: "original",
      valuation_basis: :historical,
      dimensions: %{"exposure_reference" => reference}
    }
    |> put_side(side, Decimal.new(native), Decimal.new(functional))
  end

  defp functional_line(tenant_id, account_id, line_number, side, amount) do
    %{
      tenant_id: tenant_id,
      account_id: account_id,
      line_number: line_number,
      transaction_currency: "USD",
      functional_currency: "USD",
      exchange_rate: Decimal.new(1),
      exchange_rate_source: "not_required",
      valuation_basis: :functional_residual
    }
    |> put_side(side, Decimal.new(amount), Decimal.new(amount))
  end

  defp put_side(line, :debit, native, functional) do
    Map.merge(line, %{
      debit_amount: native,
      transaction_debit_amount: native,
      functional_debit_amount: functional
    })
  end

  defp put_side(line, :credit, native, functional) do
    Map.merge(line, %{
      credit_amount: native,
      transaction_credit_amount: native,
      functional_credit_amount: functional
    })
  end

  defp rate!(tenant_id, from, to, rate, reference \\ "closing-rate-1") do
    rate_on!(tenant_id, ~D[2026-07-31], from, to, rate, reference)
  end

  defp rate_on!(tenant_id, date, from, to, rate, reference) do
    Finance.create_exchange_rate!(
      %{
        tenant_id: tenant_id,
        rate_date: date,
        from_currency: from,
        to_currency: to,
        rate: Decimal.new(rate),
        rate_type: :closing,
        source: "manual",
        source_reference: reference,
        observed_at: DateTime.utc_now()
      },
      authorize?: false,
      tenant: tenant_id
    )
  end

  defp enable_multi_currency!(tenant_id) do
    Enum.each([:foreign_documents, :foreign_posting, :multi_currency], fn capability ->
      {:ok, _tenant} = CurrencyCapability.transition(tenant_id, capability)
    end)
  end
end

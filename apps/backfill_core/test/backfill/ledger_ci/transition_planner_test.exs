# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.LedgerCI.TransitionPlannerTest do
  use ExUnit.Case, async: true

  alias Backfill.LedgerCI.TransitionPlanner

  defmodule Policy do
    def execute(version, config) do
      case config[:outcome] do
        :no_lines ->
          {:ok, :no_lines}

        {:error, reason} ->
          {:error, reason}

        _other ->
          amount = version.total_amount || Decimal.new("100.00")

          {:ok,
           %{
             entry: %{entry_date: version.document_date, functional_currency: "USD"},
             lines: [
               %{
                 account_id: config.account_ids.cash,
                 debit_amount: amount,
                 credit_amount: nil,
                 functional_currency: "USD",
                 transaction_currency: "USD",
                 transaction_debit_amount: amount,
                 transaction_credit_amount: nil,
                 functional_debit_amount: amount,
                 functional_credit_amount: nil,
                 valuation_basis: :current,
                 dimensions: %{"department" => "engineering"}
               },
               %{
                 account_id: config.account_ids.revenue,
                 debit_amount: nil,
                 credit_amount: amount,
                 functional_currency: "USD",
                 transaction_currency: "USD",
                 transaction_debit_amount: nil,
                 transaction_credit_amount: amount,
                 functional_debit_amount: nil,
                 functional_credit_amount: amount,
                 valuation_basis: :current,
                 dimensions: %{"department" => "engineering"}
               }
             ]
           }}
      end
    end
  end

  @tenant_id "10000000-0000-0000-0000-000000000001"
  @document_id "20000000-0000-0000-0000-000000000001"
  @v1_id "30000000-0000-0000-0000-000000000001"
  @v2_id "30000000-0000-0000-0000-000000000002"
  @v3_id "30000000-0000-0000-0000-000000000003"
  @policy_id "40000000-0000-0000-0000-000000000001"
  @cash_id "50000000-0000-0000-0000-000000000001"
  @revenue_id "50000000-0000-0000-0000-000000000002"
  @run1_id "60000000-0000-0000-0000-000000000001"
  @run2_id "60000000-0000-0000-0000-000000000002"
  @entry1_id "70000000-0000-0000-0000-000000000001"
  @entry2_id "70000000-0000-0000-0000-000000000002"
  @entry3_id "70000000-0000-0000-0000-000000000003"

  test "creates a stable posted replacement and records its semantic dependencies" do
    assert {:ok, first} = plan(version(@v1_id), bundle(), [], [])
    assert {:ok, second} = plan(version(@v1_id), bundle(), [], [])

    assert first == second
    assert first.status == :planned
    assert [%{role: :replacement, status: :posted}] = first.entries_created
    assert [%{outcome: :completed, document_version_id: @v1_id}] = first.policy_outcomes
    assert first.semantic_hash =~ ~r/^[0-9a-f]{64}$/
    assert first.read_set_fingerprint =~ ~r/^[0-9a-f]{64}$/
    assert first.semantic_read_set["account_ids"] == [@cash_id, @revenue_id]

    assert first.semantic_read_set["versions"] |> hd() |> Map.fetch!("payload_hash") ==
             "hash-#{@v1_id}"

    assert first.semantic_read_set["period_locks"] == [
             %{books_closed_through: ~D[2026-05-31], closing_date_enforcement: :strict}
           ]

    assert [policy_dependency] = first.semantic_read_set["policies"]
    assert policy_dependency["priority"] == 100
    refute policy_dependency["exclusive"]
  end

  test "an exact completed version is idempotent" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)
    entry = entry(@entry1_id, run, :posted, "100.00")

    assert {:ok, result} = plan(version(@v1_id), bundle(), [run], [entry])
    assert result.entries_created == []
    assert [%{outcome: :already_processed}] = result.policy_outcomes
    assert length(result.resulting_active_ledger_state) == 1
  end

  test "supersedes an existing draft before creating the replacement" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)
    entry = entry(@entry1_id, run, :draft, "100.00")

    assert {:ok, result} = plan(version(@v2_id), bundle(), [run], [entry])

    assert [superseded_ref] = result.entries_superseded
    assert superseded_ref["id"] == @entry1_id
    assert Enum.any?(result.run_transitions, &(&1.to == :superseded))
    assert [%{role: :replacement, status: :posted}] = result.entries_created
    refute Enum.any?(result.resulting_active_ledger_state, &(&1.id == @entry1_id))
  end

  test "auto-post reverses the old posted entry and creates a posted replacement" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)
    entry = entry(@entry1_id, run, :posted, "100.00")

    assert {:ok, result} =
             plan(version(@v2_id, total_amount: "150.00"), bundle(), [run], [entry])

    assert [reversed_ref] = result.entries_reversed
    assert reversed_ref["id"] == @entry1_id

    assert [replacement, reversal] = Enum.sort_by(result.entries_created, & &1.role)
    assert replacement.role == :replacement
    assert replacement.status == :posted
    assert reversal.role == :reversal
    assert reversal.status == :posted
    assert reversal.reversal_of.document_version_id == @v1_id

    debit = Enum.find(reversal.lines, & &1.debit_amount)
    credit = Enum.find(reversal.lines, & &1.credit_amount)
    assert Decimal.equal?(debit.debit_amount, "100.00")
    assert debit.account_id == @revenue_id
    assert Decimal.equal?(credit.credit_amount, "100.00")
    assert credit.account_id == @cash_id

    original = Enum.find(result.resulting_entries, &(&1.id == @entry1_id))
    assert original.status == :reversed
  end

  test "an unchanged journal follows its reversal out of a closed period" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)

    # Post in an open period first, so the entry has the values a policy stores.
    assert {:ok, %{entries_created: [posted]}} = plan(version(@v1_id), bundle(), [], [])

    original =
      @entry1_id
      |> entry(run, :posted, "100.00", nil, entry_date: ~D[2026-05-15])
      |> Map.merge(Map.take(posted, [:lines, :currency_conversion_status]))

    may = [document_date: ~D[2026-05-15]]
    settled = version(@v2_id, may)

    assert {:ok, result} = plan(settled, bundle(), [run], [original])
    assert Enum.map(result.entries_created, & &1.entry_date) == [~D[2026-06-01], ~D[2026-06-01]]

    # Dates may arrive as ISO strings.
    text = %{settled | document_date: "2026-05-15", effective_date: "2026-05-15"}
    assert {:ok, result} = plan(text, bundle(), [run], [original])
    assert Enum.map(result.entries_created, & &1.entry_date) == [~D[2026-06-01], ~D[2026-06-01]]

    # A reversal can only come from the planned version. Chains get a full review.
    restored = version(@v3_id, [parent_version_id: @v2_id] ++ may)
    bundles = %{@v2_id => [bundle(outcome: :no_lines)], @v3_id => [bundle()]}

    assert {:ok, %{status: :requires_expanded_review, entries_created: []} = chain} =
             plan([settled, restored], bundles, [run], [original])

    assert Enum.any?(chain.escalations, &(inspect(&1) =~ "dependent_version_chain"))
  end

  test "a correction keeps an earlier run linked to its reversal" do
    first_run =
      @run1_id |> run(@v1_id, :reversed, @entry1_id) |> Map.put(:reversal_entry_id, @entry2_id)

    original = entry(@entry1_id, first_run, :reversed, "100.00")

    reversal =
      @entry2_id
      |> entry(first_run, :posted, "100.00")
      |> Map.put(:reverses_entry_id, @entry1_id)

    assert {:ok, result} =
             plan(version(@v2_id), bundle(), [first_run], [original, reversal])

    assert %{status: :passed} =
             Enum.find(result.invariant_results, &(&1.name == :lifecycle_lineage))
  end

  test "reversal fields match the production reversal builder" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)

    entry =
      entry(@entry1_id, run, :posted, "100.00", nil,
        dimensions: %{"department" => "engineering"},
        entity_id: "80000000-0000-0000-0000-000000000001",
        line_entity_id: "80000000-0000-0000-0000-000000000002",
        class_id: "80000000-0000-0000-0000-000000000003",
        source_version_id: @v1_id
      )

    assert {:ok, result} = plan(version(@v2_id), bundle(), [run], [entry])
    reversal = Enum.find(result.entries_created, &(&1.role == :reversal))

    assert reversal.dimensions == %{}
    assert is_nil(reversal.entity_id)

    assert Enum.all?(reversal.lines, fn line ->
             is_nil(Map.get(line, :entity_id)) and is_nil(Map.get(line, :class_id)) and
               line.source_version_id == @v2_id
           end)
  end

  test "require-approval links a draft reversal and replacement without generated ids" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)
    entry = entry(@entry1_id, run, :posted, "100.00")

    assert {:ok, result} =
             plan(version(@v2_id), bundle(posting_mode: :require_approval), [run], [entry])

    assert [%{approval_group_ref: approval_ref, outcome: :replacement_requires_approval}] =
             result.approval_outcomes

    assert is_binary(approval_ref)
    assert String.starts_with?(approval_ref, "approval:")
    assert Enum.count(result.entries_created, &(&1.status == :draft)) == 2
    assert Enum.all?(result.entries_created, &(&1.approval_group_ref == approval_ref))

    original = Enum.find(result.resulting_entries, &(&1.id == @entry1_id))
    assert original.status == :pending_reversal
    assert original.approval_group_ref == approval_ref

    assert Enum.find(result.invariant_results, &(&1.name == :lifecycle_lineage)).status ==
             :passed
  end

  test "a third version supersedes old drafts and carries the pending reversal forward" do
    old_group = "approval:old"
    original_run = run(@run1_id, @v1_id, :pending_reversal, @entry1_id)
    replacement_run = run(@run2_id, @v2_id, :completed, @entry3_id)

    original = entry(@entry1_id, original_run, :pending_reversal, "100.00", old_group)

    draft_reversal =
      entry(@entry2_id, original_run, :draft, "100.00", old_group, reverses_entry_id: @entry1_id)

    old_replacement = entry(@entry3_id, replacement_run, :draft, "120.00", old_group)

    assert {:ok, result} =
             plan(
               version(@v3_id, total_amount: "140.00"),
               bundle(posting_mode: :require_approval),
               [original_run, replacement_run],
               [original, draft_reversal, old_replacement]
             )

    assert Enum.sort(Enum.map(result.entries_superseded, & &1["id"])) == [@entry2_id, @entry3_id]

    assert [%{approval_group_ref: new_group, outcome: :pending_reversal_carried_forward}] =
             result.approval_outcomes

    refute new_group == old_group
    assert Enum.count(result.entries_created, &(&1.status == :draft)) == 2
    assert Enum.all?(result.entries_created, &(&1.approval_group_ref == new_group))

    carried = Enum.find(result.resulting_entries, &(&1.id == @entry1_id))
    assert carried.status == :pending_reversal
    assert carried.approval_group_ref == new_group
    assert Enum.count(result.run_transitions, &(&1.to == :superseded)) == 1
    assert Enum.find(result.resulting_runs, &(&1.id == @run1_id)).status == :pending_reversal
    assert Enum.find(result.resulting_runs, &(&1.id == @run2_id)).status == :superseded

    assert {:ok, retry} =
             plan(version(@v1_id), bundle(), [original_run, replacement_run], [
               original,
               draft_reversal,
               old_replacement
             ])

    assert [%{outcome: :already_processed}] = retry.policy_outcomes
    assert retry.entries_created == []
    assert retry.entries_superseded == []
  end

  test "switching to auto-post cannot split an outstanding approval set" do
    original_run = run(@run1_id, @v1_id, :pending_reversal, @entry1_id)
    original = entry(@entry1_id, original_run, :pending_reversal, "100.00", "approval:old")

    reversal =
      entry(@entry2_id, original_run, :draft, "100.00", "approval:old",
        reverses_entry_id: @entry1_id
      )

    assert {:ok, result} =
             plan(version(@v3_id), bundle(), [original_run], [original, reversal])

    assert [%{approval_group_ref: group}] = result.approval_outcomes
    assert length(result.entries_created) == 2

    assert Enum.all?(
             result.entries_created,
             &(&1.status == :draft and &1.approval_group_ref == group)
           )
  end

  test "no-lines and policy failures remain explicit outcomes after lifecycle planning" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)
    entry = entry(@entry1_id, run, :posted, "100.00")

    assert {:ok, no_lines} =
             plan(version(@v2_id), bundle(outcome: :no_lines), [run], [entry])

    assert [%{role: :reversal}] = no_lines.entries_created
    assert [%{outcome: :no_lines}] = no_lines.policy_outcomes

    assert {:ok, failed} =
             plan(
               version(@v2_id),
               bundle(outcome: {:error, %{type: :missing_rate}}),
               [run],
               [entry]
             )

    assert [%{role: :reversal}] = failed.entries_created
    assert [%{outcome: :failed, reason: %{"type" => "missing_rate"}}] = failed.policy_outcomes
    assert Enum.any?(failed.resulting_runs, &(&1.status == :failed))
  end

  test "policy invocation applies currency and dimension validation" do
    foreign = version(@v1_id, currency: "EUR")

    assert {:ok, currency_failure} = plan(foreign, bundle(), [], [])

    assert [%{outcome: :failed, reason: %{"type" => "foreign_posting_disabled"}}] =
             currency_failure.policy_outcomes

    required_dimension = %{
      key: "project",
      type: :text,
      required_scopes: ["finance.invoice"],
      config: %{},
      values: []
    }

    assert {:ok, dimension_failure} =
             plan(version(@v1_id), bundle(dimension_definitions: [required_dimension]), [], [])

    assert [%{outcome: :failed, reason: %{"type" => "dimension_validation"}}] =
             dimension_failure.policy_outcomes
  end

  test "an unloaded policy module fails closed without raising" do
    invalid_bundle = put_in(bundle(), [:policy_meta, :module], Backfill.NotLoadedLedgerCIPolicy)

    assert {:ok, result} = plan(version(@v1_id), invalid_bundle, [], [])

    assert [%{outcome: :failed, reason: %{"type" => "invalid_policy_module"}}] =
             result.policy_outcomes
  end

  test "a replacement in a closed period fails at the production persistence boundary" do
    closed_version = version(@v1_id, document_date: ~D[2026-05-15])

    assert {:ok, result} = plan(closed_version, bundle(), [], [])
    assert result.entries_created == []

    assert [%{outcome: :failed, reason: reason}] = result.policy_outcomes
    assert reason["type"] == "period_closed"
    assert reason["entry_date"] == "2026-05-15"
    assert Enum.any?(result.resulting_runs, &(&1.status == :failed))
  end

  test "a failed exact run with entry provenance produces a quarantine outcome" do
    run = run(@run1_id, @v1_id, :failed, @entry1_id)
    entry = entry(@entry1_id, run, :posted, "100.00")

    assert {:ok, result} = plan(version(@v1_id), bundle(), [run], [entry])
    assert [%{outcome: :failed_provenance_conflict}] = result.policy_outcomes
    assert [%{code: :failed_policy_run_has_journal_entry}] = result.quarantine_outcomes
    assert result.entries_created == []
  end

  test "payments escalate while conflict-filtered policies run in registry order" do
    payment = version(@v1_id, document_type: "finance.payment")

    assert {:ok, payment_plan} = plan(payment, bundle(), [], [])
    assert payment_plan.status == :requires_expanded_review
    assert [%{code: :cross_document_dependency}] = payment_plan.escalations
    assert payment_plan.entries_created == []

    second_policy_id = "40000000-0000-0000-0000-000000000002"

    assert {:ok, multi_policy_plan} =
             plan(
               version(@v1_id),
               [bundle(priority: 200, policy_id: second_policy_id), bundle(priority: 100)],
               [],
               []
             )

    assert multi_policy_plan.status == :planned

    assert Enum.map(multi_policy_plan.policy_outcomes, & &1.policy_id) == [
             @policy_id,
             second_policy_id
           ]

    assert Enum.all?(multi_policy_plan.policy_outcomes, &(&1.outcome == :completed))
  end

  test "tombstones fail closed to expanded review" do
    tombstone = Map.put(version(@v2_id), :version_type, :tombstone)

    assert {:ok, result} = plan(tombstone, bundle(), [], [])
    assert result.status == :requires_expanded_review
    assert [%{code: :tombstone_lifecycle}] = result.escalations
    assert result.entries_created == []
  end

  test "independent multi-document plans are input-order invariant" do
    other_document_id = "20000000-0000-0000-0000-000000000002"
    other_version_id = "30000000-0000-0000-0000-000000000010"
    first = version(@v1_id)
    second = version(other_version_id, document_id: other_document_id)
    first_bundle = Map.put(bundle(), :version_id, @v1_id)
    second_bundle = Map.put(bundle(), :version_id, other_version_id)

    assert {:ok, left} = plan([first, second], [first_bundle, second_bundle], [], [])
    assert {:ok, right} = plan([second, first], [second_bundle, first_bundle], [], [])

    assert left == right
    assert length(left.entries_created) == 2
  end

  test "manifest changes invalidate only the read-set boundary when economics are unchanged" do
    assert {:ok, first} = plan(version(@v1_id), bundle(manifest_hash: "manifest-a"), [], [])
    assert {:ok, second} = plan(version(@v1_id), bundle(manifest_hash: "manifest-b"), [], [])

    assert first.semantic_hash == second.semantic_hash
    refute first.read_set_fingerprint == second.read_set_fingerprint
  end

  test "unapproved versions are skipped before supersession" do
    run = run(@run1_id, @v1_id, :completed, @entry1_id)
    entry = entry(@entry1_id, run, :posted, "100.00")
    pending = version(@v2_id, payload: %{"approval_status" => "pending_approval"})

    assert {:ok, result} =
             plan(pending, bundle(posting_mode: :require_approval), [run], [entry])

    assert [%{outcome: :skipped_unapproved}] = result.policy_outcomes
    assert result.entries_created == []
    assert Enum.find(result.resulting_entries, &(&1.id == @entry1_id)).status == :posted
  end

  test "resolved approval requirement is distinct from a policy posting-mode override" do
    pending = version(@v1_id, payload: %{"approval_status" => "pending_approval"})

    prepared =
      bundle(posting_mode: :require_approval)
      |> Map.put(:approval_required?, false)

    assert {:ok, result} = plan(pending, prepared, [], [])
    assert [%{outcome: :completed}] = result.policy_outcomes
    assert [%{status: :draft}] = result.entries_created
  end

  test "evaluates planned logical references through the invariant adapter" do
    invariant_context = %{
      accounting_equation_control_points: [
        %{
          name: "planned-close",
          currency: "USD",
          assets: "100.00",
          liabilities: "0.00",
          equity: "100.00"
        }
      ]
    }

    assert {:ok, result} =
             plan(version(@v1_id), bundle(), [], [], invariant_context: invariant_context)

    assert Enum.all?(result.invariant_results, &(&1.status == :passed))
    assert Enum.all?(result.invariant_results, & &1.blocking)
  end

  defp plan(version, bundle, runs, entries, opts \\ []) do
    TransitionPlanner.plan_transition(version, bundle, runs, entries, opts)
  end

  defp version(id, opts \\ []) do
    %{
      id: id,
      tenant_id: @tenant_id,
      document_id: Keyword.get(opts, :document_id, @document_id),
      parent_version_id: Keyword.get(opts, :parent_version_id),
      document_type: Keyword.get(opts, :document_type, "finance.invoice"),
      document_date: Keyword.get(opts, :document_date, ~D[2026-06-15]),
      effective_date:
        Keyword.get(opts, :effective_date, Keyword.get(opts, :document_date, ~D[2026-06-15])),
      currency: Keyword.get(opts, :currency, "USD"),
      total_amount: opts |> Keyword.get(:total_amount, "100.00") |> Decimal.new(),
      payload: Keyword.get(opts, :payload, %{"approval_status" => "approved"}),
      payload_hash: "hash-#{id}"
    }
  end

  defp bundle(opts \\ []) do
    posting_mode = Keyword.get(opts, :posting_mode, :auto_post)
    manifest_hash = Keyword.get(opts, :manifest_hash, "manifest-a")

    %{
      policy_meta: %{
        id: Keyword.get(opts, :policy_id, @policy_id),
        module: Policy,
        priority: Keyword.get(opts, :priority, 100),
        exclusive: Keyword.get(opts, :exclusive, false)
      },
      execution_config: %{
        account_ids: %{cash: @cash_id, revenue: @revenue_id},
        tenant_id: @tenant_id,
        functional_currency: "USD",
        currency_capability: :single_currency,
        exchange_rates: [],
        dimension_definitions: Keyword.get(opts, :dimension_definitions, []),
        outcome: Keyword.get(opts, :outcome),
        posting_mode: posting_mode,
        period_lock: %{
          books_closed_through: ~D[2026-05-31],
          closing_date_enforcement: :strict
        }
      },
      manifest: %{
        schema_version: 1,
        composite_hash: manifest_hash,
        config_hash: "config-a",
        code_hash: "code-a",
        clock_hash: "clock-a",
        config_component: %{
          period_lock: %{
            books_closed_through: ~D[2026-05-31],
            closing_date_enforcement: :strict
          },
          posting_rules: [%{id: "rule-a"}],
          item_account_assignments: [%{id: "item-a"}],
          exchange_rates: [%{id: "rate-a"}],
          policy: %{posting_mode: posting_mode}
        },
        code_component: %{
          policy_module: %{name: inspect(Policy), digest: "policy-digest-a"}
        }
      }
    }
  end

  defp run(id, version_id, status, journal_entry_id) do
    %{
      id: id,
      tenant_id: @tenant_id,
      policy_id: @policy_id,
      canonical_document_id: @document_id,
      canonical_document_version_id: version_id,
      canonical_document_version_hash: "hash-#{version_id}",
      status: status,
      journal_entry_id: journal_entry_id,
      posting_mode: :auto_post,
      manifest_hash: "manifest-a"
    }
  end

  defp entry(id, run, status, amount, approval_group \\ nil, opts \\ []) do
    amount = Decimal.new(amount)
    entry_date = Keyword.get(opts, :entry_date, ~D[2026-06-15])

    %{
      id: id,
      tenant_id: @tenant_id,
      policy_id: run.id,
      canonical_document_id: @document_id,
      canonical_document_version_id: run.canonical_document_version_id,
      entry_date: entry_date,
      effective_date: entry_date,
      posting_period: entry_date |> Date.to_iso8601() |> String.slice(0, 7),
      status: status,
      approval_set_id: approval_group,
      reverses_entry_id: Keyword.get(opts, :reverses_entry_id),
      functional_currency: "USD",
      primary_transaction_currency: "USD",
      currency_conversion_status: :not_required,
      dimensions: Keyword.get(opts, :dimensions, %{}),
      entity_id: Keyword.get(opts, :entity_id),
      lines: [
        %{
          account_id: @cash_id,
          debit_amount: amount,
          credit_amount: nil,
          functional_currency: "USD",
          transaction_currency: "USD",
          transaction_debit_amount: amount,
          transaction_credit_amount: nil,
          functional_debit_amount: amount,
          functional_credit_amount: nil,
          source_version_id: Keyword.get(opts, :source_version_id),
          entity_id: Keyword.get(opts, :line_entity_id),
          class_id: Keyword.get(opts, :class_id),
          dimensions: %{}
        },
        %{
          account_id: @revenue_id,
          debit_amount: nil,
          credit_amount: amount,
          functional_currency: "USD",
          transaction_currency: "USD",
          transaction_debit_amount: nil,
          transaction_credit_amount: amount,
          functional_debit_amount: nil,
          functional_credit_amount: amount,
          source_version_id: Keyword.get(opts, :source_version_id),
          entity_id: Keyword.get(opts, :line_entity_id),
          class_id: Keyword.get(opts, :class_id),
          dimensions: %{}
        }
      ]
    }
  end
end

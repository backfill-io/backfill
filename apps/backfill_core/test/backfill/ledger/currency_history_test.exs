# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.CurrencyHistoryTest do
  use Backfill.DataCase, async: false

  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.{CurrencyHistory, CurrencyResolution, UnresolvedCurrencyError}
  alias Backfill.Ledger.Reports.TrialBalance
  alias Backfill.Resources.CanonicalVersion

  import Backfill.TenantsFixtures

  setup do
    tenant = tenant_fixture(%{with_default_chart: true, functional_currency: "USD"})
    Repo.put_tenant(tenant.id)
    accounts = Ledger.list_canonical_accounts!(tenant: tenant.id)

    {:ok,
     tenant: tenant,
     cash: Enum.find(accounts, &(&1.code == "1000")),
     revenue: Enum.find(accounts, &(&1.code == "4000"))}
  end

  test "refuses the entire plan when foreign history is present", ctx do
    same_currency = legacy_entry!(ctx, "USD", "100.00")
    foreign = legacy_entry!(ctx, "EUR", "50.00")
    _provable_foreign = provable_foreign_entry!(ctx)
    _unbalanced_foreign = provable_foreign_entry!(ctx, "119.00")

    plan = CurrencyHistory.plan_tenant!(ctx.tenant.id)
    assert plan.provable_same_currency_count == 1
    assert plan.known_foreign_count == 3

    assert_raise ArgumentError, ~r/cannot be classified as functional currency/, fn ->
      CurrencyHistory.classify_tenant!(ctx.tenant.id,
        expected_plan_digest: plan.target_digest
      )
    end

    same_currency = Ledger.read_one_journal_entry!(same_currency.id, tenant: ctx.tenant.id)
    foreign = Ledger.read_one_journal_entry!(foreign.id, tenant: ctx.tenant.id)
    assert is_nil(same_currency.currency_conversion_status)
    assert is_nil(foreign.currency_conversion_status)

    assert_raise UnresolvedCurrencyError, fn ->
      TrialBalance.generate(ctx.tenant.id, ~D[2026-07-31])
    end
  end

  test "new single-currency manual entries dual-write explicit fields", ctx do
    entry =
      Ledger.create_journal_entry!(
        %{
          tenant_id: ctx.tenant.id,
          entry_date: ~D[2026-07-10],
          status: :posted,
          lines: legacy_lines(ctx, "25.00")
        },
        tenant: ctx.tenant.id,
        load: [:lines]
      )

    assert entry.currency == "USD"
    assert entry.functional_currency == "USD"
    assert entry.currency_conversion_status == :not_required
    assert Enum.all?(entry.lines, &(&1.functional_currency == "USD"))
    assert :ok = CurrencyResolution.ensure_resolved!(ctx.tenant.id, nil, ~D[2026-07-31])
  end

  test "recovers null entry currency from immutable canonical and reversal evidence", ctx do
    version = canonical_version!(ctx.tenant.id, "USD")
    original = legacy_entry!(ctx, "USD", "40.00")

    reversal =
      Ledger.create_journal_entry!(
        %{
          tenant_id: ctx.tenant.id,
          entry_date: ~D[2026-07-11],
          status: :reversed,
          reverses_entry_id: original.id,
          currency: "USD",
          currency_schema_version: 0,
          lines: [
            %{
              tenant_id: ctx.tenant.id,
              line_number: 1,
              account_id: ctx.revenue.id,
              debit_amount: Decimal.new("40.00")
            },
            %{
              tenant_id: ctx.tenant.id,
              line_number: 2,
              account_id: ctx.cash.id,
              credit_amount: Decimal.new("40.00")
            }
          ]
        },
        tenant: ctx.tenant.id
      )

    erase_currency_history!(ctx.tenant.id, original.id,
      canonical_version_id: version.id,
      canonical_document_id: version.document_id
    )

    erase_currency_history!(ctx.tenant.id, reversal.id)
    Repo.clear_tenant()

    plan = CurrencyHistory.plan_tenant!(ctx.tenant.id)
    assert plan.target_count == 2
    assert plan.provable_same_currency_count == 2
    assert plan.attestable_count == 0
    assert plan.target_digest =~ ~r/^sha256:[0-9a-f]{64}$/

    assert_raise ArgumentError, ~r/plan digest changed/, fn ->
      CurrencyHistory.classify_tenant!(ctx.tenant.id,
        expected_plan_digest: "sha256:stale"
      )
    end

    assert %{resolved: 2, attested: 0, reconstructed: 0, unresolved: 0} =
             CurrencyHistory.classify_tenant!(ctx.tenant.id,
               expected_plan_digest: plan.target_digest
             )

    original = Ledger.read_one_journal_entry!(original.id, tenant: ctx.tenant.id)
    reversal = Ledger.read_one_journal_entry!(reversal.id, tenant: ctx.tenant.id)

    assert original.currency_conversion_status == :not_required
    assert reversal.currency_conversion_status == :not_required
    assert original.currency == "USD"
    assert reversal.currency == "USD"
    assert "direct_canonical_version" in original.rate_provenance["evidence_routes"]

    assert "reversal_original_canonical_version" in reversal.rate_provenance["evidence_routes"]
  end

  test "requires an exact plan-bound attestation for history with no currency evidence", ctx do
    entry = legacy_entry!(ctx, "USD", "65.00")
    erase_currency_history!(ctx.tenant.id, entry.id)
    Repo.clear_tenant()

    plan = CurrencyHistory.plan_tenant!(ctx.tenant.id)
    assert plan.target_count == 1
    assert plan.provable_same_currency_count == 0
    assert plan.attestable_count == 1

    assert_raise ArgumentError, ~r/attested_currency is required/, fn ->
      CurrencyHistory.classify_tenant!(ctx.tenant.id,
        expected_plan_digest: plan.target_digest
      )
    end

    assert_raise ArgumentError, ~r/plan digest changed/, fn ->
      CurrencyHistory.classify_tenant!(ctx.tenant.id,
        attested_currency: "USD",
        expected_attestable_count: 1,
        expected_plan_digest: "sha256:stale",
        attestation_ref: "operator:bookkeeper:usd-only-books"
      )
    end

    assert %{resolved: 0, attested: 1, reconstructed: 0, unresolved: 0} =
             CurrencyHistory.classify_tenant!(ctx.tenant.id,
               attested_currency: "USD",
               expected_attestable_count: 1,
               expected_plan_digest: plan.target_digest,
               attestation_ref: "operator:bookkeeper:usd-only-books"
             )

    entry = Ledger.read_one_journal_entry!(entry.id, tenant: ctx.tenant.id)
    entry = Ash.load!(entry, :lines, tenant: ctx.tenant.id)

    assert entry.currency == "USD"
    assert entry.functional_currency == "USD"
    assert entry.currency_conversion_status == :not_required
    assert entry.rate_provenance["lookup_method"] == "operator_attested_single_currency"
    assert entry.rate_provenance["attestation_ref"] == "operator:bookkeeper:usd-only-books"
    assert entry.rate_provenance["plan_digest"] == plan.target_digest

    assert Enum.all?(entry.lines, fn line ->
             line.transaction_currency == "USD" and line.functional_currency == "USD" and
               line.exchange_rate == Decimal.new(1) and
               (line.functional_debit_amount || line.functional_credit_amount)
           end)

    assert CurrencyHistory.plan_tenant!(ctx.tenant.id).target_count == 0

    Repo.clear_tenant()
    assert :ok = CurrencyResolution.ensure_resolved!(ctx.tenant.id, nil, ~D[2026-07-31])
  end

  test "single-currency attestation aborts when persisted evidence identifies foreign history",
       ctx do
    attestable = legacy_entry!(ctx, "USD", "65.00")
    foreign = legacy_entry!(ctx, "USD", "20.00")
    foreign_version = canonical_version!(ctx.tenant.id, "EUR")

    erase_currency_history!(ctx.tenant.id, attestable.id)

    erase_currency_history!(ctx.tenant.id, foreign.id,
      canonical_version_id: foreign_version.id,
      canonical_document_id: foreign_version.document_id
    )

    plan = CurrencyHistory.plan_tenant!(ctx.tenant.id)
    assert plan.attestable_count == 1
    assert plan.known_foreign_count == 1

    assert_raise ArgumentError, ~r/cannot be classified as functional currency/, fn ->
      CurrencyHistory.classify_tenant!(ctx.tenant.id,
        attested_currency: "USD",
        expected_attestable_count: 1,
        expected_plan_digest: plan.target_digest,
        attestation_ref: "operator:bookkeeper:usd-only-books"
      )
    end

    attestable = Ledger.read_one_journal_entry!(attestable.id, tenant: ctx.tenant.id)
    foreign = Ledger.read_one_journal_entry!(foreign.id, tenant: ctx.tenant.id)
    assert is_nil(attestable.currency_conversion_status)
    assert is_nil(foreign.currency_conversion_status)
  end

  test "classifies only the selected entries and leaves blocked history alone", ctx do
    selected = legacy_entry!(ctx, "USD", "65.00")
    other = legacy_entry!(ctx, "USD", "15.00")
    foreign = legacy_entry!(ctx, "EUR", "20.00")
    for entry <- [selected, other], do: erase_currency_history!(ctx.tenant.id, entry.id)

    assert %{
             selected.id => %{category: :attestable, evidence_currency: nil},
             foreign.id => %{category: :known_foreign, evidence_currency: "EUR"}
           } == CurrencyHistory.categorize_entries(ctx.tenant.id, [selected.id, foreign.id])

    plan = CurrencyHistory.plan_tenant!(ctx.tenant.id, [selected.id])
    assert plan.target_count == 1

    assert plan.target_digest !=
             CurrencyHistory.plan_tenant!(ctx.tenant.id, [other.id]).target_digest

    opts = [
      attested_currency: "USD",
      expected_attestable_count: 1,
      expected_plan_digest: plan.target_digest,
      attestation_ref: "user:reviewer"
    ]

    # A plan for one set of entries never authorizes another.
    assert_raise ArgumentError, ~r/plan digest changed/, fn ->
      CurrencyHistory.classify_tenant!(ctx.tenant.id, [entry_ids: [other.id]] ++ opts)
    end

    with_rls_role(fn ->
      assert %{attested: 1} =
               CurrencyHistory.classify_tenant!(ctx.tenant.id, [entry_ids: [selected.id]] ++ opts)
    end)

    status =
      &Ledger.read_one_journal_entry!(&1.id, tenant: ctx.tenant.id).currency_conversion_status

    assert status.(selected) == :not_required
    assert status.(other) == nil
    assert status.(foreign) == nil
  end

  test "does not attest over surviving partial line-level currency evidence", ctx do
    entry = legacy_entry!(ctx, "USD", "25.00")
    erase_currency_history!(ctx.tenant.id, entry.id)

    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.query!(
        """
        UPDATE finance_journal_entry_lines
        SET transaction_currency = 'EUR'
        WHERE tenant_id = $1
          AND journal_entry_id = $2
          AND line_number = 1
        """,
        [Ecto.UUID.dump!(ctx.tenant.id), Ecto.UUID.dump!(entry.id)]
      )
    end)

    plan = CurrencyHistory.plan_tenant!(ctx.tenant.id)
    assert plan.attestable_count == 0
    assert plan.other_unresolved_count == 1

    assert_raise ArgumentError, ~r/cannot be classified as functional currency/, fn ->
      CurrencyHistory.classify_tenant!(ctx.tenant.id,
        expected_plan_digest: plan.target_digest
      )
    end

    entry = Ledger.read_one_journal_entry!(entry.id, tenant: ctx.tenant.id)
    entry = Ash.load!(entry, :lines, tenant: ctx.tenant.id)
    assert Enum.find(entry.lines, &(&1.line_number == 1)).transaction_currency == "EUR"
    assert is_nil(entry.currency_conversion_status)
  end

  test "retries entries previously marked legacy unresolved", ctx do
    entry = legacy_entry!(ctx, "USD", "15.00")

    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.query!(
        """
        UPDATE finance_journal_entries
        SET currency_conversion_status = 'legacy_unresolved'
        WHERE tenant_id = $1 AND id = $2
        """,
        [Ecto.UUID.dump!(ctx.tenant.id), Ecto.UUID.dump!(entry.id)]
      )
    end)

    plan = CurrencyHistory.plan_tenant!(ctx.tenant.id)
    assert plan.target_count == 1

    assert %{resolved: 1, attested: 0, reconstructed: 0, unresolved: 0} =
             CurrencyHistory.classify_tenant!(ctx.tenant.id,
               expected_plan_digest: plan.target_digest
             )

    entry = Ledger.read_one_journal_entry!(entry.id, tenant: ctx.tenant.id)
    assert entry.currency_conversion_status == :not_required
  end

  test "plans and classifies only the selected tenant under the non-superuser RLS role", ctx do
    selected = legacy_entry!(ctx, "USD", "30.00")
    erase_currency_history!(ctx.tenant.id, selected.id)

    other_tenant =
      tenant_fixture(%{with_default_chart: true, functional_currency: "USD"})

    other_accounts = Ledger.list_canonical_accounts!(tenant: other_tenant.id)

    other =
      legacy_entry!(
        %{
          tenant: other_tenant,
          cash: Enum.find(other_accounts, &(&1.code == "1000")),
          revenue: Enum.find(other_accounts, &(&1.code == "4000"))
        },
        "USD",
        "45.00"
      )

    erase_currency_history!(other_tenant.id, other.id)

    with_rls_role(fn ->
      plan = CurrencyHistory.plan_tenant!(ctx.tenant.id)
      assert plan.target_count == 1
      assert plan.attestable_count == 1

      assert %{attested: 1, unresolved: 0} =
               CurrencyHistory.classify_tenant!(ctx.tenant.id,
                 expected_plan_digest: plan.target_digest,
                 attested_currency: "USD",
                 expected_attestable_count: 1,
                 attestation_ref: "operator:bookkeeper:usd-only-books"
               )
    end)

    selected = Ledger.read_one_journal_entry!(selected.id, tenant: ctx.tenant.id)
    other = Ledger.read_one_journal_entry!(other.id, tenant: other_tenant.id)
    assert selected.currency_conversion_status == :not_required
    assert is_nil(other.currency_conversion_status)
  end

  defp legacy_entry!(ctx, currency, amount) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: ctx.tenant.id,
        entry_date: ~D[2026-07-10],
        status: :posted,
        currency: currency,
        currency_schema_version: 0,
        lines: legacy_lines(ctx, amount)
      },
      tenant: ctx.tenant.id
    )
  end

  defp legacy_lines(ctx, amount) do
    [
      %{
        tenant_id: ctx.tenant.id,
        line_number: 1,
        account_id: ctx.cash.id,
        debit_amount: Decimal.new(amount)
      },
      %{
        tenant_id: ctx.tenant.id,
        line_number: 2,
        account_id: ctx.revenue.id,
        credit_amount: Decimal.new(amount)
      }
    ]
  end

  defp provable_foreign_entry!(ctx, functional_credit \\ "120.00") do
    snapshot = %{
      transaction_currency: "EUR",
      functional_currency: "USD",
      exchange_rate: Decimal.new("1.20"),
      exchange_rate_date: ~D[2026-07-10],
      exchange_rate_source: "source_document",
      exchange_rate_metadata: %{
        "quote_convention" => "functional_per_transaction",
        "source_checksum" => "source-document-checksum"
      },
      valuation_basis: :historical
    }

    Ledger.create_journal_entry!(
      %{
        tenant_id: ctx.tenant.id,
        entry_date: ~D[2026-07-10],
        status: :posted,
        currency: "EUR",
        currency_schema_version: 0,
        lines: [
          Map.merge(snapshot, %{
            tenant_id: ctx.tenant.id,
            line_number: 1,
            account_id: ctx.cash.id,
            debit_amount: Decimal.new("100.00"),
            transaction_debit_amount: Decimal.new("100.00"),
            functional_debit_amount: Decimal.new("120.00")
          }),
          Map.merge(snapshot, %{
            tenant_id: ctx.tenant.id,
            line_number: 2,
            account_id: ctx.revenue.id,
            credit_amount: Decimal.new("100.00"),
            transaction_credit_amount: Decimal.new("100.00"),
            functional_credit_amount: Decimal.new(functional_credit)
          })
        ]
      },
      tenant: ctx.tenant.id
    )
  end

  defp canonical_version!(tenant_id, currency) do
    document_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create,
      %{
        id: Ecto.UUID.generate(),
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: "expense",
        currency: currency,
        total_amount: Decimal.new("40.00"),
        document_date: ~D[2026-07-10],
        effective_date: ~D[2026-07-10],
        recorded_at: now,
        payload_hash: "currency-history-#{System.unique_integer([:positive])}",
        payload: %{"currency" => currency},
        latest: true,
        version_sequence: 1,
        status: :posted,
        version_type: :initial,
        document_status: :active
      },
      tenant: tenant_id,
      authorize?: false
    )
    |> Ash.create!(tenant: tenant_id, authorize?: false)
  end

  defp erase_currency_history!(tenant_id, entry_id, opts \\ []) do
    Repo.with_tenant(tenant_id, fn ->
      Repo.query!(
        """
        UPDATE finance_journal_entries
        SET currency = NULL,
            functional_currency = NULL,
            primary_transaction_currency = NULL,
            rate_date = NULL,
            rate_provenance = NULL,
            currency_schema_version = 0,
            currency_conversion_status = NULL,
            canonical_document_version_id = $3,
            canonical_document_id = $4
        WHERE tenant_id = $1 AND id = $2
        """,
        [
          Ecto.UUID.dump!(tenant_id),
          Ecto.UUID.dump!(entry_id),
          opts[:canonical_version_id] && Ecto.UUID.dump!(opts[:canonical_version_id]),
          opts[:canonical_document_id] && Ecto.UUID.dump!(opts[:canonical_document_id])
        ]
      )

      Repo.query!(
        """
        UPDATE finance_journal_entry_lines
        SET transaction_currency = NULL,
            transaction_debit_amount = NULL,
            transaction_credit_amount = NULL,
            functional_currency = NULL,
            functional_debit_amount = NULL,
            functional_credit_amount = NULL,
            exchange_rate = NULL,
            exchange_rate_date = NULL,
            exchange_rate_source = NULL,
            exchange_rate_metadata = NULL,
            valuation_basis = NULL
        WHERE tenant_id = $1 AND journal_entry_id = $2
        """,
        [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(entry_id)]
      )
    end)
  end
end

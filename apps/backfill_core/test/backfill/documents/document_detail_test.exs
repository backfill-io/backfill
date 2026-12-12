# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.DocumentDetailTest do
  use Backfill.DataCase, async: true

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.DocumentGraph
  alias Backfill.Documents.LinesPersistence
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Document
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Ledger
  alias Backfill.Resources.CanonicalVersion

  setup do
    tenant = tenant_fixture()
    actor = Actor.for_api_client(tenant, scopes: ["finance:read"])
    %{tenant: tenant, actor: actor}
  end

  test "reads a single head and its exact lines, batching missing account names", %{
    tenant: tenant,
    actor: actor
  } do
    id = Ecto.UUID.generate()
    travel = account(tenant, "Travel")
    assert is_nil(travel.code)
    meals = account(tenant, "Meals")
    coded = account(tenant, "Has code")
    foreign = account(tenant_fixture(), "Foreign")

    # The accounting date can move backwards when a document is corrected.
    version(tenant, id, ~D[2026-04-01], "prior", [%{amount: 99}])

    rows =
      for account_id <- [travel.id, meals.id, travel.id, foreign.id, "invalid"] do
        %{amount: 10, expense_account_id: account_id}
      end

    latest =
      version(tenant, id, ~D[2026-03-01], "current", [
        %{amount: 5, expense_account_id: coded.id, expense_account_code: "5010"} | rows
      ])

    watch_reads()
    assert {:ok, detail} = Document.load_document_detail(id, tenant: tenant.id, actor: actor)
    assert detail.latest_version.id == latest.id
    assert detail.payload["description"] == "current"
    assert Enum.map(detail.lines, & &1.line_number) == Enum.to_list(1..6)
    assert Enum.all?(detail.lines, &(&1.version_id == latest.id))
    assert detail.expense_account_names == %{travel.id => travel.name, meals.id => meals.name}

    assert_received {:read, "canonical_versions", 1}
    assert_received {:read, "document_lines", 6}
    assert_received {:read, "finance_accounts", 2}
    assert_received {:read, "document_edges", 0}
    refute_received {:read, _, _}
  end

  test "a backdated correction wins when the legacy history has no latest flag", ctx do
    id = Ecto.UUID.generate()
    version(ctx.tenant, id, ~D[2026-04-01], "prior", [%{amount: 99}])
    current = version(ctx.tenant, id, ~D[2026-03-01], "correction", [%{amount: 10}])

    Repo.with_tenant(ctx.tenant.id, fn ->
      {1, _} =
        Repo.update_all(from(v in CanonicalVersion, where: v.id == ^current.id),
          set: [latest: false]
        )
    end)

    assert {:ok, detail} =
             Document.load_document_detail(id, tenant: ctx.tenant.id, actor: ctx.actor)

    assert detail.latest_version.id == current.id
    assert detail.payload["description"] == "correction"
    assert [%{version_id: version_id}] = detail.lines
    assert version_id == current.id
  end

  test "editing reads the same version and lines without overview relationships", ctx do
    id = Ecto.UUID.generate()
    latest = version(ctx.tenant, id, ~D[2026-03-01], "current", [%{amount: 10}])
    watch_reads()

    assert {:ok, detail} =
             Document.load_document_detail(id, %{include_related?: false},
               tenant: ctx.tenant.id,
               actor: ctx.actor
             )

    assert detail.latest_version.id == latest.id
    assert [line] = detail.lines
    assert line.version_id == latest.id
    assert_received {:read, "canonical_versions", 1}
    assert_received {:read, "document_lines", 1}
    refute_received {:read, _, _}
  end

  test "batches linked summaries in both directions even without a version", %{
    tenant: tenant,
    actor: actor
  } do
    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "currency" => "USD",
            "name" => "Linked customer"
          }
        },
        tenant: tenant.id
      )

    id = Ecto.UUID.generate()
    first = invoice(tenant, customer, "First")
    second = invoice(tenant, customer, "Second")

    assert {:ok, _} =
             DocumentGraph.create_edge(
               tenant.id,
               {id, "payment"},
               {first.id, "invoice"},
               :settles
             )

    assert {:ok, _} =
             DocumentGraph.create_edge(
               tenant.id,
               {second.id, "invoice"},
               {id, "payment"},
               :causes
             )

    watch_reads()
    assert {:ok, detail} = Document.load_document_detail(id, tenant: tenant.id, actor: actor)
    assert detail.latest_version == nil
    assert detail.payload == %{}
    assert detail.lines == []

    summaries = Enum.map(detail.related_documents, & &1.summary)
    assert Enum.sort(Enum.map(summaries, & &1.document_number)) == ["First", "Second"]
    assert Enum.all?(summaries, &(&1.customer_name == customer.name and &1.status == :draft))

    assert_received {:read, "canonical_versions", 0}
    assert_received {:read, "document_edges", 2}
    assert_received {:read, "finance_invoices", 2}
    assert_received {:read, "finance_customers", 1}
    refute_received {:read, _, _}
  end

  test "denies missing, insufficient and mismatched actor scopes before reads", %{
    tenant: tenant,
    actor: actor
  } do
    id = Ecto.UUID.generate()
    version(tenant, id, ~D[2026-01-01], "private", [%{amount: 40}])
    other = tenant_fixture()
    foreign = Actor.for_api_client(other, scopes: ["finance:read"])
    restricted = Actor.for_api_client(tenant, scopes: ["banking:read"])

    watch_reads()

    for opts <- [
          [tenant: tenant.id],
          [tenant: tenant.id, actor: nil],
          [actor: actor],
          [tenant: tenant.id, actor: restricted],
          [tenant: tenant.id, actor: foreign],
          [tenant: tenant.id, actor: foreign, authorize?: false]
        ] do
      assert {:error, %Ash.Error.Forbidden{}} = Document.load_document_detail(id, opts)
    end

    refute_received {:read, _, _}

    assert {:ok, %{latest_version: nil, payload: %{}, lines: [], related_documents: []}} =
             Document.load_document_detail(id, tenant: other.id, actor: foreign)
  end

  defp version(tenant, id, date, description, lines) do
    assert {:ok, version} =
             Versioning.create_version(
               %{id: id, document_date: date},
               "finance.expense",
               tenant.id,
               payload_map: %{"description" => description, "amount" => "55.00"}
             )

    assert {:ok, _} =
             LinesPersistence.persist_lines(tenant.id, id, version.id, lines, authorize?: false)

    version
  end

  defp invoice(tenant, customer, number) do
    create_canonical_invoice!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        document_type: "finance.invoice",
        document_number: number,
        customer_id: customer.id,
        currency: "USD",
        total_amount: Decimal.new(100),
        document_date: ~D[2026-02-01]
      },
      tenant: tenant.id
    )
  end

  defp account(tenant, name) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "csv_upload",
        source_id: Ecto.UUID.generate(),
        type: "expense",
        name: name
      },
      tenant: tenant.id
    )
  end

  defp watch_reads do
    handler = make_ref()
    :ok = :telemetry.attach(handler, [:backfill, :repo, :query], &__MODULE__.capture/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def capture(_, _, %{source: source, result: {:ok, %{num_rows: count}}}, owner)
      when is_binary(source) do
    if owner == self() or owner in Process.get(:"$callers", []) do
      send(owner, {:read, source, count})
    end
  end

  def capture(_, _, _, _), do: :ok
end

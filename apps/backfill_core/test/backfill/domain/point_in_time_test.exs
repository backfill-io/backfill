# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Domain.PointInTimeTest do
  @moduledoc """
  Tests for point-in-time query functions in the Domain.

  These functions allow querying document versions as they existed at specific points in time.
  """
  use Backfill.DataCase, async: true

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures, only: [tenant_fixture: 0]

  alias Backfill.{AccountsFixtures, Actor}
  alias Backfill.Domains.{Document, Finance}
  alias Backfill.Inbound.Finance.ExpenseWorkflow
  alias Backfill.Resources.CanonicalVersion

  describe "list_document_versions/1" do
    test "returns all versions for a document in descending order by recorded_at" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      # Create three versions at different times (only the last one should have latest=true)
      {:ok, v1} = create_version(tenant.id, invoice.id, ~U[2024-01-01 10:00:00Z], "100.00", false)
      {:ok, v2} = create_version(tenant.id, invoice.id, ~U[2024-01-02 10:00:00Z], "150.00", false)
      {:ok, v3} = create_version(tenant.id, invoice.id, ~U[2024-01-03 10:00:00Z], "200.00", true)

      {:ok, versions} = Document.list_document_versions(invoice.id, tenant: tenant.id)

      assert length(versions) == 3
      # Most recent first
      assert Enum.at(versions, 0).id == v3.id
      assert Enum.at(versions, 1).id == v2.id
      assert Enum.at(versions, 2).id == v1.id
    end

    test "returns empty list for non-existent document" do
      tenant = tenant_fixture()
      document_id = Ecto.UUID.generate()

      {:ok, versions} = Document.list_document_versions(document_id, tenant: tenant.id)

      assert versions == []
    end
  end

  describe "get_latest_document_version/1" do
    test "returns the version with latest=true" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      # Create versions - only the last one should have latest=true
      {:ok, _v1} =
        create_version(tenant.id, invoice.id, ~U[2024-01-01 10:00:00Z], "100.00", false)

      {:ok, v2} = create_version(tenant.id, invoice.id, ~U[2024-01-02 10:00:00Z], "150.00", true)

      {:ok, latest} = Document.get_latest_document_version(invoice.id, tenant: tenant.id)

      assert latest.id == v2.id
      assert latest.latest == true
    end

    test "returns error for non-existent document" do
      tenant = tenant_fixture()
      document_id = Ecto.UUID.generate()

      result = Document.get_latest_document_version(document_id, tenant: tenant.id)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} = result
    end
  end

  describe "get_document_version_at/2" do
    test "a backdated expense and its edit each appear at their own acceptance time" do
      {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture()
      actor = Actor.new(user, tenant, membership)
      opts = [tenant: tenant.id, actor: actor, authorize?: true]
      created_at = ~U[2026-02-01 12:00:00.000000Z]
      edited_at = ~U[2026-02-02 12:00:00.000000Z]

      payload = %{
        "amount" => "100.00",
        "currency" => "USD",
        "document_date" => "2026-01-01",
        "effective_date" => "2026-01-01",
        "expense_date" => "2026-01-01",
        "source_system" => "test",
        "status" => "draft"
      }

      assert {:ok, created} =
               ExpenseWorkflow.process(tenant, payload,
                 actor: actor,
                 actor_provenance: [
                   surface: :api,
                   action: :create,
                   idempotency_key: "create",
                   accepted_at: created_at
                 ]
               )

      expense = Finance.get_expense!(created.document_id, opts)

      update =
        Map.merge(payload, %{
          "expense_id" => expense.source_id,
          "source_id" => expense.source_id,
          "connection_id" => expense.connection_id,
          "amount" => "150.00"
        })

      assert {:ok, edited} =
               ExpenseWorkflow.process(tenant, update,
                 actor: actor,
                 actor_provenance: [
                   surface: :api,
                   action: :update,
                   idempotency_key: "edit",
                   target_document_id: expense.id,
                   accepted_at: edited_at
                 ]
               )

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} =
               Document.get_document_version_at(
                 expense.id,
                 DateTime.add(created_at, -1, :microsecond),
                 opts
               )

      assert {:ok, original} = Document.get_document_version_at(expense.id, created_at, opts)
      assert {:ok, revised} = Document.get_document_version_at(expense.id, edited_at, opts)
      assert original.id == created.document_version_id
      assert revised.id == edited.document_version_id
      assert revised.parent_version_id == original.id
      assert revised.recorded_at == original.recorded_at
    end

    test "prefers the highest eligible sequence even when dates and insertion order disagree" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)
      cutoff = ~U[2024-01-04 00:00:00Z]

      {:ok, newest} =
        create_version(tenant.id, invoice.id, ~U[2024-01-01 10:00:00Z], "150.00", true, 2)

      {:ok, _} =
        create_version(tenant.id, invoice.id, ~U[2024-01-02 10:00:00Z], "100.00", false, 1)

      {:ok, _} = create_version(tenant.id, invoice.id, ~U[2024-01-03 10:00:00Z], "50.00", false)

      assert {:ok, version} =
               Document.get_document_version_at(invoice.id, cutoff, tenant: tenant.id)

      assert version.id == newest.id
    end

    test "returns the version that was current at the specified time" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version(tenant.id, invoice.id, ~U[2024-01-01 10:00:00Z], "100.00", false)
      {:ok, v2} = create_version(tenant.id, invoice.id, ~U[2024-01-02 10:00:00Z], "150.00", false)
      {:ok, _v3} = create_version(tenant.id, invoice.id, ~U[2024-01-03 10:00:00Z], "200.00", true)

      # Query at different points in time
      {:ok, at_jan_1} =
        Document.get_document_version_at(
          invoice.id,
          ~U[2024-01-01 12:00:00Z],
          tenant: tenant.id
        )

      {:ok, at_jan_2} =
        Document.get_document_version_at(
          invoice.id,
          ~U[2024-01-02 12:00:00Z],
          tenant: tenant.id
        )

      assert at_jan_1.id == v1.id
      assert Decimal.equal?(at_jan_1.total_amount, Decimal.new("100.00"))

      assert at_jan_2.id == v2.id
      assert Decimal.equal?(at_jan_2.total_amount, Decimal.new("150.00"))
    end

    test "returns error when querying before any version exists" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, _v1} = create_version(tenant.id, invoice.id, ~U[2024-01-02 10:00:00Z], "100.00", true)

      result =
        Document.get_document_version_at(
          invoice.id,
          ~U[2024-01-01 10:00:00Z],
          tenant: tenant.id
        )

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} = result
    end
  end

  # Helper functions

  defp create_invoice(tenant_id) do
    connection =
      Ash.create!(
        Backfill.Resources.TenantConnection,
        %{
          connector: "stripe",
          connection_id: "test",
          label: "Stripe Test",
          enabled: true,
          config: %{}
        },
        tenant: tenant_id
      )

    create_canonical_invoice!(
      %{
        tenant_id: tenant_id,
        connection_id: connection.id,
        source_system: "stripe",
        source_id: "evt_#{System.unique_integer([:positive])}",
        document_type: "invoice",
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        recorded_at: DateTime.utc_now()
      },
      tenant: tenant_id
    )
  end

  defp create_version(tenant_id, document_id, recorded_at, amount, latest, sequence \\ nil) do
    payload_hash = :crypto.hash(:sha256, "#{document_id}-#{recorded_at}") |> Base.encode16()

    CanonicalVersion
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant_id,
      document_id: document_id,
      document_type: "invoice",
      currency: "USD",
      total_amount: Decimal.new(amount),
      document_date: Date.utc_today(),
      recorded_at: recorded_at,
      version_sequence: sequence,
      payload_hash: payload_hash,
      payload: %{"amount" => amount},
      latest: latest,
      status: :non_posting
    })
    |> Ash.create(tenant: tenant_id)
  end
end

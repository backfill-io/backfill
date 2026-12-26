# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.InvoiceReactorTest do
  use Backfill.DataCase, async: true
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query

  alias Ash
  alias Backfill.Inbound.Finance.InvoiceReactor
  alias Backfill.Resources.{CanonicalVersion, DocumentLine}
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords
  alias Reactor

  describe "Reactor.run/2" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      connection =
        Ash.create!(
          Backfill.Resources.TenantConnection,
          %{
            connector: "test",
            connection_id: "test_#{System.unique_integer([:positive])}",
            label: "Test Connection",
            enabled: true,
            config: %{}
          },
          tenant: tenant.id
        )

      %{tenant: tenant, connection: connection}
    end

    test "persists document, version, and lines", %{tenant: tenant, connection: connection} do
      params = valid_payload(connection.id)

      assert {:ok, result} = Reactor.run(InvoiceReactor, %{tenant: tenant, payload: params})

      version = TenantRecords.get!(tenant.id, CanonicalVersion, result.document_version_id)
      assert version.latest
      assert version.payload_hash == result.payload_hash

      lines =
        DocumentLine
        |> where([l], l.version_id == ^version.id)
        |> then(&TenantRecords.all(tenant.id, &1))

      assert length(lines) == 2
    end

    test "keeps a supplied document number separate from the source identity", %{
      connection: connection
    } do
      params = valid_payload(connection.id)
      assert {:ok, original} = InvoiceReactor.canonical_payload(params)
      refute Map.has_key?(original, "document_number")

      numbered = Map.put(params, "document_number", "INV-42")
      assert {:ok, canonical} = InvoiceReactor.canonical_payload(numbered)
      assert canonical == Map.put(original, "document_number", "INV-42")
      assert canonical["source_id"] == params["invoice_id"]
    end

    test "is idempotent on identical payloads", %{tenant: tenant, connection: connection} do
      params = valid_payload(connection.id)

      assert {:ok, first} = Reactor.run(InvoiceReactor, %{tenant: tenant, payload: params})
      assert {:ok, second} = Reactor.run(InvoiceReactor, %{tenant: tenant, payload: params})

      assert first.document_id == second.document_id
      assert first.document_version_id == second.document_version_id

      versions = where(CanonicalVersion, document_id: ^first.document_id)
      assert TenantRecords.count(tenant.id, versions) == 1
    end

    test "returns validation errors for invalid payloads", %{tenant: tenant} do
      assert {:error, %Reactor.Error.Invalid{} = error} =
               Reactor.run(InvoiceReactor, %{tenant: tenant, payload: %{}})

      assert Enum.any?(error.errors, fn
               %Reactor.Error.Invalid.RunStepError{error: {:invalid_payload, _}} -> true
               _ -> false
             end)
    end

    test "enqueues RunPoliciesWorker after persisting", %{tenant: tenant, connection: connection} do
      params = valid_payload(connection.id)

      assert {:ok, result} = Reactor.run(InvoiceReactor, %{tenant: tenant, payload: params})

      jobs =
        all_enqueued(worker: Backfill.Workers.RunPoliciesWorker)
        |> Enum.filter(&(&1.args["version_id"] == result.document_version_id))

      assert length(jobs) == 1

      job = hd(jobs)
      assert job.args["version_id"] == result.document_version_id
      assert job.args["tenant_id"] == tenant.id
    end

    test "creates new version when payload changes", %{tenant: tenant, connection: connection} do
      params = valid_payload(connection.id)

      assert {:ok, first} = Reactor.run(InvoiceReactor, %{tenant: tenant, payload: params})

      updated_params = Map.put(params, "total_amount", "250.00")

      assert {:ok, second} =
               Reactor.run(InvoiceReactor, %{tenant: tenant, payload: updated_params})

      assert first.document_id == second.document_id
      refute first.document_version_id == second.document_version_id

      versions = where(CanonicalVersion, document_id: ^first.document_id)
      assert TenantRecords.count(tenant.id, versions) == 2

      first_version = TenantRecords.get!(tenant.id, CanonicalVersion, first.document_version_id)
      second_version = TenantRecords.get!(tenant.id, CanonicalVersion, second.document_version_id)

      assert second_version.parent_version_id == first_version.id
      refute first_version.latest
      assert second_version.latest
    end

    test "persists correct number of lines per version", %{
      tenant: tenant,
      connection: connection
    } do
      params = valid_payload(connection.id)

      assert {:ok, result} = Reactor.run(InvoiceReactor, %{tenant: tenant, payload: params})

      lines =
        DocumentLine
        |> where([l], l.version_id == ^result.document_version_id)
        |> then(&TenantRecords.all(tenant.id, &1))

      assert length(lines) == 2
    end
  end

  defp valid_payload(connection_id) do
    %{
      "invoice_id" => "inv_#{System.unique_integer()}",
      "connection_id" => connection_id,
      "currency" => "USD",
      "total_amount" => "120.00",
      "document_date" => "2025-01-01",
      "lines" => [
        %{"amount" => "100.00", "description" => "Subscription", "sku" => "sku_1"},
        %{"amount" => "20.00", "description" => "Tax", "sku" => "sku_tax"}
      ]
    }
  end
end

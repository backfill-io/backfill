# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Domain.VersionDiffIntegrationTest do
  @moduledoc """
  Integration tests for version diff functionality.

  Tests the full flow: creating versions with computed :changes,
  and using the compare_versions action.
  """
  use Backfill.DataCase, async: true

  import Backfill.TenantsFixtures, only: [tenant_fixture: 0]

  alias Backfill.Actor
  alias Backfill.Domains.Document
  import Backfill.FinanceFixtures
  alias Backfill.Resources.CanonicalVersion

  describe "version creation with :changes" do
    test ":changes is always a map (never nil) after version creation" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      # Create initial version via create_from_canonical
      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      # Initial version should have %{} (no parent to diff against)
      assert is_map(v1.changes)
      assert v1.changes == %{}
    end

    test ":changes contains schema version v=1 when parent exists" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      assert is_map(v2.changes)
      assert v2.changes["v"] == 1
    end

    test ":changes contains counts and changed_fields" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      assert is_map(v2.changes["counts"])
      assert is_list(v2.changes["changed_fields"])
      assert "total_amount" in v2.changes["changed_fields"]
    end

    test ":changes computes total_delta correctly" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      # Initial: 100.00, Updated: 150.00, delta = 50
      assert v2.changes["total_delta"] == "50"
    end
  end

  describe "compare_versions action" do
    test "returns comparison for parent->child with stored summary" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      {:ok, comparison} = Document.compare_versions(v1.id, v2.id, tenant: tenant.id)

      assert comparison.comparison.is_direct_parent == true
      assert comparison.comparison.used_stored_summary == true
      assert comparison.comparison.type == "parent"
      assert comparison.summary["v"] == 1
      assert is_map(comparison.detail)
    end

    test "returns comparison with computed detail" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      {:ok, comparison} = Document.compare_versions(v1.id, v2.id, tenant: tenant.id)

      # Detail should have fields and lines
      assert is_list(comparison.detail.fields)
      assert is_map(comparison.detail.lines)
      assert is_list(comparison.detail.lines.added)
      assert is_list(comparison.detail.lines.removed)
      assert is_list(comparison.detail.lines.modified)
    end

    test "returns error for cross-document comparison" do
      tenant = tenant_fixture()
      invoice1 = create_invoice(tenant.id)
      invoice2 = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice1.id, initial_payload())
      {:ok, v2} = create_version_from_canonical(tenant.id, invoice2.id, initial_payload())

      result = Document.compare_versions(v1.id, v2.id, tenant: tenant.id)

      assert {:error, %Ash.Error.Invalid{}} = result
    end

    test "arbitrary comparison (non-parent) computes summary" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      {:ok, v3} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          further_updated_payload(),
          parent_version_id: v2.id
        )

      # Compare v1 to v3 (not direct parent-child)
      {:ok, comparison} = Document.compare_versions(v1.id, v3.id, tenant: tenant.id)

      assert comparison.comparison.is_direct_parent == false
      assert comparison.comparison.used_stored_summary == false
      assert comparison.comparison.type == "arbitrary"
      # Summary should still be computed
      assert is_map(comparison.summary)
    end

    test "returns version info in response" do
      tenant = tenant_fixture()
      invoice = create_invoice(tenant.id)

      {:ok, v1} = create_version_from_canonical(tenant.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      {:ok, comparison} = Document.compare_versions(v1.id, v2.id, tenant: tenant.id)

      assert comparison.base_version.id == v1.id
      assert comparison.target_version.id == v2.id
      assert comparison.base_version.version_type == :initial
      assert comparison.target_version.version_type == :update
    end
  end

  describe "tenant scoping" do
    test "compare_versions respects tenant scope" do
      tenant1 = tenant_fixture()
      tenant2 = tenant_fixture()
      invoice = create_invoice(tenant1.id)

      {:ok, v1} = create_version_from_canonical(tenant1.id, invoice.id, initial_payload())

      {:ok, v2} =
        create_version_from_canonical(
          tenant1.id,
          invoice.id,
          updated_payload(),
          parent_version_id: v1.id
        )

      # Should work with correct tenant
      {:ok, _comparison} = Document.compare_versions(v1.id, v2.id, tenant: tenant1.id)

      reader = Actor.for_api_client(tenant1, scopes: ["finance:read"])
      other = Actor.for_api_client(tenant2, scopes: ["finance:read"])
      restricted = Actor.for_api_client(tenant1, scopes: ["reports:read"])

      for actor <- [other, restricted] do
        assert {:error, _} =
                 Document.compare_versions(v1.id, v2.id, tenant: tenant1.id, actor: actor)
      end

      assert {:ok, comparison} =
               Document.compare_versions(v1.id, v2.id, tenant: tenant1.id, actor: reader)

      assert Enum.any?(comparison.detail.fields, &(&1.field == "status"))

      # Should fail with wrong tenant
      result = Document.compare_versions(v1.id, v2.id, tenant: tenant2.id)
      assert {:error, _} = result
    end
  end

  # Helper functions

  defp create_invoice(tenant_id) do
    connection =
      Ash.create!(
        Backfill.Resources.TenantConnection,
        %{
          connector: "stripe",
          connection_id: "test_#{System.unique_integer([:positive])}",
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

  defp create_version_from_canonical(tenant_id, document_id, payload, opts \\ []) do
    payload_hash =
      :crypto.hash(:sha256, "#{document_id}-#{:erlang.unique_integer()}") |> Base.encode16()

    parent_version_id = Keyword.get(opts, :parent_version_id)

    canonical = %{
      total_amount: payload["total_amount"],
      currency: payload["currency"],
      status: payload["status"],
      issued_at: DateTime.utc_now()
    }

    create_attrs =
      %{
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: "invoice",
        canonical: canonical,
        payload_map: payload,
        payload_hash: payload_hash
      }
      |> maybe_add_parent(parent_version_id)

    CanonicalVersion
    |> Ash.Changeset.for_create(:create_from_canonical, create_attrs, tenant: tenant_id)
    |> Ash.create(tenant: tenant_id)
  end

  defp maybe_add_parent(attrs, nil), do: attrs
  defp maybe_add_parent(attrs, parent_id), do: Map.put(attrs, :parent_version_id, parent_id)

  defp initial_payload do
    %{
      "total_amount" => Decimal.new("100.00"),
      "currency" => "USD",
      "status" => "pending",
      "lines" => [
        %{
          "line_ref" => "line_1",
          "line_type" => "line_item",
          "amount" => "100.00",
          "description" => "Product A"
        }
      ]
    }
  end

  defp updated_payload do
    %{
      "total_amount" => Decimal.new("150.00"),
      "currency" => "USD",
      "status" => "paid",
      "lines" => [
        %{
          "line_ref" => "line_1",
          "line_type" => "line_item",
          "amount" => "100.00",
          "description" => "Product A"
        },
        %{
          "line_ref" => "line_2",
          "line_type" => "line_item",
          "amount" => "50.00",
          "description" => "Product B"
        }
      ]
    }
  end

  defp further_updated_payload do
    %{
      "total_amount" => Decimal.new("200.00"),
      "currency" => "USD",
      "status" => "paid",
      "lines" => [
        %{
          "line_ref" => "line_1",
          "line_type" => "line_item",
          "amount" => "150.00",
          "description" => "Product A (updated)"
        },
        %{
          "line_ref" => "line_2",
          "line_type" => "line_item",
          "amount" => "50.00",
          "description" => "Product B"
        }
      ]
    }
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.DimensionValidatorTest do
  use Backfill.DataCase

  alias Backfill.Domains.{Ledger, Platform}
  alias Backfill.Repo
  alias Backfill.Ledger.Reports.DimensionValidator

  setup do
    tenant_id = Ecto.UUID.generate()
    Repo.put_tenant(tenant_id)

    tenant =
      Platform.create_tenant!(%{
        id: tenant_id,
        name: "Validator Tenant",
        slug: "validator-tenant"
      })

    # Create some dimension definitions
    {:ok, string_dim} =
      Ledger.create_dimension_definition(
        %{
          tenant_id: tenant.id,
          key: "project",
          label: "Project",
          type: :string
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, enum_dim} =
      Ledger.create_dimension_definition(
        %{
          tenant_id: tenant.id,
          key: "location",
          label: "Location",
          type: :enum,
          config: %{"use_value_set" => true}
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, required_dim} =
      Ledger.create_dimension_definition(
        %{
          tenant_id: tenant.id,
          key: "cost_center",
          label: "Cost Center",
          type: :string,
          required_scopes: ["invoice", "vendor_bill"]
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, number_dim} =
      Ledger.create_dimension_definition(
        %{
          tenant_id: tenant.id,
          key: "budget_code",
          label: "Budget Code",
          type: :number
        },
        tenant: tenant.id,
        authorize?: false
      )

    # Create some dimension values for the enum dimension
    {:ok, _nyc} =
      Ledger.create_dimension_value(
        %{
          tenant_id: tenant.id,
          dimension_definition_id: enum_dim.id,
          value: "nyc",
          label: "New York"
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, _sf} =
      Ledger.create_dimension_value(
        %{
          tenant_id: tenant.id,
          dimension_definition_id: enum_dim.id,
          value: "sf",
          label: "San Francisco"
        },
        tenant: tenant.id,
        authorize?: false
      )

    Repo.clear_tenant()

    {:ok,
     tenant: tenant,
     string_dim: string_dim,
     enum_dim: enum_dim,
     required_dim: required_dim,
     number_dim: number_dim}
  end

  describe "validate_for_posting/4" do
    test "returns :ok for valid dimensions", %{tenant: tenant} do
      dimensions = %{
        "project" => "alpha",
        "location" => "nyc",
        "cost_center" => "cc-100"
      }

      assert :ok = DimensionValidator.validate_for_posting(tenant.id, "invoice", dimensions)
    end

    test "returns error for unknown dimension keys in strict mode", %{tenant: tenant} do
      dimensions = %{
        "project" => "alpha",
        "unknown_key" => "some_value"
      }

      assert {:error, errors} =
               DimensionValidator.validate_for_posting(tenant.id, "payment", dimensions,
                 mode: :strict
               )

      assert Enum.any?(errors, fn
               {:unknown_key, "unknown_key"} -> true
               _ -> false
             end)
    end

    test "returns warning for unknown keys in warn mode", %{tenant: tenant} do
      dimensions = %{
        "project" => "alpha",
        "unknown_key" => "some_value"
      }

      assert {:warn, warnings} =
               DimensionValidator.validate_for_posting(tenant.id, "payment", dimensions,
                 mode: :warn
               )

      assert Enum.any?(warnings, fn
               {:unknown_key, "unknown_key"} -> true
               _ -> false
             end)
    end

    test "returns :ok for unknown keys in permissive mode", %{tenant: tenant} do
      dimensions = %{
        "project" => "alpha",
        "unknown_key" => "some_value"
      }

      assert :ok =
               DimensionValidator.validate_for_posting(tenant.id, "payment", dimensions,
                 mode: :permissive
               )
    end

    test "returns error for missing required dimensions", %{tenant: tenant} do
      # cost_center is required for invoice scope
      dimensions = %{
        "project" => "alpha"
      }

      assert {:error, errors} =
               DimensionValidator.validate_for_posting(tenant.id, "invoice", dimensions)

      assert Enum.any?(errors, fn
               {:missing_required, "cost_center"} -> true
               _ -> false
             end)
    end

    test "does not require dimensions for non-required scopes", %{tenant: tenant} do
      # cost_center is NOT required for payment scope
      dimensions = %{
        "project" => "alpha"
      }

      assert :ok = DimensionValidator.validate_for_posting(tenant.id, "payment", dimensions)
    end

    test "returns error for invalid enum values", %{tenant: tenant} do
      dimensions = %{
        "location" => "invalid_location",
        "cost_center" => "cc-100"
      }

      assert {:error, errors} =
               DimensionValidator.validate_for_posting(tenant.id, "invoice", dimensions)

      assert Enum.any?(errors, fn
               {:invalid_value, "location", _} -> true
               _ -> false
             end)
    end

    test "accepts valid enum values", %{tenant: tenant} do
      dimensions = %{
        "location" => "nyc",
        "cost_center" => "cc-100"
      }

      assert :ok = DimensionValidator.validate_for_posting(tenant.id, "invoice", dimensions)
    end
  end

  describe "validate_dimension/4" do
    test "validates a single dimension key-value pair", %{tenant: tenant} do
      assert :ok = DimensionValidator.validate_dimension(tenant.id, "project", "alpha")

      assert {:error, {:unknown_key, "unknown"}} =
               DimensionValidator.validate_dimension(tenant.id, "unknown", "value")
    end

    test "validates enum values", %{tenant: tenant} do
      assert :ok = DimensionValidator.validate_dimension(tenant.id, "location", "nyc")

      assert {:error, {:invalid_value, "location", _}} =
               DimensionValidator.validate_dimension(tenant.id, "location", "invalid")
    end
  end

  describe "validate_snapshot/4" do
    test "reference dimensions require UUID strings in live and captured definitions",
         %{tenant: tenant} do
      definition =
        Ledger.create_dimension_definition!(
          %{tenant_id: tenant.id, key: "campaign", label: "Campaign", type: :reference},
          tenant: tenant.id,
          authorize?: false
        )

      uuid = Ecto.UUID.generate()
      valid = %{"campaign" => uuid}
      assert :ok = DimensionValidator.validate_dimension(tenant.id, "campaign", uuid)
      assert :ok = DimensionValidator.validate_for_posting(tenant.id, "payment", valid)
      assert :ok = DimensionValidator.validate_snapshot([definition], "finance.payment", valid)

      for value <- ["invalid", "abcdefghijklmnop", 123] do
        error = {:type_mismatch, "campaign", :reference, value}
        dimensions = %{"campaign" => value}

        assert {:error, ^error} =
                 DimensionValidator.validate_dimension(tenant.id, "campaign", value)

        assert {:error, [^error]} =
                 DimensionValidator.validate_for_posting(tenant.id, "payment", dimensions)

        for snapshot <- [definition, %{"key" => "campaign", "type" => "reference"}] do
          assert {:error, [^error]} =
                   DimensionValidator.validate_snapshot([snapshot], "finance.payment", dimensions)
        end
      end
    end

    test "canonical and short document names enforce the same live and captured requirements",
         %{tenant: tenant, required_dim: required} do
      for scope <- ["invoice", "finance.invoice"] do
        expected = {:error, [{:missing_required, "cost_center"}]}
        assert DimensionValidator.validate_for_posting(tenant.id, scope, %{}) == expected
        assert DimensionValidator.validate_snapshot([required], scope, %{}) == expected

        assert ["cost_center"] =
                 DimensionValidator.find_missing_required_for_scope(tenant.id, scope, %{})

        dimensions = %{"cost_center" => "cc-100"}
        assert :ok = DimensionValidator.validate_for_posting(tenant.id, scope, dimensions)
        assert :ok = DimensionValidator.validate_snapshot([required], scope, dimensions)
      end
    end

    test "blank dimensions cannot satisfy a requirement, while false and zero can" do
      definitions = [
        %{key: "region", type: :string, required_scopes: ["all"]},
        %{key: "taxable", type: :boolean, required_scopes: ["all"]},
        %{key: "units", type: :number, required_scopes: ["all"]}
      ]

      assert {:error, [{:missing_required, "region"}]} =
               DimensionValidator.validate_snapshot(definitions, "finance.invoice", %{
                 "region" => "  ",
                 "taxable" => false,
                 "units" => 0
               })
    end

    test "all scopes apply independently of payment-specific requirements" do
      definitions = [
        %{"key" => "department", "type" => :string, "required_scopes" => ["all"]},
        %{key: "project", type: :string, required_scopes: ["finance.payment"]}
      ]

      for scope <- ["payment", "finance.payment"] do
        assert {:error, [{:missing_required, "department"}]} =
                 DimensionValidator.validate_snapshot(definitions, scope, %{"project" => "alpha"})

        assert {:warn, [{:missing_required, "project"}]} =
                 DimensionValidator.validate_snapshot(
                   definitions,
                   scope,
                   %{"department" => "ops"},
                   mode: :warn
                 )

        assert :ok =
                 DimensionValidator.validate_snapshot(definitions, scope, %{
                   "department" => "ops",
                   "project" => "alpha"
                 })
      end

      assert {:error, [{:missing_required, "department"}]} =
               DimensionValidator.validate_snapshot(definitions, "finance.bill_payment", %{})

      assert :ok =
               DimensionValidator.validate_snapshot(definitions, "bill_payment", %{
                 "department" => "ops"
               })
    end

    test "validates required keys, enum values, and types from captured definitions" do
      definitions = [
        %{
          "key" => "location",
          "type" => :enum,
          "required_scopes" => ["invoice"],
          "config" => %{"use_value_set" => true},
          "values" => [%{"value" => "nyc"}]
        },
        %{
          "key" => "budget_code",
          "type" => :number,
          "required_scopes" => [],
          "config" => %{},
          "values" => []
        }
      ]

      assert :ok =
               DimensionValidator.validate_snapshot(definitions, "invoice", %{
                 "location" => "nyc",
                 "budget_code" => "12.5"
               })

      assert {:error, errors} =
               DimensionValidator.validate_snapshot(definitions, "invoice", %{
                 "location" => "west",
                 "budget_code" => "not-a-number",
                 "unknown" => "value"
               })

      assert {:invalid_value, "location", _message} =
               Enum.find(errors, &match?({:invalid_value, "location", _}, &1))

      assert {:type_mismatch, "budget_code", :number, "not-a-number"} in errors
      assert {:unknown_key, "unknown"} in errors
    end
  end

  describe "find_unknown_keys_for_tenant/3" do
    test "returns list of unknown keys", %{tenant: tenant} do
      dimensions = %{
        "project" => "alpha",
        "unknown1" => "value1",
        "unknown2" => "value2"
      }

      unknown = DimensionValidator.find_unknown_keys_for_tenant(tenant.id, dimensions)

      assert "unknown1" in unknown
      assert "unknown2" in unknown
      refute "project" in unknown
    end

    test "returns empty list when all keys are known", %{tenant: tenant} do
      dimensions = %{
        "project" => "alpha",
        "location" => "nyc"
      }

      assert [] = DimensionValidator.find_unknown_keys_for_tenant(tenant.id, dimensions)
    end
  end

  describe "find_missing_required_for_scope/4" do
    test "returns missing required dimensions", %{tenant: tenant} do
      dimensions = %{
        "project" => "alpha"
      }

      missing =
        DimensionValidator.find_missing_required_for_scope(tenant.id, "invoice", dimensions)

      assert "cost_center" in missing
    end

    test "returns empty list when all required are present", %{tenant: tenant} do
      dimensions = %{
        "cost_center" => "cc-100"
      }

      assert [] =
               DimensionValidator.find_missing_required_for_scope(
                 tenant.id,
                 "invoice",
                 dimensions
               )
    end

    test "returns empty list for scopes with no required dimensions", %{tenant: tenant} do
      dimensions = %{}

      # payment has no required dimensions in our test setup
      assert [] =
               DimensionValidator.find_missing_required_for_scope(
                 tenant.id,
                 "payment",
                 dimensions
               )
    end
  end

  describe "type validation" do
    test "validates number type", %{tenant: tenant} do
      # Valid number
      dimensions = %{
        "budget_code" => 12345,
        "cost_center" => "cc-100"
      }

      assert :ok = DimensionValidator.validate_for_posting(tenant.id, "invoice", dimensions)

      # String that parses as number
      dimensions_string = %{
        "budget_code" => "12345",
        "cost_center" => "cc-100"
      }

      assert :ok =
               DimensionValidator.validate_for_posting(tenant.id, "invoice", dimensions_string)

      # Invalid number
      dimensions_invalid = %{
        "budget_code" => "not_a_number",
        "cost_center" => "cc-100"
      }

      assert {:error, errors} =
               DimensionValidator.validate_for_posting(tenant.id, "invoice", dimensions_invalid)

      assert Enum.any?(errors, fn
               {:type_mismatch, "budget_code", :number, _} -> true
               _ -> false
             end)
    end
  end
end

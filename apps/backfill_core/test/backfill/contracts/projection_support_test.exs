# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.ProjectionSupportTest do
  use ExUnit.Case, async: true

  alias Ash.Resource.Info
  alias Backfill.Contracts.Canonical.Invoice
  alias Backfill.Contracts.Projection
  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.CustomerProjectionMetadata
  alias Backfill.Contracts.Surface.ExpenseProjections
  alias Backfill.Contracts.Surface.InvoiceProjectionMetadata
  alias Backfill.Contracts.Surface.Item, as: ItemContract
  alias Backfill.Contracts.Surface.ItemProjections

  for projection <- Application.spec(:backfill_core, :modules),
      String.ends_with?(Atom.to_string(projection), "ProjectionData"),
      Code.ensure_loaded?(projection),
      function_exported?(projection, :list_row, 1) do
    test "#{inspect(projection)} accepts nulls and requires every declared list attribute" do
      projection = unquote(projection)
      assert [_ | _] = attributes = projection.list_attributes()
      assert Enum.uniq(attributes) == attributes
      document = Map.new(attributes, &{&1, nil})
      row = projection.list_row(document)
      assert is_map(row)
      assert projection.list_row(partial_record(projection, document)) == row

      for field <- attributes do
        assert_raise ArgumentError, "missing projection attribute #{inspect(field)}", fn ->
          projection.list_row(Map.delete(document, field))
        end

        assert_raise ArgumentError, "unloaded projection attribute #{inspect(field)}", fn ->
          projection.list_row(Map.put(document, field, %Ash.NotLoaded{field: field}))
        end
      end
    end
  end

  # Ecto omits unselected keys, while Ash leaves unloaded fields on the resource.
  defp partial_record(projection, selected) do
    name = projection |> Module.split() |> List.last() |> String.trim_trailing("ProjectionData")
    resource = Module.concat(Backfill.Resources.Finance, name)

    unloaded =
      for field <- Info.attribute_names(resource), not Map.has_key?(selected, field) do
        {field, %Ash.NotLoaded{resource: resource, type: :attribute, field: field}}
      end

    struct!(resource, Map.to_list(selected) ++ unloaded)
  end

  test "builds object projections with shared defaults" do
    projection =
      ProjectionSupport.object_projection(
        :item_api_test,
        ItemContract,
        [:name, :sku],
        casing: :camel_case
      )

    assert %Projection{
             name: :item_api_test,
             kind: :object,
             source: ItemContract,
             include: [["name"], ["sku"]],
             casing: :camel_case
           } = projection
  end

  test "builds row projections with flatten path" do
    projection =
      ProjectionSupport.row_projection(
        :invoice_rows_test,
        Invoice,
        :lines,
        [:source_id, "lines.amount"],
        rename: %{"lines.amount" => "line_amount"}
      )

    assert %Projection{
             name: :invoice_rows_test,
             kind: :rows,
             source: Invoice,
             flatten: ["lines"],
             include: [["source_id"], ["lines", "amount"]]
           } = projection

    assert projection.rename == %{"lines.amount" => "line_amount"}
  end

  test "stringifies atom statuses and preserves binaries" do
    assert ProjectionSupport.stringify_status(:pending_approval) == "pending_approval"
    assert ProjectionSupport.stringify_status("approved") == "approved"
    assert ProjectionSupport.stringify_status(nil) == nil
  end

  test "stringifies ids" do
    assert ProjectionSupport.stringify_id(nil) == nil
    assert ProjectionSupport.stringify_id(%Ash.NotLoaded{field: :expense_account_id}) == nil
    assert ProjectionSupport.stringify_id("acct_123") == "acct_123"
    assert ProjectionSupport.stringify_id(42) == "42"
  end

  test "reads both atom and string keys" do
    map = %{"status" => "approved", id: "uuid-1"}

    assert ProjectionSupport.map_get(map, "id") == "uuid-1"
    assert ProjectionSupport.map_get(map, :status) == "approved"
  end

  test "drops required fields without adding a new required list" do
    schema = %{"type" => "object", "required" => ["id", "status", "amount"]}

    assert ProjectionSupport.drop_required_fields(schema, ["id", "status"]) == %{
             "type" => "object",
             "required" => ["amount"]
           }

    assert ProjectionSupport.drop_required_fields(%{"type" => "object"}, "id") == %{
             "type" => "object"
           }
  end

  test "clears required fields" do
    assert ProjectionSupport.clear_required_fields(%{"type" => "object", "required" => ["id"]}) ==
             %{"type" => "object", "required" => []}
  end

  test "builds create input schema with dropped required fields" do
    schema =
      ProjectionSupport.create_input_json_schema(
        ItemProjections.create_input(),
        drop_required: ["product_id"]
      )

    assert schema["type"] == "object"
    refute "product_id" in schema["required"]
    assert "name" in schema["required"]
  end

  test "builds update input schema with cleared required fields" do
    schema = ProjectionSupport.update_input_json_schema(ExpenseProjections.update_input())

    assert schema["type"] == "object"
    assert schema["required"] == []
  end

  test "builds humanized status filter options" do
    assert ProjectionSupport.status_filter_options(~w(pending_approval void)) == [
             {"Pending Approval", "pending_approval"},
             {"Void", "void"}
           ]
  end

  test "metadata helper supports synthetic id columns and dataset properties" do
    assert Enum.any?(CustomerProjectionMetadata.list_columns(), &(&1.id == "id"))

    assert CustomerProjectionMetadata.dataset_json_schema()["items"]["properties"]["id"] == %{
             "type" => "string",
             "format" => "uuid"
           }
  end

  test "metadata helper supports generated status filter options" do
    assert InvoiceProjectionMetadata.status_filter_options() == [
             {"Draft", "draft"},
             {"Pending Approval", "pending_approval"},
             {"Approved", "approved"},
             {"Rejected", "rejected"},
             {"Void", "void"}
           ]
  end
end

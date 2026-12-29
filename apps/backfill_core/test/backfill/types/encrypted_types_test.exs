# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Types.EncryptedTypesTest do
  use ExUnit.Case, async: true

  require Ash.Query

  alias Ash.Error.Query.{InvalidFilterReference, UnsortableField}
  alias Ash.Resource.Info
  alias Backfill.Resources.{SourcePayload, Tenant, TenantSecret}
  alias Backfill.Types.{EncryptedPayload, Secret}

  test "encrypted attributes allow nil checks but reject database comparisons and sorting" do
    for {resource, field, value} <- [
          {Tenant, :encrypted_tax_id, "synthetic tax ID"},
          {TenantSecret, :encrypted_value, "synthetic credential"},
          {SourcePayload, :encrypted_payload, %{"event" => "example"}}
        ] do
      attribute = Info.attribute(resource, field)
      assert Ash.Type.storage_stability(attribute.type, attribute.constraints) == :runtime

      assert Ash.Query.filter(resource, is_nil(^Ash.Expr.ref(field))).valid?

      comparison = Ash.Query.filter(resource, ^Ash.Expr.ref(field) == ^value)
      assert [%InvalidFilterReference{field: ^field, nil_check?: true}] = comparison.errors
      assert [%UnsortableField{field: ^field}] = Ash.Query.sort(resource, field).errors
    end
  end

  test "the configured Ecto types round-trip secrets and compressed payloads" do
    for {type, value} <- [
          {Secret, "synthetic credential"},
          {EncryptedPayload, %{"body" => String.duplicate("x", 5000)}}
        ] do
      ecto_type = Ash.Type.ecto_type(type)
      assert {:ok, ciphertext} = Ecto.Type.dump(ecto_type, value)
      assert {:ok, ^value} = Ecto.Type.load(ecto_type, ciphertext)
    end
  end
end

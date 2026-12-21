# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Payloads.Vendor do
  @moduledoc """
  Embedded schema for validating inbound vendor payloads from external systems.

  Validates vendor data including name, contact information, currency, and tax IDs.
  """
  use Ecto.Schema

  @uuid_string ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
  @account_reference_fields [:default_expense_account_id, :accounts_payable_account_id]

  use Backfill.Inbound.Payloads.Base,
    cast: [
      :id,
      :vendor_id,
      :source_id,
      :connection_id,
      :source_system,
      :name,
      :email,
      :phone,
      :currency,
      :company_name,
      :default_expense_account_id,
      :accounts_payable_account_id,
      :category_ids,
      :address,
      :tax_ids,
      :tax_id_number,
      :tax_id_type,
      :metadata
    ],
    required: [:vendor_id, :name],
    default_source_from: :vendor_id

  @primary_key false
  embedded_schema do
    field(:id, :string)
    field(:vendor_id, :string)
    field(:source_id, :string)
    field(:connection_id, :string)
    field(:source_system, :string)
    field(:name, :string)
    field(:email, :string)
    field(:phone, :string)
    field(:currency, :string)
    field(:company_name, :string)
    field(:default_expense_account_id, Ecto.UUID)
    field(:accounts_payable_account_id, Ecto.UUID)
    field(:category_ids, {:array, :string}, default: [])
    field(:address, :map)
    field(:tax_ids, {:array, :map})
    field(:tax_id_number, :string)
    field(:tax_id_type, :string)
    field(:metadata, :map)
  end

  def after_base_changeset(changeset) do
    changeset
    |> validate_account_reference_fields()
    |> normalize_tax_id_type()
  end

  defp validate_account_reference_fields(%Ecto.Changeset{params: params} = changeset) do
    Enum.reduce(@account_reference_fields, changeset, fn field, acc ->
      raw_value = payload_value(params, field)

      invalid_account_reference? =
        is_binary(raw_value) and raw_value != "" and not Regex.match?(@uuid_string, raw_value)

      if invalid_account_reference? and not Keyword.has_key?(acc.errors, field) do
        add_error(acc, field, "is invalid")
      else
        acc
      end
    end)
  end

  defp normalize_tax_id_type(%Ecto.Changeset{params: params} = changeset) do
    raw_type = payload_value(params, :tax_id_type)
    normalized_type = if is_binary(raw_type), do: String.downcase(raw_type), else: raw_type

    cond do
      normalized_type in ["ssn", "ein"] ->
        put_change(changeset, :tax_id_type, normalized_type)

      is_nil(normalized_type) or normalized_type == "" ->
        changeset

      true ->
        add_error(changeset, :tax_id_type, "must be one of: ssn, ein")
    end
  end

  defp payload_value(params, field) do
    Map.get(params, Atom.to_string(field)) || Map.get(params, field)
  end
end

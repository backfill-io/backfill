# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Canonical.Vendor do
  @moduledoc """
  Canonical representation for vendors.

  Uses the Entity protocol for shared entity behavior.
  """

  use Backfill.Canonical.Behaviors.Entity

  alias Backfill.Canonical.Behaviors.Entity
  alias Backfill.Canonical.Document, as: CanonicalDoc
  alias Backfill.Canonical.Shared.{Address, Contact}

  defstruct [
    # Identity fields
    :id,
    :source_id,
    :source_system,
    :connection_id,

    # Core fields
    :name,
    :company_name,
    :email,
    :phone,
    :currency,
    :entity_type,

    # Relationships
    :parent_id,
    :subsidiary_of_id,
    :default_expense_account_id,
    :accounts_payable_account_id,
    :category_ids,
    :payment_terms,
    :payment_method,

    # Address and contact info
    :billing_address,
    :shipping_address,
    :contacts,

    # Tax information
    :tax_ids,
    :tax_id_number,
    :tax_id_type,
    is_1099_eligible: false,
    w9_on_file: false,
    dimensions: %{},
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          source_id: String.t() | nil,
          source_system: String.t() | nil,
          connection_id: String.t() | nil,
          name: String.t() | nil,
          company_name: String.t() | nil,
          email: String.t() | nil,
          phone: String.t() | nil,
          currency: String.t() | nil,
          entity_type: :individual | :company | nil,
          parent_id: String.t() | nil,
          subsidiary_of_id: String.t() | nil,
          default_expense_account_id: String.t() | nil,
          accounts_payable_account_id: String.t() | nil,
          category_ids: [String.t()],
          payment_terms: String.t() | nil,
          payment_method: String.t() | nil,
          billing_address: Address.t() | nil,
          shipping_address: Address.t() | nil,
          contacts: [Contact.t()],
          tax_ids: [map()] | nil,
          tax_id_number: String.t() | nil,
          tax_id_type: String.t() | nil,
          is_1099_eligible: boolean(),
          w9_on_file: boolean(),
          dimensions: map(),
          metadata: map() | nil
        }

  @impl Entity
  def entity_id(%__MODULE__{id: id}), do: id

  @impl Entity
  def entity_type, do: :vendor

  @doc """
  Transforms a validated payload into the canonical vendor representation.

  Omitted tax IDs and metadata stay absent from the serialized sync payload.
  """
  def from_payload(payload) do
    %__MODULE__{
      id: payload.id,
      source_id: payload.source_id,
      source_system: payload.source_system || "api",
      connection_id: payload.connection_id,
      name: payload.name,
      company_name: Map.get(payload, :company_name),
      email: payload.email,
      phone: payload.phone,
      currency: payload.currency,
      entity_type: Map.get(payload, :entity_type),
      parent_id: Map.get(payload, :parent_id),
      subsidiary_of_id: Map.get(payload, :subsidiary_of_id),
      default_expense_account_id: Map.get(payload, :default_expense_account_id),
      accounts_payable_account_id: Map.get(payload, :accounts_payable_account_id),
      category_ids: Map.get(payload, :category_ids) || [],
      payment_terms: Map.get(payload, :payment_terms),
      payment_method: Map.get(payload, :payment_method),
      billing_address: Entity.normalize_address(Map.get(payload, :billing_address)),
      shipping_address: Entity.normalize_address(Map.get(payload, :shipping_address)),
      contacts: Entity.normalize_contacts(Map.get(payload, :contacts)),
      tax_ids: Map.get(payload, :tax_ids),
      tax_id_number: normalize_tax_id_number(Map.get(payload, :tax_id_number)),
      tax_id_type: normalize_tax_id_type(Map.get(payload, :tax_id_type)),
      is_1099_eligible: Map.get(payload, :is_1099_eligible, false),
      w9_on_file: Map.get(payload, :w9_on_file, false),
      dimensions: Map.get(payload, :dimensions, %{}) || %{},
      metadata: payload.metadata
    }
  end

  @doc """
  Converts the canonical struct into a deeply string-keyed, serialization friendly map.
  """
  def to_map(%__MODULE__{} = canonical) do
    CanonicalDoc.to_serializable_map(canonical)
  end

  defp normalize_tax_id_number(nil), do: nil

  defp normalize_tax_id_number(value) when is_binary(value) do
    digits = String.replace(value, ~r/\D/, "")
    if digits == "", do: nil, else: digits
  end

  defp normalize_tax_id_number(value), do: value

  defp normalize_tax_id_type(nil), do: nil

  defp normalize_tax_id_type(type) when type in [:ssn, :ein], do: Atom.to_string(type)

  defp normalize_tax_id_type(type) when is_binary(type) do
    case String.downcase(type) do
      "ssn" -> "ssn"
      "ein" -> "ein"
      _ -> nil
    end
  end

  defp normalize_tax_id_type(_), do: nil
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Customer do
  @moduledoc """
  Ash resource for customer canonical documents.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Finance,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Ash.Changeset
  alias Backfill.Addresses.CountryCode
  alias Backfill.Canonical.Attributes
  alias Backfill.TaxIdPrivacy

  import Backfill.Resources.Finance.Lookups, only: [address_present?: 1]

  @legacy_false_tax_statuses ["", "false", "no", "none", "0"]
  @legacy_tax_statuses %{
    "true" => :exempt,
    "yes" => :exempt,
    "y" => :exempt,
    "exempt" => :exempt,
    "pending" => :pending,
    "reverse_charge" => :reverse_charge,
    "reverse charge" => :reverse_charge
  }

  @canonical_fields ~w(
    name email phone currency company_name description credit_limit sales_rep_id
    price_level_id tax_exempt
  )a

  postgres do
    table("finance_customers")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:connection_id, :uuid, allow_nil?: true)
    attribute(:source_system, :string, allow_nil?: false)
    attribute(:source_id, :string, allow_nil?: false)
    attribute(:name, :string, allow_nil?: false)
    attribute(:email, :string)
    attribute(:phone, :string)
    attribute(:currency, :string)
    # Storing as map[] for now, should be list of maps
    attribute(:tax_ids, {:array, :map}, default: [], sensitive?: true)
    attribute(:metadata, :map, default: %{})

    # Enhanced customer fields (9.6.8)
    attribute(:tax_exempt, :string)

    attribute :tax_exempt_status, :atom do
      constraints(one_of: [:none, :exempt, :pending, :reverse_charge])
      default(:none)
      allow_nil?(false)
    end

    attribute(:tax_exempt_reason, :string)
    attribute(:tax_exemption_certificate, :map, default: %{}, sensitive?: true)
    attribute(:source_metadata, :map, default: %{})
    attribute(:company_name, :string)
    attribute(:description, :string)
    attribute(:credit_limit, :decimal)
    attribute(:sales_rep_id, :string)
    attribute(:price_level_id, :string)
    attribute(:category_ids, {:array, :string}, default: [])

    timestamps(type: :utc_datetime_usec)
  end

  identities do
    # With attribute-based multitenancy, tenant_id must be in the identity
    # because AshPostgres adds it to the ON CONFLICT clause
    identity(:source_identity, [:tenant_id, :connection_id, :source_system, :source_id])
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    has_many :addresses, Backfill.Resources.Finance.Address do
      destination_attribute(:addressable_id)
      filter(expr(addressable_type == "customer"))
    end
  end

  actions do
    defaults([:read, :destroy])

    update :update do
      require_atomic?(false)

      argument(:address, :map, allow_nil?: true)
      argument(:billing_address, :map, allow_nil?: true)
      argument(:shipping_address, :map, allow_nil?: true)

      accept([
        :name,
        :company_name,
        :email,
        :phone,
        :currency,
        :tax_exempt,
        :tax_exempt_status,
        :tax_exempt_reason,
        :tax_exemption_certificate,
        :description,
        :credit_limit,
        :sales_rep_id,
        :price_level_id,
        :category_ids,
        :metadata
      ])

      change(&TaxIdPrivacy.preserve_api_metadata/2)

      change(fn changeset, _ctx ->
        address_args = %{
          "address" => Changeset.get_argument(changeset, :address),
          "billing_address" => Changeset.get_argument(changeset, :billing_address),
          "shipping_address" => Changeset.get_argument(changeset, :shipping_address)
        }

        Changeset.after_action(changeset, fn _changeset, customer ->
          upsert_customer_addresses(customer, address_args)
          {:ok, customer}
        end)
      end)
    end

    create :ingest do
      description("Upsert canonical customer")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)

      upsert?(true)
      upsert_identity(:source_identity)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_argument(changeset, :tenant_id)
        canonical = Changeset.get_argument(changeset, :canonical)

        attrs =
          Attributes.from_canonical(canonical, @canonical_fields, %{
            tenant_id: tenant_id,
            connection_id: Map.get(canonical, "connection_id"),
            source_system: Map.get(canonical, "source_system") || "api",
            source_id: Map.get(canonical, "source_id"),
            category_ids: Map.get(canonical, "category_ids") || [],
            tax_exempt_status: tax_exempt_status(canonical),
            tax_exempt_reason: tax_exempt_reason(canonical),
            tax_exemption_certificate:
              Map.get(canonical, "tax_exemption_certificate") ||
                Map.get(canonical, "taxExemptionCertificate") || %{},
            source_metadata: Map.get(canonical, "source_metadata") || %{},
            tax_ids: Map.get(canonical, "tax_ids") || [],
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Changeset.force_change_attributes(changeset, attrs)
      end)

      change(fn changeset, _ctx ->
        canonical = Changeset.get_argument(changeset, :canonical) || %{}

        Changeset.after_action(changeset, fn _changeset, customer ->
          upsert_customer_addresses(customer, canonical)
          {:ok, customer}
        end)
      end)
    end

    read :by_source do
      description("List customers filtered by source system")
      argument(:source_system, :string, allow_nil?: false)

      filter(expr(source_system == ^arg(:source_system)))
    end

    read :by_email do
      description("Find customer by email")
      argument(:email, :string, allow_nil?: false)

      filter(expr(email == ^arg(:email)))
    end

    read :search do
      description("Search customers by name or email")
      argument(:query, :string, allow_nil?: false)

      filter(expr(contains(name, ^arg(:query)) or contains(email, ^arg(:query))))
    end
  end

  @doc """
  Upsert a customer's billing and shipping addresses in `finance_addresses`
  from the canonical address fields.

  `canonical` may carry either `"billing_address"` or the legacy singular
  `"address"` key for the billing slot, plus optional `"shipping_address"`.
  """
  @spec upsert_customer_addresses(map(), map()) :: :ok
  def upsert_customer_addresses(customer, canonical) do
    alias Backfill.Domains.Finance

    source_system = customer.source_system || "manual"
    source_id = customer.source_id || customer.id

    billing = Map.get(canonical, "billing_address") || Map.get(canonical, "address")
    shipping = Map.get(canonical, "shipping_address")

    if address_present?(billing) do
      Finance.upsert_address(
        address_attrs(customer, billing, "billing", source_system, source_id, true, false),
        authorize?: false,
        tenant: customer.tenant_id
      )
    end

    if address_present?(shipping) do
      Finance.upsert_address(
        address_attrs(customer, shipping, "shipping", source_system, source_id, false, true),
        authorize?: false,
        tenant: customer.tenant_id
      )
    end
  end

  defp address_attrs(
         customer,
         addr,
         type,
         source_system,
         source_id,
         default_billing,
         default_shipping
       ) do
    country = fetch(addr, "country")

    %{
      tenant_id: customer.tenant_id,
      addressable_type: "customer",
      addressable_id: customer.id,
      address_type: type,
      is_default_billing: default_billing,
      is_default_shipping: default_shipping,
      addressee: fetch(addr, "addressee"),
      attention: fetch(addr, "attention"),
      line1: fetch(addr, "line1"),
      line2: fetch(addr, "line2"),
      line3: fetch(addr, "line3"),
      city: fetch(addr, "city"),
      state: fetch(addr, "state"),
      postal_code: fetch(addr, "postal_code"),
      country: country,
      country_code: fetch(addr, "country_code") || CountryCode.resolve(country),
      phone: fetch(addr, "phone"),
      is_residential: fetch(addr, "is_residential") || false,
      source_system: source_system,
      source_id: "#{source_id}-#{type}"
    }
  end

  defp fetch(addr, key) when is_map(addr) do
    Map.get(addr, key) || Map.get(addr, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(addr, key)
  end

  defp fetch(_, _), do: nil

  defp tax_exempt_status(canonical) do
    explicit =
      Map.get(canonical, "tax_exempt_status") ||
        Map.get(canonical, "taxExemptStatus")

    case status_atom(explicit) do
      status when status in [:none, :exempt, :pending, :reverse_charge] ->
        status

      _ ->
        canonical
        |> legacy_tax_exempt_value()
        |> legacy_tax_exempt_status()
    end
  end

  defp tax_exempt_reason(canonical) do
    explicit =
      Map.get(canonical, "tax_exempt_reason") ||
        Map.get(canonical, "taxExemptReason")

    legacy =
      Map.get(canonical, "tax_exempt") ||
        Map.get(canonical, "taxExempt")

    cond do
      is_binary(explicit) and String.trim(explicit) != "" ->
        explicit

      is_binary(legacy) and legacy_tax_exempt_reason?(legacy) ->
        legacy

      true ->
        nil
    end
  end

  defp status_atom(value) when value in [:none, :exempt, :pending, :reverse_charge], do: value

  defp status_atom(value) when is_binary(value) do
    case String.downcase(String.trim(value)) do
      "none" -> :none
      "exempt" -> :exempt
      "pending" -> :pending
      "reverse_charge" -> :reverse_charge
      "reverse charge" -> :reverse_charge
      _ -> nil
    end
  end

  defp status_atom(_), do: nil

  defp legacy_tax_exempt_value(canonical) do
    Map.get(canonical, "tax_exempt") ||
      Map.get(canonical, "taxExempt")
  end

  defp legacy_tax_exempt_status(true), do: :exempt

  defp legacy_tax_exempt_status(value) when is_binary(value),
    do: legacy_tax_exempt_string_status(value)

  defp legacy_tax_exempt_status(_), do: :none

  defp legacy_tax_exempt_string_status(value) do
    normalized = normalize_legacy_tax_string(value)

    cond do
      normalized in @legacy_false_tax_statuses ->
        :none

      Map.has_key?(@legacy_tax_statuses, normalized) ->
        Map.fetch!(@legacy_tax_statuses, normalized)

      true ->
        :exempt
    end
  end

  defp legacy_tax_exempt_reason?(value) do
    normalized = normalize_legacy_tax_string(value)

    normalized not in ["1"] and
      normalized not in @legacy_false_tax_statuses and
      not Map.has_key?(@legacy_tax_statuses, normalized)
  end

  defp normalize_legacy_tax_string(value) do
    value
    |> String.trim()
    |> String.downcase()
  end
end

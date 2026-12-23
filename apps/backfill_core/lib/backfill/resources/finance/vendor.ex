# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Vendor do
  @moduledoc """
  Ash resource for vendor canonical documents.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Ledger,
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

  @canonical_fields ~w(
    name company_name email phone currency default_expense_account_id
    accounts_payable_account_id
  )a

  postgres do
    table("finance_vendors")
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
    attribute(:company_name, :string)
    attribute(:email, :string)
    attribute(:phone, :string)
    attribute(:currency, :string)
    attribute(:default_expense_account_id, :uuid)
    attribute(:accounts_payable_account_id, :uuid)
    attribute(:category_ids, {:array, :string}, default: [])
    attribute(:tax_ids, {:array, :map}, default: [], sensitive?: true)
    attribute(:tax_id_number, :string, sensitive?: true)

    attribute :tax_id_type, :atom do
      constraints(one_of: [:ssn, :ein])
    end

    attribute(:metadata, :map, default: %{})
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
      filter(expr(addressable_type == "vendor"))
    end
  end

  actions do
    defaults([:read, :destroy])

    read :search do
      description("Search vendors by name")
      argument(:query, :string, allow_nil?: false)

      filter(expr(contains(name, ^arg(:query))))
    end

    update :update do
      require_atomic?(false)

      argument(:address, :map, allow_nil?: true)

      accept([
        :name,
        :company_name,
        :email,
        :phone,
        :currency,
        :default_expense_account_id,
        :accounts_payable_account_id,
        :category_ids,
        :tax_ids,
        :tax_id_number,
        :tax_id_type,
        :metadata
      ])

      change(fn changeset, _ctx -> normalize_tax_id_fields(changeset) end)
      change(&TaxIdPrivacy.preserve_api_metadata/2)

      change(fn changeset, _ctx ->
        addr = Changeset.get_argument(changeset, :address)

        Changeset.after_action(changeset, fn _changeset, vendor ->
          upsert_vendor_address(vendor, addr)
          {:ok, vendor}
        end)
      end)
    end

    create :ingest do
      primary?(true)
      upsert?(true)
      upsert_identity(:source_identity)

      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :name,
        :company_name,
        :email,
        :phone,
        :currency,
        :default_expense_account_id,
        :accounts_payable_account_id,
        :category_ids,
        :tax_ids,
        :tax_id_number,
        :tax_id_type,
        :metadata
      ])

      argument(:address, :map, allow_nil?: true)
      argument(:canonical, :map, allow_nil?: true)

      change(fn changeset, _ctx ->
        case Changeset.get_argument(changeset, :canonical) do
          canonical when is_map(canonical) ->
            attrs =
              Attributes.from_canonical(canonical, @canonical_fields, %{
                tenant_id: Changeset.get_attribute(changeset, :tenant_id),
                connection_id: Map.get(canonical, "connection_id"),
                source_system: Map.get(canonical, "source_system") || "api",
                source_id: Map.get(canonical, "source_id") || Map.get(canonical, "vendor_id"),
                category_ids: Map.get(canonical, "category_ids") || []
              })
              |> Map.merge(optional_vendor_fields(canonical))

            Changeset.force_change_attributes(changeset, attrs)

          _ ->
            changeset
        end
      end)

      change(fn changeset, _ctx -> normalize_tax_id_fields(changeset) end)
      change(&TaxIdPrivacy.preserve_api_metadata/2)

      change(fn changeset, _ctx ->
        canonical = Changeset.get_argument(changeset, :canonical) || %{}
        addr = Changeset.get_argument(changeset, :address) || Map.get(canonical, "address")

        Changeset.after_action(changeset, fn _changeset, vendor ->
          upsert_vendor_address(vendor, addr)
          {:ok, vendor}
        end)
      end)
    end
  end

  @doc """
  Upsert the vendor's default billing address in `finance_addresses` from the
  supplied address map.
  """
  @spec upsert_vendor_address(map(), map() | nil) :: :ok
  def upsert_vendor_address(vendor, addr) do
    alias Backfill.Domains.Finance

    if address_present?(addr) do
      source_system = vendor.source_system || "manual"
      source_id = vendor.source_id || vendor.id
      country = fetch(addr, "country")

      Finance.upsert_address(
        %{
          tenant_id: vendor.tenant_id,
          addressable_type: "vendor",
          addressable_id: vendor.id,
          address_type: "billing",
          is_default_billing: true,
          is_default_shipping: false,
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
          source_id: "#{source_id}-billing"
        },
        authorize?: false,
        tenant: vendor.tenant_id
      )
    end
  end

  defp fetch(addr, key) when is_map(addr) do
    Map.get(addr, key) || Map.get(addr, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(addr, key)
  end

  defp fetch(_, _), do: nil

  # Ash upserts explicitly changed attributes. An omitted field must stay out
  # of the change set so a sync preserves tax details and 1099 settings.
  defp optional_vendor_fields(canonical) do
    canonical
    |> Map.take(~w(tax_ids tax_id_number tax_id_type metadata))
    |> Map.new(fn
      {"metadata", value} -> {:metadata, value || %{}}
      {"tax_ids", value} -> {:tax_ids, value || []}
      {"tax_id_number", value} -> {:tax_id_number, value}
      {"tax_id_type", value} -> {:tax_id_type, normalize_tax_id_type(value)}
    end)
  end

  defp normalize_tax_id_fields(changeset) do
    changeset
    |> Changeset.update_change(:tax_id_number, &normalize_tax_id_number/1)
    |> Changeset.update_change(:tax_id_type, &normalize_tax_id_type/1)
  end

  defp normalize_tax_id_number(nil), do: nil

  defp normalize_tax_id_number(value) when is_binary(value) do
    digits = String.replace(value, ~r/\D/, "")
    if digits == "", do: nil, else: digits
  end

  defp normalize_tax_id_number(value), do: value

  defp normalize_tax_id_type(type) when type in [:ssn, :ein], do: type

  defp normalize_tax_id_type(type) when is_binary(type) do
    case String.downcase(type) do
      "ssn" -> :ssn
      "ein" -> :ein
      _ -> nil
    end
  end

  defp normalize_tax_id_type(_), do: nil
end

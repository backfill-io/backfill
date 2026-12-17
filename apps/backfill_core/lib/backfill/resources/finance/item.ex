# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Item do
  @moduledoc """
  Ash resource for product/item canonical documents.

  Items represent products or services that can be sold or purchased.
  Following the QBO/Xero pattern, items have:

  - **item_type**: `:service` or `:good` (product)
  - **is_sold**: Whether this item is sold to customers
  - **is_purchased**: Whether this item is purchased from vendors
  - **track_inventory**: For products, whether to track quantity on hand

  ## Account Assignments

  Accounts are conditionally required based on the item configuration:

  | Condition | Required Account |
  |-----------|------------------|
  | `is_sold` | `revenue_account_id` |
  | `is_purchased` AND NOT `track_inventory` | `expense_account_id` |
  | `track_inventory` | `asset_account_id`, `cogs_account_id` |

  ## Examples

  SaaS subscription (sold only):
      %{item_type: :service, is_sold: true, revenue_account_id: "..."}

  Office supplies (purchased only):
      %{item_type: :good, is_purchased: true, expense_account_id: "..."}

  Product for resale with inventory:
      %{item_type: :good, is_sold: true, is_purchased: true, track_inventory: true,
        revenue_account_id: "...", asset_account_id: "...", cogs_account_id: "..."}
  """
  use Ash.Resource,
    domain: Backfill.Domains.Finance,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  alias Ash.Changeset
  alias Backfill.Canonical.Attributes
  alias Backfill.Contracts.ItemTypeNormalizer
  import Ash.Expr
  require Ash.Query

  @canonical_fields ~w(
    name description sku type unit_label quantity_on_hand reorder_point
    revenue_account_id expense_account_id
    cogs_account_id preferred_vendor_id class_id subsidiary_id
  )a

  postgres do
    table("finance_items")
    repo(Backfill.Repo)

    references do
      reference(:revenue_account, on_delete: :nilify)
      reference(:expense_account, on_delete: :nilify)
      reference(:asset_account, on_delete: :nilify)
      reference(:cogs_account, on_delete: :nilify)
    end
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
    attribute(:description, :string)
    attribute(:sku, :string)
    attribute(:active, :boolean, default: true)

    # Item classification
    attribute :item_type, :atom do
      constraints(one_of: [:service, :good])
      default(:service)
      description("Whether this is a service or product")
    end

    # Legacy type field for backwards compatibility with existing data
    attribute(:type, :string, default: "unknown")

    # Sales/Purchase/Inventory flags
    attribute :is_sold, :boolean do
      default(true)
      description("Whether this item is sold to customers")
    end

    attribute :is_purchased, :boolean do
      default(false)
      description("Whether this item is purchased from vendors")
    end

    attribute :track_inventory, :boolean do
      default(false)
      description("For products, whether to track quantity on hand")
    end

    # Pricing
    attribute(:unit_price, :decimal, description: "Default sales price per unit")
    attribute(:purchase_cost, :decimal, description: "Default purchase cost per unit")
    attribute(:unit_label, :string, description: "Unit of measure (e.g., 'hour', 'each')")

    # Inventory tracking (when track_inventory is true)
    attribute(:quantity_on_hand, :decimal, default: Decimal.new(0))
    attribute(:reorder_point, :decimal, description: "Quantity at which to reorder")
    attribute(:preferred_vendor_id, :string)
    attribute(:class_id, :string)
    attribute(:subsidiary_id, :string)
    attribute(:locations, {:array, :map}, default: [])

    attribute(:metadata, :map, default: %{})
    timestamps(type: :utc_datetime_usec)
  end

  identities do
    identity(:source_identity, [:tenant_id, :connection_id, :source_system, :source_id])
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    # Account assignments
    belongs_to :revenue_account, Backfill.Resources.Finance.Account do
      attribute_type(:uuid)
      description("Revenue account when this item is sold")
    end

    belongs_to :expense_account, Backfill.Resources.Finance.Account do
      attribute_type(:uuid)
      description("Expense account when this item is purchased (non-inventory)")
    end

    belongs_to :asset_account, Backfill.Resources.Finance.Account do
      attribute_type(:uuid)
      description("Inventory asset account (for inventory items)")
    end

    belongs_to :cogs_account, Backfill.Resources.Finance.Account do
      attribute_type(:uuid)
      description("Cost of goods sold account (for inventory items)")
    end
  end

  validations do
    # Account validations only apply to manual creates/updates, not external imports
    # External systems (Stripe, QBO, etc.) don't have our account IDs
    # We check the action name since :ingest is also a create-type action

    # If sold, revenue account is required (manual actions only)
    validate(fn changeset, _ctx ->
      action_name = changeset.action && changeset.action.name

      if action_name in [:create, :update] do
        is_sold = Changeset.get_attribute(changeset, :is_sold)
        revenue_account_id = Changeset.get_attribute(changeset, :revenue_account_id)

        if is_sold && is_nil(revenue_account_id) do
          {:error,
           field: :revenue_account_id,
           message: "Revenue account is required for items that are sold"}
        else
          :ok
        end
      else
        :ok
      end
    end)

    # If purchased and NOT tracking inventory, expense account is required (manual actions only)
    validate(fn changeset, _ctx ->
      action_name = changeset.action && changeset.action.name

      if action_name in [:create, :update] do
        is_purchased = Changeset.get_attribute(changeset, :is_purchased)
        track_inventory = Changeset.get_attribute(changeset, :track_inventory)
        expense_account_id = Changeset.get_attribute(changeset, :expense_account_id)

        if is_purchased && !track_inventory && is_nil(expense_account_id) do
          {:error,
           field: :expense_account_id,
           message: "Expense account is required for purchased items that don't track inventory"}
        else
          :ok
        end
      else
        :ok
      end
    end)

    # If tracking inventory, asset and COGS accounts are required (manual actions only)
    validate(fn changeset, _ctx ->
      action_name = changeset.action && changeset.action.name

      if action_name in [:create, :update] do
        track_inventory = Changeset.get_attribute(changeset, :track_inventory)
        asset_account_id = Changeset.get_attribute(changeset, :asset_account_id)
        cogs_account_id = Changeset.get_attribute(changeset, :cogs_account_id)

        cond do
          track_inventory && is_nil(asset_account_id) ->
            {:error,
             field: :asset_account_id, message: "Asset account is required for inventory items"}

          track_inventory && is_nil(cogs_account_id) ->
            {:error,
             field: :cogs_account_id, message: "COGS account is required for inventory items"}

          true ->
            :ok
        end
      else
        :ok
      end
    end)

    # Only goods can track inventory
    validate(attribute_equals(:item_type, :good),
      where: [attribute_equals(:track_inventory, true)],
      message: "Only physical goods can track inventory"
    )

    # Must be sold or purchased (or both)
    validate(fn changeset, _context ->
      is_sold = Changeset.get_attribute(changeset, :is_sold)
      is_purchased = Changeset.get_attribute(changeset, :is_purchased)

      if is_sold || is_purchased do
        :ok
      else
        {:error, field: :is_sold, message: "Item must be either sold or purchased (or both)"}
      end
    end)
  end

  actions do
    defaults([:read, :destroy])

    update :update do
      require_atomic?(false)

      accept([
        :name,
        :description,
        :sku,
        :active,
        :item_type,
        :type,
        :is_sold,
        :is_purchased,
        :track_inventory,
        :unit_price,
        :purchase_cost,
        :unit_label,
        :quantity_on_hand,
        :reorder_point,
        :revenue_account_id,
        :expense_account_id,
        :asset_account_id,
        :cogs_account_id,
        :preferred_vendor_id,
        :class_id,
        :subsidiary_id,
        :locations,
        :metadata
      ])
    end

    create :create do
      accept([
        :tenant_id,
        :connection_id,
        :source_system,
        :source_id,
        :name,
        :description,
        :sku,
        :active,
        :item_type,
        :type,
        :is_sold,
        :is_purchased,
        :track_inventory,
        :unit_price,
        :purchase_cost,
        :unit_label,
        :quantity_on_hand,
        :reorder_point,
        :revenue_account_id,
        :expense_account_id,
        :asset_account_id,
        :cogs_account_id,
        :preferred_vendor_id,
        :class_id,
        :subsidiary_id,
        :locations,
        :metadata
      ])
    end

    create :ingest do
      description("Upsert canonical product")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)

      upsert?(true)
      upsert_identity(:source_identity)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_argument(changeset, :tenant_id)
        canonical = Changeset.get_argument(changeset, :canonical)

        # Map item_type from string if provided
        item_type =
          canonical
          |> Map.get("item_type", Map.get(canonical, "type"))
          |> ItemTypeNormalizer.resource_atom()
          |> Kernel.||(:service)

        attrs =
          Attributes.from_canonical(canonical, @canonical_fields, %{
            tenant_id: tenant_id,
            connection_id: Map.get(canonical, "connection_id"),
            source_system: Map.get(canonical, "source_system") || "api",
            source_id: Map.get(canonical, "source_id") || Map.get(canonical, "product_id"),
            active: Map.get(canonical, "active", true),
            item_type: item_type,
            is_sold: Map.get(canonical, "is_sold", true),
            is_purchased: Map.get(canonical, "is_purchased", false),
            track_inventory:
              Map.get(canonical, "track_inventory", Map.get(canonical, "track_quantity", false)),
            unit_price:
              parse_decimal(
                Map.get(canonical, "unit_price") || Map.get(canonical, "default_price")
              ),
            purchase_cost:
              parse_decimal(Map.get(canonical, "purchase_cost") || Map.get(canonical, "cost")),
            asset_account_id:
              Map.get(canonical, "asset_account_id") || Map.get(canonical, "inventory_account_id"),
            locations: Map.get(canonical, "locations") || [],
            metadata: Map.get(canonical, "metadata") || %{}
          })

        Enum.reduce(attrs, changeset, fn {field, value}, acc ->
          if value != nil do
            Changeset.force_change_attribute(acc, field, value)
          else
            acc
          end
        end)
      end)
    end

    read :by_source do
      description("List items/products filtered by source system")
      argument(:source_system, :string, allow_nil?: false)

      filter(expr(source_system == ^arg(:source_system)))
    end

    read :by_item_type do
      description("List items filtered by item type")
      argument(:item_type, :atom, allow_nil?: false)

      filter(expr(item_type == ^arg(:item_type)))
    end

    read :sold_items do
      description("List items that are sold")

      filter(expr(is_sold == true and active == true))
    end

    read :purchased_items do
      description("List items that are purchased")

      filter(expr(is_purchased == true and active == true))
    end

    read :inventory_items do
      description("List items with inventory tracking")

      filter(expr(track_inventory == true and active == true))
    end

    read :active_by_source do
      description("List active items for a source system")
      argument(:source_system, :string, allow_nil?: false)

      filter(expr(source_system == ^arg(:source_system) and active == true))
    end

    read :search do
      description("Search items by name, description, or SKU")
      argument(:query, :string, allow_nil?: false)

      prepare(fn query, _context ->
        search_pattern = "%#{Ash.Query.get_argument(query, :query)}%"

        Ash.Query.filter(
          query,
          expr(
            ilike(name, ^search_pattern) or ilike(description, ^search_pattern) or
              ilike(sku, ^search_pattern)
          )
        )
      end)
    end
  end

  defp parse_decimal(nil), do: nil
  defp parse_decimal(%Decimal{} = d), do: d

  defp parse_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, _} -> decimal
      :error -> nil
    end
  end

  defp parse_decimal(value) when is_number(value), do: Decimal.new(value)
  defp parse_decimal(_), do: nil
end

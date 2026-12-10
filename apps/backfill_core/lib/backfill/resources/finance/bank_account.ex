# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankAccount do
  @moduledoc """
  Ash resource for bank accounts linked via bank feeds.

  Represents a bank account or credit card connected for transaction import.
  Each bank account is linked to a GL account (asset for bank, liability for credit card).

  Provider balance observations use `balance_as_of` as their clock. The narrow
  `observe_balance` action leaves `updated_at` unchanged so existing posting and
  reconciliation reads keep their accounting authority. Other account mutations
  continue to advance `updated_at` and invalidate stale accounting reads.
  """
  use Ash.Resource,
    domain: Backfill.Domains.Banking,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Backfill.Notifiers.AuditNotifier]

  use Backfill.ResourceRls

  # A banking writer may identify the account being linked without general feed read access.
  policies do
    bypass [
      action(:financial_connections_link_candidates),
      {Backfill.Checks.HasPermission, permission: "banking:write"}
    ] do
      authorize_if({Backfill.Checks.TenantMatch, []})
    end
  end

  use Backfill.ResourcePolicy, read: "banking:read", write: "banking:write"

  alias Ash.Changeset

  @valid_account_types ~w(checking savings credit_card money_market other)

  postgres do
    table("finance_bank_accounts")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    # Provider identification
    attribute(:source_system, :string, allow_nil?: false)
    attribute(:source_id, :string, allow_nil?: false)

    attribute(:previous_financial_connections_ids, {:array, :string},
      allow_nil?: false,
      default: []
    )

    attribute(:institution_name, :string, allow_nil?: false)
    attribute(:institution_id, :string)

    # Account details
    attribute(:name, :string, allow_nil?: false)
    attribute(:mask, :string)
    attribute(:account_type, :string, allow_nil?: false)
    attribute(:currency, :string, allow_nil?: false)

    # GL account linkage
    attribute(:gl_account_id, :uuid)
    attribute(:gl_account_code, :string)

    # Balance tracking
    attribute(:current_balance, :decimal)
    attribute(:available_balance, :decimal)
    attribute(:balance_as_of, :utc_datetime_usec)

    # Import configuration
    attribute(:import_start_date, :date)
    attribute(:last_import_at, :utc_datetime_usec)
    attribute(:last_transaction_date, :date)
    attribute(:last_transaction_refresh_id, :string)
    attribute(:last_refresh_error, :string)

    # Status
    attribute(:status, :atom,
      default: :active,
      constraints: [one_of: [:active, :inactive, :closed]]
    )

    attribute(:metadata, :map, default: %{})
    timestamps(type: :utc_datetime_usec)
  end

  identities do
    # Note: tenant_id is automatically included via multitenancy strategy
    identity(:source_identity, [:source_system, :source_id])
  end

  def valid_account_types, do: @valid_account_types

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    belongs_to(:gl_account, Backfill.Resources.Finance.Account,
      attribute_type: :uuid,
      source_attribute: :gl_account_id
    )

    has_many(:transactions, Backfill.Resources.Finance.BankTransaction,
      destination_attribute: :bank_account_id
    )
  end

  aggregates do
    count(:pending_transaction_count, :transactions, filter: expr(status == :pending))
    count(:transaction_count, :transactions)
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      primary?(true)

      accept([
        :tenant_id,
        :source_system,
        :source_id,
        :institution_name,
        :institution_id,
        :name,
        :mask,
        :account_type,
        :currency,
        :gl_account_id,
        :gl_account_code,
        :current_balance,
        :available_balance,
        :balance_as_of,
        :import_start_date,
        :last_transaction_refresh_id,
        :status,
        :metadata
      ])

      change({Backfill.Money.Changes.NormalizeCurrencyFields, fields: [:currency]})
    end

    update :update do
      primary?(true)

      accept([
        :name,
        :source_system,
        :source_id,
        :institution_name,
        :gl_account_id,
        :gl_account_code,
        :current_balance,
        :available_balance,
        :balance_as_of,
        :import_start_date,
        :last_import_at,
        :last_transaction_date,
        :last_transaction_refresh_id,
        :last_refresh_error,
        :status,
        :metadata
      ])
    end

    create :ingest do
      description("Upsert bank account from provider")

      accept([])

      argument(:tenant_id, :uuid, allow_nil?: false)
      argument(:canonical, :map, allow_nil?: false)

      upsert?(true)
      upsert_identity(:source_identity)

      change(fn changeset, _ctx ->
        tenant_id = Changeset.get_argument(changeset, :tenant_id)
        canonical = Changeset.get_argument(changeset, :canonical)

        attrs =
          %{
            tenant_id: tenant_id,
            source_system: Map.get(canonical, "source_system") || "api",
            source_id: Map.get(canonical, "source_id"),
            institution_name: Map.get(canonical, "institution_name"),
            institution_id: Map.get(canonical, "institution_id"),
            name: Map.get(canonical, "name"),
            mask: Map.get(canonical, "mask"),
            account_type: Map.get(canonical, "account_type"),
            currency: Map.get(canonical, "currency"),
            current_balance: Map.get(canonical, "current_balance"),
            available_balance: Map.get(canonical, "available_balance"),
            balance_as_of: Map.get(canonical, "balance_as_of"),
            status: map_canonical_status(Map.get(canonical, "status")),
            metadata: Map.get(canonical, "metadata") || %{}
          }
          |> then(fn attrs ->
            Enum.reduce(
              [
                {"gl_account_id", :gl_account_id},
                {"gl_account_code", :gl_account_code},
                {"import_start_date", :import_start_date}
              ],
              attrs,
              fn {canonical_key, attr}, acc ->
                case Map.get(canonical, canonical_key) do
                  nil -> acc
                  "" -> acc
                  value -> Map.put(acc, attr, value)
                end
              end
            )
          end)

        Enum.reduce(attrs, changeset, fn {field, value}, acc ->
          Changeset.force_change_attribute(acc, field, value)
        end)
      end)

      change({Backfill.Money.Changes.NormalizeCurrencyFields, fields: [:currency]})
    end

    update :record_import do
      description("Record successful import")
      require_atomic?(false)
      accept([])

      argument(:last_transaction_date, :date)
      argument(:last_transaction_refresh_id, :string)

      change(set_attribute(:last_refresh_error, nil))

      change(fn changeset, _ctx ->
        last_txn_date = Changeset.get_argument(changeset, :last_transaction_date)

        last_transaction_refresh_id =
          Changeset.get_argument(changeset, :last_transaction_refresh_id)

        changeset
        |> Changeset.force_change_attribute(:last_import_at, DateTime.utc_now())
        |> then(fn changeset ->
          if is_nil(last_txn_date) do
            changeset
          else
            Changeset.force_change_attribute(changeset, :last_transaction_date, last_txn_date)
          end
        end)
        |> then(fn changeset ->
          if is_nil(last_transaction_refresh_id) do
            changeset
          else
            Changeset.force_change_attribute(
              changeset,
              :last_transaction_refresh_id,
              last_transaction_refresh_id
            )
          end
        end)
      end)
    end

    update :update_balance do
      description("Update balance snapshot")
      accept([:current_balance, :available_balance])

      change(set_attribute(:balance_as_of, &DateTime.utc_now/0))
    end

    update :observe_balance do
      description("Record a provider balance observation without changing accounting authority")
      accept([:current_balance, :available_balance, :balance_as_of])
      require_atomic?(false)

      change(fn changeset, _ctx ->
        previous = changeset.data.balance_as_of
        observed_at = Changeset.get_attribute(changeset, :balance_as_of)

        changeset =
          cond do
            is_nil(observed_at) ->
              Changeset.add_error(changeset, field: :balance_as_of, message: "is required")

            previous && DateTime.compare(observed_at, previous) == :lt ->
              Changeset.add_error(changeset, field: :balance_as_of, message: "is stale")

            previous && DateTime.compare(observed_at, previous) == :eq &&
                Enum.any?([:current_balance, :available_balance], fn field ->
                  Changeset.changing_attribute?(changeset, field)
                end) ->
              Changeset.add_error(changeset,
                field: :balance_as_of,
                message: "conflicts with the existing observation"
              )

            true ->
              changeset
          end

        # Accounting authority includes updated_at but deliberately excludes the
        # balance fields. Observations have their own clock, balance_as_of. Both
        # clocks fence stale callers; the SQL expression preserves the locked
        # database timestamp instead of restoring one from a resource struct.
        changeset
        |> Changeset.filter(updated_at: changeset.data.updated_at)
        |> Changeset.filter(
          if(is_nil(previous),
            do: [balance_as_of: [is_nil: true]],
            else: [balance_as_of: previous]
          )
        )
        |> Changeset.atomic_update(:updated_at, expr(updated_at))
      end)
    end

    read :financial_connections_link_candidates do
      argument(:provider_id, :string, allow_nil?: false)
      argument(:institution, :string)
      argument(:mask, :string)
      argument(:type, :string, allow_nil?: false)

      filter(
        expr(
          (source_system == "stripe_financial_connections" and
             (source_id == ^arg(:provider_id) or
                ^arg(:provider_id) in previous_financial_connections_ids)) or
            ((source_system != "stripe_financial_connections" or
                (status == :inactive and source_id == "unlinked-" <> type(id, :string))) and
               not is_nil(^arg(:institution)) and
               not is_nil(^arg(:mask)) and institution_name == ^arg(:institution) and
               mask == ^arg(:mask) and account_type == ^arg(:type))
        )
      )

      prepare(fn query, _context ->
        require Ash.Sort
        provider_id = Ash.Query.get_argument(query, :provider_id)

        query
        |> Ash.Query.sort([
          {Ash.Sort.expr_sort(
             source_system == "stripe_financial_connections" and source_id == ^provider_id,
             :boolean
           ), :desc},
          {Ash.Sort.expr_sort(^provider_id in previous_financial_connections_ids, :boolean),
           :desc},
          {:id, :asc}
        ])
        |> Ash.Query.limit(2)
      end)
    end

    read :active do
      filter(expr(status == :active))
    end

    read :by_gl_account do
      argument(:gl_account_id, :uuid, allow_nil?: false)
      filter(expr(gl_account_id == ^arg(:gl_account_id)))
    end

    update :unlink do
      description("Unlink bank account from its feed, preserving account and transactions")
      accept([])
      require_atomic?(false)

      change(set_attribute(:status, :inactive))
      change(set_attribute(:metadata, %{}))

      change(fn changeset, _ctx ->
        bank = changeset.data
        marker = "unlinked-#{bank.id}"

        changeset
        |> Changeset.before_action(fn changeset ->
          lock_financial_connections_links(bank.tenant_id)
          changeset
        end)
        |> Changeset.filter(source_system: bank.source_system, source_id: bank.source_id)
        |> remember_provider_id(bank, marker)
        |> Changeset.force_change_attribute(:source_id, marker)
      end)
    end
  end

  @doc false
  def lock_financial_connections_links(tenant_id),
    do: Backfill.Repo.advisory_xact_lock("financial_connections_link", tenant_id)

  defp remember_provider_id(
         changeset,
         %{source_system: "stripe_financial_connections", source_id: id} = bank,
         marker
       )
       when id != marker do
    previous = bank.previous_financial_connections_ids

    # A stale unlink must not overwrite history if this provider ID has since been reclaimed.
    changeset
    |> Changeset.filter(previous_financial_connections_ids: [eq: previous])
    |> Changeset.force_change_attribute(
      :previous_financial_connections_ids,
      Enum.uniq([id | previous])
    )
  end

  defp remember_provider_id(changeset, _bank, _marker), do: changeset

  defp map_canonical_status("active"), do: :active
  defp map_canonical_status("inactive"), do: :inactive
  defp map_canonical_status("closed"), do: :closed
  defp map_canonical_status(nil), do: :active
  defp map_canonical_status(_), do: :active
end

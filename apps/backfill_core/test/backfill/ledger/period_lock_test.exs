# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PeriodLockTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.AccountsFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.Ledger.JournalEntryReversal
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Resources.Tenant
  alias Backfill.Tenants

  setup do
    tenant = tenant_fixture(%{with_default_chart: true})
    Backfill.Repo.put_tenant(tenant.id)
    on_exit(fn -> Backfill.Repo.clear_tenant() end)

    {user, tenant_user} = add_user_to_tenant(tenant, role: :admin)
    actor = Backfill.Actor.new(user, tenant, tenant_user)

    {:ok, accounts} = Ledger.list_canonical_accounts(tenant: tenant.id)

    {:ok,
     tenant: tenant,
     user: user,
     actor: actor,
     cash: Enum.find(accounts, &(&1.slot == "cash")),
     revenue: Enum.find(accounts, &(&1.slot == "revenue"))}
  end

  describe "status/2" do
    test "locks the closed-through date and leaves the next day open", %{tenant: tenant} do
      {:ok, tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :password
        })

      assert PeriodLock.status(tenant, ~D[2026-01-31]) == {:locked, ~D[2026-01-31]}
      assert PeriodLock.status(tenant, ~D[2026-02-01]) == :open
    end

    test "an unknown tenant cannot supply an open period for a dated entry" do
      missing = Ash.UUID.generate()
      assert {:error, :not_found} = PeriodLock.status(missing, ~D[2026-01-31])
      assert PeriodLock.locked?(missing, ~D[2026-01-31])
      assert :open = PeriodLock.status(missing, nil)
    end
  end

  describe "verify_override/3" do
    test "accepts valid admin overrides and rejects invalid or hard-block attempts", %{
      tenant: tenant,
      actor: actor
    } do
      {:ok, tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :password
        })

      assert :ok = PeriodLock.verify_override(tenant, :admin_unconditional, actor: actor)

      {:ok, tenant} = Tenants.set_closing_date_password(tenant, "close-me", actor: actor)

      assert :ok = PeriodLock.verify_override(tenant, {:password, "close-me"}, actor: actor)

      assert {:error, :invalid_password} =
               PeriodLock.verify_override(tenant, {:password, "wrong"}, actor: actor)

      {:ok, tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :hard_block
        })

      assert {:error, :override_not_allowed} =
               PeriodLock.verify_override(tenant, {:password, "close-me"}, actor: actor)
    end
  end

  describe "journal entry enforcement" do
    test "a ledger-only writer can post in an open period but cannot override a hard close",
         ctx do
      writer = Actor.for_api_client(ctx.tenant, scopes: ["ledger:write"])

      assert {:error, %Ash.Error.Forbidden{}} =
               Platform.get_tenant(ctx.tenant.id, tenant: ctx.tenant.id, actor: writer)

      attrs = journal_entry_attrs(ctx.tenant, ctx.cash, ctx.revenue, ~D[2026-01-31])
      draft = Ledger.create_journal_entry!(attrs, tenant: ctx.tenant.id)

      assert {:ok, %{status: :posted}} =
               Ledger.post_journal_entry(draft, tenant: ctx.tenant.id, actor: writer)

      second_draft = Ledger.create_journal_entry!(attrs, tenant: ctx.tenant.id)

      {:ok, _} =
        Tenants.set_closing_date(ctx.tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :hard_block
        })

      for actor <- [writer, ctx.actor] do
        assert {:error, error} =
                 Ledger.post_journal_entry(second_draft,
                   tenant: ctx.tenant.id,
                   actor: actor,
                   context: %{period_unlock: :admin_unconditional}
                 )

        assert PeriodLock.period_closed?(error)
      end

      assert %{status: :draft} =
               Ash.get!(JournalEntry, second_draft.id, tenant: ctx.tenant.id, actor: ctx.actor)
    end

    test "a caller cannot post in another tenant or use an admin password as a member", ctx do
      attrs = journal_entry_attrs(ctx.tenant, ctx.cash, ctx.revenue, ~D[2026-01-31])
      foreign_writer = Actor.for_api_client(tenant_fixture(), scopes: ["ledger:write"])

      assert {:error, %Ash.Error.Forbidden{}} =
               Ledger.create_journal_entry(attrs, tenant: ctx.tenant.id, actor: foreign_writer)

      {:ok, tenant} =
        Tenants.set_closing_date(ctx.tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :password
        })

      {:ok, _tenant} = Tenants.set_closing_date_password(tenant, "close-me", actor: ctx.actor)
      writer = Actor.for_api_client(ctx.tenant, scopes: ["ledger:write"])

      assert {:error, error} =
               Ledger.create_journal_entry(attrs,
                 tenant: ctx.tenant.id,
                 actor: writer,
                 context: PeriodLock.context_for_password("close-me")
               )

      assert PeriodLock.period_closed?(error)
      assert [] == Ledger.list_journal_entries!(tenant: ctx.tenant.id, actor: ctx.actor)
    end

    test "a missing period-settings row fails the journal action before persistence", ctx do
      missing = Ash.UUID.generate()

      attrs =
        journal_entry_attrs(ctx.tenant, ctx.cash, ctx.revenue, ~D[2026-01-01])
        |> Map.merge(%{tenant_id: missing, currency_schema_version: 1})

      assert {:error, error} = Ledger.create_journal_entry(attrs, tenant: missing)
      assert Enum.any?(error.errors, &match?(%Ash.Error.Query.NotFound{resource: Tenant}, &1))
      assert [] == Ledger.list_journal_entries!(tenant: ctx.tenant.id, actor: ctx.actor)
    end

    test "a close after preparing the action is enforced when it writes", ctx do
      changeset =
        Ash.Changeset.for_create(
          JournalEntry,
          :create,
          journal_entry_attrs(ctx.tenant, ctx.cash, ctx.revenue, ~D[2026-01-31]),
          tenant: ctx.tenant.id,
          actor: ctx.actor
        )

      {:ok, _} =
        Tenants.set_closing_date(ctx.tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :hard_block
        })

      assert {:error, error} = Ash.create(changeset)
      assert PeriodLock.period_closed?(error)
      assert [] == Ledger.list_journal_entries!(tenant: ctx.tenant.id, actor: ctx.actor)
    end

    test "a stale open-period draft cannot post an entry that has since been backdated", ctx do
      opts = [tenant: ctx.tenant.id, actor: ctx.actor]
      attrs = journal_entry_attrs(ctx.tenant, ctx.cash, ctx.revenue, ~D[2026-02-01])
      draft = Ledger.create_journal_entry!(attrs, opts)
      Ledger.update_draft_journal_entry!(draft, %{entry_date: ~D[2026-01-15]}, opts)

      {:ok, _tenant} =
        Tenants.set_closing_date(ctx.tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :hard_block
        })

      assert {:error, _} = Ledger.post_journal_entry(draft, opts)

      assert %{entry_date: ~D[2026-01-15], status: :draft} =
               Ledger.read_one_journal_entry!(draft.id, opts)
    end

    test "a stale draft cannot move a posted journal out of a closed period", ctx do
      opts = [tenant: ctx.tenant.id, actor: ctx.actor]
      attrs = journal_entry_attrs(ctx.tenant, ctx.cash, ctx.revenue, ~D[2026-01-15])
      draft = Ledger.create_journal_entry!(attrs, opts)
      assert {:ok, %{status: :posted}} = Ledger.post_journal_entry(draft, opts)

      assert {:ok, _tenant} =
               Tenants.set_closing_date(ctx.tenant, %{
                 books_closed_through: ~D[2026-01-31],
                 closing_date_enforcement: :hard_block
               })

      assert {:error, _} =
               Ledger.update_draft_journal_entry(draft, %{entry_date: ~D[2026-02-01]}, opts)

      assert %{entry_date: ~D[2026-01-15], status: :posted} =
               Ledger.read_one_journal_entry!(draft.id, opts)
    end

    test "blocks locked-date creates without an override", %{
      tenant: tenant,
      cash: cash,
      revenue: revenue
    } do
      {:ok, _tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :password
        })

      assert {:error, error} =
               Ledger.create_journal_entry(
                 journal_entry_attrs(tenant, cash, revenue, ~D[2026-01-31]),
                 tenant: tenant.id
               )

      assert PeriodLock.period_closed?(error)
      assert PeriodLock.period_closed_reason(error) =~ "closed through 2026-01-31"
    end

    test "accepts a valid password override and records audit attribution", %{
      tenant: tenant,
      user: user,
      actor: actor,
      cash: cash,
      revenue: revenue
    } do
      {:ok, tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :password
        })

      {:ok, _tenant} = Tenants.set_closing_date_password(tenant, "close-me", actor: actor)

      assert {:ok, entry} =
               Ledger.create_journal_entry(
                 journal_entry_attrs(tenant, cash, revenue, ~D[2026-01-31]),
                 tenant: tenant.id,
                 actor: actor,
                 context:
                   PeriodLock.context_for_password("close-me",
                     reason: "Test override",
                     context: %{"source" => "test"}
                   )
               )

      %{success: n} = Oban.drain_queue(queue: :audit)
      assert n >= 1

      {:ok, logs} =
        Platform.list_audit_logs(
          %{
            action_filter: "period_close.override",
            resource_type_filter: nil,
            actor_id_filter: nil
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert Enum.any?(logs, fn log ->
               log.actor_id == user.id and
                 log.resource_id == tenant.id and
                 log.metadata["context"]["journal_entry_id"] == entry.id
             end)
    end

    test "blocks posting a draft whose date is now closed", %{
      tenant: tenant,
      actor: actor,
      cash: cash,
      revenue: revenue
    } do
      {:ok, entry} =
        Ledger.create_journal_entry(
          journal_entry_attrs(tenant, cash, revenue, ~D[2026-01-15]),
          tenant: tenant.id,
          actor: actor
        )

      {:ok, _tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: ~D[2026-01-31],
          closing_date_enforcement: :password
        })

      assert {:error, error} = Ledger.post_journal_entry(entry, tenant: tenant.id, actor: actor)
      assert PeriodLock.period_closed?(error)
    end
  end

  test "reversal dates steer to the first open day", %{
    tenant: tenant,
    actor: actor,
    cash: cash,
    revenue: revenue
  } do
    {:ok, entry} =
      Ledger.create_journal_entry(
        journal_entry_attrs(tenant, cash, revenue, ~D[2026-01-15]),
        tenant: tenant.id,
        actor: actor,
        load: [:lines]
      )

    {:ok, _tenant} =
      Tenants.set_closing_date(tenant, %{
        books_closed_through: ~D[2026-01-31],
        closing_date_enforcement: :password
      })

    attrs = JournalEntryReversal.build_reversal_attrs(entry, tenant.id)

    assert attrs.entry_date == ~D[2026-02-01]
  end

  test "closing date changes are audited with actor attribution", %{
    tenant: tenant,
    user: user,
    actor: actor
  } do
    {:ok, _tenant} =
      Tenants.set_closing_date(
        tenant,
        %{books_closed_through: ~D[2026-01-31], closing_date_enforcement: :password},
        actor: actor
      )

    %{success: n} = Oban.drain_queue(queue: :audit)
    assert n >= 1

    {:ok, logs} =
      Platform.list_audit_logs(
        %{action_filter: "closing_date.updated", resource_type_filter: nil, actor_id_filter: nil},
        tenant: tenant.id,
        authorize?: false
      )

    assert Enum.any?(logs, fn log ->
             log.actor_id == user.id and
               log.metadata["changes"]["books_closed_through"]["to"] == "2026-01-31"
           end)
  end

  defp journal_entry_attrs(tenant, cash, revenue, entry_date) do
    %{
      tenant_id: tenant.id,
      entry_date: entry_date,
      memo: "Period close test",
      lines: [
        %{
          tenant_id: tenant.id,
          line_number: 1,
          account_id: cash.id,
          debit_amount: Decimal.new("10.00"),
          memo: "Debit"
        },
        %{
          tenant_id: tenant.id,
          line_number: 2,
          account_id: revenue.id,
          credit_amount: Decimal.new("10.00"),
          memo: "Credit"
        }
      ]
    }
  end
end

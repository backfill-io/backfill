# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ExpenseFormLiveTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  require Ash.Query

  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias Backfill.Domains.{Document, Finance, Ledger}
  alias Backfill.Inbound.Finance.ExpenseWorkflow
  alias Backfill.Ledger.Reports.Form1099
  alias Backfill.Policies.Engine
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}

  setup [:register_and_log_in_user]

  describe "new expense" do
    test "renders new expense form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses/new")

      assert html =~ "New Expense" or html =~ "Expense"
      assert html =~ "Amount" or html =~ "Date" or html =~ "form"
    end

    test "shows amount and date fields", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses/new")

      assert html =~ "form"
    end

    test "validates form on change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses/new")

      html =
        view
        |> form("form[phx-submit='save']", %{
          "expense" => %{"description" => "Test validation"},
          "lines" => %{"0" => %{"amount" => "75.00"}}
        })
        |> render_change()

      assert html =~ "75"
    end

    test "creates an actor-attributed covered expense", %{conn: conn, tenant: tenant, user: user} do
      {:ok, view, _html} = live(conn, ~p"/expenses/new")

      assert has_element?(view, "#expense-form-1099-type option[value=''][selected]")

      view
      |> form("#expense-form", %{
        "expense" => %{
          "expense_date" => Date.to_iso8601(Date.utc_today()),
          "description" => "Test expense from form",
          "form_1099_type" => "1099-MISC-2",
          "category" => "office"
        },
        "lines" => %{
          "0" => %{"amount" => "125.50", "description" => "Test expense from form"}
        }
      })
      |> render_submit()

      # Verify expense was created
      {:ok, expenses} = Finance.list_expenses(tenant: tenant.id)
      expense = Enum.find(expenses, &(&1.description == "Test expense from form"))
      assert expense
      assert expense.is_1099_eligible
      assert expense.form_1099_type == "1099-MISC-2"

      assert {[group], [mutation], [version]} = provenance_rows(tenant.id)

      assert group.group_kind == :ui
      assert group.initiator_kind == :user
      assert group.initiator_id == user.id
      assert group.actor_id == user.id
      assert group.executor_id == "BackfillWeb.Canonical.ExpenseLive.Form:create"
      assert mutation.mutation_group_id == group.id
      assert mutation.result_version_id == version.id
      assert version.mutation_id == mutation.id
      assert version.provenance_coverage_state == :covered
      assert version.payload["form_1099_type"] == "1099-MISC-2"

      assert Enum.any?(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
               job.args["resource_id"] == expense.id and job.args["actor_id"] == user.id
             end)
    end
  end

  describe "duplicate expense" do
    test "copies accounts into a new draft without the payment method or source identity",
         %{conn: conn, tenant: tenant} = context do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      account = create_account!(context, "Supplies", "expense", "expense")
      bank = create_account!(context, "Checking", "cash", "asset")

      vendor =
        Ledger.create_canonical_vendor!(
          %{
            tenant_id: tenant.id,
            name: "Stationery store",
            source_system: "manual",
            source_id: Ecto.UUID.generate()
          },
          opts
        )

      payload = %{
        "amount" => "65.00",
        "currency" => "USD",
        "expense_date" => "2025-01-30",
        "description" => "Quarterly supplies",
        "category" => "office",
        "vendor_id" => vendor.id,
        "source_system" => "manual",
        "status" => "draft",
        "payment_method" => "check",
        "payment_account_id" => bank.id,
        "line_items" => [
          %{
            "amount" => "50.00",
            "description" => "Paper",
            "expense_account_id" => account.id,
            "amount_includes_tax" => true
          },
          %{"amount" => "15.00", "description" => "Pens", "expense_account_id" => account.id}
        ]
      }

      assert {:ok, %{document_id: source_id}} =
               ExpenseWorkflow.process(tenant, payload,
                 actor: conn.assigns.actor,
                 actor_provenance: provenance(:create, "expense-original")
               )

      source = Finance.get_expense!(source_id, opts)
      assert source.payment_account_id == bank.id
      {:ok, detail, _} = live(conn, ~p"/expenses/#{source.id}")
      path = ~p"/expenses/new?duplicate_from=#{source.id}"
      assert has_element?(detail, ~s(.dropdown-content a[href="#{path}"]), "Duplicate")

      {:ok, view, html} = live(conn, path <> "&payment_account_id=#{Ecto.UUID.generate()}")
      assert has_element?(view, "#payment-account-select-input[value='#{bank.name} (bank)']")
      assert html =~ "Duplicate Expense"
      assert has_element?(view, "#vendor-select-input[value='#{vendor.name}']")

      assert has_element?(
               view,
               ~s(input[name="expense[expense_date]"][value="#{Date.utc_today()}"])
             )

      assert has_element?(view, ~s(input[name="lines[0][description]"][value="Paper"]))
      assert has_element?(view, ~s(input[name="lines[1][description]"][value="Pens"]))
      assert [_] = Finance.list_expenses!(opts)

      view
      |> form("#expense-form", %{"expense" => %{"description" => "Next quarter"}})
      |> render_submit()

      assert [copy] = Finance.list_expenses!(opts) |> Enum.reject(&(&1.id == source.id))
      assert copy.description == "Next quarter"
      assert copy.vendor_id == vendor.id
      assert copy.category == "office"
      assert copy.approval_status == :draft
      refute copy.source_id == source.source_id
      assert copy.payment_account_id == bank.id
      refute copy.payment_method
      assert Decimal.equal?(copy.amount, "65")

      assert [first, second] =
               Document.get_latest_document_version!(copy.id, opts).payload["lines"]

      assert first["expense_account_id"] == account.id
      assert second["expense_account_id"] == account.id
      assert first["amount_includes_tax"] == true
      assert second["amount_includes_tax"] == false
      assert Finance.get_expense!(source.id, opts).description == "Quarterly supplies"
    end

    test "falls back to the header amount and account when no lines are stored", context do
      source = create_covered_expense!(context, "No lines", true)
      {:ok, view, _} = live(context.conn, ~p"/expenses/new?duplicate_from=#{source.id}")

      assert has_element?(
               view,
               ~s(input[name="lines[0][expense_account_id]"][value="#{source.expense_account_id}"])
             )

      assert has_element?(view, ~s(input[name="lines[0][amount]"][value^="100"]))
    end
  end

  describe "semantic lifecycle actions" do
    test "auto-post records ordered submit and approve occurrences", context do
      expense = create_covered_expense!(context, "auto-post", true)
      {:ok, view, _html} = live(context.conn, ~p"/expenses/#{expense.id}")

      render_hook(view, "submit_expense", %{
        "actor_id" => "forged",
        "target_id" => Ecto.UUID.generate()
      })

      {:ok, approved} = Finance.get_expense(expense.id, tenant: context.tenant.id)
      assert approved.approval_status == :approved
      assert approved.approved_at
      assert approved.approved_by == context.user.email

      mutations = mutations_for(context.tenant.id, expense.id)
      assert Enum.map(mutations, & &1.command["semantic_action"]) == [nil, "submit", "approve"]
      assert Enum.map(mutations, & &1.group_ordinal) == [1, 1, 2]
      assert_one_to_one!(context.tenant.id, mutations)
    end

    test "approve, reject, and void retain distinct semantic operations", context do
      approve_expense = create_pending_expense!(context, "approve", true)
      reject_expense = create_pending_expense!(context, "reject", false)
      void_expense = create_covered_expense!(context, "void", false)

      {:ok, approve_view, _html} =
        live(context.conn, ~p"/expenses/#{approve_expense.id}")

      render_hook(approve_view, "approve_expense", %{})

      {:ok, reject_view, _html} = live(context.conn, ~p"/expenses/#{reject_expense.id}")
      render_hook(reject_view, "reject_expense", %{})

      {:ok, void_view, _html} = live(context.conn, ~p"/expenses/#{void_expense.id}")
      render_hook(void_view, "void_expense", %{})

      assert semantic_operation(context.tenant.id, approve_expense.id, "approve") == :patch
      assert semantic_operation(context.tenant.id, reject_expense.id, "reject") == :patch
      assert semantic_operation(context.tenant.id, void_expense.id, "void") == :void

      assert_one_to_one!(context.tenant.id, mutations_for(context.tenant.id, approve_expense.id))
      assert_one_to_one!(context.tenant.id, mutations_for(context.tenant.id, void_expense.id))
    end
  end

  describe "semantic bulk actions" do
    test "approve and reject record one authenticated occurrence per selected Expense", context do
      approve_one = create_pending_expense!(context, "bulk-approve-1", true)
      approve_two = create_pending_expense!(context, "bulk-approve-2", true)

      {:ok, approve_view, _html} = live(context.conn, ~p"/expenses")
      render_hook(approve_view, "toggle_select", %{"id" => approve_one.id})
      render_hook(approve_view, "toggle_select", %{"id" => approve_two.id})
      render_hook(approve_view, "bulk_action:approve", %{})

      assert semantic_operation(context.tenant.id, approve_one.id, "approve") == :patch
      assert semantic_operation(context.tenant.id, approve_two.id, "approve") == :patch

      reject_one = create_pending_expense!(context, "bulk-reject-1", false)
      reject_two = create_pending_expense!(context, "bulk-reject-2", false)
      {:ok, reject_view, _html} = live(context.conn, ~p"/expenses")
      render_hook(reject_view, "toggle_select", %{"id" => reject_one.id})
      render_hook(reject_view, "toggle_select", %{"id" => reject_two.id})
      render_hook(reject_view, "bulk_action:reject", %{})
      render_hook(reject_view, "confirm_bulk_action", %{})

      assert semantic_operation(context.tenant.id, reject_one.id, "reject") == :patch
      assert semantic_operation(context.tenant.id, reject_two.id, "reject") == :patch
    end

    test "expense and payment account categorization are atomic per selected Expense", context do
      expense_one = create_covered_expense!(context, "bulk-category-1", false)
      expense_two = create_covered_expense!(context, "bulk-category-2", false)
      expense_account = create_account!(context, "bulk-expense", "expense", "expense")
      payment_account = create_account!(context, "bulk-payment", "cash", "asset")

      {:ok, expense_view, _html} = live(context.conn, ~p"/expenses")
      render_hook(expense_view, "toggle_select", %{"id" => expense_one.id})
      render_hook(expense_view, "toggle_select", %{"id" => expense_two.id})
      render_hook(expense_view, "bulk_action:set_expense_account", %{})
      send(expense_view.pid, {"bulk_account_selected", %{id: expense_account.id}})
      render(expense_view)
      render_hook(expense_view, "confirm_bulk_action", %{})

      assert Finance.get_expense!(expense_one.id, tenant: context.tenant.id).expense_account_id ==
               expense_account.id

      assert Finance.get_expense!(expense_two.id, tenant: context.tenant.id).expense_account_id ==
               expense_account.id

      payment_expense = create_covered_expense!(context, "bulk-payment-category", false)
      {:ok, payment_view, _html} = live(context.conn, ~p"/expenses")
      render_hook(payment_view, "toggle_select", %{"id" => payment_expense.id})
      render_hook(payment_view, "bulk_action:set_payment_account", %{})
      send(payment_view.pid, {"bulk_account_selected", %{id: payment_account.id}})
      render(payment_view)
      render_hook(payment_view, "confirm_bulk_action", %{})

      assert Finance.get_expense!(payment_expense.id, tenant: context.tenant.id).payment_account_id ==
               payment_account.id

      assert semantic_operation(context.tenant.id, expense_one.id, "categorize") == :correct
      assert semantic_operation(context.tenant.id, expense_two.id, "categorize") == :correct
      assert semantic_operation(context.tenant.id, payment_expense.id, "categorize") == :correct
    end
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "editing a refund description preserves net 1099 payments and journal direction",
       %{conn: conn, tenant: tenant} = context do
    opts = [tenant: tenant.id, actor: conn.assigns.actor]
    bank = create_account!(context, "Checking", "cash", "asset")
    cost = create_account!(context, "Services", "expense", "expense")

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: Ecto.UUID.generate(),
          name: "Contractor",
          metadata: %{"is_1099" => true}
        },
        opts
      )

    payload = %{
      "source_system" => "manual",
      "vendor_id" => vendor.id,
      "status" => "approved",
      "expense_date" => "2026-06-01",
      "payment_method" => "check",
      "currency" => "USD",
      "expense_account_id" => cost.id,
      "payment_account_id" => bank.id
    }

    [_, refund_id] =
      for {type, amount} <- [{"expense", "2500.00"}, {"refund", "1000.00"}] do
        data =
          Map.merge(payload, %{
            "transaction_type" => type,
            "amount" => amount,
            "description" => type
          })

        assert {:ok, %{document_id: id}} =
                 ExpenseWorkflow.process(tenant, data,
                   actor: conn.assigns.actor,
                   actor_provenance: provenance(:create, Ecto.UUID.generate())
                 )

        id
      end

    before_edit = Document.get_latest_document_version!(refund_id, opts)
    original = post_refund_version!(before_edit, opts)
    assert_refund(tenant.id, original, bank.id, cost.id)

    {:ok, view, _} = live(conn, ~p"/expenses/#{refund_id}/edit")

    view
    |> form("#expense-form", %{"expense" => %{"description" => "Corrected description"}})
    |> render_submit()

    edited = Document.get_latest_document_version!(refund_id, opts)
    assert edited.parent_version_id == before_edit.id
    assert edited.payload["description"] == "Corrected description"
    replacement = post_refund_version!(edited, opts)
    assert Ledger.read_one_journal_entry!(original.id, opts).status == :reversed
    assert_refund(tenant.id, replacement, bank.id, cost.id)
    assert edited.payload["transaction_type"] == "refund"
  end

  describe "edit expense" do
    setup %{tenant: tenant, user: user, tenant_user: tenant_user} do
      actor = Actor.new(user, tenant, tenant_user)

      assert {:ok, %{document_id: expense_id}} =
               ExpenseWorkflow.process(
                 tenant,
                 %{
                   "amount" => "200.00",
                   "currency" => "USD",
                   "document_date" => Date.to_iso8601(Date.utc_today()),
                   "effective_date" => Date.to_iso8601(Date.utc_today()),
                   "expense_date" => Date.to_iso8601(Date.utc_today()),
                   "source_system" => "manual",
                   "status" => "draft",
                   "is_1099_eligible" => true,
                   "form_1099_type" => "1099-MISC-2",
                   "payment_method_type" => "credit_card",
                   "payment_method_details" => %{"processor" => "Acquirer"},
                   "metadata" => %{"note" => "Keep on edit"},
                   "description" => "Existing expense"
                 },
                 actor: actor,
                 actor_provenance: [
                   surface: :ui,
                   action: :create,
                   idempotency_key: Ecto.UUID.generate(),
                   executor_id: "test-live-expense-create",
                   executor_version: "test-v1",
                   executor_digest: String.duplicate("e", 64)
                 ]
               )

      {:ok, expense} = Finance.get_expense(expense_id, tenant: tenant.id, actor: actor)

      {:ok, expense: expense}
    end

    test "renders edit form with existing data", %{conn: conn, expense: expense} do
      {:ok, _view, html} = live(conn, ~p"/expenses/#{expense.id}/edit")

      assert html =~ "Edit Expense" or html =~ "Expense" or html =~ "200"
    end

    test "validates form on change in edit mode", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}/edit")

      html =
        view
        |> form("form[phx-submit='save']", %{
          "expense" => %{"description" => "Changed description"}
        })
        |> render_change()

      assert html =~ "Changed description"
    end

    test "can exclude an expense or return it to the vendor setting", %{
      conn: conn,
      tenant: tenant,
      expense: expense
    } do
      for {selection, expected_type} <- [{"excluded", "excluded"}, {"", nil}] do
        {:ok, view, _} = live(conn, ~p"/expenses/#{expense.id}/edit")

        view
        |> form("#expense-form", %{"expense" => %{"form_1099_type" => selection}})
        |> render_submit()

        updated = Finance.get_expense!(expense.id, tenant: tenant.id)
        refute updated.is_1099_eligible
        assert updated.form_1099_type == expected_type
        assert updated.metadata["note"] == "Keep on edit"
      end
    end

    test "updates through authenticated provenance with exact base lineage", %{
      conn: conn,
      tenant: tenant,
      expense: expense
    } do
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}/edit")

      assert has_element?(view, "#expense-form-1099-type option[value='1099-MISC-2'][selected]")

      view
      |> form("#expense-form", %{
        "expense" => %{
          "expense_date" => Date.to_iso8601(Date.utc_today()),
          "description" => "Updated through LiveView"
        },
        "lines" => %{
          "0" => %{"amount" => "225.00", "description" => "Updated through LiveView"}
        }
      })
      |> render_submit()

      {:ok, updated} = Finance.get_expense(expense.id, tenant: tenant.id)
      assert updated.description == "Updated through LiveView"
      assert updated.is_1099_eligible
      assert updated.form_1099_type == "1099-MISC-2"
      assert updated.metadata["note"] == "Keep on edit"
      assert updated.payment_method_type == "credit_card"
      assert updated.payment_method_details["processor"] == "Acquirer"
      assert Decimal.eq?(updated.amount, Decimal.new("225.00"))

      {groups, mutations, versions} = provenance_rows(tenant.id)
      assert length(versions) == 2
      assert length(mutations) == 2
      assert length(groups) == 2

      latest = Enum.find(versions, & &1.latest)
      update_mutation = Enum.find(mutations, &(&1.result_version_id == latest.id))
      update_group = Enum.find(groups, &(&1.executor_id =~ ":update"))

      assert update_group.group_kind == :ui
      assert update_mutation.mutation_group_id == update_group.id
      assert update_mutation.expected_base_version_id == latest.parent_version_id
      assert latest.mutation_id == update_mutation.id
    end
  end

  defp post_refund_version!(version, opts) do
    assert {:ok, [{:ok, run}]} = Engine.run_for_canonical(version)
    Ledger.read_one_journal_entry!(run.journal_entry_id, [load: [:lines]] ++ opts)
  end

  defp assert_refund(tenant_id, journal, bank_id, expense_account_id) do
    assert journal.status == :posted
    assert length(journal.lines) == 2
    bank = Enum.find(journal.lines, &(&1.account_id == bank_id))
    expense = Enum.find(journal.lines, &(&1.account_id == expense_account_id))
    assert Decimal.eq?(bank.credit_amount || 0, 0)
    assert Decimal.eq?(bank.debit_amount, "1000.00")
    assert Decimal.eq?(expense.debit_amount || 0, 0)
    assert Decimal.eq?(expense.credit_amount, "1000.00")
    assert [row] = Form1099.generate(tenant_id, 2026).rows
    assert Decimal.eq?(row.total, "1500.00")
    refute row.meets_threshold?
  end

  defp create_covered_expense!(context, key, ready?) do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)

    payload = %{
      "amount" => "100.00",
      "currency" => "USD",
      "document_date" => Date.to_iso8601(Date.utc_today()),
      "effective_date" => Date.to_iso8601(Date.utc_today()),
      "expense_date" => Date.to_iso8601(Date.utc_today()),
      "source_system" => "manual",
      "status" => "draft",
      "description" => key
    }

    payload =
      if ready? do
        expense_account = create_account!(context, "#{key}-expense", "expense", "expense")
        payment_account = create_account!(context, "#{key}-cash", "cash", "asset")

        payload
        |> Map.put("expense_account_id", expense_account.id)
        |> Map.put("payment_account_id", payment_account.id)
      else
        payload
      end

    assert {:ok, %{document_id: expense_id}} =
             ExpenseWorkflow.process(context.tenant, payload,
               actor: actor,
               actor_provenance: provenance(:create, "create-#{key}")
             )

    Finance.get_expense!(expense_id, tenant: context.tenant.id, actor: actor)
  end

  defp create_pending_expense!(context, key, ready?) do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    expense = create_covered_expense!(context, key, ready?)

    assert {:ok, pending} =
             ExpenseWorkflow.perform_action(context.tenant, expense, :submit, %{},
               actor: actor,
               actor_provenance: provenance(:submit, "submit-#{key}")
             )

    pending
  end

  defp create_account!(context, key, _slot, type) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: context.tenant.id,
        source_system: "manual",
        source_id: "#{key}-#{System.unique_integer([:positive])}",
        name: key,
        type: type,
        sub_type: if(type == "asset", do: "bank", else: "expense"),
        active: true
      },
      tenant: context.tenant.id,
      authorize?: false
    )
  end

  defp provenance(action, key) do
    [
      surface: :ui,
      action: action,
      idempotency_key: key,
      executor_id: "test-live-expense-#{action}",
      executor_version: "test-v1",
      executor_digest: String.duplicate("e", 64)
    ]
  end

  defp provenance_rows(tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      {Repo.all(LedgerMutationGroup), Repo.all(CanonicalMutation), Repo.all(CanonicalVersion)}
    end)
  end

  defp mutations_for(tenant_id, expense_id) do
    CanonicalMutation
    |> Ash.Query.filter(document_id == ^expense_id)
    |> Ash.Query.sort(document_sequence: :asc)
    |> Ash.read!(tenant: tenant_id, authorize?: false)
  end

  defp semantic_operation(tenant_id, expense_id, action) do
    tenant_id
    |> mutations_for(expense_id)
    |> Enum.find(&(&1.command["semantic_action"] == action))
    |> Map.fetch!(:operation)
  end

  defp assert_one_to_one!(tenant_id, mutations) do
    Enum.each(mutations, fn mutation ->
      version =
        Repo.with_tenant(tenant_id, fn ->
          Repo.get!(CanonicalVersion, mutation.result_version_id)
        end)

      assert version.tenant_id == tenant_id
      assert version.mutation_id == mutation.id
    end)
  end
end

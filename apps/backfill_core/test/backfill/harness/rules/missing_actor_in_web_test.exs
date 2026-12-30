# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.Rules.MissingActorInWebTest do
  use ExUnit.Case, async: true

  alias Backfill.Harness.Rules.MissingActorInWeb

  describe "check/2" do
    test "flags Ash.create! without actor:" do
      contents = """
      defmodule TestLive do
        def handle_event("save", params, socket) do
          Ash.create!(changeset)
        end
      end
      """

      findings =
        MissingActorInWeb.check("apps/backfill_app/lib/backfill_web/live/test.ex", contents)

      assert length(findings) == 1
      assert hd(findings).rule == "BF002"
      assert hd(findings).severity == :warning
    end

    test "passes when the call supplies its actor" do
      contents = """
      defmodule TestLive do
        def handle_event("save", params, socket) do
          Ash.create!(changeset, actor: socket.assigns[:actor])
        end
      end
      """

      findings =
        MissingActorInWeb.check("apps/backfill_app/lib/backfill_web/live/test.ex", contents)

      assert findings == []
    end

    test "passes when # system operation comment is present" do
      contents = """
      defmodule TestLive do
        def handle_event("save", params, socket) do
          # system operation
          Ash.create!(changeset)
        end
      end
      """

      findings =
        MissingActorInWeb.check("apps/backfill_app/lib/backfill_web/live/test.ex", contents)

      assert findings == []
    end

    test "skips comment lines" do
      contents = """
      defmodule TestLive do
        # Ash.create!(changeset)
      end
      """

      findings =
        MissingActorInWeb.check("apps/backfill_app/lib/backfill_web/live/test.ex", contents)

      assert findings == []
    end

    test "passes when actor: is in a multi-line keyword list" do
      contents = """
      defmodule TestLive do
        defp update_bill(tenant, bill, params, actor) do
          case Ash.update(
                 bill,
                 %{
                   vendor_id: params["vendor_id"],
                   document_number: params["document_number"],
                   total_amount: total_amount,
                   currency: params["currency"] || "USD",
                   bill_date: bill_date,
                   due_date: due_date,
                   approval_status: :draft
                 },
                 tenant: tenant.id,
                 actor: actor
               ) do
            {:ok, bill} -> {:ok, bill}
            error -> error
          end
        end
      end
      """

      findings =
        MissingActorInWeb.check("apps/backfill_app/lib/backfill_web/live/test.ex", contents)

      assert findings == []
    end

    # The rule lookup and its neighboring mutation in 1cdbb0d.
    test "checks the read independently of a scoped update" do
      assert [%{line: 4}] =
               findings("""
               def toggle(rule_id, socket) do
                 with {:ok, rule} <- Banking.get_bank_transaction_rule(rule_id, tenant: socket.assigns.tenant.id),
                      {:ok, _} <- Banking.update_bank_transaction_rule(rule, %{}, actor: socket.assigns.actor) do
                   :ok
                 end
               end
               """)
    end

    test "checks relationship load options independently of the read" do
      assert [%{line: 5}] =
               findings("""
               def load_rules(tenant, actor) do
                 with {:ok, rules} <- Banking.list_bank_transaction_rules(tenant: tenant, actor: actor) do
                   rules |> Ash.load!([:expense_account, :revenue_account], tenant: tenant)
                 end
               end
               """)
    end

    test "accepts the local options helper, bound options and merged options from 1cdbb0d" do
      assert [] =
               findings("""
               def toggle(id, socket) do
                 opts = ash_opts(socket)
                 with {:ok, rule} <- Banking.get_bank_transaction_rule(id, opts),
                      {:ok, _} <- Banking.update_bank_transaction_rule(rule, %{}, opts) do
                   Banking.list_bank_transaction_rules(Keyword.merge(ash_opts(socket), page: [limit: 25]))
                 end
               end
               defp ash_opts(socket),
                 do: [actor: socket.assigns.actor, tenant: socket.assigns.tenant.id, authorize?: true]
               """)
    end

    test "reports actor-less shared options and ignores unrelated aliases and adjacent exemptions" do
      assert [%{line: 6}, %{line: 7}] =
               findings("""
               def rules(socket) do
                 # system operation
                 Banking.list_bank_accounts(tenant: socket.assigns.tenant.id)
                 Banking.list_bank_accounts(bad_opts(socket))
                 Ash.load!(rows, [actor: :relationship])
                 Other.Banking.list_bank_accounts(tenant: socket.assigns.tenant.id)
               end
               defp bad_opts(socket), do: [tenant: socket.assigns.tenant.id]
               """)
    end

    test "a trailing exemption applies only to its own call" do
      assert [%{line: 5}] =
               findings("""
               def rules(id) do
                 Ash.get!(Rule, id) # system operation
                 Banking.get_bank_transaction_rule!(id).priority
               end
               """)
    end

    test "checks a mutation in a function rescue clause" do
      assert [%{line: 6}] =
               findings("""
               def save(changeset, actor) do
                 Ash.update!(changeset, actor: actor)
               rescue
                 ArgumentError -> Ash.destroy!(changeset)
               end
               """)
    end

    test "recognizes an actor supplied when building a query" do
      assert [] =
               findings("""
               def load(id, actor) do
                 query = Ash.Query.for_read(Rule, :by_id, %{id: id}, actor: actor)
                 Ash.read_one(query)
               end
               """)
    end

    test "checks both tuple elements and preserves literal keyword keys" do
      assert [%{line: 4}, %{line: 5}] =
               findings("""
               def load(q, socket) do
                 {Ash.read!(q), socket}
                 {socket, Ash.read!(q)}
                 {Ash.read!(q, actor: socket.assigns.actor), socket}
               end
               """)
    end

    test "destructuring an unknown value replaces previous actor options" do
      for pattern <- ["%{opts: opts}", "{opts, _}", "[{:tag, {_, opts}}]"] do
        assert [%{line: 6}] =
                 findings("""
                 def load(q, actor, input) do
                   opts = [actor: actor]
                   #{pattern} = input
                   Ash.read!(q, opts)
                 end
                 """)
      end
    end

    test "pins and guards preserve outer actor options across a clause" do
      assert [] =
               findings("""
               def load(q, actor, input) do
                 opts = [actor: actor]
                 case input do
                   %{opts: ^opts} when is_list(opts) -> Ash.read!(q, opts)
                   _ -> Ash.read!(q, opts)
                 end
               end
               """)
    end
  end

  defp findings(body) do
    source = "defmodule RuleLive do\nalias Backfill.Domains.Banking\n" <> body <> "end"
    MissingActorInWeb.check("apps/backfill_app/lib/backfill_web/live/rule_live.ex", source)
  end
end

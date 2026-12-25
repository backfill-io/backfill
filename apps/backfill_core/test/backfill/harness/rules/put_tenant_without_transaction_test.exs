# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.Rules.PutTenantWithoutTransactionTest do
  use ExUnit.Case, async: true

  alias Backfill.Harness.Rules.PutTenantWithoutTransaction

  @test_path "apps/backfill_core/lib/backfill/services/api_clients.ex"

  describe "check/2" do
    test "flags Repo.put_tenant + Repo.insert without transaction" do
      contents = """
      defmodule ApiClients do
        def create(tenant_id, params) do
          Repo.put_tenant(tenant_id)
          %ApiClient{}
          |> ApiClient.changeset(params)
          |> Repo.insert()
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)

      assert length(findings) == 1
      assert hd(findings).rule == "BF009"
      assert hd(findings).severity == :error
      assert hd(findings).message =~ "Repo.put_tenant without Repo.transaction"
    end

    test "flags Repo.put_tenant + Repo.delete without transaction" do
      contents = """
      defmodule ApiClients do
        def delete_client(tenant_id, id) do
          Repo.put_tenant(tenant_id)
          ApiClient
          |> Repo.get!(id)
          |> Repo.delete()
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)

      assert length(findings) == 1
      assert hd(findings).rule == "BF009"
    end

    test "passes when mutation is inside Repo.transact" do
      contents = """
      defmodule ApiClients do
        def create(tenant_id, changeset) do
          Repo.transact(fn ->
            Repo.put_tenant(tenant_id)
            Repo.insert(changeset)
          end)
        end
      end
      """

      assert PutTenantWithoutTransaction.check(@test_path, contents) == []
    end

    test "passes when mutation is inside Repo.transaction" do
      contents = """
      defmodule ApiClients do
        def create(tenant_id, params) do
          Repo.put_tenant(tenant_id)
          Repo.transaction(fn ->
            %ApiClient{}
            |> ApiClient.changeset(params)
            |> Repo.insert()
          end)
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)
      assert findings == []
    end

    test "passes when Repo.put_tenant is followed by Ash operations only" do
      contents = """
      defmodule ApiClients do
        def create(tenant_id, params) do
          Repo.put_tenant(tenant_id)
          ApiClient
          |> Ash.Changeset.for_create(:create, params)
          |> Ash.create!()
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)
      assert findings == []
    end

    test "passes for Repo.all (read, not mutation)" do
      contents = """
      defmodule ApiClients do
        def list(tenant_id) do
          Repo.put_tenant(tenant_id)
          ApiClient
          |> Repo.all()
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)
      assert findings == []
    end

    test "excludes test files" do
      contents = """
      defmodule ApiClientsTest do
        def setup(tenant_id) do
          Repo.put_tenant(tenant_id)
          %ApiClient{} |> Repo.insert!()
        end
      end
      """

      findings =
        PutTenantWithoutTransaction.check(
          "apps/backfill_core/test/backfill/services/api_clients_test.exs",
          contents
        )

      assert findings == []
    end

    test "excludes migration files" do
      contents = """
      defmodule Migration do
        def change do
          Repo.put_tenant(tenant_id)
          %Seed{} |> Repo.insert!()
        end
      end
      """

      findings =
        PutTenantWithoutTransaction.check(
          "apps/backfill_core/priv/repo/migrations/001_seed.ex",
          contents
        )

      assert findings == []
    end

    test "excludes seed files" do
      contents = """
      defmodule Seeds do
        def run do
          Repo.put_tenant(tenant_id)
          %Account{} |> Repo.insert!()
        end
      end
      """

      findings =
        PutTenantWithoutTransaction.check(
          "apps/backfill_core/priv/repo/seeds/accounts.ex",
          contents
        )

      assert findings == []
    end

    test "mixed file: flags only the unsafe function" do
      contents = """
      defmodule ApiClients do
        def create_safe(tenant_id, params) do
          Repo.put_tenant(tenant_id)
          Repo.transaction(fn ->
            %ApiClient{}
            |> ApiClient.changeset(params)
            |> Repo.insert()
          end)
        end

        def delete_unsafe(tenant_id, id) do
          Repo.put_tenant(tenant_id)
          ApiClient
          |> Repo.get!(id)
          |> Repo.delete()
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)

      assert length(findings) == 1
      finding = hd(findings)
      assert finding.rule == "BF009"
      # Should point at the put_tenant in delete_unsafe, not create_safe
      assert finding.line > 5
    end

    test "does not flag put_tenant_session" do
      contents = """
      defmodule SafeModule do
        def run(tenant_id) do
          Repo.put_tenant_session(tenant_id)
          %Record{} |> Repo.insert()
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)
      assert findings == []
    end

    test "flags Repo.put_tenant + Repo.update without transaction" do
      contents = """
      defmodule ApiClients do
        def update_client(tenant_id, client, params) do
          Repo.put_tenant(tenant_id)
          client
          |> ApiClient.changeset(params)
          |> Repo.update()
        end
      end
      """

      findings = PutTenantWithoutTransaction.check(@test_path, contents)

      assert length(findings) == 1
      assert hd(findings).rule == "BF009"
    end
  end
end

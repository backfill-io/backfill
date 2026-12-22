# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.TaskActionsRetryTest do
  @moduledoc """
  LiveView tests for inbox retry handlers (retry_policy_run, retry_import)
  and tenant-context regression tests for resolve/dismiss/reopen.
  """
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Inbox
  alias Backfill.Quarantine
  alias Backfill.Repo

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    LedgerMutationGroup,
    PolicyRun
  }

  alias Backfill.Resources.Finance.{Customer, Invoice, JournalEntry}

  setup :register_and_log_in_user

  defp create_task!(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      task_type: :import_error,
      title: "Test task #{System.unique_integer([:positive])}",
      description: "A test task"
    }

    {:ok, task} = Inbox.create_task(Map.merge(defaults, attrs), tenant: tenant.id)
    task
  end

  defp select_task(view, task_id) do
    render_click(view, "select_record", %{"id" => task_id})
  end

  describe "retry_policy_run" do
    test "rejects a policy failure task without exact run authority", %{
      conn: conn,
      tenant: tenant
    } do
      task =
        create_task!(tenant, %{
          task_type: :policy_failure,
          title: "Policy failure - no version",
          metadata: %{}
        })

      {:ok, view, _html} = live(conn, ~p"/inbox")

      select_task(view, task.id)

      html = render_click(view, "retry_policy_run", %{})
      assert html =~ "Policy retry rejected"
      assert html =~ "policy_retry_request_invalid"
    end

    test "rejects task metadata that cannot authenticate a failed policy run", %{
      conn: conn,
      tenant: tenant
    } do
      fake_version_id = Ecto.UUID.generate()

      task =
        create_task!(tenant, %{
          task_type: :policy_failure,
          title: "Policy failure - missing version",
          metadata: %{"version_id" => fake_version_id, "policy_run_id" => "pr-123"}
        })

      {:ok, view, _html} = live(conn, ~p"/inbox")

      select_task(view, task.id)

      html = render_click(view, "retry_policy_run", %{})
      assert html =~ "Policy retry rejected"
      assert html =~ "policy_retry_request_invalid"
    end

    test "visible action delegates actor and request identity without inline policy execution" do
      actions =
        __DIR__
        |> Path.join("../../../../lib/backfill_web/live/inbox/task_actions.ex")
        |> Path.expand()
        |> File.read!()

      views =
        __DIR__
        |> Path.join("../../../../lib/backfill_web/live/inbox/views.ex")
        |> Path.expand()
        |> File.read!()

      assert views =~ ~s(phx-click="retry_policy_run")
      assert actions =~ "PolicyFailureRetry.enqueue("
      assert actions =~ "socket.assigns.actor"
      assert actions =~ "request_id: socket.assigns[:inbox_request_id]"
      assert actions =~ "session_digest: socket.assigns[:inbox_session_digest]"
      refute actions =~ "Engine.run_for_canonical"
    end
  end

  describe "retry_import" do
    test "shows error when task has no quarantine source", %{conn: conn, tenant: tenant} do
      task =
        create_task!(tenant, %{
          task_type: :import_error,
          title: "Import error - no source"
        })

      {:ok, view, _html} = live(conn, ~p"/inbox")

      select_task(view, task.id)

      html = render_click(view, "retry_import", %{})
      assert html =~ "No quarantine record found"
    end

    test "shows error when quarantine record not found", %{conn: conn, tenant: tenant} do
      fake_quarantine_id = Ecto.UUID.generate()

      task =
        create_task!(tenant, %{
          task_type: :import_error,
          title: "Import error - missing quarantine",
          source_type: "quarantine_record",
          source_id: fake_quarantine_id
        })

      {:ok, view, _html} = live(conn, ~p"/inbox")

      select_task(view, task.id)

      html = render_click(view, "retry_import", %{})
      # get_source_quarantine rescues Ash.Error.Query.NotFound → {:error, :not_found}
      # which falls through to the catch-all pattern in handle_retry_import
      assert html =~ "Error"
    end

    test "shows error when quarantine retry fails with invalid workflow", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, quarantine_record} =
        Quarantine.create(%{
          workflow: "invalid_workflow",
          reason: "test_error",
          payload: %{"test" => true},
          tenant_id: tenant.id
        })

      task =
        create_task!(tenant, %{
          task_type: :import_error,
          title: "Import error - bad workflow",
          source_type: "quarantine_record",
          source_id: quarantine_record.id
        })

      {:ok, view, _html} = live(conn, ~p"/inbox")

      select_task(view, task.id)

      html = render_click(view, "retry_import", %{})
      assert html =~ "This item can&#39;t be retried automatically"
    end

    for party <- ["customer", "vendor"] do
      test "#{party} import tasks, previews and editors omit tax identifiers", %{
        conn: conn,
        tenant: tenant
      } do
        payload = %{
          "name" => "Visible name",
          "tax_ids" => [%{"value" => "000000001"}],
          "tax_id_number" => "000000002",
          "tax_exemption_certificate" => %{"number" => "000000003"},
          "metadata" => %{"nested" => [%{"taxIds" => ["000000004"], "label" => "Visible label"}]}
        }

        {:ok, record} =
          Quarantine.create(%{
            tenant_id: tenant.id,
            workflow: "inbound.#{unquote(party)}",
            reason: "invalid_payload",
            details: %{"errors" => %{"tin" => ["invalid 000000005"], "email" => ["is invalid"]}},
            payload: payload
          })

        {:ok, task} = Inbox.get_task_for_source("quarantine_record", record.id, tenant: tenant.id)
        refute Jason.encode!(task.metadata) =~ "00000000"
        refute task.description =~ "00000000"

        {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
        select_task(view, task.id)
        assert render(view) =~ "Visible label"
        refute render(view) =~ "00000000"
        render_click(view, "open_resubmit_editor", %{})
        assert has_element?(view, "#inbox-import-resubmit-payload", "Visible name")
        assert render(view) =~ "Fields containing tax IDs are hidden"
        refute render(view) =~ "00000000"

        # A payload with no identity must not be redirected to another party.
        redirected = %{"#{unquote(party)}_id" => "another-record", "name" => "Visible name"}

        render_submit(view, "resubmit_import_payload", %{
          "resubmit" => %{"payload" => Jason.encode!(redirected)}
        })

        assert has_element?(view, "#inbox-import-resubmit-parse-error", "Protected fields")
        assert Quarantine.get!(record.id, tenant: tenant.id).payload == payload
      end
    end

    test "scrubs historical payloads when only task metadata is available", %{
      conn: conn,
      tenant: tenant
    } do
      task =
        create_task!(tenant, %{
          metadata: %{
            "workflow" => "inbound.vendor",
            "reason" => "invalid_payload",
            "payload" => %{"name" => "Visible name", "metadata" => %{"TIN" => "000000001"}}
          }
        })

      {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
      select_task(view, task.id)
      assert render(view) =~ "Visible name"
      refute render(view) =~ "000000001"
    end

    test "editing an import preserves server-side tax fields and rejects overrides", %{
      conn: conn,
      tenant: tenant
    } do
      edited = %{
        "customer_id" => "customer-1",
        "name" => "Corrected customer",
        "connection_id" => create_tenant_connection!(tenant).id
      }

      original =
        edited
        |> Map.delete("name")
        |> Map.put("tax_ids", [%{"value" => "000000001"}])
        |> Map.put("metadata", %{"tin" => "000000002"})

      {:ok, record} =
        Quarantine.create(%{
          tenant_id: tenant.id,
          workflow: "inbound.customer",
          reason: "invalid_payload",
          payload: original
        })

      {:ok, task} = Inbox.get_task_for_source("quarantine_record", record.id, tenant: tenant.id)
      {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
      select_task(view, task.id)
      render_click(view, "open_resubmit_editor", %{})

      for rejected <- [
            Map.put(edited, "tax_ids", [%{"value" => "000000003"}]),
            Map.put(edited, "metadata", %{}),
            Map.put(edited, "customer_id", "someone-else")
          ] do
        render_submit(view, "resubmit_import_payload", %{
          "resubmit" => %{"payload" => Jason.encode!(rejected)}
        })

        assert has_element?(view, "#inbox-import-resubmit-parse-error")
        refute render(view) =~ "00000000"
        assert Quarantine.get!(record.id, tenant: tenant.id).status == :open
      end

      render_submit(view, "resubmit_import_payload", %{
        "resubmit" => %{"payload" => Jason.encode!(edited)}
      })

      assert Quarantine.get!(record.id, tenant: tenant.id).status == :resolved

      customer =
        Repo.with_tenant(tenant.id, fn -> Repo.get_by!(Customer, source_id: "customer-1") end)

      assert customer.name == edited["name"]
      assert customer.tax_ids == original["tax_ids"]
      assert customer.metadata == original["metadata"]
    end

    test "a JSON typo keeps the browser draft editable without reflecting unparsed input", %{
      conn: conn,
      tenant: tenant
    } do
      original = %{"customer_id" => "original", "tax_ids" => [%{"value" => "000000001"}]}

      {:ok, record} =
        Quarantine.create(%{
          tenant_id: tenant.id,
          workflow: "inbound.customer",
          reason: "invalid_payload",
          payload: original
        })

      {:ok, task} = Inbox.get_task_for_source("quarantine_record", record.id, tenant: tenant.id)
      {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
      select_task(view, task.id)
      render_click(view, "open_resubmit_editor", %{})

      # LiveViewTest models the server DOM, not the browser's dirty textarea value.
      # Only the draft stays client-owned so errors and buttons can still update.
      draft = "#inbox-import-resubmit-draft-#{task.id}[phx-update=ignore] textarea"
      assert has_element?(view, draft, "original")

      view
      |> form("#inbox-import-resubmit-form",
        resubmit: %{payload: ~s({"name":"Draft","tin":"000000002",})}
      )
      |> render_submit()

      assert has_element?(view, "#inbox-import-resubmit-parse-error", "Enter a valid JSON object")
      assert has_element?(view, draft)
      refute render(view) =~ "00000000"
      assert Quarantine.get!(record.id, tenant: tenant.id).payload == original

      render_click(view, "close_resubmit_editor", %{})
      refute has_element?(view, draft)
    end

    test "edit and resubmit shows invalid payload errors inline", %{conn: conn, tenant: tenant} do
      {:ok, quarantine_record} =
        Quarantine.create(%{
          workflow: "inbound.customer",
          reason: "invalid_payload",
          details: %{"errors" => %{"customer_id" => ["can't be blank"]}},
          payload: %{"customer_id" => nil},
          tenant_id: tenant.id
        })

      {:ok, task} =
        Inbox.get_task_for_source("quarantine_record", quarantine_record.id, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      select_task(view, task.id)

      assert has_element?(view, "#inbox-import-open-resubmit")
      render_click(view, "open_resubmit_editor", %{})

      invalid_payload =
        Jason.encode!(%{"customer_id" => nil}, pretty: true)

      render_submit(view, "resubmit_import_payload", %{
        "resubmit" => %{"payload" => invalid_payload}
      })

      assert has_element?(view, "#inbox-import-resubmit-errors")
      assert render(view) =~ "Customer ID"

      reloaded = Quarantine.get!(quarantine_record.id, tenant: tenant.id)
      assert reloaded.status == :open
      assert reloaded.details["retry_count"] == 1
    end

    test "forged invalid GL resubmit fails closed without state", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, quarantine_record} =
        Quarantine.create(%{
          workflow: "inbound.invoice",
          reason: "connector_timeout",
          details: %{"provider_status" => 503},
          payload: %{"document_type" => "invoice", "payload" => %{}},
          tenant_id: tenant.id
        })

      {:ok, task} =
        Inbox.get_task_for_source("quarantine_record", quarantine_record.id, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      select_task(view, task.id)

      refute has_element?(view, "#inbox-import-open-resubmit")
      refute has_element?(view, "#inbox-import-resubmit-editor")

      invalid_payload = %{"document_type" => "invoice", "payload" => %{}}
      before_counts = mutation_counts(tenant.id)

      assert {:error, :gl_mutation_replay_retired} =
               Quarantine.resubmit!(quarantine_record, invalid_payload)

      html =
        render_submit(view, "resubmit_import_payload", %{
          "resubmit" => %{"payload" => Jason.encode!(invalid_payload, pretty: true)}
        })

      assert html =~
               "This historical GL mutation remains available for review but cannot be replayed without authenticated host evidence"

      assert_gl_resubmit_state_unchanged(
        quarantine_record,
        task,
        tenant.id,
        before_counts
      )
    end

    test "forged valid GL resubmit cannot resolve or post the source", %{
      conn: conn,
      tenant: tenant
    } do
      connection = create_tenant_connection!(tenant)

      {:ok, quarantine_record} =
        Quarantine.create(%{
          workflow: "inbound.invoice",
          reason: "connector_timeout",
          details: %{"provider_status" => 503},
          payload: %{"document_type" => "invoice", "payload" => %{}},
          tenant_id: tenant.id
        })

      {:ok, task} =
        Inbox.get_task_for_source("quarantine_record", quarantine_record.id, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      select_task(view, task.id)

      refute has_element?(view, "#inbox-import-open-resubmit")
      refute has_element?(view, "#inbox-import-resubmit-editor")

      edited_payload = %{
        "document_type" => "invoice",
        "payload" => base_invoice_payload(connection.id)
      }

      before_counts = mutation_counts(tenant.id)

      assert {:error, :gl_mutation_replay_retired} =
               Quarantine.resubmit!(quarantine_record, edited_payload)

      html =
        render_submit(view, "resubmit_import_payload", %{
          "resubmit" => %{"payload" => Jason.encode!(edited_payload, pretty: true)}
        })

      assert html =~
               "This historical GL mutation remains available for review but cannot be replayed without authenticated host evidence"

      assert_gl_resubmit_state_unchanged(
        quarantine_record,
        task,
        tenant.id,
        before_counts
      )
    end

    test "retired GL resubmit is hidden and forged events preserve all state", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, quarantine_record} =
        Quarantine.create(%{
          workflow: "inbound.invoice",
          reason: "invalid_payload",
          details: %{"errors" => %{"invoice_id" => ["can't be blank"]}},
          payload: %{"document_type" => "invoice", "payload" => %{}},
          tenant_id: tenant.id
        })

      {:ok, task} =
        Inbox.get_task_for_source("quarantine_record", quarantine_record.id, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      select_task(view, task.id)
      baseline = mutation_counts(tenant.id)

      refute has_element?(view, "#inbox-import-open-resubmit")
      refute has_element?(view, "button[phx-click=retry_import]")
      assert has_element?(view, "#inbox-import-replay-retired")

      edited_payload =
        Jason.encode!(
          %{
            "document_type" => "invoice",
            "payload" => %{
              "invoice_id" => "forged-retired-resubmit",
              "currency" => "USD",
              "total_amount" => "120.00"
            }
          },
          pretty: true
        )

      html =
        render_submit(view, "resubmit_import_payload", %{
          "resubmit" => %{"payload" => edited_payload}
        })

      assert html =~ "cannot be replayed without authenticated host evidence"

      reloaded = Quarantine.get!(quarantine_record.id, tenant: tenant.id)
      assert reloaded.status == :open
      assert reloaded.payload == quarantine_record.payload
      assert reloaded.details == quarantine_record.details
      refute Map.has_key?(reloaded.details, "retry_count")

      {:ok, updated_task} = Inbox.get_task(task.id, tenant: tenant.id)
      assert updated_task.status == :open
      assert is_nil(updated_task.resolved_at)
      assert mutation_counts(tenant.id) == baseline
    end
  end

  describe "bulk retry" do
    test "selected retired GL replay hides retry and forged bulk event preserves state", %{
      conn: conn,
      tenant: tenant
    } do
      {record, task} = create_quarantine_task!(tenant, "inbound.invoice")
      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      baseline = mutation_counts(tenant.id)

      render_click(view, "toggle_select", %{"id" => task.id})

      refute has_element?(view, "button[phx-click=bulk_retry]")
      assert has_element?(view, "button[phx-click=bulk_resolve]")
      assert has_element?(view, "button[phx-click=bulk_dismiss]")

      render_change(view, "filter_change", %{"search" => "not-the-retired-task"})
      refute has_element?(view, "#inbox-table-row-#{task.id}")
      refute has_element?(view, "button[phx-click=bulk_retry]")

      html = render_click(view, "bulk_retry", %{})
      assert html =~ "cannot be replayed without authenticated host evidence"

      assert quarantine_state(Quarantine.get!(record.id, tenant: tenant.id)) ==
               quarantine_state(record)

      assert {:ok, reloaded_task} = Inbox.get_task(task.id, tenant: tenant.id)
      assert task_state(reloaded_task) == task_state(task)
      assert mutation_counts(tenant.id) == baseline
    end

    test "non-GL retry remains available but a mixed selection fails closed", %{
      conn: conn,
      tenant: tenant
    } do
      {retired_record, retired_task} = create_quarantine_task!(tenant, "inbound.invoice")
      {customer_record, customer_task} = create_quarantine_task!(tenant, "inbound.customer")
      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      baseline = mutation_counts(tenant.id)

      render_click(view, "toggle_select", %{"id" => customer_task.id})
      assert has_element?(view, "button[phx-click=bulk_retry]")

      render_click(view, "toggle_select", %{"id" => retired_task.id})
      refute has_element?(view, "button[phx-click=bulk_retry]")

      html = render_click(view, "bulk_retry", %{})
      assert html =~ "cannot be replayed without authenticated host evidence"

      assert quarantine_state(Quarantine.get!(retired_record.id, tenant: tenant.id)) ==
               quarantine_state(retired_record)

      assert quarantine_state(Quarantine.get!(customer_record.id, tenant: tenant.id)) ==
               quarantine_state(customer_record)

      assert {:ok, reloaded_retired_task} = Inbox.get_task(retired_task.id, tenant: tenant.id)
      assert {:ok, reloaded_customer_task} = Inbox.get_task(customer_task.id, tenant: tenant.id)
      assert task_state(reloaded_retired_task) == task_state(retired_task)
      assert task_state(reloaded_customer_task) == task_state(customer_task)
      assert mutation_counts(tenant.id) == baseline
    end

    test "loads selected tasks and quarantine records in batches, including metadata links", %{
      conn: conn,
      tenant: tenant
    } do
      {record, task} = create_quarantine_task!(tenant, "import.customers")
      {_other_record, other_task} = create_quarantine_task!(tenant, "import.vendors")
      linked_task = create_task!(tenant, %{metadata: %{"quarantine_id" => record.id}})
      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")

      counter = :counters.new(2, [])
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:backfill, :repo, :query],
          &__MODULE__.count_retry_reads/4,
          {view.pid, counter}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      reads = fn selection ->
        for selected <- selection, do: render_click(view, "toggle_select", %{"id" => selected.id})
        :counters.put(counter, 1, 0)
        :counters.put(counter, 2, 0)
        html = render_click(view, "bulk_retry", %{})
        assert html =~ "#{length(selection)} can&#39;t be retried automatically"
        {:counters.get(counter, 1), :counters.get(counter, 2)}
      end

      assert {task_reads, 1} = reads.([task])
      assert task_reads > 0
      assert {^task_reads, 1} = reads.([task, other_task, linked_task])
    end

    test "retries a shared quarantine record once and counts each selected task", %{
      conn: conn,
      tenant: tenant
    } do
      {record, task} = create_quarantine_task!(tenant, "inbound.customer")
      linked = create_task!(tenant, %{metadata: %{"quarantine_id" => String.upcase(record.id)}})
      {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
      for id <- [task.id, linked.id], do: render_click(view, "toggle_select", %{"id" => id})

      assert render_click(view, "bulk_retry", %{}) =~ "2 failed"
      assert Quarantine.get!(record.id, tenant: tenant.id).details["retry_count"] == 1

      for id <- [task.id, linked.id] do
        assert {:ok, %{status: :open}} = Inbox.get_task(id, tenant: tenant.id)
      end
    end

    test "resolves every selected task linked to a successfully replayed source", %{
      conn: conn,
      tenant: tenant
    } do
      connection = create_tenant_connection!(tenant)

      {:ok, record} =
        Quarantine.create(%{
          tenant_id: tenant.id,
          workflow: "inbound.customer",
          reason: "connector_timeout",
          payload: %{
            "customer_id" => "customer-1",
            "name" => "Acme",
            "connection_id" => connection.id
          }
        })

      {:ok, task} = Inbox.get_task_for_source("quarantine_record", record.id, tenant: tenant.id)
      linked = create_task!(tenant, %{metadata: %{"quarantine_id" => record.id}})
      {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
      for id <- [task.id, linked.id], do: render_click(view, "toggle_select", %{"id" => id})

      assert render_click(view, "bulk_retry", %{}) =~ "Retried 2 items"
      assert Quarantine.get!(record.id, tenant: tenant.id).status == :resolved

      for id <- [task.id, linked.id] do
        assert {:ok, %{status: :resolved}} = Inbox.get_task(id, tenant: tenant.id)
      end
    end

    test "rejects another tenant's quarantine source before retrying a valid selection", %{
      conn: conn,
      tenant: tenant
    } do
      {local, task} = create_quarantine_task!(tenant, "inbound.customer")
      other = Backfill.TenantsFixtures.tenant_fixture()
      {foreign, _} = create_quarantine_task!(other, "inbound.customer")
      linked = create_task!(tenant, %{metadata: %{"quarantine_id" => foreign.id}})
      {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
      for id <- [task.id, linked.id], do: render_click(view, "toggle_select", %{"id" => id})

      assert render_click(view, "bulk_retry", %{}) =~
               "Could not authenticate every selected retry item"

      assert quarantine_state(Quarantine.get!(local.id, tenant: tenant.id)) ==
               quarantine_state(local)

      assert quarantine_state(Quarantine.get!(foreign.id, tenant: other.id)) ==
               quarantine_state(foreign)
    end

    test "unknown selected task blocks the entire forged bulk retry", %{
      conn: conn,
      tenant: tenant
    } do
      {record, task} = create_quarantine_task!(tenant, "inbound.customer")
      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      baseline = mutation_counts(tenant.id)

      render_click(view, "toggle_select", %{"id" => task.id})
      render_click(view, "toggle_select", %{"id" => Ecto.UUID.generate()})
      html = render_click(view, "bulk_retry", %{})

      assert html =~ "Could not authenticate every selected retry item"

      assert quarantine_state(Quarantine.get!(record.id, tenant: tenant.id)) ==
               quarantine_state(record)

      assert mutation_counts(tenant.id) == baseline
    end
  end

  describe "resolve/dismiss/reopen with tenant context" do
    test "resolve event succeeds with tenant context", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Resolve with tenant"})

      {:ok, view, _html} = live(conn, ~p"/inbox")

      html = render_click(view, "resolve", %{"id" => task.id})
      assert html =~ "Task resolved"
    end

    test "resolve event resolves quarantine source with actor-aware options", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, quarantine_record} =
        Quarantine.create(%{
          workflow: "inbound.invoice",
          reason: "invalid_payload",
          details: %{"errors" => %{"invoice_id" => ["can't be blank"]}},
          payload: %{"document_type" => "invoice", "payload" => %{}},
          tenant_id: tenant.id
        })

      {:ok, task} =
        Inbox.get_task_for_source("quarantine_record", quarantine_record.id, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")

      html = render_click(view, "resolve", %{"id" => task.id})
      assert html =~ "Task resolved"

      reloaded = Quarantine.get!(quarantine_record.id, tenant: tenant.id)
      assert reloaded.status == :resolved
    end

    test "dismiss event succeeds with tenant context", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Dismiss with tenant"})

      {:ok, view, _html} = live(conn, ~p"/inbox")

      html = render_click(view, "dismiss", %{"id" => task.id})
      assert html =~ "Task dismissed"
    end

    test "reopen event succeeds with tenant context", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Reopen with tenant"})
      {:ok, resolved} = Inbox.resolve_task(task, %{resolution_notes: "done"}, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/inbox?status=resolved")

      html = render_click(view, "reopen", %{"id" => resolved.id})
      assert html =~ "Task re-opened"
    end
  end

  def count_retry_reads(_event, _measurements, %{query: query, source: source}, {pid, counter}) do
    if (self() == pid or pid in Process.get(:"$callers", [])) and
         String.starts_with?(query, "SELECT") do
      case source do
        "inbox_tasks" -> :counters.add(counter, 1, 1)
        "quarantine_records" -> :counters.add(counter, 2, 1)
        _ -> :ok
      end
    end
  end

  defp mutation_counts(tenant_id) do
    for resource <- [
          CanonicalMutation,
          CanonicalVersion,
          LedgerMutationGroup,
          PolicyRun,
          Invoice,
          JournalEntry
        ],
        into: %{} do
      {resource, Ash.count!(resource, tenant: tenant_id, authorize?: false)}
    end
  end

  defp create_tenant_connection!(tenant) do
    Ash.create!(
      Backfill.Resources.TenantConnection,
      %{
        connector: "test",
        connection_id: "test_#{System.unique_integer([:positive])}",
        label: "Test Connection",
        enabled: true,
        config: %{}
      },
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp assert_gl_resubmit_state_unchanged(record, task, tenant_id, before_counts) do
    reloaded = Quarantine.get!(record.id, tenant: tenant_id)
    assert reloaded.status == :open
    assert is_nil(reloaded.resolved_at)
    assert is_nil(reloaded.resolved_by)
    assert is_nil(reloaded.resolution)
    assert reloaded.payload == record.payload
    assert reloaded.details == record.details
    assert reloaded.updated_at == record.updated_at
    refute Map.has_key?(reloaded.details || %{}, "retry_count")

    {:ok, reloaded_task} = Inbox.get_task(task.id, tenant: tenant_id)
    assert reloaded_task.status == :open
    assert is_nil(reloaded_task.resolved_at)
    assert is_nil(reloaded_task.resolved_by_id)
    assert reloaded_task.metadata == task.metadata
    assert reloaded_task.updated_at == task.updated_at
    assert mutation_counts(tenant_id) == before_counts
  end

  defp base_invoice_payload(connection_id) do
    %{
      "invoice_id" => "inv_#{System.unique_integer([:positive])}",
      "connection_id" => connection_id,
      "currency" => "USD",
      "total_amount" => "120.00",
      "document_date" => "2026-04-01",
      "effective_date" => "2026-04-01",
      "issued_at" => "2026-04-01T00:00:00Z",
      "lines" => [
        %{"amount" => "100.00", "description" => "Subscription", "sku" => "sku_1"},
        %{"amount" => "20.00", "description" => "Tax", "sku" => "sku_tax"}
      ]
    }
  end

  defp create_quarantine_task!(tenant, workflow) do
    {:ok, record} =
      Quarantine.create(%{
        workflow: workflow,
        reason: "invalid_payload",
        details: %{"errors" => %{"source_id" => ["can't be blank"]}},
        payload: %{"document_type" => String.replace_prefix(workflow, "inbound.", "")},
        tenant_id: tenant.id
      })

    {:ok, task} =
      Inbox.get_task_for_source("quarantine_record", record.id, tenant: tenant.id)

    {record, task}
  end

  defp quarantine_state(record) do
    Map.take(record, [
      :details,
      :last_seen_at,
      :occurrence_count,
      :payload,
      :payload_hash,
      :resolution,
      :resolved_at,
      :resolved_by,
      :status,
      :updated_at
    ])
  end

  defp task_state(task) do
    Map.take(task, [
      :metadata,
      :resolution_notes,
      :resolved_at,
      :resolved_by_id,
      :source_id,
      :source_type,
      :status,
      :updated_at
    ])
  end
end

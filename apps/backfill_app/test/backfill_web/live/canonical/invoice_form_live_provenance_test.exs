# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceFormLiveProvenanceTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Document, Finance, Ledger}
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
  alias Backfill.Test.TenantRecords

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "invoice-live-account-#{Ecto.UUID.generate()}",
          name: "Invoice Live Revenue",
          type: "income",
          active: true
        },
        tenant: tenant.id
      )

    item =
      Finance.create_canonical_item!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => "invoice-live-item-#{Ecto.UUID.generate()}",
            "name" => "Invoice Live Service",
            "item_type" => "service",
            "is_sold" => true,
            "is_purchased" => false,
            "revenue_account_id" => account.id,
            "unit_price" => "100.00"
          }
        },
        tenant: tenant.id
      )

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => "invoice-live-customer-#{Ecto.UUID.generate()}",
            "name" => "Invoice Live Customer"
          }
        },
        tenant: tenant.id
      )

    %{account: account, customer: customer, item: item}
  end

  test "create uses the authenticated actor, signed command, stable line, and shared writer",
       context do
    {:ok, view, _html} = live(context.conn, ~p"/invoices/new")
    initial = socket_assigns(view)
    command_key = initial.invoice_command_key

    assert {:ok, _uuid} = Ecto.UUID.cast(command_key)
    assert is_binary(initial.invoice_command_token)
    assert [%{"id" => line_id}] = initial.line_items

    render_hook(view, "select_customer", %{
      "invoice" => %{"customer_id" => context.customer.id}
    })

    render_hook(view, "line_item_selected", %{
      "index" => "0",
      "item_id" => context.item.id
    })

    selected = socket_assigns(view)
    assert hd(selected.line_items)["id"] == line_id
    assert hd(selected.line_items)["account_id"] == context.account.id

    render_hook(view, "save", %{
      "actor_id" => "forged-actor",
      "expected_base_version_id" => Ecto.UUID.generate(),
      "target_document_id" => Ecto.UUID.generate(),
      "invoice" => %{
        "document_number" => "INV-LIVE-PROVENANCE",
        "source_system" => "forged-source",
        "source_id" => "forged-source-id",
        "issued_at" => Date.to_iso8601(Date.utc_today()),
        "terms" => "net_30",
        "currency" => "USD",
        "customer_id" => context.customer.id
      },
      "lines" => %{
        "0" => %{
          "id" => line_id,
          "item_id" => context.item.id,
          "account_id" => context.account.id,
          "description" => "Authenticated Invoice LiveView",
          "quantity" => "1",
          "rate" => "100.00"
        }
      }
    })

    assert [group] = TenantRecords.all(context.tenant.id, LedgerMutationGroup)

    assert [mutation] = TenantRecords.all(context.tenant.id, CanonicalMutation)

    assert [version] =
             TenantRecords.all(
               context.tenant.id,
               where(CanonicalVersion, document_type: "finance.invoice")
             )

    assert group.group_kind == :ui
    assert group.initiator_kind == :user
    assert group.initiator_id == context.user.id
    assert group.actor_id == context.user.id
    assert group.executor_id == "BackfillWeb.Canonical.InvoiceFormLive.Form:create"
    assert mutation.mutation_group_id == group.id
    assert mutation.result_version_id == version.id
    assert version.mutation_id == mutation.id
    assert mutation.command_codec_version == 4
    assert mutation.command["hook_execution"] == mutation.read_set["hook_execution"]

    assert get_in(mutation.command, ["hook_execution", "selection", "action_type"]) == "create"

    assert mutation.command["payload"]["source_system"] == "ui"
    refute mutation.command["payload"]["source_id"] == "INV-LIVE-PROVENANCE"
    refute mutation.command["payload"]["source_id"] == "forged-source-id"
    assert mutation.command["payload"]["document_number"] == "INV-LIVE-PROVENANCE"

    assert [line] = mutation.command["payload"]["lines"]
    assert line["line_key"] == line_id
    assert line["account_id"] == context.account.id

    assert Enum.count(
             all_enqueued(worker: Backfill.Workers.RunPoliciesWorker),
             &(&1.args["version_id"] == version.id)
           ) == 1

    assert Enum.any?(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
             job.args["resource_id"] == mutation.document_id and
               job.args["actor_id"] == context.user.id
           end)
  end

  test "DOM submit preserves its hidden server line identity and UI document number", context do
    {:ok, view, _html} = live(context.conn, ~p"/invoices/new")

    render_hook(view, "select_customer", %{
      "invoice" => %{"customer_id" => context.customer.id}
    })

    render_hook(view, "line_item_selected", %{
      "index" => "0",
      "item_id" => context.item.id
    })

    [line | _trailing] = socket_assigns(view).line_items
    server_line_id = line["id"]

    assert {:ok, _uuid} = Ecto.UUID.cast(server_line_id)

    view
    |> form("#invoice-form", %{
      "invoice" => %{
        "document_number" => "INV-DOM-SUBMIT",
        "status" => "draft",
        "issued_at" => Date.to_iso8601(Date.utc_today()),
        "terms" => "net_30",
        "currency" => "USD",
        "customer_id" => context.customer.id
      }
    })
    |> render_submit()

    assert [mutation] = TenantRecords.all(context.tenant.id, CanonicalMutation)

    assert [persisted_line] = mutation.command["payload"]["lines"]
    assert persisted_line["line_key"] == server_line_id
    assert persisted_line["account_id"] == context.account.id

    invoice =
      Finance.get_canonical_invoice!(mutation.document_id,
        tenant: context.tenant.id,
        actor: context.conn.assigns.actor
      )

    assert invoice.document_number == "INV-DOM-SUBMIT"
  end

  test "client-invented line identity cannot be laundered through validate then save", context do
    {:ok, view, _html} = live(context.conn, ~p"/invoices/new")

    render_hook(view, "select_customer", %{
      "invoice" => %{"customer_id" => context.customer.id}
    })

    render_hook(view, "line_item_selected", %{
      "index" => "0",
      "item_id" => context.item.id
    })

    forged_line_id = Ecto.UUID.generate()

    params = %{
      "invoice" => %{
        "document_number" => "INV-FORGED-LINE",
        "status" => "draft",
        "issued_at" => Date.to_iso8601(Date.utc_today()),
        "terms" => "net_30",
        "currency" => "USD",
        "customer_id" => context.customer.id
      },
      "lines" => %{
        "0" => %{
          "id" => forged_line_id,
          "item_id" => context.item.id,
          "account_id" => context.account.id,
          "description" => "Forged identity content",
          "quantity" => "1",
          "rate" => "100.00"
        }
      }
    }

    render_hook(view, "validate", params)

    [validated_line | _trailing] = socket_assigns(view).line_items
    refute validated_line["id"] == forged_line_id
    assert {:ok, _uuid} = Ecto.UUID.cast(validated_line["id"])

    render_hook(view, "save", params)

    assert [mutation] = TenantRecords.all(context.tenant.id, CanonicalMutation)

    assert [persisted_line] = mutation.command["payload"]["lines"]
    refute persisted_line["line_key"] == forged_line_id
    refute persisted_line["line_key"] == validated_line["id"]
    assert {:ok, _uuid} = Ecto.UUID.cast(persisted_line["line_key"])
  end

  test "validation and signed recovery retain the server command while forgery fails", context do
    {:ok, first, _html} = live(context.conn, ~p"/invoices/new")
    first_assigns = socket_assigns(first)
    first_line_id = hd(first_assigns.line_items)["id"]

    first
    |> form("#invoice-form", %{
      "invoice" => %{"document_number" => "INVALID-UNTIL-CUSTOMER"}
    })
    |> render_submit()

    assert socket_assigns(first).invoice_command_key == first_assigns.invoice_command_key
    assert socket_assigns(first).errors.lines == "At least one line item is required"

    {:ok, recovered, _html} = live(context.conn, ~p"/invoices/new")

    render_hook(recovered, "recover", %{
      "_invoice_form_command" => first_assigns.invoice_command_token,
      "invoice" => %{
        "document_number" => "RECOVERED-INVOICE",
        "status" => "draft",
        "issued_at" => Date.to_iso8601(Date.utc_today()),
        "terms" => "net_30",
        "currency" => "USD",
        "customer_id" => context.customer.id
      },
      "lines" => %{
        "0" => %{
          "id" => first_line_id,
          "item_id" => context.item.id,
          "account_id" => context.account.id,
          "description" => "Recovered full-form line",
          "quantity" => "1",
          "rate" => "100.00"
        }
      }
    })

    recovered_assigns = socket_assigns(recovered)
    [recovered_line | _trailing] = recovered_assigns.line_items

    assert recovered_assigns.invoice_command_key == first_assigns.invoice_command_key
    assert recovered_assigns.form_data["document_number"] == "RECOVERED-INVOICE"
    assert recovered_line["description"] == "Recovered full-form line"
    refute recovered_line["id"] == first_line_id
    assert {:ok, _uuid} = Ecto.UUID.cast(recovered_line["id"])

    render_hook(recovered, "select_customer", %{
      "invoice" => %{"customer_id" => context.customer.id}
    })

    recovered
    |> form("#invoice-form", %{
      "invoice" => %{
        "document_number" => "RECOVERED-INVOICE",
        "status" => "draft",
        "issued_at" => Date.to_iso8601(Date.utc_today()),
        "terms" => "net_30",
        "currency" => "USD",
        "customer_id" => context.customer.id
      }
    })
    |> render_submit()

    assert [recovered_mutation] = TenantRecords.all(context.tenant.id, CanonicalMutation)

    assert [persisted_line] = recovered_mutation.command["payload"]["lines"]
    assert persisted_line["line_key"] == recovered_line["id"]
    refute persisted_line["line_key"] == first_line_id

    {:ok, forged, _html} = live(context.conn, ~p"/invoices/new")
    fresh_key = socket_assigns(forged).invoice_command_key

    render_hook(forged, "recover", %{
      "_invoice_form_command" => first_assigns.invoice_command_token <> "tampered",
      "invoice" => %{"document_number" => "FORGED-INVOICE"}
    })

    forged_assigns = socket_assigns(forged)
    assert forged_assigns.invoice_command_key == fresh_key
    assert forged_assigns.errors == %{base: "Invoice form session could not be recovered"}
    refute forged_assigns.form_data["document_number"] == "FORGED-INVOICE"
  end

  test "editing the header preserves the amount and identity of a line with no rate", context do
    line_key = Ecto.UUID.generate()

    invoice = %{
      "currency" => "USD",
      "total_amount" => "100.00",
      "customer_id" => context.customer.id,
      "issued_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "lines" => [
        %{
          "line_key" => line_key,
          "description" => "Service",
          "quantity" => "3",
          "amount" => "100.00"
        }
      ]
    }

    assert {:ok, created} =
             InvoiceWorkflow.process(context.tenant, invoice,
               actor: context.conn.assigns.actor,
               actor_provenance: provenance(:create, "invoice-amount-only")
             )

    {:ok, view, _} = live(context.conn, ~p"/invoices/#{created.document_id}/edit")

    view
    |> form("#invoice-form", %{
      "invoice" => %{"document_number" => "INV-42"},
      "lines" => %{"0" => %{"rate" => ""}}
    })
    |> render_submit()

    assert_redirect(view, ~p"/invoices/#{created.document_id}")

    {:ok, version} =
      Document.get_latest_document_version(created.document_id, tenant: context.tenant.id)

    assert version.payload["document_number"] == "INV-42"
    assert Decimal.equal?(version.payload["total_amount"], "100")
    assert [line] = version.payload["lines"]
    assert line["line_key"] == line_key
    assert Decimal.equal?(line["quantity"], "3")
    assert Decimal.equal?(line["amount"], "100")
  end

  test "editing skips calculated tax and validates the visible row after a blank spacer",
       context do
    invoice = %{
      "currency" => "USD",
      "total_amount" => "80.00",
      "customer_id" => context.customer.id,
      "issued_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "lines" => [
        %{
          "line_key" => Ecto.UUID.generate(),
          "description" => "Service",
          "unit_amount" => "80.00",
          "amount" => "80.00"
        },
        %{
          "line_key" => Ecto.UUID.generate(),
          "line_type" => "tax",
          "description" => "Calculated tax",
          "amount" => "0.00",
          "metadata" => %{"calculation_owned" => true}
        }
      ]
    }

    assert {:ok, created} =
             InvoiceWorkflow.process(context.tenant, invoice,
               actor: context.conn.assigns.actor,
               actor_provenance: provenance(:create, "invoice-edit-tax")
             )

    {:ok, view, _} = live(context.conn, ~p"/invoices/#{created.document_id}/edit")
    refute has_element?(view, "#li-row-1")
    render_hook(view, "add_line", %{})
    render_hook(view, "add_line", %{})

    view
    |> form("#invoice-form", %{"lines" => %{"2" => %{"description" => "Additional service"}}})
    |> render_submit()

    assert has_element?(view, "#invoice-errors li", "Enter an amount or a rate on line 3.")
    assert has_element?(view, "#li-row-2 [title] input[name='lines[2][amount]']")
    refute has_element?(view, "#invoice-errors li", "line 2")

    view
    |> form("#invoice-form", %{"lines" => %{"2" => %{"rate" => "15"}}})
    |> render_submit()

    assert_redirect(view, ~p"/invoices/#{created.document_id}")
  end

  test "update binds the authorized UUID and exact canonical base with authenticated evidence",
       context do
    actor = context.conn.assigns.actor
    line_key = Ecto.UUID.generate()

    assert {:ok, created} =
             InvoiceWorkflow.process(
               context.tenant,
               %{
                 "document_number" => "INV-LIVE-UPDATE",
                 "currency" => "USD",
                 "total_amount" => "100.00",
                 "customer_id" => context.customer.id,
                 "issued_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
                 "status" => "approved",
                 "lines" => [
                   %{
                     "line_key" => line_key,
                     "account_id" => context.account.id,
                     "amount" => "100.00",
                     "description" => "Original Invoice Live line"
                   }
                 ]
               },
               actor: actor,
               actor_provenance: provenance(:create, "create-update-fixture")
             )

    {:ok, view, _html} = live(context.conn, ~p"/invoices/#{created.document_id}/edit")
    assigns = socket_assigns(view)
    assert hd(assigns.line_items)["id"] == line_key
    assert hd(assigns.line_items)["account_id"] == context.account.id
    assert assigns.form_data["status"] == "approved"

    render_hook(view, "save", %{
      "target_document_id" => Ecto.UUID.generate(),
      "invoice" => %{
        "document_number" => "INV-LIVE-UPDATE",
        "issued_at" => Date.to_iso8601(Date.utc_today()),
        "terms" => "net_30",
        "currency" => "USD",
        "customer_id" => context.customer.id
      },
      "lines" => %{
        "0" => %{
          "id" => line_key,
          "account_id" => context.account.id,
          "description" => "Updated Invoice Live line",
          "quantity" => "1",
          "rate" => "125.00"
        }
      }
    })

    versions =
      TenantRecords.all(
        context.tenant.id,
        from(row in CanonicalVersion,
          where: row.document_id == ^created.document_id,
          order_by: row.version_sequence
        )
      )

    mutations =
      TenantRecords.all(
        context.tenant.id,
        from(row in CanonicalMutation,
          where: row.document_id == ^created.document_id,
          order_by: row.inserted_at
        )
      )

    assert [base, updated] = versions
    assert [create_mutation, update_mutation] = mutations
    assert update_mutation.document_id == created.document_id
    assert update_mutation.expected_base_version_id == base.id
    assert update_mutation.result_version_id == updated.id
    assert updated.parent_version_id == base.id
    assert updated.mutation_id == update_mutation.id
    assert create_mutation.result_version_id == base.id
    assert update_mutation.command_codec_version == 7

    assert get_in(update_mutation.command, ["hook_execution", "selection", "action_type"]) ==
             "update"

    assert [line] = update_mutation.command["payload"]["lines"]
    assert line["line_key"] == line_key
    assert line["account_id"] == context.account.id
    assert line["description"] == "Updated Invoice Live line"
    assert update_mutation.command["payload"]["approval_status"] == "approved"

    invoice =
      Finance.get_canonical_invoice!(created.document_id,
        tenant: context.tenant.id,
        actor: actor
      )

    assert invoice.approval_status == :approved

    update_group =
      TenantRecords.get!(
        context.tenant.id,
        LedgerMutationGroup,
        update_mutation.mutation_group_id
      )

    assert update_group.group_kind == :ui
    assert update_group.actor_id == context.user.id
    assert update_group.executor_id == "BackfillWeb.Canonical.InvoiceFormLive.Form:update"
  end

  defp provenance(action, key) do
    [
      surface: :ui,
      action: action,
      idempotency_key: key,
      correlation_id: key,
      executor_id: "invoice-form-live-provenance-test:#{action}"
    ]
  end

  defp socket_assigns(view), do: :sys.get_state(view.pid).socket.assigns
end

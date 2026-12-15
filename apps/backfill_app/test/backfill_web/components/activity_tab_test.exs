# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.ActivityTabTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.Audit.ActivityTimeline
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.TenantsFixtures
  alias BackfillWeb.Components.ActivityTab
  alias Phoenix.HTML.Safe
  alias Phoenix.LiveView.Socket

  defp render_activity(timeline) do
    render_component(ActivityTab, %{
      id: "activity-tab",
      timeline: timeline,
      tenant: %{id: "00000000-0000-0000-0000-000000000001"},
      actor: nil
    })
  end

  defp version(overrides) do
    Map.merge(
      %{
        id: "550e8400-e29b-41d4-a716-446655440000",
        latest: true,
        version_type: :update,
        recorded_at: ~U[2025-01-22 10:00:00Z],
        inserted_at: ~U[2025-01-22 10:00:01Z],
        changes: nil,
        parent_version_id: nil,
        total_amount: Decimal.new("1500.00"),
        currency: "USD"
      },
      overrides
    )
  end

  describe "render/1" do
    test "renders empty state when no activity exists" do
      html = render_activity([])

      assert html =~ "No activity recorded yet."
    end

    test "generated invoice audit summaries hide the internal suffix and repeated actor" do
      event = %{
        id: Ecto.UUID.generate(),
        actor_label: "user@example.invalid",
        action: "invoice.ingest_invoice",
        resource_type: "invoice",
        metadata: %{}
      }

      timeline = [
        %{
          type: :audit,
          timestamp: ~U[2026-05-02 00:00:00Z],
          data: event,
          summary: "user@example.invalid ingest invoice Invoice abcd1234.."
        }
      ]

      html = render_activity(timeline)
      assert html =~ "user@example.invalid"
      assert html =~ "Invoice recorded"
      refute html =~ "ingest invoice"
      refute html =~ "abcd1234"
    end

    test "renders audit events" do
      timeline = [
        %{
          type: :audit,
          timestamp: ~U[2025-01-22 10:00:00Z],
          data: %{
            id: "audit-1",
            actor_label: "Pat User",
            summary: "Invoice updated",
            metadata: %{}
          },
          summary: "Invoice updated",
          version_number: nil
        }
      ]

      html = render_activity(timeline)

      assert html =~ "Pat User"
      assert html =~ "Invoice updated"
      assert html =~ "activity-event-audit-1"
    end

    test "renders version entries with version tab affordances" do
      timeline =
        ActivityTimeline.build([], [
          version(%{
            id: "v1-id",
            latest: false,
            version_type: :initial,
            parent_version_id: nil,
            total_amount: Decimal.new("100.00")
          }),
          version(%{
            id: "v2-id",
            latest: true,
            version_type: :update,
            parent_version_id: "v1-id",
            total_amount: Decimal.new("150.00"),
            changes: %{
              "field_changes" => [
                %{"field" => "status", "old" => "draft", "new" => "open"}
              ],
              "counts" => %{"lines_added" => 1}
            }
          })
        ])

      html = render_activity(timeline)

      assert html =~ "activity-version-v2-id"
      assert html =~ "v2"
      assert html =~ "Updated"
      assert html =~ "Current"
      assert html =~ "$150.00"
      assert html =~ "Status: draft -&gt; open"
      assert html =~ "1 line added"
      refute html =~ "Versions"
    end

    test "renders initial version creation summary" do
      timeline = ActivityTimeline.build([], [version(%{version_type: :initial})])

      html = render_activity(timeline)

      assert html =~ "v1"
      assert html =~ "Created"
      assert html =~ "Created with $1,500.00"
    end

    test "renders mixed audit and version items in timeline order" do
      timeline =
        ActivityTimeline.build(
          [
            %{
              id: "audit-1",
              inserted_at: ~U[2025-01-22 10:30:00Z],
              actor_label: "Pat User",
              summary: "Invoice approved",
              metadata: %{}
            }
          ],
          [
            version(%{
              id: "v1-id",
              recorded_at: ~U[2025-01-22 10:00:00Z],
              latest: false,
              version_type: :initial
            }),
            version(%{
              id: "v2-id",
              recorded_at: ~U[2025-01-22 11:00:00Z],
              latest: true,
              version_type: :update,
              parent_version_id: "v1-id"
            })
          ]
        )

      html = render_activity(timeline)

      assert html =~ ~r/activity-version-v2-id.*activity-event-audit-1.*activity-version-v1-id/s
    end
  end

  describe "version detail expansion" do
    test "loads and renders expanded version diffs" do
      tenant = TenantsFixtures.tenant_fixture()
      Backfill.Repo.put_tenant(tenant.id)
      document_id = Ash.UUID.generate()

      v1 =
        create_version!(tenant.id,
          document_id: document_id,
          version_type: :initial,
          latest: false,
          payload: initial_payload()
        )

      v2 =
        create_version!(tenant.id,
          document_id: document_id,
          version_type: :update,
          parent_version_id: v1.id,
          latest: true,
          payload: updated_payload()
        )

      timeline = ActivityTimeline.build([], [v1, v2])
      html = render_expanded_activity(timeline, tenant.id, v2.id)

      assert html =~ "activity-version-#{v2.id}"
      assert html =~ "Field Changes"
      assert html =~ "Status"
      assert html =~ "Pending"
      assert html =~ "Paid"
      assert html =~ "Line Item Changes"
      assert html =~ "Product B"
      refute html =~ "ID: #{v2.id}"
    end

    test "unavailable versions do not report a successful comparison with no differences" do
      tenant = TenantsFixtures.tenant_fixture()
      Backfill.Repo.put_tenant(tenant.id)
      missing = version(%{parent_version_id: Ash.UUID.generate()})
      timeline = ActivityTimeline.build([], [missing])
      html = render_expanded_activity(timeline, tenant.id, missing.id)

      assert html =~ "Version comparison unavailable"
      refute html =~ "No differences detected"
    end

    test "collapses expanded version diffs when the timeline changes" do
      tenant = TenantsFixtures.tenant_fixture()
      Backfill.Repo.put_tenant(tenant.id)
      document_id = Ash.UUID.generate()

      v1 =
        create_version!(tenant.id,
          document_id: document_id,
          version_type: :initial,
          latest: false,
          payload: initial_payload()
        )

      v2 =
        create_version!(tenant.id,
          document_id: document_id,
          version_type: :update,
          parent_version_id: v1.id,
          latest: true,
          payload: updated_payload()
        )

      socket = %Socket{assigns: %{__changed__: %{}}}
      {:ok, socket} = ActivityTab.mount(socket)

      {:ok, socket} =
        ActivityTab.update(
          %{id: "activity-tab", timeline: ActivityTimeline.build([], [v1, v2]), tenant: tenant},
          socket
        )

      {:noreply, socket} =
        ActivityTab.handle_event("toggle_version_detail", %{"version-id" => v2.id}, socket)

      assert socket.assigns.expanded_version_id == v2.id
      assert socket.assigns.expanded_diff

      {:ok, socket} =
        ActivityTab.update(
          %{id: "activity-tab", timeline: ActivityTimeline.build([], [v1]), tenant: tenant},
          socket
        )

      assert socket.assigns.expanded_version_id == nil
      assert socket.assigns.expanded_diff == nil
    end
  end

  defp render_expanded_activity(timeline, tenant_id, version_id) do
    socket = %Socket{assigns: %{__changed__: %{}}}
    {:ok, socket} = ActivityTab.mount(socket)

    {:ok, socket} =
      ActivityTab.update(
        %{id: "activity-tab", timeline: timeline, tenant: %{id: tenant_id}, actor: nil},
        socket
      )

    {:noreply, socket} =
      ActivityTab.handle_event("toggle_version_detail", %{"version-id" => version_id}, socket)

    socket.assigns
    |> Map.put(:myself, nil)
    |> ActivityTab.render()
    |> Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp create_version!(tenant_id, attrs) do
    payload = Keyword.fetch!(attrs, :payload)

    create_attrs = %{
      tenant_id: tenant_id,
      document_id: Keyword.fetch!(attrs, :document_id),
      document_type: "invoice",
      currency: payload["currency"],
      total_amount: payload["total_amount"],
      document_date: ~D[2025-01-22],
      recorded_at: Keyword.get(attrs, :recorded_at, ~U[2025-01-22 10:00:00Z]),
      payload_hash:
        :crypto.hash(:sha256, "#{tenant_id}-#{System.unique_integer([:positive])}")
        |> Base.encode16(),
      payload: payload,
      latest: Keyword.get(attrs, :latest, true),
      parent_version_id: Keyword.get(attrs, :parent_version_id),
      version_type: Keyword.get(attrs, :version_type, :initial)
    }

    CanonicalVersion
    |> Ash.Changeset.for_create(:create, create_attrs, tenant: tenant_id)
    |> Ash.create!(tenant: tenant_id)
  end

  defp initial_payload do
    %{
      "currency" => "USD",
      "status" => "pending",
      "total_amount" => Decimal.new("100.00"),
      "lines" => [
        %{
          "line_ref" => "line_1",
          "line_type" => "line_item",
          "amount" => "100.00",
          "description" => "Product A"
        }
      ]
    }
  end

  defp updated_payload do
    %{
      "currency" => "USD",
      "status" => "paid",
      "total_amount" => Decimal.new("150.00"),
      "lines" => [
        %{
          "line_ref" => "line_1",
          "line_type" => "line_item",
          "amount" => "100.00",
          "description" => "Product A"
        },
        %{
          "line_ref" => "line_2",
          "line_type" => "line_item",
          "amount" => "50.00",
          "description" => "Product B"
        }
      ]
    }
  end
end

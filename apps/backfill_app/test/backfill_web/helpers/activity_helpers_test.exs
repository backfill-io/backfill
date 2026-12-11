# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ActivityHelpersTest do
  use BackfillWeb.ConnCase, async: false

  alias Backfill.Actor
  alias Backfill.Documents.Versioning
  alias Backfill.TenantsFixtures
  alias BackfillWeb.Helpers.ActivityHelpers

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    Backfill.Repo.put_tenant(tenant.id)

    {:ok, tenant: tenant}
  end

  test "the activity tab loads all version summaries with the current actor", %{tenant: tenant} do
    invoice = %{id: Ecto.UUID.generate(), document_date: Date.utc_today()}

    [first, second] =
      for amount <- ["10.00", "15.00"] do
        {:ok, version} =
          Versioning.create_version(invoice, "finance.invoice", tenant.id,
            payload_map: %{"total_amount" => amount}
          )

        version
      end

    unloaded = socket(tenant, %{versions: nil})
    assert {:noreply, loaded} = ActivityHelpers.open_activity(unloaded, "invoice", invoice.id)
    assert loaded.assigns.active_tab == "activity"

    assert [
             %{type: :version, version_number: 2, data: latest},
             %{type: :version, version_number: 1, data: initial}
           ] = loaded.assigns.activity_timeline

    assert latest.id == second.id
    assert latest.latest
    assert latest.parent_version_id == first.id
    assert initial.id == first.id
    refute initial.latest
    refute Ash.Resource.selected?(latest, :payload)

    foreign = Actor.for_api_client(TenantsFixtures.tenant_fixture(), scopes: ["finance:read"])
    denied = Phoenix.Component.assign(loaded, :actor, foreign)
    assert {:noreply, denied} = ActivityHelpers.open_activity(denied, "invoice", invoice.id)
    assert denied.assigns.activity_timeline == []
  end

  describe "load_activity_timeline/4" do
    test "uses versions already assigned on the socket", %{tenant: tenant} do
      version = version("version-from-assigns")

      socket =
        socket(tenant, %{
          versions: [version]
        })

      socket = ActivityHelpers.load_activity_timeline(socket, "invoice", Ecto.UUID.generate())

      assert [%{type: :version, data: ^version}] = socket.assigns.activity_timeline
    end

    test "explicit versions option overrides socket-assigned versions", %{tenant: tenant} do
      assigned_version = version("version-from-assigns")
      option_version = version("version-from-options")

      socket =
        socket(tenant, %{
          versions: [assigned_version]
        })

      socket =
        ActivityHelpers.load_activity_timeline(socket, "invoice", Ecto.UUID.generate(),
          versions: [option_version]
        )

      assert [%{type: :version, data: ^option_version}] = socket.assigns.activity_timeline
    end
  end

  defp socket(tenant, assigns) do
    %Phoenix.LiveView.Socket{
      assigns:
        Map.merge(
          %{
            __changed__: %{},
            tenant: tenant,
            actor: Actor.for_api_client(tenant, scopes: ["finance:read"])
          },
          assigns
        )
    }
  end

  defp version(id) do
    %{
      id: id,
      parent_version_id: nil,
      version_type: :initial,
      recorded_at: ~U[2026-04-01 12:00:00Z],
      inserted_at: ~U[2026-04-01 12:00:01Z]
    }
  end
end

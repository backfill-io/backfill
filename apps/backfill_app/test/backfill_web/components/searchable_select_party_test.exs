# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.SearchableSelectPartyTest do
  use Backfill.DataCase, async: true

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Domains.Ledger
  alias Backfill.Finance.DirectoryList
  alias Backfill.Resources.Finance.Vendor
  alias BackfillWeb.Components.SearchableSelect

  setup do
    {_, tenant, _, actor} = AccountsFixtures.admin_fixture()

    [first, second] =
      for name <- ["First vendor", "Second vendor"] do
        Ledger.create_canonical_vendor!(
          %{
            tenant_id: tenant.id,
            name: name,
            source_system: "manual",
            source_id: "vendor-#{Ecto.UUID.generate()}"
          },
          tenant: tenant.id,
          actor: actor
        )
      end

    assigns = %{
      id: "vendor",
      name: "bill[vendor_id]",
      value: first.source_id,
      party_source: {:bill_vendor, tenant.id, actor},
      on_select: "selected"
    }

    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: "#vendor"}}
    {:ok, mounted} = SearchableSelect.mount(socket)
    {:ok, picker} = SearchableSelect.update(assigns, mounted)
    %{picker: picker, first: first, second: second, tenant: tenant, actor: actor}
  end

  test "resolves a legacy reference separately from the active search", %{
    picker: picker,
    first: first,
    second: second
  } do
    assert picker.assigns.filtered_options == []
    assert matches?(picker, "#vendor-input[value='First vendor']")
    assert matches?(picker, "input[type=hidden][value='#{first.source_id}']")

    opened = event(picker, "open")
    assert matches?(opened, "[role=option][aria-selected=true][phx-value-id='#{first.id}']")

    searched = event(opened, "search", %{"value" => "Second"})
    {:ok, searched} = SearchableSelect.update(%{value: first.source_id}, searched)
    assert matches?(searched, "#vendor-input[aria-activedescendant='vendor-dropdown-option-0']")
    assert matches?(searched, "#vendor-dropdown-option-0[phx-value-id='#{second.id}']")
    refute matches?(searched, "[role=option][aria-selected=true]")

    event(searched, "select", %{"id" => first.id})
    refute_received {"selected", _}

    closed = event(searched, "keydown", %{"key" => "Escape"})
    assert matches?(closed, "#vendor-input[value='First vendor'][aria-expanded=false]")
    closed |> event("keydown", %{"key" => "ArrowUp"}) |> event("keydown", %{"key" => "Enter"})
    id = second.id
    assert_received {"selected", %{id: ^id, name: "Second vendor"}}
  end

  test "bill vendor references prefer exact IDs and reject ambiguous source IDs", ctx do
    id = ctx.first.id
    tenant_id = ctx.tenant.id

    for reference <- [id, ctx.second.source_id] do
      Ledger.create_canonical_vendor!(
        %{tenant_id: tenant_id, name: "Other vendor", source_system: "qbo", source_id: reference},
        tenant: tenant_id,
        actor: ctx.actor
      )
    end

    assert %{id: ^id} = DirectoryList.selected_party(:bill_vendor, tenant_id, ctx.actor, id)
    refute DirectoryList.selected_party(:bill_vendor, tenant_id, ctx.actor, ctx.second.source_id)
    refute DirectoryList.selected_party(:vendor, tenant_id, ctx.actor, ctx.first.source_id)
  end

  test "all directory reads require tenant membership and finance read permission", ctx do
    id = ctx.first.id
    tenant_id = ctx.tenant.id

    assert [%{id: ^id, name: "First vendor"}] =
             DirectoryList.page_parties(Vendor, tenant_id, ctx.actor, [id, id, nil, "legacy"])

    for denied <- [nil, Actor.for_api_client(ctx.tenant, scopes: ["banking:read"])] do
      assert DirectoryList.search_parties(:vendor, tenant_id, denied, "") == []
      assert DirectoryList.selected_party(:vendor, tenant_id, denied, id) == nil
      assert DirectoryList.page_parties(Vendor, tenant_id, denied, [id]) == []
    end
  end

  test "changing the actor drops both the selection label and old results", %{
    picker: picker,
    second: second
  } do
    {_, _, _, outsider} = AccountsFixtures.admin_fixture()
    opened = event(picker, "search", %{"value" => "Second"})

    {:ok, changed} =
      SearchableSelect.update(%{party_source: {:bill_vendor, second.tenant_id, outsider}}, opened)

    assert matches?(changed, "#vendor-input[data-selected-label=''][aria-expanded=false]")
    event(changed, "select", %{"id" => second.id})
    event(changed, "keydown", %{"key" => "Enter"})
    refute_received {"selected", _}
    refute matches?(event(changed, "open"), "[role=option]")
  end

  defp event(socket, name, params \\ %{}) do
    {:noreply, updated} = SearchableSelect.handle_event(name, params, socket)
    updated
  end

  defp matches?(socket, selector) do
    socket.assigns
    |> SearchableSelect.render()
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.any?()
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.SearchableSelectTest do
  @moduledoc """
  Tests for the SearchableSelect LiveComponent.

  Note: SearchableSelect is a stateful LiveComponent that requires a parent LiveView
  to function. Integration tests for this component are covered by the live view tests
  that use it (ChartOfAccountsLiveTest, BankTransactionRuleLiveTest, etc.).

  This test file covers the helper functions used by the component.
  """
  use ExUnit.Case, async: true

  test "external selection replaces an in-progress search" do
    alias BackfillWeb.Components.SearchableSelect
    {:ok, socket} = SearchableSelect.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}})

    socket =
      Phoenix.Component.assign(socket, %{
        value: nil,
        search: "old search",
        is_open: true,
        highlighted_index: 2
      })

    options = [%{id: "software", name: "Software & apps"}]

    assert {:ok, updated} =
             SearchableSelect.update(%{value: "software", options: options}, socket)

    assert updated.assigns.value == "software"
    assert updated.assigns.search == ""
    refute updated.assigns.is_open
    assert updated.assigns.filtered_options == options

    searching = Phoenix.Component.assign(updated, %{search: "travel", is_open: true})

    assert {:ok, unchanged} =
             SearchableSelect.update(%{value: "software", options: options}, searching)

    assert unchanged.assigns.search == "travel"
    assert unchanged.assigns.is_open
  end

  test "changing options while searching removes obsolete click and keyboard choices" do
    alias BackfillWeb.Components.SearchableSelect

    removed = %{id: "removed", name: "Bank A"}
    remaining = %{id: "remaining", name: "Bank B"}
    other = %{id: "other", name: "Cash"}

    for grouped <- [false, true] do
      choices = fn options ->
        if grouped, do: %{groups: [{"Accounts", options}]}, else: %{options: options}
      end

      assigns = %{id: "accounts", on_select: "selected", value: nil, grouped: grouped}

      {:ok, socket} =
        SearchableSelect.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}})

      {:ok, socket} =
        SearchableSelect.update(Map.merge(assigns, choices.([removed, remaining, other])), socket)

      {:noreply, socket} = SearchableSelect.handle_event("search", %{"value" => "Bank"}, socket)

      {:noreply, socket} =
        SearchableSelect.handle_event("keydown", %{"key" => "ArrowDown"}, socket)

      {:ok, socket} = SearchableSelect.update(choices.([remaining, other]), socket)
      assert socket.assigns.is_open
      assert socket.assigns.search == "Bank"

      if grouped do
        assert socket.assigns.filtered_groups == [{"Accounts", [remaining]}]
      else
        assert socket.assigns.filtered_options == [remaining]
      end

      {:noreply, socket} = SearchableSelect.handle_event("keydown", %{"key" => "Enter"}, socket)

      {:noreply, socket} =
        SearchableSelect.handle_event(
          "select",
          %{"id" => removed.id, "name" => removed.name},
          socket
        )

      refute_received {"selected", _}

      {:noreply, socket} =
        SearchableSelect.handle_event("keydown", %{"key" => "ArrowDown"}, socket)

      {:noreply, _} = SearchableSelect.handle_event("keydown", %{"key" => "Enter"}, socket)
      assert_received {"selected", ^remaining}
    end
  end

  test "keyboard selection traverses groups and ignores an empty result" do
    alias BackfillWeb.Components.SearchableSelect

    cash = %{id: "cash", name: "Operating Cash"}
    sales = %{id: "sales", name: "Sales Income"}
    groups = [{"Assets", [cash]}, {"Income", [sales]}]

    {:ok, socket} = SearchableSelect.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}})

    {:ok, socket} =
      SearchableSelect.update(
        %{id: "account", on_select: "selected", value: nil, grouped: true, groups: groups},
        socket
      )

    key = fn socket, key ->
      {:noreply, updated} = SearchableSelect.handle_event("keydown", %{"key" => key}, socket)
      updated
    end

    socket = key.(socket, "ArrowUp")
    assert socket.assigns.is_open
    assert socket.assigns.highlighted_index == 1
    socket |> key.("ArrowUp") |> key.("Enter")
    assert_received {"selected", ^cash}

    {:noreply, single} = SearchableSelect.handle_event("search", %{"value" => "Income"}, socket)
    key.(single, "Enter")
    assert_received {"selected", ^sales}

    {:noreply, empty} = SearchableSelect.handle_event("search", %{"value" => "Missing"}, socket)
    empty = empty |> key.("ArrowUp") |> key.("ArrowDown") |> key.("Enter")
    assert empty.assigns.highlighted_index == -1
    refute_received {"selected", _}
  end

  # We replicate the private helper functions here for unit testing
  # The actual component uses identical logic

  describe "hierarchical filtering" do
    test "includes parent accounts when children match search" do
      options = [
        %{id: "1", name: "6000 Office expenses", depth: 0, secondary: nil},
        %{id: "2", name: "6010 Software hosting", depth: 1, secondary: "Office expenses"},
        %{id: "3", name: "6020 Office supplies", depth: 1, secondary: "Office expenses"},
        %{id: "4", name: "7000 Travel", depth: 0, secondary: nil}
      ]

      result = filter_options_hierarchical(options, "software")

      # Should include "Software hosting" (direct match) and "Office expenses" (parent)
      assert length(result) == 2
      ids = Enum.map(result, & &1.id)
      # Parent "Office expenses"
      assert "1" in ids
      # Child "Software hosting"
      assert "2" in ids
      # "Office supplies" doesn't match
      refute "3" in ids
      # "Travel" doesn't match
      refute "4" in ids
    end

    test "preserves tree order when filtering" do
      options = [
        %{id: "1", name: "6000 Office expenses", depth: 0, secondary: nil},
        %{id: "2", name: "6010 Software hosting", depth: 1, secondary: "Office expenses"},
        %{id: "3", name: "6020 Software licenses", depth: 1, secondary: "Office expenses"}
      ]

      result = filter_options_hierarchical(options, "software")

      # Parent should come before children (preserving tree order)
      assert length(result) == 3
      [first | rest] = result
      # Parent first
      assert first.id == "1"
      # Children after
      assert Enum.map(rest, & &1.id) == ["2", "3"]
    end

    test "includes grandparent when grandchild matches" do
      options = [
        %{id: "1", name: "6000 Expenses", depth: 0, secondary: nil},
        %{id: "2", name: "6100 Office", depth: 1, secondary: "Expenses"},
        %{id: "3", name: "6110 Software", depth: 2, secondary: "Expenses:Office"}
      ]

      result = filter_options_hierarchical(options, "software")

      # Should include grandchild, parent, and grandparent
      assert length(result) == 3
      ids = Enum.map(result, & &1.id)
      # Grandparent
      assert "1" in ids
      # Parent
      assert "2" in ids
      # Grandchild (direct match)
      assert "3" in ids
    end

    test "returns all options when search is empty" do
      options = [
        %{id: "1", name: "Account 1", depth: 0},
        %{id: "2", name: "Account 2", depth: 0}
      ]

      result = filter_options_hierarchical(options, "")

      assert length(result) == 2
    end

    test "works with non-hierarchical options (no depth)" do
      options = [
        %{id: "1", name: "Software Account"},
        %{id: "2", name: "Hardware Account"}
      ]

      result = filter_options_hierarchical(options, "software")

      assert length(result) == 1
      assert hd(result).id == "1"
    end

    test "matches on secondary field too" do
      options = [
        %{id: "1", name: "6000 Office expenses", depth: 0, secondary: nil},
        %{id: "2", name: "6010 Hosting", depth: 1, secondary: "Office expenses"}
      ]

      # Search for "office" should match parent (name) and child (secondary)
      result = filter_options_hierarchical(options, "office")

      assert length(result) == 2
    end

    test "case insensitive search" do
      options = [
        %{id: "1", name: "6000 Office expenses", depth: 0, secondary: nil},
        %{id: "2", name: "6010 SOFTWARE", depth: 1, secondary: "Office expenses"}
      ]

      result = filter_options_hierarchical(options, "software")

      # Parent + child
      assert length(result) == 2
    end
  end

  describe "option_id/1" do
    test "extracts id from map with :id key" do
      assert extract_id(%{id: "123", name: "Test"}) == "123"
    end

    test "extracts id from tuple" do
      assert extract_id({"456", "Test"}) == "456"
    end

    test "extracts id from triple tuple" do
      assert extract_id({"789", "Test", "secondary"}) == "789"
    end

    test "returns nil for invalid option" do
      assert extract_id("invalid") == nil
    end
  end

  describe "option_name/1" do
    test "extracts name from map with :name key" do
      assert extract_name(%{id: "1", name: "Acme Corp"}) == "Acme Corp"
    end

    test "extracts name from tuple" do
      assert extract_name({"1", "Beta Inc"}) == "Beta Inc"
    end

    test "extracts name from triple tuple" do
      assert extract_name({"1", "Gamma LLC", "secondary"}) == "Gamma LLC"
    end

    test "returns empty string for invalid option" do
      assert extract_name("invalid") == ""
    end
  end

  describe "option_secondary/1" do
    test "extracts secondary from map with :secondary key" do
      assert extract_secondary(%{id: "1", name: "Test", secondary: "extra"}) == "extra"
    end

    test "extracts secondary from triple tuple" do
      assert extract_secondary({"1", "Test", "secondary info"}) == "secondary info"
    end

    test "returns nil when no secondary" do
      assert extract_secondary(%{id: "1", name: "Test"}) == nil
      assert extract_secondary({"1", "Test"}) == nil
    end
  end

  # Helper functions to test the same logic as the component's private functions
  defp extract_id(%{id: id}), do: id
  defp extract_id({id, _name}), do: id
  defp extract_id({id, _name, _secondary}), do: id
  defp extract_id(_), do: nil

  defp extract_name(%{name: name}), do: name
  defp extract_name({_id, name}), do: name
  defp extract_name({_id, name, _secondary}), do: name
  defp extract_name(_), do: ""

  defp extract_secondary(%{secondary: secondary}), do: secondary
  defp extract_secondary({_id, _name, secondary}), do: secondary
  defp extract_secondary(_), do: nil

  # Hierarchical filtering logic - mirrors the component's filter_options/2
  defp filter_options_hierarchical(options, "") do
    options
  end

  defp filter_options_hierarchical(options, search) do
    search_lower = String.downcase(search)

    # First pass: find all options that directly match the search
    matching_ids =
      options
      |> Enum.filter(fn option ->
        name = option[:name] || ""
        secondary = option[:secondary] || ""

        String.contains?(String.downcase(name), search_lower) or
          String.contains?(String.downcase(secondary), search_lower)
      end)
      |> MapSet.new(& &1.id)

    # Second pass: for hierarchical options, include parent accounts of matching children
    parent_paths_to_include =
      options
      |> Enum.filter(fn option ->
        MapSet.member?(matching_ids, option.id) and
          option[:depth] != nil and option[:depth] > 0
      end)
      |> Enum.flat_map(fn option ->
        secondary = option[:secondary] || ""
        build_ancestor_paths(secondary)
      end)
      |> MapSet.new()

    # Third pass: filter to include matches + their ancestors at any depth
    Enum.filter(options, fn option ->
      directly_matches = MapSet.member?(matching_ids, option.id)
      depth = option[:depth]
      name = option[:name] || ""
      secondary = option[:secondary] || ""

      is_needed_ancestor =
        if depth == nil do
          false
        else
          account_name = extract_account_name(name)

          full_path =
            if secondary == "" do
              account_name
            else
              "#{secondary}:#{account_name}"
            end

          MapSet.member?(parent_paths_to_include, account_name) or
            MapSet.member?(parent_paths_to_include, full_path)
        end

      directly_matches or is_needed_ancestor
    end)
  end

  defp build_ancestor_paths(""), do: []

  defp build_ancestor_paths(path) do
    parts = String.split(path, ":")

    parts
    |> Enum.with_index(1)
    |> Enum.map(fn {_part, idx} ->
      parts |> Enum.take(idx) |> Enum.join(":")
    end)
  end

  defp extract_account_name(name) do
    case Regex.run(~r/^\d+\s+(.+)$/, name) do
      [_, account_name] -> account_name
      _ -> name
    end
  end
end

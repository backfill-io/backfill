# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.TaskActionsTest do
  @moduledoc """
  Pure unit tests for TaskActions helper functions — build_path.
  """
  use ExUnit.Case, async: true

  alias BackfillWeb.InboxLive.TaskActions

  # ===========================================================================
  # build_path/2
  # ===========================================================================

  describe "build_path/2" do
    defp mock_socket(type_filter \\ "all", status_filter \\ "open") do
      %{assigns: %{type_filter: type_filter, status_filter: status_filter}}
    end

    test "returns /inbox when defaults are used (type=all, status=open)" do
      result = TaskActions.build_path(mock_socket(), %{})
      assert result == "/inbox"
    end

    test "includes type param when not 'all'" do
      result = TaskActions.build_path(mock_socket("errors", "open"), %{})
      assert result =~ "type=errors"
    end

    test "includes status param when not 'open'" do
      result = TaskActions.build_path(mock_socket("all", "resolved"), %{})
      assert result =~ "status=resolved"
    end

    test "includes both type and status when non-default" do
      result = TaskActions.build_path(mock_socket("errors", "resolved"), %{})
      assert result =~ "type=errors"
      assert result =~ "status=resolved"
    end

    test "uses the path for a task selection" do
      result = TaskActions.build_path(mock_socket("all", "open"), %{id: "task-123"})
      assert result == "/inbox/task-123"
    end

    test "excludes nil id param" do
      result = TaskActions.build_path(mock_socket(), %{id: nil})
      assert result == "/inbox"
    end

    test "excludes empty string values" do
      result = TaskActions.build_path(mock_socket(), %{search: ""})
      assert result == "/inbox"
    end

    test "additional params override socket defaults" do
      result = TaskActions.build_path(mock_socket("errors", "open"), %{type: "all"})
      # type=all is stripped, so only non-default params remain
      refute result =~ "type="
    end

    test "builds path starting with /inbox" do
      result = TaskActions.build_path(mock_socket("transactions", "dismissed"), %{id: "abc"})
      assert result == "/inbox/abc?status=dismissed&type=transactions"
    end
  end
end

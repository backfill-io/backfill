# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.LegacyDetailRoutesTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  setup :register_and_log_in_user

  test "bookmarks redirect to record paths and retain only list context", %{conn: conn} do
    id = Ecto.UUID.generate()
    account = Ecto.UUID.generate()

    for {old, path} <- [
          {"/inbox?type=errors&id=#{id}", "/inbox/#{id}?type=errors"},
          {"/ledger?entry=#{id}", "/ledger/entries/#{id}"},
          {"/ledger?view=entries&entry=#{id}&account=#{account}",
           "/ledger/entries/#{id}?account=#{account}"},
          {"/ledger?view=entries", "/ledger"},
          {"/ledger?action=new&prefill_account=#{account}",
           "/ledger/entries/new?prefill_account=#{account}"},
          {"/ledger?entry=#{id}&action=edit&status=draft",
           "/ledger/entries/#{id}/edit?status=draft"},
          {"/ledger?entry=#{id}&action=duplicate", "/ledger/entries/#{id}/duplicate"},
          {"/ledger?view=trial_balance&as_of=2026-04-30",
           "/ledger/trial-balance?as_of=2026-04-30"},
          {"/ledger?view=trial_balance&account_id=#{account}&dimension_class=retail",
           "/ledger/trial-balance/#{account}?dimension_class=retail"},
          {"/ledger/accounts/#{account}?entry=#{id}&from=banking&page=2",
           "/ledger/accounts/#{account}/entries/#{id}?from=banking&page=2"},
          {"/ledger/accounts?action=new&default_sub_type=bank",
           "/ledger/accounts/new?default_sub_type=bank"},
          {"/ledger/accounts?account=#{account}&action=edit", "/ledger/accounts/#{account}/edit"},
          {"/dimensions?action=new", "/dimensions/new"},
          {"/dimensions?id=#{id}&action=edit&search=West", "/dimensions/#{id}/edit?search=West"},
          {"/dimensions/locations?action=new", "/dimensions/locations/new"},
          {"/dimensions/locations?id=#{id}&action=edit", "/dimensions/locations/#{id}/edit"},
          {"/items?action=new", "/items/new"},
          {"/items/#{id}?action=edit&q=test", "/items/#{id}/edit?q=test"},
          {"/items?id=#{id}&action=edit", "/items/#{id}/edit"},
          {"/items?id=#{id}", "/items/#{id}"},
          {"/bills?id=#{id}&status=open", "/vendor-bills/#{id}?status=open"},
          {"/vendor-bills?id=#{id}", "/vendor-bills/#{id}"},
          {"/payments?id=#{id}", "/payments/#{id}"},
          {"/expenses?id=#{id}", "/expenses/#{id}"},
          {"/imports?job_id=#{id}", "/imports/#{id}"}
        ] do
      assert conn |> get(old) |> redirected_to() == path, "Unexpected redirect for #{old}"
    end
  end

  test "old LiveView patches redirect and ordinary filter changes remain patches", %{conn: conn} do
    id = Ecto.UUID.generate()
    {:ok, view, _} = live(conn, ~p"/inbox?type=errors")
    render_patch(view, ~p"/inbox?type=transactions")

    assert {:error, {:redirect, %{to: path}}} =
             render_patch(view, ~p"/inbox?id=#{id}&type=errors")

    assert path == "/inbox/#{id}?type=errors"
  end
end

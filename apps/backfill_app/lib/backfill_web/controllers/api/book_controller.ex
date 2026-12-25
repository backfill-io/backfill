# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BookController do
  @moduledoc """
  Identifies the company bound to the authenticated API client.

  Capabilities describe supported operations. Each operation checks its own
  authorization when called.
  """
  use BackfillWeb, :controller

  alias Backfill.ApprovalSettings

  plug(BackfillWeb.Plugs.RequireScope, scope: "finance:read")

  def show(conn, _params) do
    tenant = conn.assigns.current_tenant

    json(conn, %{
      "object" => "book",
      "id" => tenant.id,
      "data" => %{
        "name" => tenant.name,
        "functional_currency" => tenant.functional_currency,
        "invoice_approval_required" => ApprovalSettings.requires_approval?(tenant, "invoice"),
        "scopes" => Enum.sort(conn.assigns.actor.scopes),
        "capabilities" => [
          "invoice_post",
          "invoice_settlement",
          "apply_invoice_deposit",
          "invoice_approve",
          "batch_files_optional",
          "invoice_line_items"
        ]
      }
    })
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.AccessController do
  @moduledoc "Fixed discovery flags without identities, record identifiers or key labels."
  use BackfillWeb, :controller
  alias Backfill.ApprovalSettings
  alias BackfillWeb.Plugs.RequireScope

  def show(conn, _) do
    client = conn.assigns.api_client

    flags = %{
      summary_reports: "reports:summary" in client.scopes,
      activity: "finance:activity" in client.scopes,
      submit_proposals: "proposals:write" in client.scopes,
      finance_read: RequireScope.allowed?(conn, "finance:read"),
      report_read: RequireScope.allowed?(conn, "reports:read")
    }

    result = %{object: "access", schema_version: 1, profile: client.profile, capabilities: flags}

    body =
      if flags.finance_read or flags.report_read or flags.summary_reports or flags.activity do
        tenant = conn.assigns.current_tenant

        Map.merge(result, %{
          functional_currency: tenant.functional_currency,
          invoice_approval_required: ApprovalSettings.requires_approval?(tenant, "invoice")
        })
      else
        result
      end

    conn |> put_resp_header("cache-control", "no-store") |> json(body)
  end
end

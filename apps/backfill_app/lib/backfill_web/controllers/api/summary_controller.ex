# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.SummaryController do
  @moduledoc "Fixed-schema reports and activity for the private agent API profile."

  use BackfillWeb, :controller

  alias Backfill.PrivateSummary.{Activity, Reports}
  alias BackfillWeb.Api.ResponseHelpers
  alias BackfillWeb.Plugs.RequireScope

  @reports [:trial_balance, :income_statement, :cash_flow, :balance_sheet]
  @activity [:bank, :invoices, :payments, :journals]

  plug(RequireScope, [explicit_scope: "reports:summary"] when action in @reports)
  plug(RequireScope, [explicit_scope: "finance:activity"] when action in @activity)

  for action <- @reports ++ @activity do
    def unquote(action)(conn, params), do: respond(conn, unquote(action), params)
  end

  defp respond(conn, action, params) do
    service = if action in @reports, do: Reports, else: Activity

    # Duplicate parameters and nested keys must not disappear during Plug decoding.
    with true <- Enum.sort(URI.query_decoder(conn.query_string)) == Enum.sort(params),
         {:ok, result} <-
           service.fetch(conn.assigns.actor, conn.assigns.api_client, action, params) do
      json(conn, result)
    else
      {:error, :forbidden} -> error(conn, 403, "forbidden", "Forbidden")
      {:error, :unavailable} -> error(conn, 422, "validation_error", "Summary unavailable")
      _ -> error(conn, 422, "validation_error", "Invalid payload")
    end
  end

  defp error(conn, status, code, message) do
    body = ResponseHelpers.with_request_id(conn, %{status: "error", code: code, message: message})
    conn |> put_status(status) |> json(body)
  end
end

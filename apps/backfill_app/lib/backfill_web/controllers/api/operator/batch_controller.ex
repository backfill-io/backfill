# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Operator.BatchController do
  @moduledoc "Review and execute named selections using a human session."
  use BackfillWeb, :controller

  alias Backfill.Accounts.OperatorSession
  alias Backfill.FinancialProposals.Workspace
  alias BackfillWeb.Api.ResponseHelpers
  alias BackfillWeb.Plugs.OperatorAuth

  def index(conn, _), do: collection(conn, Workspace.list(conn.assigns.actor))
  def inbox(conn, _), do: collection(conn, Workspace.inbox(conn.assigns.actor))
  def show(conn, _), do: respond(conn, Workspace.show(conn.assigns.actor, conn.path_params["id"]))

  def evidence(conn, _) do
    respond(
      conn,
      Workspace.evidence(conn.assigns.actor, conn.path_params["id"], conn.path_params["item_id"])
    )
  end

  def create(conn, _) do
    respond(conn, Workspace.create(conn.assigns.actor, conn.body_params, key(conn)), :created)
  end

  def changes(conn, _) do
    respond(
      conn,
      Workspace.changes(conn.assigns.actor, conn.path_params["id"], conn.body_params, key(conn))
    )
  end

  def preview(conn, _) do
    respond(conn, Workspace.preview(conn.assigns.actor, conn.path_params["id"], conn.body_params))
  end

  def execute(conn, _) do
    token = OperatorAuth.bearer(conn)

    reauthorize = fn ->
      case OperatorSession.authenticate(token) do
        {:ok, _} -> :ok
        error -> error
      end
    end

    respond(
      conn,
      Workspace.execute(
        conn.assigns.actor,
        conn.path_params["id"],
        conn.body_params,
        key(conn),
        reauthorize
      )
    )
  end

  defp key(conn) do
    case get_req_header(conn, "idempotency-key") do
      [key] -> String.trim(key)
      _ -> nil
    end
  end

  defp collection(conn, {:ok, rows}), do: json(conn, %{data: rows})
  defp collection(conn, error), do: respond(conn, error)

  defp respond(conn, result, status \\ :ok)
  defp respond(conn, {:ok, data}, status), do: conn |> put_status(status) |> json(data)

  defp respond(conn, {:error, reason}, _) when reason in [:unauthorized, :forbidden],
    do: OperatorAuth.deny(conn, reason)

  defp respond(conn, {:error, reason}, _) do
    {status, code, message} = error(reason)

    conn
    |> put_status(status)
    |> json(
      ResponseHelpers.with_request_id(conn, %{status: "error", code: code, message: message})
    )
  end

  defp error(:not_found), do: {:not_found, "not_found", "Review not found."}

  defp error(:idempotency_key_required),
    do: {:bad_request, "invalid_idempotency_key", "A single Idempotency-Key is required."}

  defp error(:idempotency_conflict),
    do: {:conflict, "idempotency_conflict", "This key belongs to another request."}

  defp error(:stale_proposal),
    do: {:conflict, "stale_proposal", "Reload the batch and preview your selection again."}

  defp error(reason) when reason in [:duplicate_invoice, :duplicate_payment],
    do: {:conflict, to_string(reason), "A matching record or proposal already exists."}

  defp error(:invalid_evidence),
    do:
      {:unprocessable_entity, "invalid_evidence",
       "The source file is missing, changed or invalid."}

  defp error(_),
    do:
      {:unprocessable_entity, "invalid_proposal",
       "Check the selected items, amounts, dates, accounts and evidence."}
end

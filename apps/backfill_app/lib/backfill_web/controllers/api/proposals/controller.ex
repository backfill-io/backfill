# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Proposals.Controller do
  @moduledoc """
  Submits evidence for human review and returns the submitting client's status.
  """
  use BackfillWeb, :controller

  alias Backfill.FinancialProposals
  alias BackfillWeb.Api.ResponseHelpers

  plug(BackfillWeb.Plugs.RequireScope, explicit_scope: "proposals:write")
  plug(BackfillWeb.Plugs.Idempotency)

  def create(conn, _params) do
    # The replay plug validates any supplied key. Only the body can supply
    # proposal fields, so URLs never need to contain financial data.
    with [key] <- get_req_header(conn, "idempotency-key"),
         {:ok, proposal} <-
           FinancialProposals.submit_external(
             conn.assigns.actor,
             conn.body_params,
             String.trim(key)
           ) do
      conn |> put_status(:created) |> json(envelope(conn, proposal))
    else
      [] -> error(conn, :idempotency_key_required)
      {:error, reason} -> error(conn, reason)
    end
  end

  def show(conn, %{"id" => id}) do
    case FinancialProposals.get_external(conn.assigns.actor, id) do
      {:ok, proposal} -> json(conn, envelope(conn, proposal))
      {:error, :not_found} -> ResponseHelpers.not_found(conn, "Proposal not found")
      {:error, reason} -> error(conn, reason)
    end
  end

  defp envelope(conn, proposal) do
    proposal =
      if conn.assigns.api_client.profile in ["private_agent", "submission"] do
        Map.merge(proposal, %{"document_id" => nil, "inbox_task_id" => nil, "batch_id" => nil})
      else
        proposal
      end

    %{
      id: proposal["id"],
      object: "proposal",
      data: Map.take(proposal, ~w(action batch_id status inbox_task_id document_id))
    }
  end

  defp error(conn, :idempotency_key_required),
    do: respond(conn, :bad_request, "invalid_idempotency_key", "Idempotency-Key is required.")

  defp error(conn, :idempotency_conflict),
    do:
      respond(
        conn,
        :conflict,
        "idempotency_key_conflict",
        "Idempotency-Key was already used with a different request."
      )

  defp error(conn, :forbidden),
    do: respond(conn, :forbidden, "forbidden", "Proposal access denied.")

  defp error(conn, :duplicate_invoice),
    do:
      respond(
        conn,
        :conflict,
        "duplicate_invoice",
        "This invoice was already submitted or recorded."
      )

  defp error(conn, :duplicate_payment),
    do:
      respond(
        conn,
        :conflict,
        "duplicate_payment",
        "This payment was already submitted or recorded."
      )

  defp error(conn, :invalid_evidence),
    do:
      ResponseHelpers.validation_error(
        conn,
        "Provide one invoice PDF or one PNG or JPEG payment screenshot up to 5 MB.",
        code: "invalid_evidence"
      )

  defp error(conn, :invalid_payment),
    do:
      ResponseHelpers.validation_error(conn, "Check the payment details and invoice reference.",
        code: "invalid_payment"
      )

  defp error(conn, {:invalid_proposal, _reason}), do: error(conn, :invalid_proposal)

  defp error(conn, reason) when reason in [:invalid_proposal, :not_found],
    do:
      ResponseHelpers.validation_error(conn, "Check the proposal fields and references.",
        code: "invalid_proposal"
      )

  defp error(conn, _reason), do: ResponseHelpers.server_error(conn)

  defp respond(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(
      ResponseHelpers.with_request_id(conn, %{status: "error", code: code, message: message})
    )
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.EvidenceController do
  @moduledoc "Downloads only the immutable source file attached to an authorized proposal."
  use BackfillWeb, :controller
  alias Backfill.FinancialProposals

  def show(conn, %{"proposal_id" => id, "upload_id" => upload_id}) do
    actor = conn.assigns.actor

    with {:ok, upload} <- FinancialProposals.evidence_upload(actor, id, upload_id),
         {:ok, bytes} <- Backfill.Storage.get_upload(upload.storage_path),
         true <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == upload.sha256 do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> send_download({:binary, bytes},
        filename: Path.basename(upload.filename),
        content_type: upload.content_type
      )
    else
      _ -> send_resp(conn, 404, "File unavailable")
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Attachments.ContentTypes do
  @moduledoc false
  @allowed_content_types ~w(
    application/pdf
    application/octet-stream
    image/png image/jpeg image/gif image/webp
    text/plain text/csv
    application/zip
    application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
    application/vnd.ms-excel
  )

  def allowed, do: @allowed_content_types
end

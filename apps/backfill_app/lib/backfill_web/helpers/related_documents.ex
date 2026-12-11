# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.RelatedDocuments do
  @moduledoc "Presentation rules for related documents in the canonical detail pane."

  def has_fulfilling_edge?(edges), do: Enum.any?(edges, &(to_string(&1.edge_type) == "fulfills"))
end

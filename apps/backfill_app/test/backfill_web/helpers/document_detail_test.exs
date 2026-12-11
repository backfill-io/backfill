# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.DocumentDetailTest do
  use ExUnit.Case, async: true

  alias BackfillWeb.Helpers.DocumentDetail
  alias Phoenix.LiveView.Socket

  describe "assign_detail/4" do
    test "clears stale activity timeline when assigning a new detail record" do
      socket = %Socket{
        assigns: %{
          __changed__: %{},
          versions: [%{id: "old-version"}],
          journal_entries: [%{id: "old-entry"}],
          activity_timeline: [%{type: :version, data: %{id: "stale-version"}}]
        }
      }

      detail = %{related_documents: [%{id: "related-document"}]}

      socket = DocumentDetail.assign_detail(socket, detail, :selected_invoice, %{id: "invoice-1"})

      assert socket.assigns.selected_invoice == %{id: "invoice-1"}
      assert socket.assigns.activity_timeline == []
      assert socket.assigns.versions == nil
      assert socket.assigns.journal_entries == []
      assert socket.assigns.detail_record_key == :selected_invoice
      assert socket.assigns.related_documents == [%{id: "related-document"}]
    end
  end
end

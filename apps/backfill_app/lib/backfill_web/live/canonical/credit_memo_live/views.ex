# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CreditMemoLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Finance.CreditList

  alias BackfillWeb.Components.CreditDetail
  alias BackfillWeb.Components.CreditEditorForm
  alias BackfillWeb.Components.CreditTable
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.ListConfigs.CreditMemoListConfig
  alias BackfillWeb.ListViewConfig

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [get_customer_name: 2]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  defp memo_display(memo) do
    DocumentReference.label(memo, :credit_memo)
  end
end

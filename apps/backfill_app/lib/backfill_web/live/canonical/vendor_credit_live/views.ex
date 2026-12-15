# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Finance.CreditList

  alias BackfillWeb.Canonical.VendorCreditLive.FromBill
  alias BackfillWeb.Components.CreditDetail
  alias BackfillWeb.Components.CreditEditorForm
  alias BackfillWeb.Components.CreditTable
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsGrid
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.ListConfigs.VendorCreditListConfig
  alias BackfillWeb.ListViewConfig

  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  embed_templates("*.html")

  def render(assigns) do
    page(assigns)
  end

  def get_vendor_name(%{vendor_name: name}, _vendors) when is_binary(name) and name != "",
    do: name

  defdelegate get_vendor_name(record, vendors), to: BackfillWeb.Live.Canonical.DocumentFormHelpers

  defp credit_display(credit) do
    DocumentReference.label(credit, :vendor_credit)
  end
end

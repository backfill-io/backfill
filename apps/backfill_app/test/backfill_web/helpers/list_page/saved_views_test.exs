# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ListPage.SavedViewsTest do
  use ExUnit.Case, async: true

  alias Backfill.Finance.ListFilterSpec
  alias BackfillWeb.Helpers.ListPage.{Events, Pagination, SavedViews, UrlState}
  alias BackfillWeb.ListConfigs
  alias Phoenix.LiveView.Socket

  @lists %{
    quotes: ListConfigs.QuoteListConfig,
    purchase_orders: ListConfigs.PurchaseOrderListConfig,
    sales_orders: ListConfigs.SalesOrderListConfig,
    invoices: ListConfigs.InvoiceListConfig,
    payments: ListConfigs.PaymentListConfig,
    credit_memos: ListConfigs.CreditMemoListConfig,
    vendor_credits: ListConfigs.VendorCreditListConfig,
    vendor_bills: ListConfigs.VendorBillListConfig,
    bill_payments: ListConfigs.BillPaymentListConfig,
    transfers: ListConfigs.BankTransferListConfig,
    deposits: ListConfigs.DepositListConfig,
    sales_receipts: ListConfigs.SalesReceiptListConfig,
    refund_receipts: ListConfigs.RefundReceiptListConfig,
    expenses: ListConfigs.ExpenseListConfig,
    customers: ListConfigs.CustomerListConfig,
    vendors: ListConfigs.VendorListConfig,
    items: ListConfigs.ItemListConfig
  }

  test "every finance filter reaches the query and survives save and reload" do
    # The chart of accounts uses its own form instead of ListPage.
    assert Enum.sort(ListFilterSpec.scopes() -- [:accounts]) == Enum.sort(Map.keys(@lists))

    for {scope, list} <- @lists do
      spec = ListFilterSpec.spec(scope)
      config = SavedViews.config(spec, "/")
      params = Map.new(ListFilterSpec.keys(scope), fn {_, [url | _]} -> {url, value(url)} end)
      socket = UrlState.parse_list_params(%Socket{}, params, list, spec.fields, spec.ids)
      ids = Pagination.id_values(socket.assigns, spec.ids)
      filters = Map.merge(socket.assigns.filters, ids)
      assert ListFilterSpec.from_saved(scope, params) == filters

      saved =
        Map.new(config.filter_keys, fn
          {key, {:assign, assign}} -> {key, Map.fetch!(socket.assigns, assign)}
          {key, field} -> {key, to_string(Map.fetch!(filters, field))}
        end)

      assert ListFilterSpec.url_params(scope, saved) == params
      assert ListFilterSpec.from_saved(scope, saved) == filters
    end
  end

  test "the list form exposes every declared field exactly once" do
    for {scope, list} <- @lists do
      controls =
        Enum.flat_map(list.filter_config(), fn
          %{from_key: from, to_key: to} -> [from, to]
          %{key: field} -> [field]
        end)

      # TableFilters supplies the common search input.
      expected = Keyword.keys(ListFilterSpec.spec(scope).fields)
      assert Enum.sort([:search | controls]) == Enum.sort(expected)
    end
  end

  test "custom lists retain their own URL keys and omit empty values" do
    view = %{id: "view", filters: %{"search" => "north", "type" => "", "status" => nil}}
    socket = Phoenix.Component.assign(%Socket{}, :saved_views, [view])
    config = %{base_path: "/files", scope: :files}
    loaded = SavedViews.load_saved_view(socket, %{"id" => view.id}, config)
    assert {:live, :patch, %{to: "/files?search=north"}} = loaded.redirected
  end

  test "every alias restores the same filter and a non-empty public key wins" do
    for scope <- ListFilterSpec.scopes(),
        {_, [url | aliases]} <- ListFilterSpec.keys(scope),
        legacy <- aliases do
      public = %{url => value(url)}
      expected = ListFilterSpec.from_saved(scope, public)

      for params <- [
            %{legacy => value(url)},
            %{legacy => value(url), url => ""},
            %{legacy => "other", url => value(url)}
          ] do
        assert ListFilterSpec.url_params(scope, params) == public
        assert ListFilterSpec.from_saved(scope, params) == expected
      end
    end
  end

  test "clearing one typed boundary preserves the omitted end of the range" do
    fields = ListFilterSpec.spec(:refund_receipts).fields

    socket =
      UrlState.parse_list_params(
        %Socket{},
        %{"from" => "2026-04-01", "to" => "2026-04-30"},
        ListConfigs.RefundReceiptListConfig,
        fields
      )

    assert {:noreply, updated} =
             Events.apply_filters(socket, %{"date_from" => ""}, fields, &Function.identity/1)

    assert updated.assigns.filters.date_from == nil
    assert updated.assigns.filters.date_to == ~D[2026-04-30]
  end

  defp value("from"), do: "2026-04-01"
  defp value("to"), do: "2026-04-30"
  defp value(other), do: "value-#{other}"
end

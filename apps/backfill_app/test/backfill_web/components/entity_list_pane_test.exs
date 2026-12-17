# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.EntityListPaneTest do
  use ExUnit.Case, async: true

  alias BackfillWeb.Components.EntityListPane

  @all_entity_types [
    :invoice,
    :payment,
    :customer,
    :vendor,
    :vendor_bill,
    :expense,
    :deposit,
    :credit_memo
  ]

  describe "entity_config/1" do
    test "invoice returns correct title" do
      config = EntityListPane.entity_config(:invoice)
      assert config.title == "Invoices"
    end

    test "payment returns correct title" do
      config = EntityListPane.entity_config(:payment)
      assert config.title == "Payments"
    end

    test "customer returns correct title" do
      config = EntityListPane.entity_config(:customer)
      assert config.title == "Customers"
    end

    test "vendor returns correct title" do
      config = EntityListPane.entity_config(:vendor)
      assert config.title == "Vendors"
    end

    test "vendor_bill uses the vendor bills routes" do
      config = EntityListPane.entity_config(:vendor_bill)
      assert config.title == "Bills"
      assert config.path_prefix == "/vendor-bills"
      assert config.new_path == "/vendor-bills/new"
    end

    test "expense returns correct title" do
      config = EntityListPane.entity_config(:expense)
      assert config.title == "Expenses"
    end

    test "deposit returns correct title" do
      config = EntityListPane.entity_config(:deposit)
      assert config.title == "Deposits"
    end

    test "credit_memo returns correct title" do
      config = EntityListPane.entity_config(:credit_memo)
      assert config.title == "Credit Memos"
    end

    test "all configs have required keys" do
      required_keys = [:resource, :title, :icon, :path_prefix, :sort, :display, :search_fn]

      for entity <- @all_entity_types do
        config = EntityListPane.entity_config(entity)

        for key <- required_keys do
          assert Map.has_key?(config, key),
                 "#{entity} config missing key: #{key}"
        end
      end
    end

    test "all configs have search_fn as function" do
      for entity <- @all_entity_types do
        config = EntityListPane.entity_config(entity)

        assert is_function(config.search_fn, 2),
               "#{entity} search_fn should be arity-2 function"
      end
    end
  end
end

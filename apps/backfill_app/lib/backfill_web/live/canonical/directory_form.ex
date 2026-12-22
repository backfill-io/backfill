# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.Canonical.DirectoryForm do
  @moduledoc "Save feedback and initial billing address for the customer and vendor forms."

  require Logger

  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Finance.OpeningBalanceService
  alias Backfill.Resources.Finance.{Customer, Vendor}
  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.DocumentEditor

  @address_fields ~w(addressee attention line1 line2 line3 city state postal_code country phone)a

  def save_customer(socket, params, action) do
    fields =
      Map.merge(contact(params), %{
        company_name: Parsing.presence(params["company_name"]),
        tax_exempt: Parsing.presence(params["tax_exempt"])
      })

    save(socket, socket.assigns.selected_customer || %Customer{}, fields, params, action)
  end

  def save_vendor(socket, params, action, metadata) do
    save(
      socket,
      socket.assigns.selected_vendor || %Vendor{},
      Map.put(contact(params), :metadata, metadata),
      params,
      action
    )
  end

  defp contact(params) do
    %{
      name: params["name"],
      email: Parsing.presence(params["email"]),
      phone: Parsing.presence(params["phone"]),
      currency: Parsing.presence(params["currency"])
    }
  end

  defp save(socket, party, fields, params, action) do
    opts = [tenant: socket.assigns.tenant.id, actor: socket.assigns[:actor]]
    {label, path} = directory(party)

    result =
      case socket.assigns.form_mode do
        :edit ->
          Ash.update(party, fields, [action: :update] ++ opts)

        :new ->
          fields =
            Map.merge(fields, %{
              source_system: "manual",
              source_id: "manual-#{Ecto.UUID.generate()}"
            })

          create(party, fields, opts)
      end

    case {socket.assigns.form_mode, result} do
      {:new, {:ok, created}} ->
        create_address(created, params, opts)

        case opening_balance(created, params) do
          {:error, reason} ->
            Logger.warning(
              "Opening balance failed for #{label} #{created.id}: #{inspect(reason)}"
            )

            {:noreply,
             socket
             |> Phoenix.LiveView.put_flash(
               :error,
               "#{label} created, but the opening balance could not be recorded."
             )
             |> Phoenix.LiveView.push_navigate(to: "#{path}/#{created.id}")}

          _ ->
            DocumentEditor.finish_save(socket, result, action, label, path, &inspect/1)
        end

      {_, {:error, _}} when is_struct(party, Vendor) ->
        DocumentEditor.finish_save(socket, result, action, label, path, fn _ ->
          "Check the vendor details and try again."
        end)

      _ ->
        DocumentEditor.finish_save(socket, result, action, label, path, &inspect/1)
    end
  end

  defp directory(%Customer{}), do: {"Customer", "/customers"}
  defp directory(%Vendor{}), do: {"Vendor", "/vendors"}

  defp create(%Customer{}, fields, opts) do
    canonical = Map.new(fields, fn {key, value} -> {Atom.to_string(key), value} end)
    Finance.create_canonical_customer(%{tenant_id: opts[:tenant], canonical: canonical}, opts)
  end

  defp create(%Vendor{}, fields, opts),
    do: Ledger.create_canonical_vendor(Map.put(fields, :tenant_id, opts[:tenant]), opts)

  defp opening_balance(party, params) do
    if amount = Parsing.presence(params["opening_balance"]) do
      date = Parsing.parse_date(params["opening_balance_date"]) || Date.utc_today()
      post_balance(party, amount, date, Parsing.presence(params["currency"]))
    end
  end

  defp post_balance(%Customer{} = party, amount, date, currency),
    do:
      OpeningBalanceService.create_customer_opening_balance(
        party.tenant_id,
        party.id,
        amount,
        date,
        currency
      )

  defp post_balance(%Vendor{} = party, amount, date, currency),
    do:
      OpeningBalanceService.create_vendor_opening_balance(
        party.tenant_id,
        party.id,
        party.source_id,
        amount,
        date,
        currency
      )

  defp create_address(%Customer{} = party, params, opts) do
    defaults = %{
      addressable_type: "customer",
      label: "Billing",
      is_residential: params["billing_is_residential"] == "true"
    }

    create_address(party, params, opts, "billing", defaults)
  end

  defp create_address(%Vendor{} = party, params, opts),
    do:
      create_address(party, params, opts, "address", %{
        addressable_type: "vendor",
        label: "Primary"
      })

  defp create_address(party, params, opts, prefix, defaults) do
    fields = Map.new(@address_fields, &{&1, Parsing.presence(params["#{prefix}_#{&1}"])})

    if Enum.any?(Map.delete(fields, :attention), fn {_field, value} -> value != nil end) do
      attrs =
        Map.merge(fields, defaults)
        |> Map.merge(%{
          tenant_id: party.tenant_id,
          addressable_id: party.id,
          address_type: "billing",
          is_default_billing: true,
          source_system: "manual",
          source_id: "manual-#{party.id}-#{System.system_time(:millisecond)}"
        })

      Finance.create_address(attrs, opts)
    end
  end
end

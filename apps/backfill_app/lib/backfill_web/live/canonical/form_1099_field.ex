# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.Canonical.Form1099Field do
  @moduledoc "1099 reporting choice shared by expense and bill payment forms."
  use BackfillWeb, :html

  alias Backfill.Ledger.Reports.Form1099.Rules

  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:value, :string, default: nil)

  def select(assigns) do
    ~H"""
    <div class="col-span-2">
      <.styled_select
        id={@id}
        name={@name}
        label="1099 reporting"
        value={@value}
        options={Rules.options()}
      />
      <p class="mt-1 text-xs text-base-content/60">
        Credit and debit card payments are excluded from this report.
      </p>
    </div>
    """
  end

  def value(%{form_1099_type: "excluded"}), do: "excluded"

  def value(%{is_1099_eligible: true} = record) do
    Rules.category(%{form_type: record.form_1099_type, metadata: record.metadata}).code
  end

  def value(_record), do: ""

  def attributes(params, existing \\ nil) do
    type = params["form_1099_type"]

    cond do
      existing && (is_nil(type) || type == value(existing)) ->
        %{
          "is_1099_eligible" => existing.is_1099_eligible,
          "form_1099_type" => existing.form_1099_type
        }

      type in [nil, ""] ->
        %{}

      true ->
        %{"is_1099_eligible" => type != "excluded", "form_1099_type" => type}
    end
  end
end

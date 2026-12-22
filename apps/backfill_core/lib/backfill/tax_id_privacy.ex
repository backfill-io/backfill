# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.TaxIdPrivacy do
  @moduledoc "Filters tax identifier fields in structured data, including imported metadata."

  @identifiers ~w(taxid taxids taxidentifier taxidentifiers taxidnumber taxidlast4 taxidentificationnumber
                  taxpayeridentificationnumber federaltaxid taxexemptioncertificate
                  tin ssn ein itin tinnumber ssnnumber einnumber itinnumber
                  socialsecuritynumber employeridentificationnumber)

  def identifier_key?(key) when is_atom(key), do: identifier_key?(Atom.to_string(key))

  def identifier_key?(key) when is_binary(key) do
    normalized = key |> String.downcase(:ascii) |> String.replace(~r/[_ .-]/, "")
    normalized in @identifiers
  end

  def identifier_key?(_), do: false

  def without_identifiers(value) when is_struct(value), do: value

  def without_identifiers(map) when is_map(map) do
    for {key, value} <- map, not identifier_key?(key), into: %{} do
      {key, without_identifiers(value)}
    end
  end

  def without_identifiers(list) when is_list(list), do: Enum.map(list, &without_identifiers/1)

  # Integrations sometimes embed a JSON object or array in a metadata string.
  # Preserve its exact representation unless we have to remove a field.
  def without_identifiers(value) when is_binary(value) do
    with <<first, _::binary>> when first in [?{, ?[] <- String.trim_leading(value),
         {:ok, decoded} <- Jason.decode(value),
         safe when safe != decoded <- without_identifiers(decoded) do
      Jason.encode!(safe)
    else
      _ -> value
    end
  end

  def without_identifiers(value), do: value
end

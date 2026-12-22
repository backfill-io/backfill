# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.TaxIdPrivacy do
  @moduledoc "Handles private tax identifier fields in structured data and API metadata updates."

  import Ash.Expr, only: [expr: 1]

  alias Ash.Changeset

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

  # Preserve only hidden top-level keys from the current row. Doing this in
  # the write also handles ON CONFLICT for sync clients without read access.
  # The incoming map is already cast by Ash and explicit values win.
  def preserve_api_metadata(changeset, %{actor: %{api_client_id: id}}) when is_binary(id) do
    with true <- :metadata not in changeset.defaults,
         {:ok, replacement} when is_map(replacement) <-
           Changeset.fetch_change(changeset, :metadata) do
      merged =
        expr(
          fragment(
            """
            (SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb)
             FROM jsonb_each(?)
             WHERE translate(lower(key), '_ .-', '') = ANY(?::text[])) || ?::jsonb
            """,
            metadata,
            ^@identifiers,
            ^replacement
          )
        )

      Changeset.atomic_update(changeset, :metadata, {:atomic, merged})
    else
      _ ->
        changeset
    end
  end

  def preserve_api_metadata(changeset, _context), do: changeset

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

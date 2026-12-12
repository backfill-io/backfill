# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

ex_unit_options =
  case System.get_env("EXUNIT_MAX_CASES") do
    nil -> []
    "" -> []
    max_cases -> [max_cases: String.to_integer(max_cases)]
  end

Application.put_env(:ex_json_schema, :decode_json, &Jason.decode/1)
ExUnit.start(ex_unit_options)
Ecto.Adapters.SQL.Sandbox.mode(Backfill.Repo, :manual)

Mox.defmock(BackfillWeb.Live.DocumentLive.PolymorphicLoaderMock,
  for: BackfillWeb.Live.DocumentLive.PolymorphicLoader.Behaviour
)

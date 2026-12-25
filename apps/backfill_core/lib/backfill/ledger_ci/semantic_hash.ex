# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.LedgerCI.SemanticHash do
  @moduledoc """
  Content-addresses ledger output by accounting meaning instead of row identity.

  The input is a list of semantic entry maps. Each entry must provide stable
  lineage (`document_id`, `document_version_id`, and the accounting `policy_id`),
  dates, currencies, valuation provenance, and lines. Journal-entry IDs,
  policy-run IDs, timestamps, approval-set IDs, account codes, line numbers, and
  insertion order are never hashed.

  Use `from_journal_entry/3` when adapting a journal entry and its `PolicyRun`.
  `JournalEntry.policy_id` is the policy-run ID, so it is intentionally not used
  as the accounting policy identity.
  """

  alias Backfill.LedgerCI.CanonicalJSON

  @type lineage :: %{
          required(:document_id) => Ecto.UUID.t(),
          required(:document_version_id) => Ecto.UUID.t(),
          required(:policy_id) => Ecto.UUID.t()
        }

  @type semantic_line :: %{
          required(:account_id) => Ecto.UUID.t(),
          optional(:direction) => :debit | :credit | String.t(),
          optional(:amount) => Decimal.t() | String.t() | integer(),
          optional(:debit_amount) => Decimal.t() | String.t() | integer(),
          optional(:credit_amount) => Decimal.t() | String.t() | integer(),
          optional(:transaction_currency) => String.t(),
          optional(:transaction_debit_amount) => Decimal.t() | String.t() | integer(),
          optional(:transaction_credit_amount) => Decimal.t() | String.t() | integer(),
          optional(:functional_currency) => String.t(),
          optional(:functional_debit_amount) => Decimal.t() | String.t() | integer(),
          optional(:functional_credit_amount) => Decimal.t() | String.t() | integer(),
          optional(:exchange_rate) => Decimal.t() | String.t() | integer(),
          optional(:exchange_rate_date) => Date.t() | String.t(),
          optional(:exchange_rate_source) => String.t(),
          optional(:exchange_rate_metadata) => map(),
          optional(:valuation_basis) => atom() | String.t(),
          optional(:source_version_id) => Ecto.UUID.t(),
          optional(:source_line_id) => String.t(),
          optional(:dimensions) => map(),
          optional(:class_id) => Ecto.UUID.t(),
          optional(:location_id) => Ecto.UUID.t(),
          optional(:entity_id) => Ecto.UUID.t()
        }

  @type semantic_entry :: %{
          required(:lineage) => lineage(),
          required(:effective_date) => Date.t() | String.t(),
          required(:posting_period) => String.t(),
          required(:lines) => [semantic_line()],
          optional(:functional_currency) => String.t(),
          optional(:primary_transaction_currency) => String.t(),
          optional(:rate_date) => Date.t() | String.t(),
          optional(:rate_provenance) => map(),
          optional(:currency_conversion_status) => atom() | String.t(),
          optional(:dimensions) => map(),
          optional(:entity_id) => Ecto.UUID.t(),
          optional(:reversal_of) => lineage(),
          optional(:replaced_by) => lineage()
        }

  @doc "Returns the lowercase hexadecimal SHA-256 semantic digest for entries."
  @spec hash([semantic_entry() | map()]) :: String.t()
  def hash(entries) when is_list(entries) do
    entries
    |> canonicalize()
    |> CanonicalJSON.sha256()
  end

  @doc "Returns canonical, deterministically ordered semantic entry maps."
  @spec canonicalize([semantic_entry() | map()]) :: [map()]
  def canonicalize(entries) when is_list(entries) do
    entries
    |> Enum.map(&canonicalize_entry/1)
    |> Enum.sort_by(&CanonicalJSON.encode!/1)
  end

  @line_evidence ~w(
    exchange_rate_date exchange_rate_source exchange_rate_metadata
    source_version_id source_line_id
  )

  @doc """
  Returns the canonical accounting effect of one entry. It leaves out dates,
  source references and the evidence for a rate, but keeps the rate itself.
  """
  @spec posting(semantic_entry() | map()) :: String.t()
  def posting(entry) do
    lines =
      entry
      |> fetch_first!([:lines], "entry lines")
      |> Enum.map(&(&1 |> canonicalize_line() |> Map.drop(@line_evidence)))
      |> Enum.sort_by(&CanonicalJSON.encode!/1)

    entry |> canonicalize_valuation() |> Map.put("lines", lines) |> CanonicalJSON.encode!()
  end

  @doc "Compares two entry collections by semantic digest."
  @spec equal?([semantic_entry() | map()], [semantic_entry() | map()]) :: boolean()
  def equal?(left, right), do: hash(left) == hash(right)

  @doc "Builds a semantic entry from a journal entry and its resolved policy run."
  @spec from_journal_entry(map(), map(), keyword()) :: semantic_entry()
  def from_journal_entry(journal_entry, policy_run, opts \\ []) do
    validate_policy_run_link!(journal_entry, policy_run)

    lineage = %{
      document_id:
        fetch_first!(policy_run, [:canonical_document_id], "policy run document identity"),
      document_version_id:
        fetch_first!(
          policy_run,
          [:canonical_document_version_id],
          "policy run document version identity"
        ),
      policy_id: fetch_first!(policy_run, [:policy_id], "accounting policy identity")
    }

    reversal_of = stable_reversal_lineage!(journal_entry, opts)
    replaced_by = stable_replacement_lineage(journal_entry, lineage, opts)

    %{
      lineage: lineage,
      effective_date:
        fetch_first!(journal_entry, [:effective_date, :entry_date], "effective date"),
      posting_period: fetch_first!(journal_entry, [:posting_period], "posting period"),
      functional_currency: get(journal_entry, :functional_currency),
      primary_transaction_currency:
        get(journal_entry, :primary_transaction_currency) || get(journal_entry, :currency),
      rate_date: get(journal_entry, :rate_date),
      rate_provenance: get(journal_entry, :rate_provenance) || %{},
      currency_conversion_status: get(journal_entry, :currency_conversion_status),
      dimensions: get(journal_entry, :dimensions) || %{},
      entity_id: get(journal_entry, :entity_id) || get(journal_entry, :subsidiary_id),
      reversal_of: reversal_of,
      replaced_by: replaced_by,
      lines: fetch_first!(journal_entry, [:lines], "journal entry lines")
    }
  end

  defp canonicalize_entry(entry) do
    lineage = fetch_first!(entry, [:lineage], "entry lineage")
    lines = fetch_first!(entry, [:lines], "entry lines")

    unless is_list(lines) do
      raise ArgumentError, "semantic entry lines must be a list"
    end

    entry
    |> canonicalize_valuation()
    |> Map.merge(%{
      "lineage" => canonicalize_lineage(lineage),
      "effective_date" => fetch_first!(entry, [:effective_date], "effective date"),
      "posting_period" => fetch_first!(entry, [:posting_period], "posting period"),
      "rate_date" => get(entry, :rate_date),
      "rate_provenance" => get(entry, :rate_provenance) || %{},
      "reversal_of" => canonicalize_optional_lineage(get(entry, :reversal_of)),
      "replaced_by" => canonicalize_optional_lineage(get(entry, :replaced_by)),
      "lines" =>
        lines
        |> Enum.map(&canonicalize_line/1)
        |> Enum.sort_by(&CanonicalJSON.encode!/1)
    })
  end

  defp canonicalize_valuation(entry) do
    %{
      "functional_currency" => normalize_currency(get(entry, :functional_currency)),
      "primary_transaction_currency" =>
        normalize_currency(get(entry, :primary_transaction_currency) || get(entry, :currency)),
      "currency_conversion_status" => get(entry, :currency_conversion_status),
      "entity_id" => get(entry, :entity_id) || get(entry, :subsidiary_id),
      "dimensions" => get(entry, :dimensions) || %{}
    }
  end

  defp canonicalize_line(line) do
    {direction, amount} = direction_and_amount!(line)

    %{
      "account_id" => fetch_first!(line, [:account_id], "line account_id"),
      "direction" => direction,
      "amount" => normalize_amount!(amount),
      "transaction_currency" => normalize_currency(get(line, :transaction_currency)),
      "transaction_debit_amount" =>
        normalize_optional_amount(get(line, :transaction_debit_amount)),
      "transaction_credit_amount" =>
        normalize_optional_amount(get(line, :transaction_credit_amount)),
      "functional_currency" => normalize_currency(get(line, :functional_currency)),
      "functional_debit_amount" => normalize_optional_amount(get(line, :functional_debit_amount)),
      "functional_credit_amount" =>
        normalize_optional_amount(get(line, :functional_credit_amount)),
      "exchange_rate" => normalize_optional_amount(get(line, :exchange_rate)),
      "exchange_rate_date" => get(line, :exchange_rate_date),
      "exchange_rate_source" => get(line, :exchange_rate_source),
      "exchange_rate_metadata" => get(line, :exchange_rate_metadata) || %{},
      "valuation_basis" => get(line, :valuation_basis),
      "source_version_id" => get(line, :source_version_id),
      "source_line_id" => get(line, :source_line_id),
      "entity_id" => get(line, :entity_id) || get(line, :subsidiary_id),
      "class_id" => get(line, :class_id),
      "location_id" => get(line, :location_id),
      "dimensions" => get(line, :dimensions) || %{}
    }
  end

  defp direction_and_amount!(line) do
    direction = get(line, :direction)
    amount = get(line, :amount)

    if direction && !is_nil(amount) do
      normalized_direction = direction |> to_string() |> String.downcase()

      if normalized_direction in ["debit", "credit"] do
        {normalized_direction, amount}
      else
        raise ArgumentError, "semantic line direction must be debit or credit"
      end
    else
      direction_from_amounts!(get(line, :debit_amount), get(line, :credit_amount))
    end
  end

  defp direction_from_amounts!(debit, credit) do
    debit_decimal = cast_optional_decimal!(debit)
    credit_decimal = cast_optional_decimal!(credit)

    case {debit_decimal, credit_decimal} do
      {nil, nil} ->
        raise ArgumentError, "semantic line must contain a debit or credit amount"

      {%Decimal{} = debit_decimal, nil} ->
        {"debit", debit_decimal}

      {nil, %Decimal{} = credit_decimal} ->
        {"credit", credit_decimal}

      {%Decimal{} = debit_decimal, %Decimal{} = credit_decimal} ->
        classify_two_sided_amounts!(debit_decimal, credit_decimal)
    end
  end

  defp classify_two_sided_amounts!(debit, credit) do
    case {Decimal.equal?(debit, Decimal.new(0)), Decimal.equal?(credit, Decimal.new(0))} do
      {false, false} ->
        raise ArgumentError, "semantic line cannot contain both debit and credit amounts"

      {false, true} ->
        {"debit", debit}

      {true, false} ->
        {"credit", credit}

      {true, true} ->
        {"debit", debit}
    end
  end

  defp normalize_amount!(value) do
    cast_decimal!(value)
  end

  defp normalize_optional_amount(nil), do: nil
  defp normalize_optional_amount(value), do: normalize_amount!(value)

  defp normalize_currency(nil), do: nil
  defp normalize_currency(value), do: value |> to_string() |> String.upcase()

  defp cast_optional_decimal!(nil), do: nil
  defp cast_optional_decimal!(value), do: cast_decimal!(value)

  defp cast_decimal!(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> decimal
      :error -> raise ArgumentError, "invalid semantic line amount: #{inspect(value)}"
    end
  end

  defp canonicalize_optional_lineage(nil), do: nil
  defp canonicalize_optional_lineage(lineage), do: canonicalize_lineage(lineage)

  defp canonicalize_lineage(lineage) do
    %{
      "document_id" => fetch_first!(lineage, [:document_id], "lineage document_id"),
      "document_version_id" =>
        fetch_first!(lineage, [:document_version_id], "lineage document_version_id"),
      "policy_id" => fetch_first!(lineage, [:policy_id], "lineage policy_id")
    }
  end

  defp validate_policy_run_link!(journal_entry, policy_run) do
    case {get(journal_entry, :policy_id), get(policy_run, :id)} do
      {journal_entry_policy_run_id, policy_run_id}
      when not is_nil(journal_entry_policy_run_id) and not is_nil(policy_run_id) and
             journal_entry_policy_run_id != policy_run_id ->
        raise ArgumentError,
              "journal entry policy_id does not match the supplied PolicyRun id"

      _other ->
        :ok
    end
  end

  defp stable_reversal_lineage!(journal_entry, opts) do
    case {get(journal_entry, :reverses_entry_id), Keyword.get(opts, :reversal_of)} do
      {reverses_entry_id, nil} when not is_nil(reverses_entry_id) ->
        raise ArgumentError,
              "reversal entries require :reversal_of stable lineage; reverses_entry_id is generated and cannot be hashed"

      {_reverses_entry_id, reversal_of} ->
        reversal_of
    end
  end

  defp stable_replacement_lineage(journal_entry, lineage, opts) do
    case {Keyword.get(opts, :replaced_by), get(journal_entry, :superseded_by_version_id)} do
      {nil, nil} -> nil
      {nil, version_id} -> Map.put(lineage, :document_version_id, version_id)
      {replaced_by, _version_id} -> replaced_by
    end
  end

  defp fetch_first!(map, keys, label) do
    case Enum.find_value(keys, &get(map, &1)) do
      nil -> raise ArgumentError, "semantic hash requires #{label}"
      value -> value
    end
  end

  defp get(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp get(_value, _key), do: nil
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Quarantine.ErrorFormatter do
  @moduledoc false

  alias Backfill.Errors.UserMessage
  alias Backfill.TaxIdPrivacy

  @max_messages 5

  def summary(reason, details) do
    messages = all_validation_messages(details)

    case messages do
      [] -> message(details) || error_message(details) || humanize_reason(reason)
      messages -> format_validation_messages(messages)
    end
  end

  def validation_fields(details) do
    details
    |> validation_errors()
    |> Map.keys()
    |> Enum.map(&to_string/1)
  end

  def validation_messages(details) do
    details
    |> all_validation_messages()
    |> Enum.take(@max_messages)
  end

  defp all_validation_messages(details) do
    details
    |> validation_errors()
    |> Enum.flat_map(fn {field, messages} ->
      messages
      |> List.wrap()
      |> Enum.map(&field_message(field, &1))
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp validation_errors(%{"errors" => errors}) when is_map(errors), do: public_errors(errors)
  defp validation_errors(%{errors: errors}) when is_map(errors), do: public_errors(errors)
  defp validation_errors(_details), do: %{}

  # Retry messages also reach flash notices, logs and the stored retry history.
  defp public_errors(errors) do
    safe = TaxIdPrivacy.without_identifiers(errors)

    if safe == errors do
      safe
    else
      Map.put(safe, "protected_fields", ["must be corrected at the source"])
    end
  end

  defp field_message(field, message) when is_binary(message) do
    "#{humanize_field(field)} #{message}"
  end

  defp field_message(field, message) do
    "#{humanize_field(field)} #{inspect(message)}"
  end

  defp message(%{"message" => message}) when is_binary(message) and message != "", do: message
  defp message(%{message: message}) when is_binary(message) and message != "", do: message
  defp message(_details), do: nil

  defp error_message(%{"error" => error}) when is_binary(error) and error != "" do
    UserMessage.sanitize(error)
  end

  defp error_message(%{error: error}) when is_binary(error) and error != "" do
    UserMessage.sanitize(error)
  end

  defp error_message(_details), do: nil

  defp format_validation_messages(messages) do
    visible_messages = Enum.take(messages, @max_messages)
    hidden_count = length(messages) - length(visible_messages)

    if hidden_count > 0 do
      Enum.join(visible_messages ++ ["… and #{hidden_count} more"], "; ")
    else
      Enum.join(visible_messages, "; ")
    end
  end

  defp humanize_reason(nil), do: "Unknown error"

  defp humanize_reason(reason) when is_binary(reason) do
    reason
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  defp humanize_reason(reason), do: inspect(reason)

  defp humanize_field(field) do
    field
    |> to_string()
    |> String.replace("_", " ")
    |> String.split(" ", trim: true)
    |> Enum.map_join(" ", fn
      "id" -> "ID"
      part -> String.capitalize(part)
    end)
  end
end

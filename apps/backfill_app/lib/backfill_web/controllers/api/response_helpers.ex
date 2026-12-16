# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.ResponseHelpers do
  @moduledoc """
  Standardized response helpers for CLI-friendly API responses.

  Uses `Backfill.MapUtils.maybe_put/3` for conditional map building.

  All API endpoints return consistent JSON shapes:

  ## Status Values

  - `needs_input` - Missing required info, includes `message` and `options` or `prompt`
  - `preview` - Ready for confirmation, includes `data`, `actions`, `deep_link`
  - `success` - Action completed, includes `data`, `follow_ups`, `deep_link`
  - `error` - Validation/system error, includes `message`, `errors`, optionally `suggestions`

  ## Response Shape

      %{
        status: "preview",
        message: "Review this entry",
        data: %{...},
        options: [%{key: "1", label: "Option", value: "val"}],
        actions: [%{key: "p", label: "Post", action: "post", primary: true}],
        follow_ups: [%{key: "1", label: "Create another", action: "new"}],
        deep_link: "/ledger/entries/123",
        errors: [%{field: "amount", code: "required", message: "is required"}]
      }
  """

  alias Backfill.Platform.AppRoutes

  import Plug.Conn
  import Phoenix.Controller, only: [json: 2]

  @type status :: :needs_input | :preview | :success | :error

  @type option :: %{
          key: String.t(),
          label: String.t(),
          value: String.t(),
          description: String.t() | nil
        }

  @type action :: %{
          key: String.t(),
          label: String.t(),
          action: String.t(),
          primary: boolean() | nil,
          endpoint: String.t() | nil,
          params: map() | nil
        }

  @type error_detail :: %{
          field: String.t() | nil,
          code: String.t(),
          message: String.t()
        }

  import Backfill.MapUtils, only: [maybe_put: 3]

  @doc """
  Adds the request ID to API error envelopes when Plug.RequestId has set one.
  """
  def with_request_id(conn, response) when is_map(response) do
    case request_id(conn) do
      nil -> response
      request_id -> Map.put(response, :request_id, request_id)
    end
  end

  # ============================================================================
  # Success Responses
  # ============================================================================

  @doc """
  Returns a success response with data and optional follow-ups.

  ## Options

  - `:message` - Success message (default: "Success")
  - `:follow_ups` - List of follow-up actions
  - `:deep_link` - Link to web UI for this resource

  ## Example

      success(conn, %{id: "123", name: "Entry"},
        message: "Entry posted",
        deep_link: "/ledger/entries/123",
        follow_ups: [
          %{key: "1", label: "Create another", action: "new"}
        ]
      )
  """
  def success(conn, data, opts \\ []) do
    response = %{
      status: "success",
      message: Keyword.get(opts, :message, "Success"),
      data: data
    }

    response =
      response
      |> maybe_put(:follow_ups, Keyword.get(opts, :follow_ups))
      |> maybe_put(:deep_link, Keyword.get(opts, :deep_link))
      |> maybe_put(:actions, Keyword.get(opts, :actions))

    conn
    |> put_status(Keyword.get(opts, :status, :ok))
    |> json(response)
  end

  @doc """
  Returns a preview response for two-phase confirm pattern.

  The data should include the entity in its draft state.
  Actions typically include confirm/draft/cancel options.

  ## Options

  - `:message` - Preview message (default: "Review before confirming")
  - `:actions` - Available actions (post, save draft, cancel, etc.)
  - `:deep_link` - Link to web UI

  ## Example

      preview(conn, %{id: "draft_123", lines: [...]},
        message: "Review this journal entry",
        deep_link: "/ledger/entries/draft_123",
        actions: [
          %{key: "p", label: "Post now", action: "post", endpoint: "/v1/journal_entries/draft_123/confirm", primary: true},
          %{key: "d", label: "Save as draft", action: "draft"},
          %{key: "o", label: "Open in web", action: "open_web"}
        ]
      )
  """
  def preview(conn, data, opts \\ []) do
    response = %{
      status: "preview",
      message: Keyword.get(opts, :message, "Review before confirming"),
      data: data
    }

    response =
      response
      |> maybe_put(:actions, Keyword.get(opts, :actions))
      |> maybe_put(:deep_link, Keyword.get(opts, :deep_link))

    conn
    |> put_status(:ok)
    |> json(response)
  end

  @doc """
  Returns a needs_input response when more information is required.

  ## Options

  - `:message` - Prompt message
  - `:options` - Selection options
  - `:prompt` - Free-text prompt hint

  ## Example

      needs_input(conn,
        message: "Which account did you mean?",
        options: [
          %{key: "1", label: "Chase Checking", value: "1000"},
          %{key: "2", label: "Chase Savings", value: "1001"}
        ]
      )
  """
  def needs_input(conn, opts \\ []) do
    response = %{
      status: "needs_input",
      message: Keyword.get(opts, :message, "Additional information required")
    }

    response =
      response
      |> maybe_put(:options, Keyword.get(opts, :options))
      |> maybe_put(:prompt, Keyword.get(opts, :prompt))
      |> maybe_put(:data, Keyword.get(opts, :data))

    conn
    |> put_status(:ok)
    |> json(response)
  end

  # ============================================================================
  # List/Index Responses
  # ============================================================================

  @doc """
  Returns a list response with pagination.

  ## Options

  - `:key` - Key name for the list (default: "items")
  - `:pagination` - Pagination info (page, limit, total)
  - `:filters` - Applied filters
  """
  def list(conn, items, opts \\ []) do
    key = Keyword.get(opts, :key, "items")

    data = %{key => items}

    data =
      data
      |> maybe_put(:pagination, Keyword.get(opts, :pagination))
      |> maybe_put(:filters, Keyword.get(opts, :filters))
      |> maybe_put(:total, Keyword.get(opts, :total))

    conn
    |> put_status(:ok)
    |> json(%{status: "success", data: data})
  end

  # ============================================================================
  # Error Responses
  # ============================================================================

  @doc """
  Returns a validation error response.

  ## Options

  - `:code` - Error code (default: "validation_error")
  - `:errors` - List of field-level errors
  - `:suggestions` - Suggested corrections

  ## Example

      validation_error(conn, "Could not find account 'Chase'",
        code: "not_found",
        suggestions: [
          %{code: "1000", name: "Chase Checking"},
          %{code: "1001", name: "Chase Savings"}
        ]
      )
  """
  def validation_error(conn, message, opts \\ []) do
    response = %{
      status: "error",
      code: Keyword.get(opts, :code, "validation_error"),
      message: message
    }

    response =
      response
      |> maybe_put(:errors, Keyword.get(opts, :errors))
      |> maybe_put(:suggestions, Keyword.get(opts, :suggestions))
      |> maybe_put(:details, Keyword.get(opts, :details))

    response = with_request_id(conn, response)

    conn
    |> put_status(:unprocessable_entity)
    |> json(response)
  end

  @doc """
  Returns a not found error response.
  """
  def not_found(conn, message, opts \\ []) do
    response = %{
      status: "error",
      code: "not_found",
      message: message
    }

    response = maybe_put(response, :suggestions, Keyword.get(opts, :suggestions))
    response = with_request_id(conn, response)

    conn
    |> put_status(:not_found)
    |> json(response)
  end

  @doc """
  Returns a server error response.
  """
  def server_error(conn, message \\ "An unexpected error occurred") do
    response =
      with_request_id(conn, %{
        status: "error",
        code: "server_error",
        message: message
      })

    conn
    |> put_status(:internal_server_error)
    |> json(response)
  end

  @doc """
  Returns an unauthorized error response.
  """
  def unauthorized(conn, message \\ "Unauthorized") do
    response =
      with_request_id(conn, %{
        status: "error",
        code: "unauthorized",
        message: message
      })

    conn
    |> put_status(:unauthorized)
    |> json(response)
  end

  # ============================================================================
  # Action/Option Builders
  # ============================================================================

  @doc """
  Builds a confirm action for two-phase confirm pattern.
  """
  def confirm_action(endpoint, opts \\ []) do
    %{
      key: Keyword.get(opts, :key, "c"),
      label: Keyword.get(opts, :label, "Confirm"),
      action: "confirm",
      endpoint: endpoint,
      primary: Keyword.get(opts, :primary, true)
    }
  end

  @doc """
  Builds a post action.
  """
  def post_action(endpoint, opts \\ []) do
    %{
      key: Keyword.get(opts, :key, "p"),
      label: Keyword.get(opts, :label, "Post now"),
      action: "post",
      endpoint: endpoint,
      primary: Keyword.get(opts, :primary, true)
    }
  end

  @doc """
  Builds a save draft action.
  """
  def draft_action(endpoint \\ nil, opts \\ []) do
    action = %{
      key: Keyword.get(opts, :key, "d"),
      label: Keyword.get(opts, :label, "Save as draft"),
      action: "draft"
    }

    if endpoint, do: Map.put(action, :endpoint, endpoint), else: action
  end

  @doc """
  Builds an open in web action.
  """
  def open_web_action(opts \\ []) do
    %{
      key: Keyword.get(opts, :key, "o"),
      label: Keyword.get(opts, :label, "Open in web"),
      action: "open_web"
    }
  end

  @doc """
  Builds a cancel action.
  """
  def cancel_action(opts \\ []) do
    %{
      key: Keyword.get(opts, :key, "x"),
      label: Keyword.get(opts, :label, "Cancel"),
      action: "cancel"
    }
  end

  @doc """
  Builds a "create another" follow-up action.
  """
  def create_another_action(opts \\ []) do
    %{
      key: Keyword.get(opts, :key, "1"),
      label: Keyword.get(opts, :label, "Create another"),
      action: "new"
    }
  end

  @doc """
  Builds an option for selection.
  """
  def option(key, label, value, description \\ nil) do
    opt = %{key: key, label: label, value: value}
    if description, do: Map.put(opt, :description, description), else: opt
  end

  # ============================================================================
  # Deep Link Helpers
  # ============================================================================

  @doc """
  Generates a deep link path for a resource.

  ## Examples

      deep_link(:journal_entry, "je_123")
      # => "/ledger/entries/je_123"

      deep_link(:invoice, "inv_456")
      # => "/invoices/inv_456"
  """
  def deep_link(:journal_entry, id), do: AppRoutes.path!(:journal_entry, id: id)
  def deep_link(:invoice, id), do: "/invoices/#{id}"
  def deep_link(:payment, id), do: "/payments/#{id}"
  def deep_link(:bank_account, id), do: "/banking/#{id}"
  def deep_link(:bank_transaction, id), do: "/banking/transactions/#{id}"
  def deep_link(:account, id), do: "/ledger/accounts/#{id}"
  def deep_link(:customer, id), do: "/customers/#{id}"
  def deep_link(:vendor, id), do: "/vendors/#{id}"
  def deep_link(:draft, _id), do: "/drafts"

  # ============================================================================
  # Error Formatting
  # ============================================================================

  @doc """
  Formats Ash errors into structured error list.
  """
  def format_ash_errors(%Ash.Error.Invalid{errors: errors}) do
    Enum.map(errors, fn error ->
      %{
        field: to_string(error.field || "base"),
        code: error_code(error),
        message: Exception.message(error)
      }
    end)
  end

  def format_ash_errors(error) do
    [%{field: "base", code: "unknown", message: inspect(error)}]
  end

  defp error_code(%{class: class}), do: to_string(class)
  defp error_code(_), do: "invalid"

  @doc """
  Formats field messages or calculation error maps into structured errors.
  """
  def format_field_errors(errors) when is_list(errors) do
    Enum.map(errors, fn error ->
      %{
        field: Map.get(error, "field", Map.get(error, :field, "base")),
        code: Map.get(error, "code", Map.get(error, :code, "invalid")),
        message: Map.get(error, "message", Map.get(error, :message, "Invalid value"))
      }
    end)
  end

  def format_field_errors(errors) when is_map(errors) do
    Enum.map(errors, fn {field, message} ->
      %{
        field: to_string(field),
        code: "invalid",
        message: message
      }
    end)
  end

  defp request_id(conn) do
    conn
    |> get_resp_header("x-request-id")
    |> List.first()
  end
end

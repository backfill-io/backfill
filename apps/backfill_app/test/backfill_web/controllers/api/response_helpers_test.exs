# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.ResponseHelpersTest do
  use BackfillWeb.ConnCase, async: true

  alias BackfillWeb.Api.ResponseHelpers

  describe "success/3" do
    test "returns success response with data", %{conn: conn} do
      data = %{id: "123", name: "Test"}

      conn = ResponseHelpers.success(conn, data)

      assert %{
               "status" => "success",
               "message" => "Success",
               "data" => %{"id" => "123", "name" => "Test"}
             } = json_response(conn, 200)
    end

    test "includes optional fields when provided", %{conn: conn} do
      data = %{id: "123"}

      conn =
        ResponseHelpers.success(conn, data,
          message: "Entry posted",
          deep_link: "/entries/123",
          follow_ups: [%{key: "1", label: "Create another", action: "new"}]
        )

      response = json_response(conn, 200)
      assert response["message"] == "Entry posted"
      assert response["deep_link"] == "/entries/123"
      assert [%{"key" => "1", "action" => "new"}] = response["follow_ups"]
    end

    test "allows custom status code", %{conn: conn} do
      conn = ResponseHelpers.success(conn, %{}, status: :created)
      assert conn.status == 201
    end
  end

  describe "preview/3" do
    test "returns preview response", %{conn: conn} do
      data = %{id: "draft_123", memo: "Test entry"}

      conn =
        ResponseHelpers.preview(conn, data,
          message: "Review this entry",
          actions: [
            %{key: "p", label: "Post", action: "post", primary: true},
            %{key: "d", label: "Draft", action: "draft"}
          ]
        )

      response = json_response(conn, 200)
      assert response["status"] == "preview"
      assert response["message"] == "Review this entry"
      assert response["data"]["id"] == "draft_123"
      assert length(response["actions"]) == 2
    end
  end

  describe "needs_input/2" do
    test "returns needs_input response with options", %{conn: conn} do
      conn =
        ResponseHelpers.needs_input(conn,
          message: "Select an account",
          options: [
            %{key: "1", label: "Example Bank", value: "1000"},
            %{key: "2", label: "Savings", value: "1001"}
          ]
        )

      response = json_response(conn, 200)
      assert response["status"] == "needs_input"
      assert response["message"] == "Select an account"
      assert length(response["options"]) == 2
    end

    test "can include prompt for free text", %{conn: conn} do
      conn =
        ResponseHelpers.needs_input(conn,
          message: "Describe the entry",
          prompt: "e.g., owner draw 5k from Example Bank"
        )

      response = json_response(conn, 200)
      assert response["prompt"] == "e.g., owner draw 5k from Example Bank"
    end
  end

  describe "list/3" do
    test "returns list with items and pagination", %{conn: conn} do
      items = [%{id: "1"}, %{id: "2"}]

      conn =
        ResponseHelpers.list(conn, items,
          key: "entries",
          pagination: %{page: 1, limit: 50}
        )

      response = json_response(conn, 200)
      assert response["status"] == "success"
      assert length(response["data"]["entries"]) == 2
      assert response["data"]["pagination"]["page"] == 1
    end

    test "defaults key to items", %{conn: conn} do
      conn = ResponseHelpers.list(conn, [%{id: "1"}])
      response = json_response(conn, 200)
      assert Map.has_key?(response["data"], "items")
    end
  end

  describe "validation_error/3" do
    test "returns validation error with message", %{conn: conn} do
      conn = ResponseHelpers.validation_error(conn, "Invalid amount")

      response = json_response(conn, 422)
      assert response["status"] == "error"
      assert response["code"] == "validation_error"
      assert response["message"] == "Invalid amount"
    end

    test "includes suggestions when provided", %{conn: conn} do
      conn =
        ResponseHelpers.validation_error(conn, "Account not found",
          code: "not_found",
          suggestions: [
            %{code: "1000", name: "Example Bank Checking"},
            %{code: "1001", name: "Example Bank Savings"}
          ]
        )

      response = json_response(conn, 422)
      assert response["code"] == "not_found"
      assert length(response["suggestions"]) == 2
    end

    test "includes field-level errors", %{conn: conn} do
      conn =
        ResponseHelpers.validation_error(conn, "Validation failed",
          errors: [
            %{field: "amount", code: "required", message: "is required"},
            %{field: "date", code: "invalid", message: "invalid format"}
          ]
        )

      response = json_response(conn, 422)
      assert length(response["errors"]) == 2
    end

    test "includes request id when present", %{conn: conn} do
      conn =
        conn
        |> put_resp_header("x-request-id", "req_api_error")
        |> ResponseHelpers.validation_error("Invalid amount")

      assert json_response(conn, 422)["request_id"] == "req_api_error"
    end
  end

  describe "not_found/3" do
    test "returns 404 error", %{conn: conn} do
      conn = ResponseHelpers.not_found(conn, "Entry not found")

      response = json_response(conn, 404)
      assert response["status"] == "error"
      assert response["code"] == "not_found"
      assert response["message"] == "Entry not found"
    end

    test "includes suggestions when provided", %{conn: conn} do
      conn =
        ResponseHelpers.not_found(conn, "Account 'Example Bank' not found",
          suggestions: [%{code: "1000", name: "Example Bank Checking"}]
        )

      response = json_response(conn, 404)
      assert length(response["suggestions"]) == 1
    end
  end

  describe "server_error/2" do
    test "returns 500 error", %{conn: conn} do
      conn = ResponseHelpers.server_error(conn, "Database connection failed")

      response = json_response(conn, 500)
      assert response["status"] == "error"
      assert response["code"] == "server_error"
      assert response["message"] == "Database connection failed"
    end

    test "uses default message", %{conn: conn} do
      conn = ResponseHelpers.server_error(conn)

      response = json_response(conn, 500)
      assert response["message"] == "An unexpected error occurred"
    end
  end

  describe "action builders" do
    test "confirm_action/2 builds confirm action" do
      action = ResponseHelpers.confirm_action("/v1/entries/123/confirm")

      assert action == %{
               key: "c",
               label: "Confirm",
               action: "confirm",
               endpoint: "/v1/entries/123/confirm",
               primary: true
             }
    end

    test "post_action/2 builds post action" do
      action = ResponseHelpers.post_action("/v1/entries/123/confirm", key: "p")

      assert action.key == "p"
      assert action.action == "post"
      assert action.primary == true
    end

    test "draft_action/2 builds draft action" do
      action = ResponseHelpers.draft_action()
      assert action.key == "d"
      assert action.action == "draft"
      refute Map.has_key?(action, :endpoint)

      action_with_endpoint = ResponseHelpers.draft_action("/v1/entries/123")
      assert action_with_endpoint.endpoint == "/v1/entries/123"
    end

    test "open_web_action/1 builds open web action" do
      action = ResponseHelpers.open_web_action()
      assert action.key == "o"
      assert action.action == "open_web"
    end

    test "cancel_action/1 builds cancel action" do
      action = ResponseHelpers.cancel_action()
      assert action.key == "x"
      assert action.action == "cancel"
    end

    test "create_another_action/1 builds follow-up action" do
      action = ResponseHelpers.create_another_action()
      assert action.key == "1"
      assert action.action == "new"
    end
  end

  describe "option/4" do
    test "builds option without description" do
      opt = ResponseHelpers.option("1", "Example Bank Checking", "1000")
      assert opt == %{key: "1", label: "Example Bank Checking", value: "1000"}
    end

    test "builds option with description" do
      opt = ResponseHelpers.option("1", "Example Bank", "1000", "Primary checking account")
      assert opt.description == "Primary checking account"
    end
  end

  describe "deep_link/2" do
    test "generates correct paths" do
      assert ResponseHelpers.deep_link(:journal_entry, "123") == "/journal-entries/123"
      assert ResponseHelpers.deep_link(:invoice, "456") == "/invoices/456"
      assert ResponseHelpers.deep_link(:payment, "789") == "/payments/789"
      assert ResponseHelpers.deep_link(:bank_account, "abc") == "/banking/abc"
      assert ResponseHelpers.deep_link(:account, "1000") == "/ledger/accounts/1000"
      assert ResponseHelpers.deep_link(:customer, "def") == "/customers/def"
      assert ResponseHelpers.deep_link(:vendor, "ghi") == "/vendors/ghi"
    end
  end

  describe "format_field_errors/1" do
    test "preserves structured native calculation errors" do
      assert ResponseHelpers.format_field_errors([
               %{
                 "code" => "retired_calculation_provider",
                 "message" => "Review saved tax amounts"
               }
             ]) == [
               %{
                 field: "base",
                 code: "retired_calculation_provider",
                 message: "Review saved tax amounts"
               }
             ]
    end

    test "converts map to error list" do
      errors = %{amount: "is required", date: "is invalid"}
      formatted = ResponseHelpers.format_field_errors(errors)

      assert length(formatted) == 2
      assert Enum.any?(formatted, &(&1.field == "amount" && &1.message == "is required"))
      assert Enum.any?(formatted, &(&1.field == "date" && &1.message == "is invalid"))
    end
  end
end

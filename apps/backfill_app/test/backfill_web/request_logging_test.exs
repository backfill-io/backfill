# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.RequestLoggingTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.ApiClientsFixtures
  import ExUnit.CaptureLog

  alias BackfillWeb.Endpoint

  test "debug request and database logs omit customer and vendor tax IDs", %{conn: conn} do
    client = api_client_fixture()

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{client.token}")
      |> put_req_header("content-type", "application/json")

    previous_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    for path <- ["/v1/customers", "/v1/vendors"] do
      payload = %{
        "name" => "Test",
        "tax_ids" => [%{"value" => "000000001"}],
        "metadata" => %{"tin" => "000000002", "nested" => [%{"taxIds" => ["000000003"]}]}
      }

      log =
        capture_log([level: :debug], fn ->
          assert post(conn, path, payload).status == 201
        end)

      assert log =~ "POST #{path}"
      assert log =~ "Parameters:"
      assert log =~ "[FILTERED]"
      refute log =~ "000000001"
      refute log =~ "000000002"
      refute log =~ "000000003"
    end
  end

  test "Phoenix filters encoded metadata and Inbox editor payloads" do
    json = Jason.encode!(%{"TaxIdNumber" => "000000004"})

    params = %{"metadata" => json, "resubmit" => %{"payload" => json}}

    assert Phoenix.Logger.filter_values(params) == %{
             "metadata" => "[FILTERED]",
             "resubmit" => %{"payload" => "[FILTERED]"}
           }
  end

  test "canonical and encoded recovery pages do not log their bearer capability", %{conn: conn} do
    token = "SYNTHETIC_RESET_CAPABILITY"
    previous_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    log =
      capture_log(fn ->
        assert get(conn, "/reset-password/#{token}").status == 200
        assert get(recycle(conn), "/reset%2Dpassword/#{token}").status == 200
        assert get(recycle(conn), "/%72eset-password/#{token}").status == 200
        assert get(recycle(conn), "/reset-password").status == 200
      end)

    refute log =~ token
    assert log =~ "GET /reset-password"
  end

  test "all current capability route families suppress raw request logging" do
    for path <- [
          "/reset-password/SYNTHETIC_TOKEN",
          "/pay/SYNTHETIC_TOKEN",
          "/pay/SYNTHETIC_TOKEN/checkout",
          "/pay/SYNTHETIC_TOKEN/success",
          "/%70ay/SYNTHETIC_TOKEN",
          "/p%61y/SYNTHETIC_TOKEN/checkout",
          "/%72eset%2dpassword/SYNTHETIC_TOKEN",
          "/downloads/attachments?token=SYNTHETIC_TOKEN",
          "/%64ownloads/attachments?token=SYNTHETIC_TOKEN",
          "/downloads/uploads?token=SYNTHETIC_TOKEN",
          "/downloads/csv_exports/export-id?token=SYNTHETIC_TOKEN",
          "/downloads/pdf_exports/export-id?token=SYNTHETIC_TOKEN",
          "/email/unsubscribe?token=SYNTHETIC_TOKEN",
          "/%65mail/un%73ubscribe?token=SYNTHETIC_TOKEN",
          "/companies/switch/tenant-id?token=SYNTHETIC_TOKEN",
          "/%63ompanies/%73witch/tenant-id?token=SYNTHETIC_TOKEN"
        ] do
      assert Endpoint.log_level(Plug.Test.conn(:get, path)) == false
    end

    assert Endpoint.log_level(Plug.Test.conn(:get, "/reset-password")) == :info
    assert Endpoint.log_level(Plug.Test.conn(:get, "/v1/invoices")) == :info
    assert Endpoint.log_level(Plug.Test.conn(:get, "/%76%31/invoices")) == :info
  end

  test "malformed path encoding suppresses raw logging" do
    for segment <- ["reset%", "reset%2", "reset%ZZpassword"] do
      assert Endpoint.log_level(%Plug.Conn{path_info: [segment, "SYNTHETIC_TOKEN"]}) == false
    end
  end
end

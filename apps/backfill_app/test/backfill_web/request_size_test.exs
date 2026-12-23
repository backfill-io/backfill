# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.RequestSizeTest do
  use BackfillWeb.ConnCase, async: true

  @limit 8_000_000

  # Attachments arrive as base64 inside JSON, so one string can fill the body.
  test "JSON bodies are accepted up to 8 MB" do
    assert json_status(@limit - 100) == 401
    assert_raise Plug.Parsers.RequestTooLargeError, fn -> json_status(@limit + 1) end
  end

  test "uploaded files are accepted up to 8 MB" do
    assert upload_status(@limit - 1_000) == 401
    assert_raise Plug.Parsers.RequestTooLargeError, fn -> upload_status(@limit + 1) end
  end

  defp json_status(size) do
    body = ~s({"base64_content":") <> String.duplicate("A", size) <> ~s("})
    post_status("application/json", body)
  end

  defp upload_status(size) do
    body =
      Enum.join(
        [
          "--part",
          ~s(content-disposition: form-data; name="file"; filename="a.pdf"),
          "content-type: application/pdf",
          "",
          String.duplicate("A", size),
          "--part--",
          ""
        ],
        "\r\n"
      )

    post_status("multipart/form-data; boundary=part", body)
  end

  defp post_status(content_type, body) do
    build_conn()
    |> put_req_header("content-type", content_type)
    |> post("/v1/attachments", body)
    |> Map.fetch!(:status)
  end
end

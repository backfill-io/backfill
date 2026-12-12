# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.DocumentExtractionWorkerTest do
  use Backfill.DataCase, async: false

  import ExUnit.CaptureLog
  import Backfill.TenantsFixtures

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.DocumentExtractionEvidence
  alias Backfill.Domains.Import
  alias Backfill.Domains.Inbox
  alias Backfill.Inbox.DocumentExtractionRetry
  alias Backfill.Inbox.TaskGenerator
  alias Backfill.LedgerCI.CanonicalJSON
  alias Backfill.Repo
  alias Backfill.Resources.Inbox.Task
  alias Backfill.Resources.Upload
  alias Backfill.Workers.DocumentExtractionWorker

  setup {Req.Test, :verify_on_exit!}

  setup do
    previous = Application.get_env(:backfill, Backfill.AnthropicClient)

    Application.put_env(:backfill, Backfill.AnthropicClient,
      api_key: "synthetic-worker-key",
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backfill, Backfill.AnthropicClient, previous),
        else: Application.delete_env(:backfill, Backfill.AnthropicClient)
    end)

    %{tenant: tenant_fixture()}
  end

  test "authorized retry refreshes its existing review and persists matching extraction authority",
       %{
         tenant: tenant
       } do
    Req.Test.set_req_test_to_shared()
    previous_config = Application.get_env(:backfill, Backfill.AnthropicClient)

    Application.put_env(:backfill, Backfill.AnthropicClient,
      api_key: "test-key",
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      case previous_config do
        nil -> Application.delete_env(:backfill, Backfill.AnthropicClient)
        config -> Application.put_env(:backfill, Backfill.AnthropicClient, config)
      end
    end)

    extracted = %{
      "document_type" => "invoice",
      "confidence" => "high",
      "invoice_number" => "INV-EVIDENCE-1",
      "currency" => "USD",
      "total_amount" => 25.0
    }

    Req.Test.expect(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      assert request["model"] == "claude-sonnet-4-6"
      assert [%{"name" => "extract_document_data"}] = request["tools"]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          "id" => "msg_document_evidence",
          "model" => request["model"],
          "role" => "assistant",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => "tool_document_evidence",
              "name" => "extract_document_data",
              "input" => extracted
            }
          ],
          "stop_reason" => "tool_use",
          "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
        })
      )
    end)

    tmp_path =
      Path.join(
        System.tmp_dir!(),
        "backfill-document-evidence-#{System.unique_integer([:positive])}.pdf"
      )

    File.write!(tmp_path, "%PDF-1.4\nexact authority\n")
    on_exit(fn -> File.rm(tmp_path) end)

    bytes = File.read!(tmp_path)

    upload =
      Import.create_upload!(
        %{
          tenant_id: tenant.id,
          filename: "invoice-evidence.pdf",
          content_type: "application/pdf",
          meta: %{"upload_type" => "document_extraction"}
        },
        tenant: tenant.id
      )

    upload =
      Import.mark_upload_uploaded!(
        upload,
        %{
          storage_path: tmp_path,
          byte_size: byte_size(bytes),
          sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
        },
        tenant: tenant.id
      )

    failed_upload =
      Import.mark_upload_failed!(
        upload,
        %{meta: %{"error" => "transient extraction failure"}},
        tenant: tenant.id
      )

    assert {:ok, failed_task} =
             TaskGenerator.create_from_document_extraction(
               failed_upload,
               %{
                 "document_type" => "unknown",
                 "extraction_failed" => true,
                 "error" => "transient extraction failure"
               },
               tenant_id: tenant.id
             )

    refute failed_task.metadata[DocumentExtractionEvidence.metadata_key()]

    {user, _tenant, membership} =
      AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant, role: :member})

    assert {:ok, job} =
             DocumentExtractionRetry.enqueue(
               tenant,
               failed_task.id,
               Actor.new(user, tenant, membership)
             )

    assert Inbox.get_task!(failed_task.id, tenant: tenant.id).status == :in_progress
    assert :ok = DocumentExtractionWorker.perform(Repo.get!(Oban.Job, job.id))

    committed = Import.get_upload!(upload.id, tenant: tenant.id)

    task =
      Inbox.get_task_for_source!("upload", upload.id,
        tenant: tenant.id,
        authorize?: false
      )

    assert committed.status == :committed
    assert task.id == failed_task.id
    assert task.status == :in_progress
    assert is_nil(task.resolved_at)
    assert task.title == "Invoice #INV-EVIDENCE-1 from Unknown Vendor"

    assert {:ok, %{authority: authority, result: ^extracted}} =
             DocumentExtractionEvidence.verify(task, committed)

    assert authority == committed.meta[DocumentExtractionEvidence.metadata_key()]
    assert authority["file"]["sha256"] == committed.sha256
    assert authority["extraction"]["model"] == "claude-sonnet-4-6"
    assert is_nil(authority["extraction"]["document_type_hint"])
    assert byte_size(authority["extraction"]["schema_digest"]) == 64
    assert byte_size(authority["extraction"]["result_digest"]) == 64
    assert :ok = DocumentExtractionEvidence.verify_blob(committed, tmp_path)

    assert :ok =
             DocumentExtractionWorker.perform(%Oban.Job{
               args: %{"tenant_id" => tenant.id, "upload_id" => upload.id}
             })

    File.write!(tmp_path, "%PDF-1.4\ntampered\n")

    assert {:error, :document_approval_file_changed} =
             DocumentExtractionEvidence.verify_blob(committed, tmp_path)
  end

  test "unconfigured extraction cancels before reading a blob or contacting a provider", %{
    tenant: tenant
  } do
    Application.put_env(:backfill, Backfill.AnthropicClient,
      api_key: " ",
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    Req.Test.stub(__MODULE__, fn _ -> flunk("Unconfigured worker contacted provider") end)

    upload =
      Import.create_upload!(
        %{tenant_id: tenant.id, filename: "stored.pdf", content_type: "application/pdf"},
        tenant: tenant.id
      )

    assert {:cancel, :not_configured} =
             DocumentExtractionWorker.perform(%Oban.Job{
               args: %{"tenant_id" => tenant.id, "upload_id" => upload.id}
             })

    failed = Import.get_upload!(upload.id, tenant: tenant.id)
    assert failed.status == :failed
    assert failed.meta["technical_error"] == "not_configured"
    task = Inbox.get_task_for_source!("upload", upload.id, tenant: tenant.id, authorize?: false)
    assert task.metadata["extraction_failed"]
  end

  test "raises for non-existent tenant" do
    fake_tenant_id = Ecto.UUID.generate()

    job = %Oban.Job{
      args: %{
        "tenant_id" => fake_tenant_id,
        "upload_id" => Ecto.UUID.generate()
      }
    }

    assert_raise Ash.Error.Invalid, fn ->
      DocumentExtractionWorker.perform(job)
    end
  end

  test "raises for non-existent upload", %{tenant: tenant} do
    job = %Oban.Job{
      args: %{
        "tenant_id" => tenant.id,
        "upload_id" => Ecto.UUID.generate()
      }
    }

    assert_raise Ash.Error.Invalid, fn ->
      DocumentExtractionWorker.perform(job)
    end
  end

  describe "extraction without commercial quotas" do
    test "an eleventh upload proceeds to extraction without a subscription", %{tenant: tenant} do
      # Create 10 committed uploads to hit the trial limit
      for i <- 1..10 do
        upload =
          Import.create_upload!(
            %{tenant_id: tenant.id, filename: "doc_#{i}.pdf", content_type: "application/pdf"},
            tenant: tenant.id
          )

        Import.mark_upload_committed!(upload, %{}, tenant: tenant.id)
      end

      # Create the 11th upload (pending — the one we'll try to extract)
      target_upload =
        Import.create_upload!(
          %{tenant_id: tenant.id, filename: "doc_11.pdf", content_type: "application/pdf"},
          tenant: tenant.id
        )

      job = %Oban.Job{
        args: %{
          "tenant_id" => tenant.id,
          "upload_id" => target_upload.id
        }
      }

      # No blob is stored: reaching fetch_blob! proves commercial quota removal.
      assert_raise FunctionClauseError, fn -> DocumentExtractionWorker.perform(job) end
    end

    test "a sixth upload proceeds to extraction", %{tenant: tenant} do
      # Create 5 committed uploads
      for i <- 1..5 do
        upload =
          Import.create_upload!(
            %{tenant_id: tenant.id, filename: "doc_#{i}.pdf", content_type: "application/pdf"},
            tenant: tenant.id
          )

        Import.mark_upload_committed!(upload, %{}, tenant: tenant.id)
      end

      target_upload =
        Import.create_upload!(
          %{tenant_id: tenant.id, filename: "doc_6.pdf", content_type: "application/pdf"},
          tenant: tenant.id
        )

      job = %Oban.Job{
        args: %{
          "tenant_id" => tenant.id,
          "upload_id" => target_upload.id
        }
      }

      # Should NOT be cancelled due to OCR limit — crashes at fetch_blob! (no storage_path)
      # which proves the limit check passed
      assert_raise FunctionClauseError, fn ->
        DocumentExtractionWorker.perform(job)
      end
    end

    test "a sixteenth upload proceeds without a subscription", %{tenant: tenant} do
      # Create 15 committed uploads
      for i <- 1..15 do
        upload =
          Import.create_upload!(
            %{tenant_id: tenant.id, filename: "doc_#{i}.pdf", content_type: "application/pdf"},
            tenant: tenant.id
          )

        Import.mark_upload_committed!(upload, %{}, tenant: tenant.id)
      end

      target_upload =
        Import.create_upload!(
          %{tenant_id: tenant.id, filename: "doc_16.pdf", content_type: "application/pdf"},
          tenant: tenant.id
        )

      job = %Oban.Job{
        args: %{
          "tenant_id" => tenant.id,
          "upload_id" => target_upload.id
        }
      }

      # Extraction proceeds regardless of the number of previous uploads.
      # Crashes at fetch_blob! (no storage_path), proving limit check passed.
      assert_raise FunctionClauseError, fn ->
        DocumentExtractionWorker.perform(job)
      end
    end
  end

  describe "extraction failures" do
    @tag :tmp_dir
    test "malformed structured fields never escape through worker errors, logs, or failure metadata",
         %{
           tenant: tenant,
           tmp_dir: tmp_dir
         } do
      marker = "PRIVATE-STRUCTURED-customer@example.invalid"
      path = Path.join(tmp_dir, "synthetic.pdf")
      bytes = "%PDF-1.4\nSynthetic document\n"
      File.write!(path, bytes)

      malformed_results = [
        %{"document_type" => "invoice", "vendor_name" => %{"private" => marker}},
        %{"document_type" => "receipt", "receipt_total" => %{"private" => marker}},
        %{"document_type" => "bank_statement", "transactions" => marker},
        %{"document_type" => "invoice", "line_items" => [%{"description" => [marker]}]}
      ]

      for extracted <- malformed_results do
        Req.Test.expect(__MODULE__, fn conn ->
          Req.Test.json(conn, %{
            content: [
              %{
                type: "tool_use",
                id: "synthetic-tool",
                name: "extract_document_data",
                input: extracted
              }
            ]
          })
        end)

        upload =
          Import.create_upload!(
            %{tenant_id: tenant.id, filename: "synthetic.pdf", content_type: "application/pdf"},
            tenant: tenant.id
          )

        upload =
          Import.mark_upload_uploaded!(
            upload,
            %{
              storage_path: path,
              byte_size: byte_size(bytes),
              sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
            },
            tenant: tenant.id
          )

        log =
          capture_log(fn ->
            assert {:error, :invalid_response} =
                     DocumentExtractionWorker.perform(%Oban.Job{
                       args: %{"tenant_id" => tenant.id, "upload_id" => upload.id}
                     })
          end)

        refute log =~ marker
        failed = Import.get_upload!(upload.id, tenant: tenant.id)
        assert failed.status == :failed
        assert failed.meta["technical_error"] == "invalid_response"
        refute inspect(failed.meta) =~ marker

        task =
          Inbox.get_task_for_source!("upload", upload.id, tenant: tenant.id, authorize?: false)

        assert task.metadata["extraction_failed"]
        refute inspect(task.metadata) =~ marker
        refute task.title =~ marker
      end
    end

    test "uses current Sonnet model and reports Anthropic API errors", %{tenant: tenant} do
      Req.Test.set_req_test_to_shared()

      previous_config = Application.get_env(:backfill, Backfill.AnthropicClient)

      Application.put_env(:backfill, Backfill.AnthropicClient,
        api_key: "test-key",
        req_options: [plug: {Req.Test, __MODULE__}]
      )

      on_exit(fn ->
        case previous_config do
          nil -> Application.delete_env(:backfill, Backfill.AnthropicClient)
          config -> Application.put_env(:backfill, Backfill.AnthropicClient, config)
        end
      end)

      Req.Test.expect(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert decoded["model"] == "claude-sonnet-4-6"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          404,
          Jason.encode!(%{
            "error" => %{
              "message" =>
                "PRIVATE provider error customer@example.invalid model: claude-sonnet-4-20250514",
              "type" => "not_found_error"
            },
            "request_id" => "req_test_model_missing",
            "type" => "error"
          })
        )
      end)

      tmp_path =
        Path.join(
          System.tmp_dir!(),
          "backfill-document-extraction-#{System.unique_integer([:positive])}.pdf"
        )

      File.write!(tmp_path, "%PDF-1.4\n")
      on_exit(fn -> File.rm(tmp_path) end)

      upload =
        Import.create_upload!(
          %{
            tenant_id: tenant.id,
            filename: "receipt.pdf",
            content_type: "application/pdf",
            meta: %{"upload_type" => "document_extraction"}
          },
          tenant: tenant.id
        )

      upload =
        Import.mark_upload_uploaded!(
          upload,
          %{
            storage_path: tmp_path,
            byte_size: File.stat!(tmp_path).size,
            sha256: :crypto.hash(:sha256, File.read!(tmp_path)) |> Base.encode16(case: :lower)
          },
          tenant: tenant.id
        )

      job = %Oban.Job{
        args: %{
          "tenant_id" => tenant.id,
          "upload_id" => upload.id
        }
      }

      log =
        capture_log([level: :error], fn ->
          assert {:error, {:api_error, 404, _body}} = DocumentExtractionWorker.perform(job)
        end)

      assert log =~ "[DocumentExtractionWorker] Extraction failed for upload #{upload.id}"
      refute log =~ "customer@example.invalid"
      refute log =~ "claude-sonnet-4-20250514"

      failed_upload = Import.get_upload!(upload.id, tenant: tenant.id)
      assert failed_upload.status == :failed

      assert failed_upload.meta["error"] ==
               "AI extraction service configuration is invalid. The engineering team has been notified."

      assert failed_upload.meta["provider_request_id"] == "req_test_model_missing"
      assert failed_upload.meta["technical_error"] == "provider_error"
      assert failed_upload.meta["provider_status"] == 404
      refute inspect(failed_upload.meta) =~ "customer@example.invalid"

      task =
        Inbox.get_task_for_source!("upload", upload.id,
          tenant: tenant.id,
          authorize?: false
        )

      assert task.metadata["extraction_failed"] == true

      assert task.metadata["error"] ==
               "AI extraction service configuration is invalid. The engineering team has been notified."

      assert task.metadata["provider_request_id"] == "req_test_model_missing"
      assert task.metadata["technical_error"] == "provider_error"
      refute inspect(task.metadata) =~ "customer@example.invalid"
    end
  end

  describe "extraction evidence JSONB round trip" do
    # Jason encodes 5000.0 as "5.0e3". JSONB returns the value as an integer,
    # so the persisted result differs from the hashed one.
    @round_total_invoice %{
      "document_type" => "invoice",
      "confidence" => "high",
      "invoice_number" => "TEST-INV-003",
      "currency" => "USD",
      "subtotal" => 5000.0,
      "total_amount" => 5000.0,
      "line_items" => [
        %{"description" => "Display panels", "quantity" => 2.25, "amount" => 1012.5},
        %{"description" => "Frame sets", "quantity" => 6, "amount" => 3000.0},
        %{"description" => "Vinyl lettering", "quantity" => 2.5, "amount" => 987.5}
      ]
    }

    test "verifies an extraction with integral float amounts after reload", %{tenant: tenant} do
      evidence =
        DocumentExtractionEvidence.extraction(
          @round_total_invoice,
          "claude-sonnet-4-6",
          String.duplicate("d", 64)
        )

      {task, upload} = committed_extraction!(tenant, @round_total_invoice, evidence)

      assert task.metadata["total_amount"] === 5000

      assert {:ok, %{result: result}} = DocumentExtractionEvidence.verify(task, upload)
      assert result["subtotal"] === 5000
    end

    test "verifies legacy mixed integer and float amounts independently after reload", %{
      tenant: tenant
    } do
      extracted = %{
        "document_type" => "invoice",
        "total_amount" => 5000.0,
        "line_items" => [
          %{"quantity" => 1000, "amount" => 2000},
          %{"quantity" => 1000.0, "amount" => 3000.0}
        ]
      }

      evidence =
        extracted
        |> DocumentExtractionEvidence.extraction("claude-sonnet-4-6", String.duplicate("d", 64))
        |> Map.put("result_digest", CanonicalJSON.sha256(extracted))

      {task, upload} = committed_extraction!(tenant, extracted, evidence)

      assert task.metadata["total_amount"] === 5000
      assert Enum.at(task.metadata["line_items"], 1)["quantity"] === 1000
      assert {:ok, _verified} = DocumentExtractionEvidence.verify(task, upload)

      # Numeric equivalence must not permit changes to amounts or other evidence.
      for {key, value} <- [{"total_amount", 5001}, {"document_type", "receipt"}] do
        tampered = %{task | metadata: Map.put(task.metadata, key, value)}

        assert {:error, :document_approval_evidence_changed} =
                 DocumentExtractionEvidence.verify(tampered, upload)
      end
    end

    test "bounds legacy recovery and rejects an unmatched digest", %{tenant: tenant} do
      # This representation lies beyond the mixed-candidate search budget and is
      # neither the unchanged nor the all-float fast path.
      extracted = %{
        "document_type" => "invoice",
        "line_items" => [%{"amount" => 5000.0} | List.duplicate(%{"amount" => 1000}, 13)]
      }

      evidence =
        extracted
        |> DocumentExtractionEvidence.extraction("claude-sonnet-4-6", String.duplicate("d", 64))
        |> Map.put("result_digest", CanonicalJSON.sha256(extracted))

      {task, upload} = committed_extraction!(tenant, extracted, evidence)

      assert {:error, :document_approval_evidence_changed} =
               DocumentExtractionEvidence.verify(task, upload)
    end

    test "still verifies legacy evidence hashed over the raw float result", %{tenant: tenant} do
      evidence =
        @round_total_invoice
        |> DocumentExtractionEvidence.extraction("claude-sonnet-4-6", String.duplicate("d", 64))
        |> Map.put("result_digest", CanonicalJSON.sha256(@round_total_invoice))

      {task, upload} = committed_extraction!(tenant, @round_total_invoice, evidence)

      assert {:ok, _verified} = DocumentExtractionEvidence.verify(task, upload)

      tampered_metadata = Map.put(task.metadata, "total_amount", 5001)

      assert {:error, :document_approval_evidence_changed} =
               DocumentExtractionEvidence.verify(%{task | metadata: tampered_metadata}, upload)
    end
  end

  defp committed_extraction!(tenant, extracted, evidence) do
    bytes = "%PDF-1.4\nround trip #{System.unique_integer([:positive])}\n"

    upload =
      Import.create_upload!(
        %{tenant_id: tenant.id, filename: "round-trip.pdf", content_type: "application/pdf"},
        tenant: tenant.id
      )

    upload =
      Import.mark_upload_uploaded!(
        upload,
        %{
          storage_path: "/tmp/round-trip-#{upload.id}.pdf",
          byte_size: byte_size(bytes),
          sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
        },
        tenant: tenant.id
      )

    {:ok, task} =
      TaskGenerator.create_from_document_extraction(upload, extracted,
        tenant_id: tenant.id,
        extraction_evidence: evidence
      )

    {:ok, metadata} = DocumentExtractionEvidence.finalize(task, upload)

    {:ok, task} =
      Inbox.update_task(task, %{metadata: metadata}, tenant: tenant.id, authorize?: false)

    Import.mark_document_extraction_committed!(
      upload,
      %{meta: DocumentExtractionEvidence.upload_metadata(upload, task.metadata)},
      tenant: tenant.id,
      authorize?: false
    )

    # Reload through Ecto exactly as DocumentApproval locks the rows.
    Repo.with_tenant(tenant.id, fn ->
      {Repo.get!(Task, task.id), Repo.get!(Upload, upload.id)}
    end)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

"""Offline checks for the example manifest and Backfill's external client."""

import base64
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import financial_proposals as proposals


EXAMPLE = Path(__file__).resolve().parents[2] / "docs/api/financial-proposals.example.json"
INVOICE = "d67bc1c4-8ad4-47e3-91ef-56e7317efb5c"
PAYMENT = "abfda70c-aade-47b8-9807-9d7f1fa214b1"
TOKEN = "bf_live_private"
ORIGIN = "https://books.example.test"


def response(data):
    return io.BytesIO(json.dumps(data).encode())


class ManifestTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = root / "manifest.json"
        self.source = root / "issued/INV-42.pdf"
        self.source.parent.mkdir()
        self.source.write_bytes(b"%PDF-1.4\nSynthetic\n%%EOF")
        (root / "deposits.png").write_bytes(b"\x89PNG\r\n\x1a\nSynthetic")
        self.manifest = json.loads(EXAMPLE.read_text())
        self.enterContext(patch.dict(os.environ, BACKFILL_PUBLIC_URL=ORIGIN, BACKFILL_API_TOKEN=TOKEN))
        self.build = self.enterContext(patch.object(proposals, "build_opener"))
        self.request = self.build.return_value.open
        self.request.side_effect = self.receipt

    def receipt(self, req, timeout):
        self.assertEqual(req.full_url, ORIGIN + "/v1/proposals")
        self.assertEqual(req.get_method(), "POST")
        self.assertEqual(req.get_header("Authorization"), "Bearer " + TOKEN)
        action = json.loads(req.data)["action"]
        return response({"id": INVOICE if action == "import_invoice" else PAYMENT,
                         "data": {"status": "pending_review", "inbox_task_id": INVOICE,
                                  "document_id": None}})

    def run_cli(self, *flags, manifest=True, expected=0):
        self.path.write_text(json.dumps(self.manifest))
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = proposals.main([*flags, *([str(self.path)] if manifest else [])])
        self.assertEqual(code, expected, err.getvalue())
        for value in (TOKEN, "Synthetic", "Second deposit", "base64_content"):
            self.assertNotIn(value, out.getvalue() + err.getvalue())
        if expected:
            self.failure_output = json.loads(out.getvalue()) if out.getvalue() else None
            return err.getvalue()
        return json.loads(out.getvalue())

    def test_dry_run_needs_no_credentials_and_never_connects(self):
        del os.environ["BACKFILL_PUBLIC_URL"], os.environ["BACKFILL_API_TOKEN"]
        result = self.run_cli()
        self.assertEqual(result["mode"], "dry_run")
        self.assertEqual(result["unmatched"], 1)
        self.assertEqual(result["payments"][0]["invoice_number"], "INV-42")
        self.build.assert_not_called()

    def test_invoice_is_submitted_before_linked_payment_and_retries_are_stable(self):
        result = self.run_cli("--submit")
        self.assertEqual(result["payments"][0]["proposal_id"], PAYMENT)
        self.assertEqual(result["invoices"][0]["proposal_id"], INVOICE)
        invoice, payment = [c.args[0] for c in self.request.call_args_list]
        first, second = json.loads(invoice.data), json.loads(payment.data)
        self.assertEqual(first["batch_id"], "june-2026")
        self.assertEqual(first["evidence"][0]["filename"], "INV-42.pdf")
        self.assertEqual(base64.b64decode(first["evidence"][0]["base64_content"]), self.source.read_bytes())
        self.assertEqual(second["payload"]["invoice_proposal_id"], INVOICE)
        self.assertNotIn("invoice_number", second)
        self.assertNotIn("unmatched", second)

        self.manifest["invoices"][0]["payload"] = dict(reversed(first["payload"].items()))
        self.run_cli("--submit")
        self.source.write_bytes(b"%PDF-1.4\nDifferent\n%%EOF")
        self.run_cli("--submit")
        self.manifest["payments"][0]["payload"]["reference"] = "New reference"
        self.run_cli("--submit")
        keys = [c.args[0].get_header("Idempotency-key") for c in self.request.call_args_list]
        self.assertTrue(all(keys))
        self.assertEqual(keys[:2], keys[2:4])
        self.assertNotEqual(keys[0], keys[4])
        self.assertNotEqual(keys[1], keys[7])

    def test_restricted_keys_that_hide_record_links_can_submit_and_refresh(self):
        def hidden(status):
            return {"status": status, "inbox_task_id": None, "document_id": None, "batch_id": None}

        self.request.side_effect = [response({"id": uid, "data": hidden("pending_review")})
                                    for uid in (INVOICE, PAYMENT)]
        self.manifest = self.run_cli("--submit")
        self.assertEqual(self.manifest["mode"], "submitted")
        self.assertEqual(self.manifest["invoices"][0]["proposal_id"], INVOICE)
        self.assertIsNone(self.manifest["payments"][0]["inbox_task_id"])

        self.request.side_effect = [response({"id": uid, "data": hidden("applied")})
                                    for uid in (INVOICE, PAYMENT)]
        current = self.run_cli("--status")
        self.assertEqual([current[kind][0]["status"] for kind in ("invoices", "payments")],
                         ["applied", "applied"])

    def test_payment_can_target_an_existing_invoice_without_an_import(self):
        self.manifest.pop("invoices")
        payment = self.manifest["payments"][0]
        del payment["invoice_number"]
        payment["payload"]["invoice_id"] = INVOICE
        self.run_cli("--submit")
        self.request.assert_called_once()
        self.assertEqual(json.loads(self.request.call_args.args[0].data)["payload"], payment["payload"])

    def test_partial_failure_keeps_prior_receipts_and_status_refresh_only_reads_them(self):
        def fail_payment(req, timeout):
            if json.loads(req.data)["action"] == "record_payment":
                body = response({"code": "duplicate_payment", "message": TOKEN})
                raise HTTPError(ORIGIN, 409, TOKEN, {}, body)
            return self.receipt(req, timeout)

        self.request.side_effect = fail_payment
        error = self.run_cli("--submit", expected=1)
        self.assertIn("payments[0]", error)
        self.assertIn("HTTP 409 duplicate_payment", error)
        self.assertIn("1 of 2", error)
        self.manifest = self.failure_output
        self.assertEqual(self.manifest["mode"], "partial")
        self.assertEqual(self.manifest["invoices"][0]["proposal_id"], INVOICE)

        self.request.reset_mock()
        self.request.side_effect = [response({"id": INVOICE, "data": {"status": "applied",
            "inbox_task_id": INVOICE, "document_id": PAYMENT, "private": TOKEN}})]
        current = self.run_cli("--status")
        self.request.assert_called_once()
        req = self.request.call_args.args[0]
        self.assertEqual(req.full_url, ORIGIN + "/v1/proposals/" + INVOICE)
        self.assertEqual(req.get_method(), "GET")
        self.assertEqual(current["invoices"][0]["status"], "applied")
        self.assertEqual(current["invoices"][0]["document_number"], "INV-42")
        self.assertEqual(current["invoices"][0]["document_id"], PAYMENT)
        self.assertEqual(current["payments"][0]["status"], "no_receipt")

    def test_status_cannot_use_untrusted_paths_in_place_of_proposal_ids(self):
        self.manifest = {"mode": "submitted", "batch_id": "batch", "unmatched": 0,
                         "invoices": [{"proposal_id": "../accounts"}], "payments": []}
        self.run_cli("--status", expected=1)
        self.request.assert_not_called()

    def test_preflight_rejects_invalid_later_items_before_any_submission(self):
        for field, value in [("invoice_id", INVOICE), ("status", "completed"), ("amount", 75),
                             ("amount", "76"), ("currency", "EUR"), ("payment_date", "bad")]:
            with self.subTest(field=field), patch.dict(self.manifest["payments"][0]["payload"], {field: value}):
                self.run_cli("--submit", expected=1)
        self.manifest["payments"][0]["invoice_number"] = "unknown"
        self.run_cli("--submit", expected=1)
        self.manifest["invoices"].append(self.manifest["invoices"][0])
        self.assertIn("unique invoice", self.run_cli("--submit", expected=1))
        self.request.assert_not_called()

    def test_duplicate_json_fields_are_ambiguous(self):
        self.path.write_text('{"batch_id":"one","batch_id":"two"}')
        with self.assertRaisesRegex(proposals.Invalid, "Duplicate JSON field"):
            proposals.process(self.path, submit=True)
        self.request.assert_not_called()

    def test_rejects_path_escape_symlinks_bad_content_and_large_files(self):
        (self.path.parent / "alias.pdf").symlink_to(self.source)
        for filename in ("alias.pdf", "../outside.pdf", str(self.source), "deposits.png", "none.pdf"):
            with self.subTest(filename=filename), patch.dict(self.manifest["invoices"][0], file=filename):
                self.run_cli("--submit", expected=1)
        self.source.write_bytes(b"not a PDF")
        self.run_cli("--submit", expected=1)
        self.source.write_bytes(b"%PDF-" + b"x" * 5_000_000)
        self.run_cli("--submit", expected=1)
        self.request.assert_not_called()

    def test_only_https_or_local_origin_and_no_redirects(self):
        for url in ("http://books.example.test", "http://localhost.example.test", "https://host/v1",
                    "https://name:password@host", "https://host?x=1", "file:///tmp"):
            with self.subTest(url=url), patch.dict(os.environ, BACKFILL_PUBLIC_URL=url):
                self.run_cli("--submit", expected=1)
        self.build.assert_not_called()
        os.environ["BACKFILL_PUBLIC_URL"] = "http://127.0.0.1:4000"
        self.request.side_effect = HTTPError(ORIGIN, 302, TOKEN, {}, io.BytesIO(TOKEN.encode()))
        self.assertIn("HTTP 302", self.run_cli("--submit", expected=1))
        self.request.assert_called_once()
        handler = next(arg for arg in self.build.call_args.args if isinstance(arg, proposals.NoRedirect))
        self.assertIsNone(handler.redirect_request(None, None, 302, "", {}, ORIGIN))

    def test_catalog_paginates_and_returns_only_mapping_fields(self):
        def page(data, more=False):
            return response({"data": [{"id": INVOICE, "data": data}], "pagination": {"has_more": more}})

        self.request.side_effect = [
            page({"name": "Client", "email": "private@example.test"}, True),
            page({"name": "Other"}),
            page({"name": "Sales", "account_type": "revenue", "is_active": True, "balance": "999"}),
            page({"status": "approved", "total_amount": "75", "currency": "USD", "customer": {"name": "Client"}}),
            page({"status": "void"}),
        ]
        catalog = self.run_cli("--catalog", manifest=False)
        urls = [c.args[0].full_url for c in self.request.call_args_list]
        self.assertIn("page=2", urls[1])
        self.assertIn("status=open", urls[3])
        self.assertIn("status=partially_paid", urls[4])
        self.assertEqual(len(catalog["customers"]), 2)
        self.assertNotIn("email", catalog["customers"][0])
        self.assertNotIn("balance", catalog["accounts"][0])
        self.assertEqual([row["id"] for row in catalog["invoices"]], [INVOICE])

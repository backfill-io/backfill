#!/usr/bin/env python3
# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

"""Check a local manifest, submit it for human review or refresh saved receipts."""

import argparse
import base64
from datetime import date
from decimal import Decimal, localcontext
import hashlib
from http.client import HTTPException
import json
import os
from pathlib import Path
import re
import sys
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import build_opener, HTTPRedirectHandler, ProxyHandler, Request
from uuid import UUID


class Invalid(Exception):
    """A diagnostic safe to display without revealing secrets or file contents."""


def require(condition, message):
    if not condition:
        raise Invalid(message)


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def api_failure(error):
    # Never include raw upstream messages, submitted data or request headers.
    try:
        code = json.loads(error.read(8192)).get("code")
    except (ValueError, AttributeError, OSError, HTTPException):
        code = None
    known = ("duplicate_invoice", "duplicate_payment", "invalid_evidence", "invalid_payment",
             "invalid_proposal", "invalid_idempotency_key", "idempotency_key_conflict",
             "idempotency_key_in_progress", "forbidden", "unauthorized", "not_found", "rate_limited")
    return f"Backfill returned HTTP {error.code}" + (f" {code}." if code in known else ".")


class Client:
    def __init__(self):
        self.origin = os.environ.get("BACKFILL_PUBLIC_URL", "").rstrip("/")
        self.token = os.environ.get("BACKFILL_API_TOKEN", "")
        try:
            url = urlsplit(self.origin)
            loopback = url.hostname in ("localhost", "127.0.0.1", "::1")
            require(url.hostname and url.username is None and url.port != 0
                    and not (url.path or url.query or url.fragment)
                    and re.fullmatch(r"[!-~]+", self.origin) and "\\" not in self.origin
                    and (url.scheme == "https" or url.scheme == "http" and loopback),
                    "Set BACKFILL_PUBLIC_URL to an HTTPS origin or HTTP loopback origin.")
        except ValueError:
            raise Invalid("Invalid BACKFILL_PUBLIC_URL.") from None
        require(re.fullmatch(r"[!-~]+", self.token), "Set BACKFILL_API_TOKEN.")
        self.opener = build_opener(ProxyHandler({}), NoRedirect())

    def request(self, path, body=None):
        headers = {"Authorization": "Bearer " + self.token, "Accept": "application/json"}
        data = None
        if body is not None:
            data = json.dumps(body, sort_keys=True, separators=(",", ":")).encode()
            headers["Content-Type"] = "application/json"
            headers["Idempotency-Key"] = "proposal-" + hashlib.sha256(data).hexdigest()
        try:
            req = Request(self.origin + "/v1/" + path, data=data, headers=headers)
            with self.opener.open(req, timeout=60) as response:
                return json.load(response)
        except HTTPError as exc:
            with exc:
                raise Invalid(api_failure(exc)) from None
        except (OSError, HTTPException, ValueError):
            raise Invalid("Unable to read a valid response from Backfill.") from None

    def rows(self, resource, **filters):
        page = 1
        while True:
            query = urlencode(dict(filters, page=page, limit=100))
            response = self.request(resource + "?" + query)
            for row in response["data"]:
                yield row["id"], row["data"]
            if not response["pagination"]["has_more"]:
                return
            page += 1

    def catalog(self):
        return {
            "customers": [
                {"id": uid, "name": row["name"], "currency": row.get("currency")}
                for uid, row in self.rows("customers")
            ],
            "accounts": [
                {"id": uid, "name": row["name"], "code": row.get("code"),
                 "account_type": row["account_type"]}
                for uid, row in self.rows("accounts")
                if row["is_active"] and row["account_type"] in ("revenue", "asset")
            ],
            "invoices": [
                {"id": uid, "document_number": row.get("document_number"),
                 "customer_name": (row.get("customer") or {}).get("name"),
                 "document_date": row.get("document_date"), "currency": row["currency"],
                 "total_amount": row["total_amount"], "payment_status": status}
                for status in ("open", "partially_paid")
                for uid, row in self.rows("invoices", status=status)
                if row.get("status") == "approved"
            ],
        }


def fields(obj, required, optional=()):
    require(isinstance(obj, dict) and set(required) <= obj.keys() <= set(required).union(optional),
            "Missing or unexpected fields. Check the manifest format.")


def unique_fields(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "Duplicate JSON field. Use one value for each field.")
    return obj


def text(value, maximum):
    require(isinstance(value, str) and value.strip() and len(value) <= maximum
            and not re.search(r"[\x00-\x1f\x7f]", value), "Invalid or missing text.")


def identifier(value):
    try:
        if isinstance(value, str) and str(UUID(value)) == value.lower():
            return value
    except ValueError:
        pass
    raise Invalid("Expected a Backfill UUID.")


def day(value):
    try:
        if isinstance(value, str) and date.fromisoformat(value).isoformat() == value:
            return value
    except ValueError:
        pass
    raise Invalid("Use calendar dates in YYYY-MM-DD format.")


def amount(value):
    require(isinstance(value, str) and len(value) <= 24 and re.fullmatch(r"[0-9]+(\.[0-9]+)?", value)
            and Decimal(value) > 0, "Use positive decimal strings.")
    return Decimal(value)


def check_invoice(payload, invoices):
    fields(payload, ("customer_id", "document_number", "document_date", "due_date",
                     "currency", "total_amount", "lines"))
    number = payload["document_number"]
    text(number, 255)
    require(number == number.strip() and number.casefold() not in invoices,
            "Use a unique invoice number without surrounding spaces.")
    identifier(payload["customer_id"])
    require(day(payload["due_date"]) >= day(payload["document_date"]), "Due date precedes issue date.")
    lines = payload["lines"]
    require(isinstance(lines, list) and 1 <= len(lines) <= 1000, "Provide 1 to 1,000 invoice lines.")
    total = Decimal(0)
    for line in lines:
        fields(line, ("account_id", "description", "amount"), ("quantity", "unit_price"))
        identifier(line["account_id"])
        text(line["description"], 2000)
        value = amount(line["amount"])
        if "quantity" in line or "unit_price" in line:
            with localcontext() as ctx:
                ctx.prec = 48
                require(amount(line.get("quantity")) * amount(line.get("unit_price")) == value,
                        "Quantity times unit price must equal line amount.")
        total += value
    require(total == amount(payload["total_amount"]), "Invoice lines do not match the total.")
    invoices[number.casefold()] = payload


def check_payment(item, payload, invoices):
    fields(payload, ("deposit_account_id", "amount", "currency", "payment_date"), ("invoice_id", "reference"))
    identifier(payload["deposit_account_id"])
    day(payload["payment_date"])
    value = amount(payload["amount"])
    if "reference" in payload:
        text(payload["reference"], 255)
    require(("invoice_number" in item) != ("invoice_id" in payload),
            "Provide either invoice_number or payload.invoice_id.")
    if "invoice_number" in item:
        text(item["invoice_number"], 255)
        target = invoices.get(item["invoice_number"].casefold())
        require(target is not None, "Invoice number not found in this manifest.")
        require(target["currency"] == payload["currency"] and value <= amount(target["total_amount"]),
                "Payment does not match the invoice currency or exceeds the total.")
    else:
        identifier(payload["invoice_id"])


def evidence(root, filename, kind):
    text(filename, 4096)
    path = Path(filename)
    require(not path.is_absolute() and ".." not in path.parts and "\\" not in filename,
            "Evidence paths must stay inside the manifest directory.")
    source = root
    for part in path.parts:
        source = source / part
        require(not source.is_symlink(), "Evidence cannot use symlinks.")
    require(source.is_file() and len(source.name.encode()) <= 180, "Missing or invalid evidence file.")
    try:
        with source.open("rb") as file:
            data = file.read(5_000_001)
    except OSError:
        raise Invalid("Cannot read evidence file.") from None
    require(len(data) <= 5_000_000, "Evidence exceeds 5 MB.")
    ext = source.suffix.lower()
    if kind == "invoices" and ext == ".pdf" and data.startswith(b"%PDF-"):
        mime = "application/pdf"
    elif kind == "payments" and ext == ".png" and data.startswith(b"\x89PNG\r\n\x1a\n"):
        mime = "image/png"
    elif kind == "payments" and ext in (".jpg", ".jpeg") and data.startswith(b"\xff\xd8\xff"):
        mime = "image/jpeg"
    else:
        raise Invalid("Expected an invoice PDF or a PNG/JPEG payment screenshot.")
    return source.name, mime, data


def receipt(response, expected_id=None):
    try:
        uid = identifier(response["id"])
        data = response["data"]
        require(expected_id is None or uid == expected_id, "Unexpected proposal ID.")
        require(data["status"] in ("pending_review", "applied", "dismissed"), "Invalid status.")
        # Submission-only and private agent keys receive null for these links.
        links = {key: identifier(data[key]) if data[key] is not None else None
                 for key in ("inbox_task_id", "document_id")}
        return {"proposal_id": uid, "status": data["status"], **links}
    except (KeyError, TypeError):
        raise Invalid("Invalid proposal receipt.") from None


def refresh(path):
    saved = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_fields)
    require(isinstance(saved, dict) and saved.get("mode") in ("submitted", "partial", "status"),
            "Use a saved --submit receipt file with --status.")
    text(saved["batch_id"], 120)
    require(isinstance(saved["unmatched"], int), "Expected an unmatched item count.")
    client = Client()
    output = {"mode": "status", "batch_id": saved["batch_id"], "invoices": [], "payments": [],
              "unmatched": saved["unmatched"]}
    for kind in ("invoices", "payments"):
        for index, row in enumerate(saved[kind]):
            try:
                if "proposal_id" in row:
                    uid = identifier(row["proposal_id"])
                    current = receipt(client.request("proposals/" + uid), uid)
                else:
                    current = {"status": "no_receipt"}
                for key in ("document_number", "invoice_number", "invoice_id", "total_amount", "amount", "currency"):
                    if isinstance(row.get(key), str):
                        current[key] = row[key]
                output[kind].append(current)
            except Invalid as exc:
                raise Invalid(f"{kind}[{index}] {exc}") from None
    return output


def process(path, submit):
    manifest = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_fields)
    fields(manifest, ("batch_id",), ("invoices", "payments", "unmatched"))
    text(manifest["batch_id"], 120)
    for kind in ("invoices", "payments", "unmatched"):
        require(isinstance(manifest.setdefault(kind, []), list), f"{kind} must be a list.")
    result = {"mode": "submitted" if submit else "dry_run", "batch_id": manifest["batch_id"],
              "invoices": [], "payments": [], "unmatched": len(manifest["unmatched"])}
    root = path.resolve().parent
    invoices = {}
    # Preflight the entire folder before any write. Keep only hashes in memory between files.
    plan = []
    for kind in ("invoices", "payments"):
        for index, item in enumerate(manifest[kind]):
            try:
                fields(item, ("file", "payload"), ("invoice_number",) if kind == "payments" else ())
                payload = item["payload"]
                if kind == "invoices":
                    check_invoice(payload, invoices)
                    summary = {key: payload[key] for key in ("document_number", "total_amount", "currency")}
                else:
                    check_payment(item, payload, invoices)
                    summary = {key: payload[key] for key in ("amount", "currency")}
                    if "invoice_number" in item:
                        summary["invoice_number"] = item["invoice_number"]
                    else:
                        summary["invoice_id"] = payload["invoice_id"]
                require(isinstance(payload["currency"], str) and re.fullmatch("[A-Z]{3}", payload["currency"]),
                        "Use a three-letter currency code.")
                _, _, data = evidence(root, item["file"], kind)
                digest = hashlib.sha256(data).digest()
                plan.append((kind, index, item, digest))
                result[kind].append(summary)
            except Invalid as exc:
                raise Invalid(f"{kind}[{index}] {exc}") from None

    if submit and plan:
        send(Client(), root, plan, result)
    return result


def send(client, root, plan, result):
    links = {}
    for completed, (kind, index, item, digest) in enumerate(plan):
        try:
            name, mime, data = evidence(root, item["file"], kind)
            require(hashlib.sha256(data).digest() == digest, "Evidence changed during submission.")
            payload = item["payload"].copy()
            if "invoice_number" in item:
                payload["invoice_proposal_id"] = links[item["invoice_number"].casefold()]
            body = {
                "action": "import_invoice" if kind == "invoices" else "record_payment",
                "batch_id": result["batch_id"],
                "payload": payload,
                "evidence": [{"filename": name, "content_type": mime,
                              "base64_content": base64.b64encode(data).decode("ascii")}],
            }
            row = receipt(client.request("proposals", body))
            if kind == "invoices":
                links[payload["document_number"].casefold()] = row["proposal_id"]
            result[kind][index].update(row)
        except Invalid as exc:
            result.update(mode="partial", error=f"{kind}[{index}] {exc} Received {completed} of {len(plan)} receipts.")
            break


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("path", type=Path, nargs="?", help="manifest or saved receipts JSON")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--submit", action="store_true", help="submit checked items for review")
    mode.add_argument("--catalog", action="store_true", help="list customer, account and open invoice IDs")
    mode.add_argument("--status", action="store_true", help="refresh a saved --submit receipt file")
    args = parser.parse_args(argv)
    if bool(args.path) == args.catalog:
        parser.error("Provide a JSON path or use --catalog alone.")
    try:
        if args.catalog:
            output = Client().catalog()
        elif args.status:
            output = refresh(args.path)
        else:
            output = process(args.path, args.submit)
        print(json.dumps(output, indent=2))
        if "error" in output:
            raise Invalid(output["error"])
    except Invalid as exc:
        print(exc, file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError):
        print("Check the manifest, local files and Backfill response format.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

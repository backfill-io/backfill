# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

"""Fault-injection tests for durable operator transitions; containers are qualified separately."""

import copy
from contextlib import ExitStack, redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ops"))
import backfill

IMAGE = "ghcr.io/backfill-io/backfill@sha256:" + "a" * 64
TARGET_IMAGE = "ghcr.io/backfill-io/backfill@sha256:" + "b" * 64
CONTENT = "sha256:" + "c" * 64
TARGET_CONTENT = "sha256:" + "d" * 64


def compose_recipe(image, db_image="postgres:18.7-bookworm", db_target="/var/lib/postgresql"):
    environment = {"STORAGE_BACKEND": "local", "DATABASE_URL": "ecto://backfill_app@db/backfill"}
    return {"name": "existing-installation", "services": {
        "app": {"image": image, "environment": environment,
                "volumes": [{"type": "volume", "source": "files", "target": "/data"}]},
        "maintenance": {"image": image, "environment": {"DATABASE_URL": "ecto://postgres@db/backfill"}},
        "db": {"image": db_image, "volumes": [{"type": "volume", "source": "database", "target": db_target}]},
    }}


class ArchiveAndStateTests(unittest.TestCase):
    def test_first_upgrade_rechecks_the_source_image_before_adoption(self):
        with tempfile.TemporaryDirectory() as temporary:
            install = backfill.Installation(temporary)
            active = {"directory": temporary, "image": IMAGE}
            config = {"services": {"app": {"image": TARGET_IMAGE}, "maintenance": {"image": TARGET_IMAGE}, "db": {}}}
            with patch.object(install, "configuration", return_value=config):
                with self.assertRaisesRegex(backfill.MaintenanceError, "differs from the recorded source"):
                    install.supported(active)

    def test_postgres_release_images_require_the_matching_named_volume_layout(self):
        current = "/var/lib/postgresql"
        legacy = "/var/lib/postgresql/data"
        with tempfile.TemporaryDirectory() as temporary:
            install = backfill.Installation(temporary)
            active = {"directory": temporary, "image": IMAGE}
            with patch.object(install, "configuration") as configuration, \
                 patch.object(install, "compose", return_value=subprocess.CompletedProcess([], 0, "", "")):
                for image, target, wrong_target in (
                    ("postgres:18.7-bookworm", current, legacy),
                    ("postgres:16.16-bookworm", legacy, current),
                ):
                    with self.subTest(image=image):
                        config = compose_recipe(IMAGE, image, target)
                        configuration.return_value = config
                        self.assertEqual(install.supported(active), config)
                        configuration.return_value = compose_recipe(IMAGE, image, wrong_target)
                        with self.assertRaisesRegex(backfill.MaintenanceError, "db must use the supplied local named volume"):
                            install.supported(active)
                for image in ("postgres:17.12-bookworm", "postgres:18", "postgres:latest"):
                    with self.subTest(image=image):
                        configuration.return_value = compose_recipe(IMAGE, image)
                        with self.assertRaisesRegex(backfill.MaintenanceError, "separate maintenance procedure"):
                            install.supported(active)

    def test_pool_and_smtp_transition_limits(self):
        def recipe(image, **changes):
            env = {"POOL_SIZE": "5", **changes}
            return {"name": "books", "x-app-environment": env.copy(),
                    "services": {"app": {"image": image, "environment": env.copy()},
                                 "maintenance": {"image": image, "environment": env.copy()},
                                 "db": {"image": "postgres:16.16-bookworm"}}}

        smtp = dict.fromkeys(("SMTP_HOST", "SMTP_USERNAME", "SMTP_PASSWORD", "SMTP_SECURITY", "SMTP_PORT"), "")
        for pool in ("5", "10"):
            self.assertTrue(backfill.compatible_recipes(
                recipe(IMAGE), recipe(TARGET_IMAGE, **smtp, POOL_SIZE=pool)))
        for key, value in (("SMTP_HOST", "new-relay"), ("POOL_SIZE", "20"), ("SECRET_KEY_BASE", "changed")):
            candidate = recipe(TARGET_IMAGE, **{**smtp, "POOL_SIZE": "10", key: value})
            self.assertFalse(backfill.compatible_recipes(recipe(IMAGE), candidate))
        candidate = recipe(TARGET_IMAGE, **smtp, POOL_SIZE="10")
        candidate["services"]["maintenance"]["environment"]["POOL_SIZE"] = "5"
        self.assertFalse(backfill.compatible_recipes(recipe(IMAGE), candidate))
        candidate = recipe(TARGET_IMAGE, **smtp, POOL_SIZE="10")
        candidate["services"]["db"]["image"] = "postgres:17"
        self.assertFalse(backfill.compatible_recipes(recipe(IMAGE), candidate))
        self.assertFalse(backfill.compatible_recipes(
            recipe(IMAGE, **smtp, POOL_SIZE="5"), recipe(TARGET_IMAGE, **smtp, POOL_SIZE="10")))

    def test_atomic_state_has_private_permissions_and_can_be_reloaded(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            install = backfill.Installation(root)
            install.state = {"format_version": 1, "active": {"engine": "docker"}, "phase": "migrating"}
            install.save()
            self.assertEqual(install.state, backfill.Installation(root).state)
            self.assertEqual(install.state_path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(list(install.private.glob(".writing-*")), [])

    def test_unknown_state_version_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / ".backfill/state.json"
            backfill.atomic_write(state, json.dumps({"format_version": 99}))
            with self.assertRaisesRegex(backfill.MaintenanceError, "Unsupported installation state"):
                backfill.Installation(temporary)

    def test_lock_excludes_another_maintenance_command(self):
        with tempfile.TemporaryDirectory() as temporary:
            first, second = backfill.Installation(temporary), backfill.Installation(temporary)
            with first.lock(), self.assertRaisesRegex(backfill.MaintenanceError, "Another maintenance"):
                with second.lock():
                    self.fail("Concurrent maintenance was admitted")

    def test_lock_reloads_state_written_since_the_command_started(self):
        with tempfile.TemporaryDirectory() as temporary:
            first = backfill.Installation(temporary)
            second = backfill.Installation(temporary)
            second.state = {"format_version": 1, "active": {"engine": "docker"}, "phase": "migrating"}
            second.save()
            with first.lock():
                self.assertEqual(first.state["phase"], "migrating")

    def test_archive_rejects_traversal_links_and_duplicate_files(self):
        for attack in ("traversal", "absolute", "symlink", "hardlink", "duplicate"):
            with self.subTest(attack=attack), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                archive = root / "archive.tar"
                with tarfile.open(archive, "w") as bundle:
                    entry = tarfile.TarInfo({"traversal": "../outside", "absolute": "/outside"}.get(attack, "file"))
                    if attack in {"symlink", "hardlink"}:
                        entry.type = tarfile.SYMTYPE if attack == "symlink" else tarfile.LNKTYPE
                        entry.linkname = "../outside"
                        bundle.addfile(entry)
                    else:
                        entry.size = 3
                        bundle.addfile(entry, io.BytesIO(b"one"))
                        if attack == "duplicate":
                            bundle.addfile(entry, io.BytesIO(b"two"))
                with self.assertRaises(backfill.MaintenanceError):
                    backfill.extract_archive(archive, root / "staged")
                self.assertFalse((root / "outside").exists())

    def test_image_replacement_preserves_secrets_and_rejects_ambiguous_configuration(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / ".env"
            original = f"SECRET_KEY_BASE=keep-secret\nBACKFILL_IMAGE={IMAGE}\nPORT=4000\n"
            path.write_text(original)
            backfill.replace_image(root, TARGET_IMAGE)
            self.assertEqual(path.read_text(), original.replace(IMAGE, TARGET_IMAGE))
            path.write_text(original + f"BACKFILL_IMAGE={IMAGE}\n")
            with self.assertRaisesRegex(backfill.MaintenanceError, "exactly one"):
                backfill.replace_image(root, TARGET_IMAGE)

    def test_missing_published_release_has_an_actionable_error_without_staging_files(self):
        for version, message in ((None, "No published stable Backfill release"), ("0.2.0", "No published Backfill 0.2.0 release")):
            with self.subTest(version=version), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                error = HTTPError("https://api.github.com/releases/latest", 404, "Not Found", {}, io.BytesIO())
                self.addCleanup(error.close)
                with patch.dict(os.environ, {"BACKFILL_RELEASE_DIR": ""}), \
                     patch.object(backfill, "fetch", side_effect=error), \
                     patch.object(backfill, "extract_archive") as extract:
                    with self.assertRaisesRegex(backfill.MaintenanceError, message):
                        backfill.Installation(root).release(version, root)
                    extract.assert_not_called()
                    self.assertEqual(list(root.iterdir()), [])

    def test_release_service_errors_are_not_misreported_as_no_published_release(self):
        with tempfile.TemporaryDirectory() as temporary:
            error = HTTPError("https://api.github.com/releases/latest", 503, "Unavailable", {}, io.BytesIO())
            self.addCleanup(error.close)
            with patch.dict(os.environ, {"BACKFILL_RELEASE_DIR": ""}), patch.object(backfill, "fetch", side_effect=error):
                with self.assertRaises(HTTPError) as raised:
                    backfill.Installation(temporary).release(None, temporary)
                self.assertIs(raised.exception, error)

    def test_compose_ignores_shell_overrides_for_whitespace_and_export_dotenv_assignments(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / ".env").write_text(
                "  export BACKFILL_IMAGE = installed-image\n"
                " SECRET_KEY_BASE = persistent-secret\n"
                "export POSTGRES_PASSWORD=database-secret\n"
            )
            active = {"directory": str(root), "engine": "docker", "project": "recorded-project"}
            shell = {"BACKFILL_IMAGE": "wrong-image", "SECRET_KEY_BASE": "wrong-secret",
                     "POSTGRES_PASSWORD": "wrong-password", "COMPOSE_FILE": "wrong.yml",
                     "COMPOSE_PROFILES": "unexpected", "COMPOSE_PROJECT_NAME": "wrong-project",
                     "UNRELATED_VARIABLE": "retain"}
            with patch.dict(os.environ, shell, clear=True), patch.object(backfill, "command") as command:
                backfill.Installation(root).compose(active, "config")
                environment = command.call_args.kwargs["env"]
                for name in shell.keys() - {"UNRELATED_VARIABLE"}:
                    self.assertNotIn(name, environment)
                self.assertEqual(environment["UNRELATED_VARIABLE"], "retain")
                args = command.call_args.args[0]
                self.assertEqual(args[args.index("--project-name") + 1], "recorded-project")
                self.assertEqual(args[args.index("--env-file") + 1], root / ".env")
                self.assertEqual(os.environ["SECRET_KEY_BASE"], "wrong-secret")

    def test_status_never_advertises_an_older_checkpoint_during_an_interrupted_upgrade(self):
        with tempfile.TemporaryDirectory() as temporary:
            install = backfill.Installation(temporary)
            active = {"directory": temporary, "engine": "docker", "version": "0.2.0"}
            old = {"created_at": "older-checkpoint", "source": {"version": "0.1.0"}}
            current = {"created_at": "current-checkpoint", "source": {"version": "0.2.0"}}
            install.state = {"active": active, "phase": "failed", "checkpoint": old,
                             "start_attempted": False, "operation": None}
            for operation, expected in ((None, old), ({"checkpoint": None}, None), ({"checkpoint": current}, current)):
                with self.subTest(operation=operation):
                    install.state["operation"] = operation
                    output = io.StringIO()
                    with patch.object(install, "compose", return_value=subprocess.CompletedProcess([], 0, "", "")), redirect_stdout(output):
                        install.status(as_json=True)
                    result = json.loads(output.getvalue())
                    self.assertEqual(result["checkpoint"], expected)
                    self.assertEqual(result["phase"], "failed")
                    self.assertFalse(result["running"])

    def test_corrupt_download_rejected_before_extraction(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            release = root / "release"
            release.mkdir()
            (release / "backfill-ops.tar.gz").write_bytes(b"truncated")
            manifest = {"format_version": 1, "version": "0.2.0", "git_revision": "e" * 40,
                        "image": TARGET_IMAGE, "release_digest": TARGET_CONTENT,
                        "ops_sha256": "f" * 64, "platforms": ["linux/amd64"], "upgrade_from": []}
            (release / "release.json").write_text(json.dumps(manifest))
            stage = root / "stage"
            stage.mkdir()
            with patch.dict(os.environ, {"BACKFILL_RELEASE_DIR": str(release)}), \
                 patch.object(backfill, "extract_archive") as extract:
                with self.assertRaisesRegex(backfill.MaintenanceError, "checksum"):
                    backfill.Installation(root).release("0.2.0", stage)
                extract.assert_not_called()


class VersionCommandTests(unittest.TestCase):
    def test_launcher_reports_the_active_release_after_upgrade_or_rollback(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name in ("backfill", "backfill.py", "release_contract.py"):
                (root / name).write_bytes(Path(backfill.__file__).with_name(name).read_bytes())
            (root / "VERSION").write_text("0.2.0\n")

            def version():
                return subprocess.check_output(["bash", root / "backfill", "version"], text=True).strip()

            self.assertEqual(version(), "0.2.0")
            install = backfill.Installation(root)
            for active in ("0.3.0-rc.1", "0.2.0"):
                install.state = {"format_version": 1, "active": {"version": active, "engine": "docker"}}
                install.save()
                self.assertEqual(version(), active)

    def test_custom_image_reads_the_running_app_version(self):
        with tempfile.TemporaryDirectory() as temporary:
            install = backfill.Installation(temporary)
            active = {"version": "unknown"}
            install.state = {"active": active}
            with patch.object(install, "compose") as compose:
                compose.return_value = subprocess.CompletedProcess([], 0, "0.4.0\n", "")
                self.assertEqual(install.version(), "0.4.0")
                compose.assert_called_once_with(active, "exec", "-T", "app", "cat", "/app/VERSION",
                                                capture=True, check=False)
                compose.return_value = subprocess.CompletedProcess([], 1, "", "")
                with self.assertRaisesRegex(backfill.MaintenanceError, "No recorded version"):
                    install.version()


class DemoCommandTests(unittest.TestCase):
    def test_runs_in_saved_app_and_encodes_owner_as_data(self):
        with tempfile.TemporaryDirectory() as temporary:
            install = backfill.Installation(temporary)
            active = {"engine": "podman", "project": "saved-project", "directory": temporary}
            install.state = {"phase": "ready", "active": active}
            email = 'owner#{raise("interpolation")}@example.com'
            result = subprocess.CompletedProcess([], 0, ":created\n", "")
            with patch.object(install, "compose", return_value=result) as compose, redirect_stdout(io.StringIO()):
                install.demo(email)
            arguments = compose.call_args.args
            self.assertEqual(arguments[:-1], (active, "exec", "-T", "app", "bin/backfill", "rpc"))
            self.assertNotIn(email, arguments[-1])
            self.assertIn("Base.decode64!", arguments[-1])

    def test_refuses_during_recovery(self):
        with tempfile.TemporaryDirectory() as temporary:
            install = backfill.Installation(temporary)
            install.state = {"phase": "restoring"}
            with patch.object(install, "compose") as compose, self.assertRaises(backfill.MaintenanceError):
                install.demo(None)
            compose.assert_not_called()


class OwnerCommandTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.password = self.root / "owner-password"
        self.password.write_bytes(b"synthetic-private-password\n")
        self.password.chmod(0o600)
        self.record = self.root / "rpc-record.json"
        (self.root / "bin").mkdir()
        rpc = self.root / "bin/backfill"
        rpc.write_text('''#!/usr/bin/env python3
import hashlib, json, os, pathlib, re, sys
assert sys.argv[1] == "rpc"
expression = sys.argv[2]
match = re.search(r'password_file: "(/tmp/backfill-owner\\.[A-Za-z0-9]+)"\\)$', expression)
assert match, expression
password = pathlib.Path(match.group(1))
record = {"expression": expression, "path": str(password),
          "mode": password.stat().st_mode & 0o777,
          "sha256": hashlib.sha256(password.read_bytes()).hexdigest()}
pathlib.Path(os.environ["OWNER_TEST_RECORD"]).write_text(json.dumps(record))
sys.exit(int(os.environ.get("OWNER_TEST_EXIT", "0")))
''')
        rpc.chmod(0o700)
        self.install = backfill.Installation(self.root)
        self.calls = []
        self.real_run = subprocess.run

    def saved_installation(self, directory, project, phase="ready", engine="docker"):
        active = self.root / ".backfill" / directory
        active.mkdir(parents=True)
        (active / ".env").write_text("BACKFILL_IMAGE=installed-image\nSECRET_KEY_BASE=saved-key\n")
        (active / "docker-compose.prod.yml").write_text("services: {}\n")
        self.install.state = {
            "format_version": 1, "phase": phase, "operation": None, "checkpoint": None,
            "active": {"directory": str(active), "engine": engine, "project": project,
                       "version": "0.2.0"},
        }
        self.install.save()
        return active

    def run_container_shell(self, args, **kwargs):
        # Exercise the shipped shell, password stdin and EXIT trap without Docker
        # or Elixir. Only the final RPC executable is a synthetic stand-in.
        self.calls.append((args, kwargs["env"]))
        start = args.index("sh")
        environment = dict(kwargs["env"], OWNER_TEST_RECORD=str(self.record))
        return self.real_run(args[start:], cwd=self.root, **dict(kwargs, env=environment))

    def test_cli_uses_saved_project_and_environment_after_upgrade_and_rollback(self):
        for directory, project, engine in (("installations/20261009-upgrade", "original-books", "docker"),
                                           ("restores/restored-id", "original-books-restore-restored-id", "podman")):
            with self.subTest(directory=directory):
                active = self.saved_installation(directory, project, engine=engine)
                argv = ["backfill", "owner", "recover", "--email", "owner@example.com",
                        "--password-file", str(self.password)]
                shell = {"BACKFILL_HOME": str(self.root), "COMPOSE_PROJECT_NAME": "wrong-project",
                         "SECRET_KEY_BASE": "wrong-key", "BACKFILL_IMAGE": "wrong-image"}
                output = io.StringIO()
                with patch.dict(os.environ, shell), patch.object(sys, "argv", argv), \
                     patch.object(backfill.subprocess, "run", side_effect=self.run_container_shell), \
                     redirect_stdout(output):
                    backfill.main()
                args, environment = self.calls[-1]
                self.assertEqual(args[0], engine)
                self.assertEqual(args[args.index("--project-name") + 1], project)
                self.assertEqual(args[args.index("--env-file") + 1], str(active / ".env"))
                self.assertEqual(args[args.index("-f") + 1], str(active / "docker-compose.prod.yml"))
                for name in ("COMPOSE_PROJECT_NAME", "SECRET_KEY_BASE", "BACKFILL_IMAGE"):
                    self.assertNotIn(name, environment)
                record = json.loads(self.record.read_text())
                self.assertEqual(record["mode"], 0o600)
                self.assertEqual(record["sha256"], hashlib.sha256(self.password.read_bytes()).hexdigest())
                self.assertIn("reset_totp?: false", record["expression"])
                self.assertFalse(Path(record["path"]).exists())
                self.assertNotIn(self.password.read_text().strip(), repr(args) + output.getvalue())
                self.assertTrue(self.password.exists())

    def test_bootstrap_encodes_literal_options_and_removes_password_after_rpc_failure(self):
        self.saved_installation("installations/upgrade", "original-books")
        company = 'My "Books" #{ordinary text}'
        with patch.dict(os.environ, {"OWNER_TEST_EXIT": "17"}), \
             patch.object(backfill.subprocess, "run", side_effect=self.run_container_shell):
            with self.assertRaisesRegex(backfill.MaintenanceError, "exit 17"):
                self.install.owner("bootstrap", "owner@example.com", self.password, company_name=company)
        record = json.loads(self.record.read_text())
        self.assertIn("owner_bootstrap(", record["expression"])
        self.assertNotIn(company, record["expression"])
        self.assertFalse(Path(record["path"]).exists())

    def test_second_factor_reset_is_explicit_and_not_inherited_from_server_environment(self):
        self.saved_installation("installations/upgrade", "original-books")
        with patch.dict(os.environ, {"BACKFILL_OPERATOR_RESET_TOTP": "true"}), \
             patch.object(backfill.subprocess, "run", side_effect=self.run_container_shell), \
             redirect_stdout(io.StringIO()):
            for reset in (False, True):
                self.install.owner("recover", "owner@example.com", self.password, reset_totp=reset)
                expression = json.loads(self.record.read_text())["expression"]
                self.assertIn("reset_totp?: " + str(reset).lower(), expression)

    def test_incomplete_or_stopped_restore_and_public_password_file_are_rejected_before_exec(self):
        for phase in ("failed", "restored"):
            self.saved_installation("installations/" + phase, "original-books", phase=phase)
            with patch.object(backfill, "command") as command:
                with self.assertRaisesRegex(backfill.MaintenanceError, "explicitly start"):
                    self.install.owner("recover", "owner@example.com", self.password)
                command.assert_not_called()
        self.install.state["phase"] = "ready"
        self.password.chmod(0o644)
        with patch.object(backfill, "command") as command:
            with self.assertRaisesRegex(backfill.MaintenanceError, "mode 0600 or 0400"):
                self.install.owner("recover", "owner@example.com", self.password)
            command.assert_not_called()

    def test_human_status_identifies_saved_project_engine_and_configuration(self):
        active = self.saved_installation("restores/restored-id", "original-books-restore-restored-id")
        output = io.StringIO()
        with patch.object(self.install, "compose", return_value=subprocess.CompletedProcess([], 0, "", "")), \
             redirect_stdout(output):
            self.install.status()
        self.assertIn("Compose project: original-books-restore-restored-id (docker)", output.getvalue())
        self.assertIn(f"Configuration: {active}/.env", output.getvalue())

    def test_owner_launcher_uses_original_tools_when_cached_upgrade_tools_are_older(self):
        launcher = self.root / "backfill"
        launcher.write_bytes((Path(backfill.__file__).parent / "backfill").read_bytes())
        (self.root / "backfill.py").write_text('print("original owner tooling")\n')
        cached = self.root / ".backfill/releases/older"
        cached.mkdir(parents=True)
        (cached / "backfill.py").write_text('raise SystemExit("older tooling has no owner command")\n')
        (self.root / ".backfill/runtime").write_text(str(cached) + "\n")
        result = self.real_run(["bash", str(launcher), "owner", "--help"],
                               check=True, capture_output=True, text=True)
        self.assertEqual(result.stdout.strip(), "original owner tooling")


class UpgradeTransitionsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name) / "installation"
        self.root.mkdir()
        self.bundle = Path(self.temporary.name) / "candidate-ops"
        self.bundle.mkdir()
        for directory, version in ((self.root, "0.1.0"), (self.bundle, "0.2.0")):
            for name in backfill.OPS_FILES:
                (directory / name).write_text(version + "\n" if name == "VERSION" else f"reviewed {name}\n")
        (self.root / ".env").write_text(f"BACKFILL_IMAGE={IMAGE}\nSECRET_KEY_BASE=persistent-secret\n")
        self.install = backfill.Installation(self.root)
        self.source = {"directory": str(self.root), "bundle": str(self.root), "engine": "docker",
                       "project": "existing-installation", "version": "0.1.0", "image": IMAGE,
                       "release_digest": CONTENT}
        self.manifest = {"format_version": 1, "version": "0.2.0", "git_revision": "e" * 40,
                         "image": TARGET_IMAGE, "release_digest": TARGET_CONTENT,
                         "ops_sha256": "f" * 64, "platforms": ["linux/amd64"],
                         "upgrade_from": [{key: self.source[key] for key in ("version", "image", "release_digest")}]}
        self.events = []
        self.saved = []
        self.fail_migration = False
        self.fail_readiness = False
        self.fail_backup = False
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(redirect_stdout(io.StringIO()))
        self.stack.enter_context(redirect_stderr(io.StringIO()))
        self.stack.enter_context(patch.dict(os.environ, {"CONTAINER_ENGINE": "docker"}))
        self.stack.enter_context(patch.object(self.install, "active", side_effect=lambda: self.install.state["active"] if self.install.state else self.source))
        self.stack.enter_context(patch.object(self.install, "supported", side_effect=self.configuration))
        self.stack.enter_context(patch.object(self.install, "configuration", side_effect=self.configuration))
        self.stack.enter_context(patch.object(self.install, "release", return_value=(self.manifest, self.bundle)))
        self.stack.enter_context(patch.object(self.install, "identity", side_effect=self.identity))
        self.space = self.stack.enter_context(patch.object(self.install, "space", return_value=1024))
        self.stop = self.stack.enter_context(patch.object(self.install, "stop", side_effect=lambda active: self.events.append(("stop", active["project"]))))
        self.stack.enter_context(patch.object(self.install, "start", side_effect=self.start))
        self.stack.enter_context(patch.object(self.install, "preflight", side_effect=lambda active: self.events.append(("preflight", active["project"]))))
        self.stack.enter_context(patch.object(self.install, "compose", side_effect=self.compose))
        self.stack.enter_context(patch.object(self.install, "report", return_value={"account_id": "uncoded-account-uuid", "debits": "2400", "credits": "2400"}))
        self.stack.enter_context(patch.object(self.install, "recovery", side_effect=self.recovery))
        self.stack.enter_context(patch.object(backfill, "command", side_effect=self.command))
        self.stack.enter_context(patch.object(backfill.shutil, "which", return_value="/usr/bin/tool"))
        real_save = self.install.save
        def save():
            self.saved.append(copy.deepcopy(self.install.state))
            real_save()
        self.stack.enter_context(patch.object(self.install, "save", side_effect=save))

    def configuration(self, active):
        return compose_recipe(active["image"])

    def identity(self, active):
        return (active["image"], TARGET_CONTENT if active["image"] == TARGET_IMAGE else CONTENT)

    def command(self, args, **_kwargs):
        if str(args[0]) == "age-keygen" and "-o" in args:
            Path(args[-1]).write_text("private age identity")
        return subprocess.CompletedProcess(args, 0, "age1recipient\n", "")

    def compose(self, active, *args, **_kwargs):
        if "Backfill.Release.migrate()" in args:
            persisted = json.loads(self.install.state_path.read_text())
            self.assertEqual(persisted["phase"], "migrating")
            self.assertIsNotNone(persisted["checkpoint"])
            self.assertFalse(persisted["start_attempted"])
            self.events.append(("migrate", active["project"]))
            if self.fail_migration:
                raise backfill.MaintenanceError("Synthetic migration failure")
        return subprocess.CompletedProcess(args, 0, "", "")

    def start(self, active):
        persisted = json.loads(self.install.state_path.read_text())
        self.events.append(("start", active["image"]))
        if active["image"] == TARGET_IMAGE:
            self.assertTrue(persisted["start_attempted"])
            self.assertEqual(persisted["phase"], "starting")
            if self.fail_readiness:
                raise backfill.MaintenanceError("Synthetic readiness timeout")

    def recovery(self, action, active, *args, **_kwargs):
        self.events.append((action, active["project"]))
        if action == "backup":
            if self.fail_backup:
                raise backfill.MaintenanceError("Synthetic backup failure")
            Path(args[0]).write_bytes(b"complete encrypted checkpoint")
        elif action == "restore":
            directory = Path(active["directory"])
            (directory / ".env").write_text((self.root / ".env").read_text())
            (directory / "docker-compose.prod.yml").write_text("restored recipe")

    def test_success_keeps_project_and_secrets_and_persists_checkpoint_before_migration(self):
        self.install.upgrade("0.2.0")
        state = self.install.state
        self.assertEqual(state["phase"], "ready")
        self.assertEqual(state["active"]["project"], "existing-installation")
        self.assertEqual(state["active"]["image"], TARGET_IMAGE)
        self.assertIn("SECRET_KEY_BASE=persistent-secret", (Path(state["active"]["directory"]) / ".env").read_text())
        self.assertTrue(Path(state["checkpoint"]["backup"]).is_file())
        self.assertEqual([entry[0] for entry in self.events][:4], ["preflight", "stop", "backup", "verify"])
        phases = [state["phase"] for state in self.saved]
        self.assertLess(phases.index("backed_up"), phases.index("migrating"))
        self.assertLess(phases.index("starting"), phases.index("ready", phases.index("starting")))

    def test_legacy_tag_is_pinned_in_checkpoint_configuration_without_changing_original_env(self):
        legacy_tag = "ghcr.io/backfill-io/backfill:legacy-reviewed-image"
        self.source["image"] = legacy_tag
        original_env = f"BACKFILL_IMAGE={legacy_tag}\nSECRET_KEY_BASE=persistent-secret\n"
        (self.root / ".env").write_text(original_env)
        original_recovery = self.recovery
        backup_sources = []
        def inspect_backup(action, active, *args, **kwargs):
            if action == "backup":
                configuration = (Path(active["directory"]) / ".env").read_text()
                self.assertIn(f"BACKFILL_IMAGE={IMAGE}\n", configuration)
                self.assertNotIn(legacy_tag, configuration)
                self.assertEqual(active["project"], "existing-installation")
                backup_sources.append(copy.deepcopy(active))
            return original_recovery(action, active, *args, **kwargs)
        def immutable_identity(active):
            return (TARGET_IMAGE, TARGET_CONTENT) if active["image"] == TARGET_IMAGE else (IMAGE, CONTENT)
        with patch.object(self.install, "identity", side_effect=immutable_identity), \
             patch.object(self.install, "recovery", side_effect=inspect_backup):
            self.install.upgrade("0.2.0")
        self.assertEqual(len(backup_sources), 1)
        self.assertNotEqual(backup_sources[0]["directory"], str(self.root))
        self.assertEqual((self.root / ".env").read_text(), original_env)
        self.assertEqual(self.install.state["checkpoint"]["source"]["image"], IMAGE)

    def test_migration_failure_restores_fresh_project_then_returns_failure(self):
        self.fail_migration = True
        with self.assertRaisesRegex(backfill.MaintenanceError, "Synthetic migration failure"):
            self.install.upgrade("0.2.0")
        state = self.install.state
        self.assertEqual(state["phase"], "ready")
        self.assertEqual(state["active"]["image"], IMAGE)
        self.assertNotEqual(state["active"]["project"], "existing-installation")
        self.assertEqual(state["rescues"][0]["project"], "existing-installation")
        self.assertTrue(any(event[0] == "restore" for event in self.events))
        self.assertNotIn(("start", TARGET_IMAGE), self.events)

    def test_failed_readiness_keeps_checkpoint_and_never_automatically_restores(self):
        self.fail_readiness = True
        with self.assertRaisesRegex(backfill.MaintenanceError, "Synthetic readiness timeout"):
            self.install.upgrade("0.2.0")
        state = self.install.state
        self.assertEqual(state["phase"], "failed")
        self.assertTrue(state["start_attempted"])
        self.assertEqual(state["active"]["image"], TARGET_IMAGE)
        self.assertFalse(any(event[0] == "restore" for event in self.events))
        self.assertTrue(Path(state["checkpoint"]["backup"]).exists())

    def test_failed_backup_does_not_use_previous_upgrade_checkpoint(self):
        self.install.adopt(self.source)
        previous = {"created_at": "previous upgrade checkpoint"}
        self.install.state["checkpoint"] = previous
        self.fail_backup = True
        with self.assertRaisesRegex(backfill.MaintenanceError, "Synthetic backup failure"):
            self.install.upgrade("0.2.0")
        self.assertEqual(self.install.state["checkpoint"], previous)
        self.assertEqual(self.install.state["active"]["image"], IMAGE)
        self.assertFalse(any(event[0] == "restore" for event in self.events))

    def test_same_release_is_noop(self):
        self.manifest.update(image=IMAGE, release_digest=CONTENT, version="0.1.0")
        self.install.upgrade("0.1.0")
        self.stop.assert_not_called()
        self.space.assert_not_called()
        self.assertFalse(self.install.state_path.exists())

    def test_postgres_major_change_is_rejected_before_downtime(self):
        source = compose_recipe(IMAGE, "postgres:16.16-bookworm", "/var/lib/postgresql/data")
        with patch.object(self.install, "supported", return_value=source):
            with self.assertRaisesRegex(backfill.MaintenanceError, "changes the deployment recipe"):
                self.install.upgrade("0.2.0")
        self.stop.assert_not_called()
        self.assertFalse(self.install.state_path.exists())

    def test_incompatible_source_and_incomplete_operation_fail_before_downtime(self):
        for version in ("0.2.0", "0.2.0-alpha.1"):
            with self.subTest(version=version):
                self.manifest.update(version=version, upgrade_from=[])
                with self.assertRaisesRegex(backfill.MaintenanceError, "fresh installs only"):
                    self.install.upgrade(version)
                self.stop.assert_not_called()
        self.install.adopt(self.source)
        self.install.state["phase"] = "migrating"
        with self.assertRaisesRegex(backfill.MaintenanceError, "incomplete"):
            self.install.upgrade("0.2.0")
        self.stop.assert_not_called()

    def test_poststartup_rollback_requires_confirmation_then_leaves_restored_app_stopped(self):
        self.install.upgrade("0.2.0")
        before = len(self.events)
        with patch.object(backfill.sys.stdin, "isatty", return_value=False):
            with self.assertRaisesRegex(backfill.MaintenanceError, "interactive confirmation"):
                self.install.rollback()
        self.assertFalse(any(event[0] in {"stop", "start", "restore"} for event in self.events[before:]))
        with patch.object(backfill.sys.stdin, "isatty", return_value=True), patch("builtins.input", return_value="rollback"):
            self.install.rollback()
        self.assertEqual(self.install.state["phase"], "restored")
        self.assertEqual(self.install.state["active"]["image"], IMAGE)
        self.assertFalse(any(event[0] == "start" for event in self.events[before:]))
        with self.assertRaisesRegex(backfill.MaintenanceError, "[Rr]eview"):
            self.install.upgrade("0.2.0")
        self.assertEqual(self.install.state["phase"], "restored")
        self.assertFalse(any(event[0] == "start" for event in self.events[before:]))
        before = len(self.events)
        self.install.rollback()
        self.assertEqual(len(self.events), before)

    def test_month_end_cutoff_and_report_bundle_match_at_all_three_stages(self):
        cutoff = "2026-11-30"
        self.install.upgrade("0.2.0", cutoff=cutoff)
        checkpoint = self.install.state["checkpoint"]
        self.assertEqual(checkpoint["cutoff"], cutoff)
        with patch.object(backfill.sys.stdin, "isatty", return_value=True), patch("builtins.input", return_value="rollback"):
            self.install.rollback()
        calls = self.install.report.call_args_list
        self.assertEqual([call.args[0]["image"] for call in calls], [IMAGE, TARGET_IMAGE, IMAGE])
        self.assertEqual([call.args[2] for call in calls], [cutoff] * 3)
        self.assertEqual({str(call.args[1]) for call in calls}, {checkpoint["report_bundle"]})

    def test_restored_report_mismatch_keeps_restore_unverified_and_stopped(self):
        self.install.upgrade("0.2.0")
        self.install.report.return_value = {"debits": "0"}
        before = len(self.events)
        with patch.object(backfill.sys.stdin, "isatty", return_value=True), patch("builtins.input", return_value="rollback"):
            with self.assertRaisesRegex(backfill.MaintenanceError, "differs from the checkpoint"):
                self.install.rollback()
        self.assertEqual(self.install.state["restore"]["status"], "failed")
        self.assertNotIn("restored_checkpoint", self.install.state)
        self.assertFalse(any(event[0] == "start" for event in self.events[before:]))

    def test_invalid_cutoff_fails_before_downtime(self):
        for cutoff in ("2026-02-30", "20261130", ""):
            with self.assertRaisesRegex(backfill.MaintenanceError, "cutoff"):
                self.install.upgrade("0.2.0", cutoff=cutoff)
        self.stop.assert_not_called()

    def test_unknown_startup_state_requires_confirmation(self):
        self.install.upgrade("0.2.0")
        for value in (None, "unknown", 0):
            with self.subTest(value=value):
                self.install.state["start_attempted"] = value
                before = len(self.events)
                with patch.object(backfill.sys.stdin, "isatty", return_value=False):
                    with self.assertRaisesRegex(backfill.MaintenanceError, "interactive confirmation"):
                        self.install.rollback()
                self.assertFalse(any(event[0] in {"stop", "start", "restore"} for event in self.events[before:]))
        self.install.state.pop("start_attempted")
        with patch.object(backfill.sys.stdin, "isatty", return_value=False):
            with self.assertRaisesRegex(backfill.MaintenanceError, "interactive confirmation"):
                self.install.rollback()

    def test_missing_key_or_changed_checkpoint_refuses_before_stopping_current_release(self):
        self.install.upgrade("0.2.0")
        checkpoint = self.install.state["checkpoint"]
        before = len(self.events)
        key = Path(checkpoint["identity"])
        original_key = key.read_bytes()
        key.unlink()
        with self.assertRaisesRegex(backfill.MaintenanceError, "missing"):
            self.install.rollback()
        key.write_bytes(original_key)
        Path(checkpoint["backup"]).write_bytes(b"corrupt")
        with self.assertRaisesRegex(backfill.MaintenanceError, "bytes have changed"):
            self.install.rollback()
        self.assertEqual(len(self.events), before)

    def test_repeated_rollback_after_reviewed_restart_is_already_restored(self):
        self.install.upgrade("0.2.0")
        with patch.object(backfill.sys.stdin, "isatty", return_value=True), patch("builtins.input", return_value="rollback"):
            self.install.rollback()
        self.install.low_level("start")
        self.assertEqual(self.install.state["phase"], "ready")
        before = len(self.events)
        self.install.rollback()
        self.assertEqual(len(self.events), before)

    def test_interrupted_restore_is_recorded_before_writes_and_retained_on_retry(self):
        self.install.upgrade("0.2.0")
        original_recovery = self.recovery
        interrupted = []
        def interrupted_recovery(action, active, *args, **kwargs):
            if action == "restore":
                durable = json.loads(self.install.state_path.read_text())
                self.assertEqual(durable["phase"], "restoring")
                self.assertEqual(durable["restore"]["target"], active)
                self.assertEqual(durable["restore"]["checkpoint_sha256"], durable["checkpoint"]["backup_sha256"])
                interrupted.append(copy.deepcopy(active))
                raise KeyboardInterrupt("Simulated process death during restore")
            return original_recovery(action, active, *args, **kwargs)
        with patch.object(backfill.sys.stdin, "isatty", return_value=True), \
             patch("builtins.input", return_value="rollback"), \
             patch.object(self.install, "recovery", side_effect=interrupted_recovery):
            with self.assertRaises(KeyboardInterrupt):
                self.install.rollback()
        with patch.object(backfill.sys.stdin, "isatty", return_value=True), patch("builtins.input", return_value="rollback"):
            self.install.rollback()
        self.assertEqual(len(interrupted), 1)
        self.assertNotEqual(self.install.state["active"]["project"], interrupted[0]["project"])
        self.assertIn(interrupted[0], self.install.state["rescues"])
        self.assertEqual(self.install.state["phase"], "restored")

    def test_dry_run_checks_recipe_and_tools_without_stopping_or_saving_state(self):
        self.install.upgrade("0.2.0", dry_run=True)
        self.stop.assert_not_called()
        self.assertFalse(self.install.state_path.exists())
        with patch.object(backfill.shutil, "which", return_value=None):
            with self.assertRaisesRegex(backfill.MaintenanceError, "Install age"):
                self.install.upgrade("0.2.0", dry_run=True)
        self.stop.assert_not_called()
        with patch.object(self.install, "configuration", return_value={"services": {"app": {"image": TARGET_IMAGE}, "maintenance": {"image": TARGET_IMAGE}}, "changed": True}):
            with self.assertRaisesRegex(backfill.MaintenanceError, "deployment recipe"):
                self.install.upgrade("0.2.0", dry_run=True)
        self.stop.assert_not_called()

    def test_candidate_must_render_the_manifest_image_for_each_service(self):
        for name in ("app", "maintenance"):
            with self.subTest(name=name):
                config = {"services": {"app": {"image": TARGET_IMAGE}, "maintenance": {"image": TARGET_IMAGE}}}
                config["services"][name]["image"] = IMAGE
                with patch.object(self.install, "configuration", return_value=config):
                    with self.assertRaisesRegex(backfill.MaintenanceError, "manifest image"):
                        self.install.upgrade("0.2.0", dry_run=True)
                self.stop.assert_not_called()

    def test_missing_recorded_key_and_disk_exhaustion_fail_before_downtime(self):
        self.install.adopt(self.source)
        self.install.state["identity"] = str(self.root / "missing-key")
        with self.assertRaisesRegex(backfill.MaintenanceError, "key is missing"):
            self.install.upgrade("0.2.0")
        self.stop.assert_not_called()
        self.assertFalse(Path(self.install.state["identity"]).exists())
        self.install.state.pop("identity")
        with patch.object(self.install, "space", side_effect=backfill.MaintenanceError("Insufficient free space")):
            with self.assertRaisesRegex(backfill.MaintenanceError, "Insufficient free space"):
                self.install.upgrade("0.2.0")
        self.stop.assert_not_called()

    def test_accounting_change_stops_before_startup_and_recovers_checkpoint(self):
        with patch.object(self.install, "report", side_effect=[{"debits": "2400"}, {"debits": "2500"}, {"debits": "2400"}]):
            with self.assertRaisesRegex(backfill.MaintenanceError, "evidence changed"):
                self.install.upgrade("0.2.0")
        self.assertNotIn(("start", TARGET_IMAGE), self.events)
        self.assertEqual(self.install.state["active"]["image"], IMAGE)
        self.assertEqual(self.install.state["phase"], "ready")

    def test_process_death_at_each_durable_upgrade_phase_has_a_safe_recovery_path(self):
        for phase in ("preparing", "stopped", "backed_up", "migrating", "starting", "failed"):
            with self.subTest(phase=phase):
                scenario = UpgradeTransitionsTests(methodName="runTest")
                scenario.setUp()
                try:
                    scenario.fail_migration = phase == "failed"
                    real_save = scenario.install.save
                    def die_after_persist():
                        real_save()
                        if scenario.install.state["phase"] == phase:
                            raise KeyboardInterrupt("Simulated process death after durable transition")
                    with patch.object(scenario.install, "save", side_effect=die_after_persist):
                        with self.assertRaises(KeyboardInterrupt):
                            scenario.install.upgrade("0.2.0")
                    durable = json.loads(scenario.install.state_path.read_text())
                    self.assertEqual(durable["phase"], phase)
                    self.assertEqual(durable["start_attempted"], phase == "starting")
                    if phase == "starting":
                        with patch.object(backfill.sys.stdin, "isatty", return_value=False):
                            with self.assertRaisesRegex(backfill.MaintenanceError, "interactive confirmation"):
                                scenario.install.rollback()
                        self.assertFalse(any(event[0] == "restore" for event in scenario.events))
                    else:
                        scenario.install.rollback()
                        self.assertEqual(scenario.install.state["active"]["image"], IMAGE)
                        self.assertEqual(scenario.install.state["phase"], "ready")
                finally:
                    scenario.doCleanups()

    def test_rollback_without_checkpoint_refuses(self):
        with self.assertRaisesRegex(backfill.MaintenanceError, "no recorded"):
            self.install.rollback()
        self.install.adopt(self.source)
        with self.assertRaisesRegex(backfill.MaintenanceError, "no completed"):
            self.install.rollback()
        self.stop.assert_not_called()


if __name__ == "__main__":
    unittest.main()

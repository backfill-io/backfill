#!/usr/bin/env python3

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

"""Local maintenance for the supported Backfill Compose installation."""

import argparse
import base64
from contextlib import contextmanager
from datetime import date, datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
from urllib.parse import urlparse
from urllib.error import HTTPError
from urllib.request import Request, urlopen
import uuid

from release_contract import validate_manifest, version_key


class MaintenanceError(Exception):
    """An actionable maintenance failure without credentials in its message."""


OPS_FILES = (
    "backfill", "backfill.py", "release_contract.py", "recovery", "preflight.sh",
    "docker-compose.prod.yml", ".env.example", "Caddyfile", "README.md",
    "upgrade.ex", "upgrade_snapshot.exs", "demo.exs", "VERSION",
)
REPOSITORY = "backfill-io/backfill"
INCOMPLETE = {"preparing", "stopped", "backed_up", "migrating", "starting", "failed", "restoring"}


def command(args, *, capture=False, check=True, env=None, timeout=600, stdin=None):
    result = subprocess.run(
        [str(arg) for arg in args], env=env, text=True,
        stdout=subprocess.PIPE if capture else sys.stderr,
        stderr=subprocess.PIPE if capture else sys.stderr, timeout=timeout, stdin=stdin,
    )
    if check and result.returncode:
        # Docker errors may contain rendered configuration; don't echo captured stderr.
        raise MaintenanceError(f"{Path(str(args[0])).name} failed (exit {result.returncode}).")
    return result


def atomic_write(path, content, mode=0o600):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=".writing-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            os.fchmod(stream.fileno(), mode)
            stream.write(content.encode() if isinstance(content, str) else content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        # hashlib.file_digest needs Python 3.11; stock LTS hosts ship older.
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def compatible_recipes(current, candidate):
    """Compare full Compose configurations, allowing the qualified pool/SMTP transition."""
    for config in (current, candidate):
        config.pop("name", None)
        for service in ("app", "maintenance"):
            config["services"][service]["image"] = "release"
    if current == candidate:
        return True

    # The old recipe fixed both pools at five and exposed no SMTP settings.
    # Enable only the new pool default (or the old value) and dormant SMTP keys.
    smtp_keys = ("SMTP_HOST", "SMTP_USERNAME", "SMTP_PASSWORD", "SMTP_SECURITY", "SMTP_PORT")
    environments = [
        (current["services"][service].get("environment", {}),
         candidate["services"][service].get("environment", {}))
        for service in ("app", "maintenance")
    ]
    # Some Compose versions also emit the resolved YAML extension in config JSON.
    if "x-app-environment" in current or "x-app-environment" in candidate:
        environments.append((current.get("x-app-environment", {}), candidate.get("x-app-environment", {})))
    pool = environments[0][1].get("POOL_SIZE")
    if pool not in ("5", "10"):
        return False
    for old, new in environments:
        if (old.get("POOL_SIZE") != "5" or new.get("POOL_SIZE") != pool
                or any(key in old or new.get(key) != "" for key in smtp_keys)):
            return False
        new["POOL_SIZE"] = old["POOL_SIZE"]
        for key in smtp_keys:
            del new[key]
    return current == candidate


def sync_paths(root, *paths):
    """Persist selected artifacts and their directory entries before state references them."""
    root = Path(root).resolve()
    files, directories = [], {root}
    for value in paths:
        path = Path(value).absolute()
        if not path.is_relative_to(root):
            raise MaintenanceError("Installation artifacts must remain inside their installation root.")
        if path.is_dir():
            for directory, _children, filenames in os.walk(path):
                directories.add(Path(directory))
                files.extend(Path(directory) / name for name in filenames)
        else:
            files.append(path)
        directories.update(parent for parent in path.parents if parent.is_relative_to(root))
    for path in files:
        with path.open("rb") as stream:
            os.fsync(stream.fileno())
    # Flush descendants before the entries in their parents that make them reachable.
    for path in sorted(directories, key=lambda item: len(item.parts), reverse=True):
        descriptor = os.open(path, os.O_DIRECTORY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)


def extract_archive(archive, destination):
    """Extract only regular files/directories; never follow archive links."""
    destination = Path(destination).resolve()
    destination.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tarfile.open(archive, "r:*") as bundle:
        seen = set()
        for member in bundle:
            name = PurePosixPath(member.name)
            if name.is_absolute() or ".." in name.parts or not (member.isfile() or member.isdir()):
                raise MaintenanceError("Archive contains an unsafe path or entry.")
            target = destination.joinpath(*name.parts)
            if not target.resolve().is_relative_to(destination):
                raise MaintenanceError("Archive escapes its destination.")
            if member.isdir():
                target.mkdir(mode=0o700, parents=True, exist_ok=True)
                continue
            if str(name) in seen or target.exists():
                raise MaintenanceError("Archive contains a duplicate file.")
            seen.add(str(name))
            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with bundle.extractfile(member) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output)
            target.chmod(0o700 if member.mode & 0o111 else 0o600)


def replace_image(directory, image):
    path = Path(directory) / ".env"
    content = path.read_text()
    if len(re.findall(r"(?m)^BACKFILL_IMAGE=", content)) != 1:
        raise MaintenanceError(".env must contain exactly one BACKFILL_IMAGE entry.")
    content = re.sub(r"(?m)^BACKFILL_IMAGE=.*$", f"BACKFILL_IMAGE={image}", content)
    atomic_write(path, content)


def fetch(url, destination=None):
    request = Request(url, headers={"Accept": "application/vnd.github+json", "User-Agent": "Backfill"})
    with urlopen(request, timeout=60) as response:
        if urlparse(response.geturl()).scheme != "https":
            raise MaintenanceError("Release downloads must remain on HTTPS.")
        if destination is None:
            return json.load(response)
        with Path(destination).open("xb") as output:
            shutil.copyfileobj(response, output)


class Installation:
    def __init__(self, root):
        self.root = Path(root).resolve()
        self.private = self.root / ".backfill"
        self.state_path = self.private / "state.json"
        self.engine = os.environ.get("CONTAINER_ENGINE", "docker")
        if self.engine not in {"docker", "podman"}:
            raise MaintenanceError("CONTAINER_ENGINE must be docker or podman.")
        self.state = json.loads(self.state_path.read_text()) if self.state_path.exists() else None
        if self.state:
            if self.state.get("format_version") != 1:
                raise MaintenanceError("Unsupported installation state. Use its matching maintenance tools.")
            self.engine = self.state["active"]["engine"]

    def save(self):
        atomic_write(self.state_path, json.dumps(self.state, indent=2, sort_keys=True) + "\n")

    @contextmanager
    def lock(self):
        self.private.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (self.private / "lock").open("a") as lock:
            os.chmod(lock.name, 0o600)
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise MaintenanceError("Another maintenance command is running.") from error
            # A command may have completed after __init__ but before this lock.
            self.state = json.loads(self.state_path.read_text()) if self.state_path.exists() else None
            if self.state:
                if self.state.get("format_version") != 1:
                    raise MaintenanceError("Unsupported installation state.")
                self.engine = self.state["active"]["engine"]
            yield

    def compose(self, active, *arguments, capture=False, check=True, timeout=600, stdin=None):
        directory = Path(active["directory"])
        environment = dict(os.environ)
        # .env is the installation's authority, not unrelated variables in the caller's shell.
        for line in (directory / ".env").read_text().splitlines():
            match = re.match(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=", line)
            if match:
                environment.pop(match.group(1), None)
        environment.pop("COMPOSE_FILE", None)
        environment.pop("COMPOSE_PROFILES", None)
        environment.pop("COMPOSE_PROJECT_NAME", None)
        args = [active["engine"], "compose", "--profile", "operations"]
        if active.get("project"):
            args += ["--project-name", active["project"]]
        args += ["--env-file", directory / ".env", "-f", directory / "docker-compose.prod.yml"]
        return command(args + list(arguments), capture=capture, check=check, env=environment,
                       timeout=timeout, stdin=stdin)

    def configuration(self, active):
        return json.loads(self.compose(active, "config", "--format", "json", capture=True).stdout)

    def active(self):
        if self.state:
            return self.state["active"]
        if not (self.root / ".env").is_file():
            raise MaintenanceError("Not configured. Run: ./backfill configure IMAGE")
        active = {
            "directory": str(self.root), "bundle": str(self.root),
            "engine": self.engine, "project": os.environ.get("COMPOSE_PROJECT_NAME"),
            "version": "unknown", "image": None, "release_digest": None,
        }
        config = self.configuration(active)
        active["project"] = config["name"]
        active["image"] = config["services"]["app"]["image"]
        manifest_path = self.root / "release.json"
        if manifest_path.exists():
            manifest = validate_manifest(json.loads(manifest_path.read_text()), allow_local=True)
            if manifest["image"] == active["image"]:
                active.update({key: manifest[key] for key in ("version", "image", "release_digest")})
        return active

    def adopt(self, active):
        if self.state is None:
            self.state = {
                "format_version": 1, "active": active, "phase": "ready",
                "checkpoint": None, "operation": None, "start_attempted": True,
                "rescues": [],
            }
            self.save()

    def configure(self, image=None):
        if image is None:
            path = self.root / "release.json"
            if not path.is_file():
                raise MaintenanceError("Download release.json beside the launcher, or run ./backfill configure IMAGE.")
            image = validate_manifest(json.loads(path.read_text()))["image"]
        if not re.fullmatch(r"[A-Za-z0-9_./:@-]+", image) or image.endswith(":latest"):
            raise MaintenanceError("Use a versioned image or immutable digest.")
        if not re.search(r":[^/:]+$|@sha256:[a-f0-9]{64}$", image):
            raise MaintenanceError("Use a versioned image or immutable digest.")
        if (self.root / ".env").exists() or self.state:
            raise MaintenanceError("Installation already configured; preserve its existing secrets.")
        values = {
            "BACKFILL_IMAGE": image, "BACKFILL_PUBLIC_URL": "http://localhost:4000",
            "BACKFILL_PORT": "4000", "POSTGRES_PASSWORD": secrets.token_hex(32),
            "BACKFILL_APP_DATABASE_PASSWORD": secrets.token_hex(32) + "Aa1_",
            "SECRET_KEY_BASE": secrets.token_hex(64),
            "CREDENTIALS_KEY": base64.b64encode(secrets.token_bytes(32)).decode(),
            "BACKFILL_SESSION_SIGNING_SALT": secrets.token_hex(32),
            "BACKFILL_SESSION_ENCRYPTION_SALT": secrets.token_hex(32),
        }
        atomic_write(self.root / ".env", "".join(f"{key}={value}\n" for key, value in values.items()))
        print("Created private .env. Keep an encrypted copy with your backups.")

    def version(self):
        if self.state or (self.root / ".env").is_file():
            active = self.active()
            if active["version"] != "unknown":
                return active["version"]
            result = self.compose(active, "exec", "-T", "app", "cat", "/app/VERSION",
                                  capture=True, check=False)
            if result.returncode:
                raise MaintenanceError("No recorded version. Start the app to read its release version.")
            version = result.stdout.strip()
        else:
            path = self.root / "VERSION"
            if not path.exists() and self.root.name == "ops" and (self.root.parent / "mix.exs").is_file():
                path = self.root.parent / "VERSION"
            version = path.read_text().strip()
        version_key(version)
        return version

    def status(self, as_json=False):
        active = self.active()
        checkpoint = None
        if self.state:
            operation = self.state.get("operation")
            checkpoint = operation.get("checkpoint") if operation else self.state.get("checkpoint")
        ids = self.compose(active, "ps", "-q", "app", capture=True, check=False).stdout.split()
        ready = bool(ids) and self.compose(
            active, "exec", "-T", "app", "curl", "--fail", "--silent",
            "http://localhost:4000/ready", capture=True, check=False, timeout=15,
        ).returncode == 0
        status = {
            "active": active, "phase": self.state["phase"] if self.state else "unmanaged",
            "checkpoint": checkpoint, "running": bool(ids), "ready": ready,
            "start_attempted": self.state.get("start_attempted", True) if self.state else True,
        }
        if as_json:
            print(json.dumps(status, sort_keys=True))
        else:
            health = "ready" if ready else "not ready" if ids else "stopped"
            print(f"Backfill {active['version']}: {health} ({status['phase']})")
            print(f"Configuration: {active['directory']}/.env")
            print(f"Compose project: {active['project']} ({active['engine']})")
            if checkpoint:
                print(f"Rollback checkpoint: {checkpoint['created_at']} ({checkpoint['source']['version']})")
            if status["phase"] in INCOMPLETE:
                print("An operation is incomplete. Run: ./backfill rollback")

    def demo(self, email):
        if self.state and self.state["phase"] != "ready":
            raise MaintenanceError("Finish recovery and start the installation before loading demo books.")
        source = Path(__file__).with_name("demo.exs").read_text()
        recipient = f'Base.decode64!("{base64.b64encode(email.encode()).decode()}")' if email is not None else "nil"
        expression = source + f"\nIO.puts(inspect(Backfill.Ops.Demo.install({recipient})))"
        result = self.compose(self.active(), "exec", "-T", "app", "bin/backfill", "rpc", expression,
                              capture=True, check=False)
        outcome = result.stdout.strip().rpartition("\n")[2] if result.returncode == 0 else ""
        if outcome in (":created", ":expanded", ":existing"):
            print("Wavelength Labs is ready. Refresh Backfill and select it in the company switcher.")
        elif outcome == ":choose_owner":
            raise MaintenanceError("Multiple active owners. Run ./backfill demo --email OWNER_EMAIL.")
        elif outcome == ":owner_missing":
            raise MaintenanceError("No matching active instance owner. Check the email or bootstrap your owner first.")
        elif outcome == ":occupied":
            raise MaintenanceError("The demo company slug is already in use or belongs to another owner.")
        else:
            raise MaintenanceError("Unable to load demo books. Check ./backfill status and the app logs.")

    def owner(self, operation, email, password_file, company_name=None, reset_totp=False):
        if operation not in {"bootstrap", "recover"}:
            raise MaintenanceError("Owner operation must be bootstrap or recover.")
        if operation == "bootstrap" and (not company_name or reset_totp):
            raise MaintenanceError("Bootstrap needs --company-name and cannot reset an existing second factor.")
        if operation == "recover" and company_name is not None:
            raise MaintenanceError("Recovery preserves the existing company; omit --company-name.")
        if self.state and self.state["phase"] != "ready":
            raise MaintenanceError("Finish recovery and explicitly start the installation before changing its owner.")

        # Encode non-secret user input instead of interpolating it as Elixir source.
        options = [f'email: Base.decode64!("{base64.b64encode(email.encode()).decode()}")']
        if company_name is not None:
            options.append(f'company_name: Base.decode64!("{base64.b64encode(company_name.encode()).decode()}")')
        if operation == "recover":
            options.append("reset_totp?: " + ("true" if reset_totp else "false"))
        expression = f"Backfill.Release.owner_{operation}(" + ", ".join(options)
        script = '''set -eu
umask 077
password_file=$(mktemp /tmp/backfill-owner.XXXXXXXXXX)
trap 'rm -f -- "$password_file"' EXIT
cat > "$password_file"
bin/backfill rpc "$1, password_file: \\"$password_file\\")"
'''

        descriptor = os.open(password_file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as password:
            info = os.fstat(password.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
                raise MaintenanceError("Use a regular password file owned by you with mode 0600 or 0400.")
            if not 1 <= info.st_size <= 74:
                raise MaintenanceError("Password files may contain at most 72 UTF-8 bytes plus a trailing newline.")
            self.compose(self.active(), "exec", "-T", "app", "sh", "-c", script,
                         "backfill-owner", expression, capture=True, stdin=password)
        print("Owner and company created." if operation == "bootstrap" else "Owner password updated; sessions revoked.")

    def stop(self, active):
        self.compose(active, "stop", "app")
        if self.compose(active, "ps", "-q", "app", capture=True).stdout.strip():
            raise MaintenanceError("Application is still running; refusing to snapshot or restore.")
        clients = self.compose(
            active, "exec", "-T", "db", "psql", "-U", "postgres", "-d", "backfill", "-Atc",
            "SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() "
            "AND backend_type='client backend' AND pid <> pg_backend_pid()", capture=True,
        ).stdout.strip()
        if clients != "0":
            raise MaintenanceError("Other database clients remain. Stop every writer before continuing.")

    def preflight(self, active):
        self.compose(active, "run", "--rm", "-T", "--no-deps", "app", "bin/backfill",
                     "eval", "Backfill.Release.preflight()")

    def start(self, active):
        self.compose(active, "up", "-d", "app")
        timeout = int(os.environ.get("BACKFILL_READY_TIMEOUT", "150"))
        if not 1 <= timeout <= 600:
            raise MaintenanceError("BACKFILL_READY_TIMEOUT must be between 1 and 600 seconds.")
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            ready = self.compose(
                active, "exec", "-T", "app", "curl", "--fail", "--silent",
                "http://localhost:4000/ready", capture=True, check=False, timeout=15,
            )
            if ready.returncode == 0:
                return
            time.sleep(2)
        raise MaintenanceError("Backfill did not become ready before the timeout.")

    def low_level(self, action):
        active = self.active()
        self.adopt(active)
        if action in {"start", "initialize", "migrate"} and self.state["phase"] in INCOMPLETE:
            raise MaintenanceError("An operation is incomplete. Run: ./backfill rollback")
        if action == "stop":
            self.compose(active, "stop", "app")
        elif action == "start":
            self.preflight(active)
            self.state["start_attempted"] = True
            self.save()
            self.start(active)
            self.state["phase"] = "ready"
            self.save()
        else:
            if action == "initialize":
                self.compose(active, "up", "-d", "db")
                expression = "Backfill.Release.migrate(); Backfill.Release.initialize()"
            else:
                self.stop(active)
                expression = "Backfill.Release.migrate()"
            self.compose(active, "run", "--rm", "-T", "maintenance", "bin/backfill", "eval", expression)

    def release(self, version, destination):
        local = os.environ.get("BACKFILL_RELEASE_DIR")
        if local:
            source = Path(local).resolve()
            manifest = json.loads((source / "release.json").read_text())
        else:
            endpoint = "latest" if version is None else f"tags/v{version}"
            try:
                release = fetch(f"https://api.github.com/repos/{REPOSITORY}/releases/{endpoint}")
            except HTTPError as error:
                if error.code == 404:
                    requested = f"Backfill {version}" if version else "stable Backfill"
                    raise MaintenanceError(f"No published {requested} release is available.") from error
                raise
            if release.get("draft") or (version is None and release.get("prerelease")):
                raise MaintenanceError("No published stable release is available.")
            tag = release["tag_name"]
            if not re.fullmatch(r"v[0-9A-Za-z.-]+", tag):
                raise MaintenanceError("Invalid release tag.")
            base = f"https://github.com/{REPOSITORY}/releases/download/{tag}"
            manifest = fetch(base + "/release.json")
            if manifest["version"] != tag[1:]:
                raise MaintenanceError("Release tag and manifest version disagree.")
        validate_manifest(manifest, allow_local=bool(local))
        if version and version != manifest["version"]:
            raise MaintenanceError("Requested version does not match the release manifest.")
        if version is None and "-" in manifest["version"]:
            raise MaintenanceError("Prereleases require an explicit version.")
        archive = Path(destination) / "backfill-ops.tar.gz"
        if local:
            shutil.copyfile(source / "backfill-ops.tar.gz", archive)
        else:
            fetch(base + "/backfill-ops.tar.gz", archive)
        if sha256_file(archive) != manifest["ops_sha256"]:
            raise MaintenanceError("Operations archive checksum does not match the release.")
        bundle = Path(destination) / "ops"
        extract_archive(archive, bundle)
        if set(path.name for path in bundle.iterdir()) != set(OPS_FILES):
            raise MaintenanceError("Operations bundle is incomplete or contains unexpected files.")
        if (bundle / "VERSION").read_text().strip() != manifest["version"]:
            raise MaintenanceError("Operations bundle version does not match the release.")
        # These are public program files, mounted read-only into the nobody container.
        bundle.chmod(0o755)
        for path in bundle.iterdir():
            path.chmod(0o755 if path.name in {"backfill", "backfill.py", "recovery", "preflight.sh"} else 0o644)
        return manifest, bundle

    def identity(self, active):
        image = active["image"]
        info = json.loads(command([self.engine, "image", "inspect", image], capture=True).stdout)[0]
        digests = info.get("RepoDigests") or []
        if "@sha256:" in image:
            pinned = image
            if image not in digests:
                raise MaintenanceError("Installed image digest is not present in the local image cache.")
        elif len(digests) == 1:
            pinned = digests[0]
        else:
            raise MaintenanceError("Cannot identify this image. Use an approved digest-pinned release baseline.")
        content = command(
            [self.engine, "run", "--rm", "--network", "none", "--entrypoint", "cat",
             pinned, "/app/release.sha256"], capture=True,
        ).stdout.strip()
        if not re.fullmatch(r"sha256:[a-f0-9]{64}", content):
            raise MaintenanceError("Installed image has no valid release-content identity.")
        if info.get("Os", info.get("OS")) != "linux" or info["Architecture"] != "amd64":
            raise MaintenanceError("Only the qualified linux/amd64 installation is supported.")
        return pinned, content

    def supported(self, active):
        if os.environ.get("COMPOSE_FILE") or os.environ.get("COMPOSE_PROFILES"):
            raise MaintenanceError("Compose overrides require a separately qualified upgrade path.")
        directory = Path(active["directory"])
        if any(directory.glob("*override*.y*ml")):
            raise MaintenanceError("Compose overrides require a separately qualified upgrade path.")
        config = self.configuration(active)
        services = config.get("services", {})
        if set(services) != {"app", "db", "maintenance"}:
            raise MaintenanceError("Only the supplied single-host Compose stack is supported.")
        app, db, maintenance = (services[name] for name in ("app", "db", "maintenance"))
        if app["image"] != active["image"]:
            raise MaintenanceError("The configured image differs from the recorded source; check ./backfill status.")
        if app["image"] != maintenance["image"]:
            raise MaintenanceError("Application and maintenance images must match.")
        postgres = re.fullmatch(r"postgres:(16|18)\.[0-9]+-bookworm", db["image"])
        if not postgres:
            raise MaintenanceError("PostgreSQL changes require a separate maintenance procedure.")
        # The official image moved PGDATA below a major-specific directory in 18.
        db_target = "/var/lib/postgresql/data" if postgres[1] == "16" else "/var/lib/postgresql"
        for name, service, source, target in (
            ("app", app, "files", "/data"),
            ("db", db, "database", db_target),
        ):
            volumes = service.get("volumes", [])
            if len(volumes) != 1 or any(
                volume.get("type") != "volume" or volume.get("source") != source
                or volume.get("target") != target for volume in volumes
            ):
                raise MaintenanceError(f"{name} must use the supplied local named volume.")
            if service.get("deploy", {}).get("replicas", 1) != 1:
                raise MaintenanceError("Multiple replicas require a separately qualified upgrade path.")
        environment = app["environment"]
        if environment.get("STORAGE_BACKEND") != "local":
            raise MaintenanceError("Object storage requires a separately qualified recovery path.")
        for service in (app, maintenance):
            url = urlparse(service["environment"]["DATABASE_URL"])
            if url.hostname != "db" or url.path != "/backfill":
                raise MaintenanceError("External databases require a separately qualified recovery path.")
        containers = self.compose(active, "ps", "-q", "app", capture=True).stdout.split()
        if len(containers) > 1:
            raise MaintenanceError("Stop extra application replicas before upgrading.")
        if containers:
            installed = json.loads(command([self.engine, "image", "inspect", app["image"]], capture=True).stdout)[0]
            running = json.loads(command([self.engine, "inspect", containers[0]], capture=True).stdout)[0]
            if running["Image"].removeprefix("sha256:") != installed["Id"].removeprefix("sha256:"):
                raise MaintenanceError("The running image differs from .env; reconcile the installation before upgrading.")
        return config

    def space(self, active):
        database = self.compose(
            active, "exec", "-T", "db", "psql", "-U", "postgres", "-d", "backfill",
            "-Atc", "SELECT pg_database_size(current_database())", capture=True,
        ).stdout.strip()
        files = self.compose(
            active, "run", "--rm", "-T", "--no-deps", "app", "du", "-sb", "/data", capture=True,
        ).stdout.split()[0]
        required = (int(database) + int(files)) * 4 + 256 * 1024 * 1024
        engine_info = json.loads(command([self.engine, "info", "--format", "json"], capture=True).stdout)
        storage = engine_info.get("DockerRootDir") or engine_info.get("store", {}).get("graphRoot")
        if not storage or not Path(storage).is_dir():
            raise MaintenanceError("The container engine must use accessible local storage.")
        for path in (self.root, Path(storage), Path(tempfile.gettempdir())):
            if shutil.disk_usage(path).free < required:
                raise MaintenanceError("Insufficient free space for a checkpoint and a fresh restore.")
        return required

    def recovery(self, action, active, *args, operations=None):
        environment = dict(os.environ, CONTAINER_ENGINE=self.engine,
                           BACKFILL_ACTIVE_DIR=active["directory"],
                           COMPOSE_PROJECT_NAME=active["project"],
                           BACKFILL_HOME=str(self.root), BACKFILL_LOCK_HELD="1")
        if operations:
            environment["BACKFILL_OPERATIONS_DIR"] = str(operations)
        command([Path(__file__).resolve().parent / "recovery", action, *args], env=environment)

    def report(self, active, bundle, cutoff):
        report_path = f"/data/.backfill-upgrade-{uuid.uuid4().hex}.json"
        try:
            self.compose(
                active, "run", "--rm", "-T", "--no-deps",
                "--volume", f"{bundle}:/opt/backfill-upgrade:ro,Z",
                "-e", f"BACKFILL_UPGRADE_REPORT={report_path}",
                "-e", f"BACKFILL_UPGRADE_CUTOFF={cutoff}", "maintenance",
                "bin/backfill", "eval",
                'Code.require_file("/opt/backfill-upgrade/upgrade.ex"); '
                'Code.require_file("/opt/backfill-upgrade/upgrade_snapshot.exs")',
            )
            content = self.compose(active, "run", "--rm", "-T", "--no-deps", "app",
                                   "cat", report_path, capture=True).stdout
            return json.loads(content)
        finally:
            self.compose(active, "run", "--rm", "-T", "--no-deps", "app",
                         "rm", "-f", report_path, capture=True, check=False)

    def upgrade(self, version=None, dry_run=False, cutoff=None):
        if cutoff is not None:
            try:
                if date.fromisoformat(cutoff).isoformat() != cutoff:
                    raise ValueError
            except ValueError:
                raise MaintenanceError("The accounting cutoff must be a date in YYYY-MM-DD format.") from None
        if version:
            version = version.removeprefix("v")
            version_key(version)
        if self.state and self.state["phase"] in INCOMPLETE:
            raise MaintenanceError("An operation is incomplete. Run: ./backfill rollback")
        if self.state and self.state["phase"] == "restored":
            raise MaintenanceError("Rollback is verified and stopped. Review provider activity, then run ./backfill start before upgrading.")
        source = dict(self.active())
        current_config = self.supported(source)
        with tempfile.TemporaryDirectory(prefix="backfill-release-") as temporary:
            manifest, downloaded = self.release(version, temporary)
            pinned, content_digest = self.identity(source)
            if pinned == manifest["image"] and content_digest == manifest["release_digest"]:
                print(f"Backfill {manifest['version']} is already installed.")
                return
            if source["version"] != "unknown" and version_key(manifest["version"]) <= version_key(source["version"]):
                raise MaintenanceError("Use ./backfill rollback to return to the saved previous release.")
            origin = next((entry for entry in manifest["upgrade_from"]
                           if entry["image"] == pinned and entry["release_digest"] == content_digest), None)
            if origin is None:
                if not manifest["upgrade_from"]:
                    raise MaintenanceError(f"Backfill {manifest['version']} supports fresh installs only.")
                supported = manifest["upgrade_from"][0]["version"]
                raise MaintenanceError(
                    f"This release is qualified only from: {supported}. "
                    f"Try the required intermediate release: ./backfill upgrade {supported}"
                )
            source.update(origin)
            if version_key(manifest["version"]) <= version_key(source["version"]):
                raise MaintenanceError("Use ./backfill rollback to return to the saved previous release.")
            self.space(source)
            for tool in ("age", "age-keygen"):
                if not shutil.which(tool):
                    raise MaintenanceError(f"Install {tool} before upgrading.")
            if self.state and self.state.get("identity"):
                identity = Path(self.state["identity"])
                if not identity.is_file():
                    raise MaintenanceError("The recorded backup key is missing. Recover it; do not regenerate it.")
                command(["age-keygen", "-y", identity], capture=True)
            preview = Path(temporary) / "preview"
            preview.mkdir(mode=0o700)
            shutil.copyfile(Path(source["directory"]) / ".env", preview / ".env")
            shutil.copyfile(downloaded / "docker-compose.prod.yml", preview / "docker-compose.prod.yml")
            replace_image(preview, manifest["image"])
            candidate_config = self.configuration(dict(source, directory=str(preview), image=manifest["image"]))
            if any(candidate_config.get("services", {}).get(name, {}).get("image") != manifest["image"]
                   for name in ("app", "maintenance")):
                raise MaintenanceError("Candidate deployment recipe must use the manifest image for app and maintenance.")
            if not compatible_recipes(current_config, candidate_config):
                raise MaintenanceError("This release changes the deployment recipe; follow its maintenance notes.")
            self.preflight(source)
            if dry_run:
                print(f"Would upgrade Backfill {source['version']} -> {manifest['version']}.")
                print("Checkpoint, migration, accounting verification, and restart would follow.")
                return
            pull = [self.engine, "pull"]
            if self.engine == "podman" and os.environ.get("BACKFILL_RELEASE_DIR") and re.match(r"(localhost|127\.0\.0\.1):[0-9]+/", manifest["image"]):
                pull.append("--tls-verify=false")
            command(pull + [manifest["image"]])
            candidate_identity = dict(source, image=manifest["image"])
            if self.identity(candidate_identity) != (manifest["image"], manifest["release_digest"]):
                raise MaintenanceError("Candidate image does not match its release-content digest.")
            identifier = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ-") + secrets.token_hex(4)
            bundle = self.private / "releases" / f"{manifest['version']}-{manifest['ops_sha256'][:12]}"
            if not bundle.exists():
                bundle.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                shutil.copytree(downloaded, bundle)
            elif any((bundle / name).read_bytes() != (downloaded / name).read_bytes() for name in OPS_FILES):
                raise MaintenanceError("Cached operations bundle does not match the release.")
            # Save the verified source digest in the checkpoint's configuration too.
            # A legacy tag must never select different bytes during offline recovery.
            source_dir = self.private / "installations" / f"{identifier}-source"
            source_dir.mkdir(mode=0o700, parents=True)
            for name in (".env", "docker-compose.prod.yml"):
                shutil.copyfile(Path(source["directory"]) / name, source_dir / name)
            replace_image(source_dir, source["image"])
            source = dict(source, directory=str(source_dir))
            target_dir = self.private / "installations" / identifier
            target_dir.mkdir(mode=0o700, parents=True)
            shutil.copyfile(preview / ".env", target_dir / ".env")
            (target_dir / ".env").chmod(0o600)
            shutil.copyfile(bundle / "docker-compose.prod.yml", target_dir / "docker-compose.prod.yml")
            replace_image(target_dir, manifest["image"])
            target = dict(source, directory=str(target_dir), bundle=str(bundle),
                          **{key: manifest[key] for key in ("version", "image", "release_digest")})
            sync_paths(self.root, bundle, source_dir, target_dir)
            self.adopt(source)
            identity = self.private / "backup.key"
            if self.state.get("identity") and not Path(self.state["identity"]).is_file():
                raise MaintenanceError("The recorded backup key is missing. Recover it; do not regenerate it.")
            if self.state.get("identity"):
                identity = Path(self.state["identity"])
            elif not identity.exists():
                command(["age-keygen", "-o", identity], capture=True)
                identity.chmod(0o600)
                print(f"Backup key created at {identity}. Keep a separate off-host copy.", file=sys.stderr)
            recipient = command(["age-keygen", "-y", identity], capture=True).stdout.strip()
            if not self.state.get("identity"):
                sync_paths(self.root, identity)
            self.state.update(identity=str(identity), active=source, phase="preparing",
                              start_attempted=False, operation={"id": identifier, "source": source,
                                                               "target": target, "checkpoint": None})
            self.save()
            print(f"Upgrading Backfill {source['version']} -> {target['version']}", file=sys.stderr)
            try:
                self.state["phase"] = "stopped"
                self.save()
                self.stop(source)
                cutoff = cutoff or datetime.now(timezone.utc).date().isoformat()
                evidence = self.report(source, bundle, cutoff)
                checkpoint_dir = self.private / "checkpoints" / identifier
                checkpoint_dir.mkdir(mode=0o700, parents=True)
                old_ops = checkpoint_dir / "operations"
                old_ops.mkdir(mode=0o700)
                for name in OPS_FILES:
                    original = Path(source["bundle"]) / name
                    if original.is_file():
                        shutil.copy2(original, old_ops / name)
                backup_dir = self.root / "backups"
                backup_dir.mkdir(mode=0o700, exist_ok=True)
                backup = backup_dir / f"{identifier}.age"
                self.recovery("backup", source, backup, recipient, operations=old_ops)
                self.recovery("verify", source, backup, identity)
                sync_paths(self.root, old_ops, backup)
                checkpoint = {
                    "directory": str(checkpoint_dir), "backup": str(backup), "identity": str(identity),
                    "source": dict(source, bundle=str(old_ops)), "created_at": datetime.now(timezone.utc).isoformat(),
                    "cutoff": cutoff, "evidence": evidence, "report_bundle": str(bundle),
                    "backup_sha256": sha256_file(backup),
                }
                self.state["operation"]["checkpoint"] = checkpoint
                self.state.update(checkpoint=checkpoint, phase="backed_up")
                self.save()
                self.state.update(active=target, phase="migrating")
                self.save()
                self.compose(target, "run", "--rm", "-T", "maintenance", "bin/backfill",
                             "eval", "Backfill.Release.migrate()")
                self.preflight(target)
                if self.report(target, bundle, cutoff) != evidence:
                    raise MaintenanceError("Accounting or identity evidence changed unexpectedly.")
                self.state.update(phase="starting", start_attempted=True)
                self.save()
                self.start(target)
                self.state.update(phase="ready", operation=None)
                self.save()
                atomic_write(self.private / "runtime", str(bundle) + "\n")
                print(f"Backfill {target['version']} is ready. Rollback checkpoint: {checkpoint['created_at']}.")
            except (MaintenanceError, OSError, ValueError, subprocess.TimeoutExpired):
                self.state["phase"] = "failed"
                self.save()
                if not self.state["start_attempted"]:
                    print("Upgrade failed before startup; recovering the previous installation.", file=sys.stderr)
                    self.rollback(automatic=True)
                else:
                    self.compose(self.state["active"], "stop", "app", check=False)
                    print("Upgrade failed after startup. Inspect status, then run ./backfill rollback.", file=sys.stderr)
                raise

    def rollback(self, automatic=False):
        if not self.state:
            raise MaintenanceError("There is no recorded upgrade checkpoint.")
        operation = self.state.get("operation")
        checkpoint = operation.get("checkpoint") if operation else self.state.get("checkpoint")
        if not checkpoint:
            if operation and self.state.get("start_attempted") is False:
                active = operation["source"]
                self.preflight(active)
                # No migration ran. Select the unchanged source before restarting,
                # and preserve startup intent if readiness fails or this process dies.
                self.state.update(active=active, phase="restored", operation=None,
                                  start_attempted=True)
                self.save()
                self.start(active)
                self.state["phase"] = "ready"
                self.save()
                print("Previous installation restarted; no migration checkpoint had been applied.")
                return
            raise MaintenanceError("There is no completed checkpoint for this upgrade.")
        if self.state.get("restored_checkpoint") == checkpoint["backup_sha256"]:
            print("This upgrade checkpoint has already been restored; no data was changed.")
            if self.state["phase"] == "restored":
                print("Review provider activity, then run: ./backfill start")
            return
        backup, identity = Path(checkpoint["backup"]), Path(checkpoint["identity"])
        if not backup.is_file() or not identity.is_file():
            raise MaintenanceError("Checkpoint or backup key is missing; recover it before rollback.")
        if sha256_file(backup) != checkpoint["backup_sha256"]:
            raise MaintenanceError("The checkpoint bytes have changed; refusing rollback.")
        source = checkpoint["source"]
        if self.identity(source) != (source["image"], source["release_digest"]):
            raise MaintenanceError("The previous image is unavailable in the local cache.")
        self.space(self.state["active"])
        self.recovery("verify", self.state["active"], backup, identity)
        started = self.state.get("start_attempted") is not False
        if started:
            if automatic or not sys.stdin.isatty():
                raise MaintenanceError("Rollback after startup requires an interactive confirmation.")
            print(f"Restore Backfill {source['version']} to {checkpoint['created_at']}.", flush=True)
            print("Later changes will be removed from the restored books. Provider actions cannot be undone.", flush=True)
            if input("Confirm rollback by typing rollback: ").strip() != "rollback":
                raise MaintenanceError("Rollback cancelled.")
        displaced = dict(self.state["active"])
        restore_id = secrets.token_hex(6)
        directory = self.private / "restores" / restore_id
        restored = dict(source, directory=str(directory),
                        project=f"{source['project'][:40]}-restore-{restore_id}")
        pending = self.state.get("restore")
        if pending and pending["status"] in {"restoring", "failed"}:
            if pending["target"] not in self.state["rescues"]:
                self.state["rescues"].append(pending["target"])
        self.state.update(phase="restoring", restore={
            "target": restored, "displaced": displaced,
            "checkpoint_sha256": checkpoint["backup_sha256"], "status": "restoring",
        })
        # Track every attempted destination before creating its directory or volumes.
        # Interrupted destinations remain rescue evidence; retries never overwrite them.
        self.save()
        try:
            self.stop(displaced)
            directory.mkdir(mode=0o700, parents=True)
            self.recovery("restore", restored, backup, identity)
            self.preflight(restored)
            # New checkpoints pin the same report implementation used on both images.
            if "report_bundle" in checkpoint:
                restored_report = self.report(restored, checkpoint["report_bundle"], checkpoint["cutoff"])
                if restored_report != checkpoint["evidence"]:
                    raise MaintenanceError("Restored accounting or identity evidence differs from the checkpoint.")
            sync_paths(self.root, directory / ".env", directory / "docker-compose.prod.yml")
        except (MaintenanceError, OSError, ValueError, subprocess.TimeoutExpired):
            self.state["restore"]["status"] = "failed"
            self.save()
            raise
        if displaced not in self.state["rescues"]:
            self.state["rescues"].append(displaced)
        self.state["restore"]["status"] = "verified"
        self.state.update(active=restored, phase="restored", operation=None,
                          start_attempted=started, restored_checkpoint=checkpoint["backup_sha256"])
        self.save()
        if not started:
            self.state["start_attempted"] = True
            self.save()
            self.start(restored)
            self.state["phase"] = "ready"
            self.state["restore"]["status"] = "ready"
            self.save()
            print(f"Previous Backfill {restored['version']} is ready.")
        else:
            print(f"Backfill {restored['version']} restored to {checkpoint['created_at']}.")
            print("The replaced installation is retained. Backfill is stopped.")
            print("Review provider activity since the checkpoint, then run: ./backfill start")


def main():
    if sys.version_info < (3, 9):
        raise SystemExit("Backfill maintenance requires Python 3.9 or newer.")
    parser = argparse.ArgumentParser(prog="backfill", description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True, metavar="COMMAND")
    configure = sub.add_parser("configure", help="Generate persistent configuration once")
    configure.add_argument("image", nargs="?")
    for name, description in {
        "initialize": "Initialize the database and persistent keys",
        "start": "Start Backfill and wait until ready",
        "stop": "Stop Backfill and background jobs",
        "migrate": "Apply migrations during manual maintenance",
        "rollback": "Restore the checkpoint from the last upgrade",
    }.items():
        sub.add_parser(name, help=description)
    sub.add_parser("version", help="Print the active release version or the unconfigured bundle version")
    status = sub.add_parser("status", help="Show version, readiness and rollback checkpoint")
    status.add_argument("--json", action="store_true")
    demo = sub.add_parser("demo", help="Load Wavelength Labs into the running installation")
    demo.add_argument("--email", help="Existing instance owner, required when there are multiple owners")
    owner = sub.add_parser("owner", help="Provision or recover an owner in the active installation")
    owner.add_argument("operation", choices=("bootstrap", "recover"))
    owner.add_argument("--email", required=True)
    owner.add_argument("--password-file", required=True, type=Path)
    owner.add_argument("--company-name", help="Company to create; required only for bootstrap")
    owner.add_argument("--reset-totp", action="store_true", help="Explicitly remove a lost second factor during recovery")
    upgrade = sub.add_parser("upgrade", help="Upgrade to a published release")
    upgrade.add_argument("version", nargs="?", help="Release version (default: latest stable)")
    upgrade.add_argument("--dry-run", action="store_true", help="Check the upgrade without changing the installation")
    upgrade.add_argument("--cutoff", metavar="YYYY-MM-DD", help="Compare balances at this accounting cutoff (default: today in UTC)")
    archive = sub.add_parser("archive-extract")
    archive.add_argument("archive")
    archive.add_argument("destination")
    args = parser.parse_args()
    try:
        if args.action == "archive-extract":
            extract_archive(args.archive, args.destination)
            return
        root = os.environ.get("BACKFILL_HOME", Path(__file__).resolve().parent)
        installation = Installation(root)
        if args.action == "version":
            print(installation.version())
        elif args.action == "status":
            installation.status(args.json)
        elif args.action == "upgrade" and args.dry_run:
            installation.upgrade(args.version, dry_run=True, cutoff=args.cutoff)
        else:
            with installation.lock():
                if args.action == "configure":
                    installation.configure(args.image)
                elif args.action == "upgrade":
                    installation.upgrade(args.version, cutoff=args.cutoff)
                elif args.action == "rollback":
                    installation.rollback()
                elif args.action == "demo":
                    installation.demo(args.email)
                elif args.action == "owner":
                    installation.owner(args.operation, args.email, args.password_file,
                                       company_name=args.company_name, reset_totp=args.reset_totp)
                else:
                    installation.low_level(args.action)
    except (MaintenanceError, ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
        print(f"Backfill: {error}", file=sys.stderr)
        raise SystemExit(1)


if __name__ == "__main__":
    main()

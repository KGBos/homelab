"""Shared record identity and private authorization handoff for maintenance."""
import datetime as dt
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import uuid

AUTHORIZATION_TTL = dt.timedelta(minutes=15)
REMOTE_APPLY_HOSTS = ("liteflix-server", "nexus")
POLICY_PATH = Path("config/host-maintenance.json")


def plan_digest(changes):
    canonical = json.dumps(changes, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(canonical).hexdigest()


def committed_policy_revision(root):
    revision = subprocess.run(
        ["git", "log", "-1", "--format=%H", "--", str(POLICY_PATH)],
        cwd=root, text=True, capture_output=True, check=True,
    ).stdout.strip()
    if not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", revision):
        raise RuntimeError("could not resolve committed host-maintenance policy revision")
    dirty = subprocess.run(
        ["git", "status", "--porcelain", "--", str(POLICY_PATH)],
        cwd=root, text=True, capture_output=True, check=True,
    ).stdout.strip()
    if dirty:
        raise RuntimeError("host-maintenance policy has uncommitted changes")
    return revision


def run_uuid(value):
    if not isinstance(value, str) or str(uuid.UUID(value)) != value.lower():
        raise ValueError("run_id must be a UUID")
    return value


def utc_timestamp(value):
    if not isinstance(value, str):
        raise ValueError("missing timestamp")
    timestamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if timestamp.utcoffset() != dt.timedelta(0):
        raise ValueError("timestamp must be UTC")
    return timestamp


def read_authorization(path, *, host, run_id, revision, digest):
    try:
        if path is None:
            raise ValueError("missing proof")
        path = Path(path)
        parent = path.parent.stat()
        if parent.st_uid != os.geteuid() or parent.st_mode & 0o077:
            raise ValueError("handoff directory is not private")
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd) as stream:
            info = os.fstat(stream.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or stat.S_IMODE(info.st_mode) != 0o600):
                raise ValueError("handoff file must be private and owned by the adapter user")
            proof = json.load(stream)
        identity = {"host": host, "run_id": run_uuid(run_id),
                    "policy_revision": revision, "plan_digest": digest}
        if not isinstance(proof, dict) or any(proof.get(k) != v for k, v in identity.items()):
            raise ValueError("authorization does not match the reviewed plan")
        issued, consumed, expires = (
            utc_timestamp(proof.get(key)) for key in ("authorized_at", "consumed_at", "expires_at")
        )
        if not issued <= consumed < expires or expires - issued > AUTHORIZATION_TTL:
            raise ValueError("authorization has an invalid consumption window")
        return {**identity, "authorized_at": issued.isoformat(),
                "consumed_at": consumed.isoformat(), "expires_at": expires.isoformat()}
    except (OSError, ValueError) as exc:
        raise RuntimeError("APPLY_NOT_AUTHORIZED: invalid or missing consumed Core proof") from exc


def require_fresh_authorization(proof):
    if datetime.now(dt.timezone.utc) >= utc_timestamp(proof["expires_at"]):
        raise RuntimeError("APPLY_AUTHORIZATION_EXPIRED: Core authorization expired before apply")

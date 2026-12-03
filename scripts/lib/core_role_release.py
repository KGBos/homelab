"""Validate a root-controlled Core maintenance release manifest.

Callers must separately protect the manifest and release from modification.
This module never installs units or grants permission to deploy.
"""
import hashlib
from pathlib import Path
import re

UNITS = frozenset({
    'host-maintenance-audit.service', 'host-maintenance-audit.timer',
    'host-maintenance-notify.service', 'host-maintenance-notify.timer',
})


def verify_release(manifest, revision, release):
    if not isinstance(revision, str) or not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('invalid revision')
    if not isinstance(manifest, dict) or set(manifest) != {'revision', 'units'}:
        raise ValueError('invalid manifest')
    hashes = manifest['units']
    if manifest['revision'] != revision or not isinstance(hashes, dict) or set(hashes) != UNITS:
        raise ValueError('release or unit set mismatch')
    root = Path(release) / 'hosts/core/systemd'
    for unit in sorted(UNITS):
        expected = hashes[unit]
        if not isinstance(expected, str) or not re.fullmatch(r'[0-9a-f]{64}', expected):
            raise ValueError('invalid unit digest')
        path = root / unit
        if path.is_symlink() or not path.is_file():
            raise ValueError('missing or linked unit')
        if hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError('unit digest mismatch')

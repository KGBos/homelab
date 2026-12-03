"""Validate declared Core role keys without reading or changing a host."""
import base64
import binascii
import hashlib
import re
import subprocess

ROLES = frozenset({'steward', 'deployer'})
KEY_TYPES = frozenset({'ssh-ed25519', 'ssh-rsa', 'ecdsa-sha2-nistp256',
                       'ecdsa-sha2-nistp384', 'ecdsa-sha2-nistp521',
                       'sk-ssh-ed25519@openssh.com', 'sk-ecdsa-sha2-nistp256@openssh.com'})


def validate(declaration):
    if not isinstance(declaration, dict) or set(declaration) != ROLES:
        raise ValueError('exactly steward and deployer declarations are required')
    fingerprints, seats = set(), set()
    result = {}
    for role in sorted(ROLES):
        entries = declaration[role]
        if not isinstance(entries, list) or not entries:
            raise ValueError('each role requires at least one key')
        result[role] = []
        for entry in entries:
            if not isinstance(entry, dict) or set(entry) != {'seat', 'public_key'}:
                raise ValueError('invalid key declaration')
            seat, key = entry['seat'], entry['public_key']
            if not isinstance(seat, str) or not re.fullmatch(r'[a-z][a-z0-9-]{0,62}', seat):
                raise ValueError('invalid seat')
            if seat in seats:
                raise ValueError('seat declared more than once')
            seats.add(seat)
            if not isinstance(key, str) or len(key) > 16384:
                raise ValueError('invalid public key')
            parts = key.split(' ')
            if len(parts) != 2 or parts[0] not in KEY_TYPES:
                raise ValueError('invalid public key format')
            try:
                blob = base64.b64decode(parts[1], validate=True)
            except (binascii.Error, ValueError):
                raise ValueError('invalid public key encoding') from None
            if base64.b64encode(blob).decode('ascii') != parts[1] or len(blob) < 8:
                raise ValueError('invalid public key encoding')
            size = int.from_bytes(blob[:4], 'big')
            if size == 0 or len(blob) <= size + 4 or blob[4:4 + size] != parts[0].encode('ascii'):
                raise ValueError('public key type mismatch')
            try:
                checked = subprocess.run(['/usr/bin/ssh-keygen', '-l', '-f', '-'], input=key + '\n',
                                         text=True, stdout=subprocess.DEVNULL,
                                         stderr=subprocess.DEVNULL, timeout=5, check=False)
            except (OSError, subprocess.TimeoutExpired):
                raise ValueError('public key validation unavailable') from None
            if checked.returncode != 0:
                raise ValueError('invalid public key')
            fingerprint = hashlib.sha256(blob).hexdigest()
            if fingerprint in fingerprints:
                raise ValueError('public key declared more than once')
            fingerprints.add(fingerprint)
            result[role].append({'seat': seat, 'public_key': key, 'sha256': fingerprint})
        result[role].sort(key=lambda value: value['seat'])
    return result


def authorized_key_lines(declaration):
    """Render deterministic forced-command lines from validated public keys."""
    validated = validate(declaration)
    return {
        role: [f'restrict,command="/usr/local/libexec/core-role-ssh {role}" '
               f'{entry["public_key"]} {role}@{entry["seat"]}'
               for entry in entries]
        for role, entries in validated.items()
    }

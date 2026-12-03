#!/usr/bin/env python3
"""Tests for scripts/core-role-access check -> plan -> apply -> verify."""
import datetime as dt
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
ADAPTER = ROOT / 'scripts/core-role-access'


def make_ed25519_key(tmpdir: Path, name: str) -> str:
    key_path = tmpdir / name
    subprocess.run(['/usr/bin/ssh-keygen', '-t', 'ed25519', '-N', '', '-f', str(key_path)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    parts = key_path.with_suffix('.pub').read_text(encoding='utf-8').strip().split(' ')
    return f'{parts[0]} {parts[1]}'


class CoreRoleAccessAdapterTest(unittest.TestCase):
    def run_adapter(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(ADAPTER), *args, '--json'],
                              capture_output=True, text=True, check=False)

    def test_check_plan_apply_verify_lifecycle(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            target_root = base / 'rootfs'
            target_root.mkdir()

            # Pre-seed an existing sudoers file, leon-nopasswd (must stay untouched),
            # and an existing steward authorized_keys entry to verify additive merge + backups.
            sudoers_d = target_root / 'etc/sudoers.d'
            sudoers_d.mkdir(parents=True)
            (sudoers_d / 'leon-nopasswd').write_text('leon ALL=(ALL) NOPASSWD: ALL\n')
            (sudoers_d / 'homelab-steward').write_text('# stale\n')
            (sudoers_d / 'homelab-steward').chmod(0o440)

            steward_ssh = target_root / 'home/steward/.ssh'
            steward_ssh.mkdir(parents=True)
            steward_ssh.chmod(0o700)
            existing_key = make_ed25519_key(base, 'existing')
            existing_line = (
                f'restrict,command="/usr/local/libexec/core-role-ssh steward" '
                f'{existing_key} steward@existing-seat'
            )
            (steward_ssh / 'authorized_keys').write_text(existing_line + '\n')
            (steward_ssh / 'authorized_keys').chmod(0o600)

            decl_path = base / 'declaration.json'
            decl_path.write_text(json.dumps({
                'steward': [{'seat': 'helm', 'public_key': make_ed25519_key(base, 'helm')}],
                'deployer': [{'seat': 'warden', 'public_key': make_ed25519_key(base, 'warden')}],
            }))

            # 1. Check reports drift before apply.
            chk = self.run_adapter('check', '--declaration', str(decl_path),
                                   '--target-root', str(target_root))
            self.assertEqual(chk.returncode, 0, chk.stderr)
            chk_data = json.loads(chk.stdout)
            self.assertFalse(chk_data['compliant'])
            self.assertEqual(chk_data['status'], 'DRIFT')

            # 2. Plan produces deterministic plan_sha256.
            pln = self.run_adapter('plan', '--declaration', str(decl_path),
                                   '--target-root', str(target_root))
            self.assertEqual(pln.returncode, 0, pln.stderr)
            plan_data = json.loads(pln.stdout)
            self.assertEqual(plan_data['status'], 'PLAN_READY')
            plan_sha = plan_data['plan_sha256']

            # 3. Apply with wrong grant target fails closed and does not mutate.
            bad_grant = base / 'bad-grant.json'
            now = dt.datetime.now(dt.timezone.utc)
            bad_grant.write_text(json.dumps({
                'host': 'core',
                'action': 'apply-role-access',
                'target': '0' * 64,
                'not_before': (now - dt.timedelta(minutes=5)).isoformat(),
                'not_after': (now + dt.timedelta(minutes=5)).isoformat(),
                'approval_reference': 'issue:1',
            }))
            bad_res = self.run_adapter('apply', '--declaration', str(decl_path),
                                       '--target-root', str(target_root),
                                       '--grant', str(bad_grant))
            self.assertNotEqual(bad_res.returncode, 0)
            self.assertTrue(bad_grant.exists())

            # 4. Unprotected grant (0666) is rejected before consuming or mutating.
            grant_path = base / 'grant.json'
            grant_path.write_text(json.dumps({
                'host': 'core',
                'action': 'apply-role-access',
                'target': plan_sha,
                'not_before': (now - dt.timedelta(minutes=5)).isoformat(),
                'not_after': (now + dt.timedelta(minutes=5)).isoformat(),
                'approval_reference': 'leon:core-window-1',
            }))
            grant_path.chmod(0o666)
            unprot_res = self.run_adapter('apply', '--declaration', str(decl_path),
                                          '--target-root', str(target_root),
                                          '--grant', str(grant_path))
            self.assertNotEqual(unprot_res.returncode, 0)
            self.assertTrue(grant_path.exists())

            # 5. Dry-run with 0600 valid grant succeeds without consuming grant.
            grant_path.chmod(0o600)
            dry_res = self.run_adapter('apply', '--declaration', str(decl_path),
                                       '--target-root', str(target_root),
                                       '--grant', str(grant_path), '--dry-run')
            self.assertEqual(dry_res.returncode, 0, dry_res.stderr)
            self.assertFalse(json.loads(dry_res.stdout)['applied'])
            self.assertTrue(grant_path.exists())

            # 6. Real apply consumes grant, backs up sudoers & authorized_keys, applies additively.
            # Because existing_line is not in decl_path, additive apply preserves it and
            # post_check flags it as undeclared drift until reconciled.
            app_res = self.run_adapter('apply', '--declaration', str(decl_path),
                                       '--target-root', str(target_root),
                                       '--grant', str(grant_path))
            self.assertNotEqual(app_res.returncode, 0)
            app_data = json.loads(app_res.stdout)
            self.assertEqual(app_data['status'], 'APPLY_VERIFY_FAILED')
            self.assertEqual(app_data['post_check']['authorized_keys']['steward']['undeclared_count'], 1)
            self.assertFalse(grant_path.exists())

            backup_dir = Path(app_data['backup_dir'])
            self.assertTrue((backup_dir / 'sudoers-steward').exists())
            self.assertTrue((backup_dir / 'authorized_keys-steward').exists())

            # Additive preservation: existing steward key & leon-nopasswd untouched.
            steward_keys = (steward_ssh / 'authorized_keys').read_text(encoding='utf-8')
            self.assertIn(existing_line, steward_keys)
            self.assertIn('steward@helm', steward_keys)
            self.assertEqual((sudoers_d / 'leon-nopasswd').read_text(),
                             'leon ALL=(ALL) NOPASSWD: ALL\n')

            # 7. Check without declaration reports unverified, not HEALTHY.
            unchk = self.run_adapter('check', '--target-root', str(target_root))
            self.assertEqual(unchk.returncode, 0, unchk.stderr)
            unchk_data = json.loads(unchk.stdout)
            self.assertFalse(unchk_data['compliant'])
            self.assertTrue(unchk_data['authorized_keys']['steward']['unverified'])

            # 8. With full declaration matching all present keys, check is HEALTHY and verify passes.
            full_decl = base / 'full-declaration.json'
            full_decl.write_text(json.dumps({
                'steward': [
                    {'seat': 'existing-seat', 'public_key': existing_key},
                    {'seat': 'helm', 'public_key': json.loads(decl_path.read_text())['steward'][0]['public_key']},
                ],
                'deployer': json.loads(decl_path.read_text())['deployer'],
            }))
            chk2 = self.run_adapter('check', '--declaration', str(full_decl),
                                    '--target-root', str(target_root))
            self.assertEqual(chk2.returncode, 0, chk2.stderr)
            self.assertTrue(json.loads(chk2.stdout)['compliant'])

            ver = self.run_adapter('verify', '--declaration', str(full_decl),
                                   '--target-root', str(target_root))
            self.assertEqual(ver.returncode, 0, ver.stderr)
            ver_data = json.loads(ver.stdout)
            self.assertTrue(ver_data['verified'])
            self.assertEqual(ver_data['status'], 'VERIFIED')
            self.assertTrue(any(c['command'] == 'sudoers-dropin' for c in ver_data['boundary_checks']))

    def test_rejects_symlinked_authorized_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            target_root = base / 'rootfs'
            ssh_dir = target_root / 'home/steward/.ssh'
            ssh_dir.mkdir(parents=True)
            (ssh_dir / 'authorized_keys').symlink_to(base / 'elsewhere')
            chk = self.run_adapter('check', '--target-root', str(target_root))
            self.assertEqual(chk.returncode, 0, chk.stderr)
            self.assertFalse(json.loads(chk.stdout)['authorized_keys']['steward']['compliant'])


if __name__ == '__main__':
    unittest.main()

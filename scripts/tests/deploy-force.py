#!/usr/bin/env python3
"""Boundary and rollback tests for scripts/deploy-force."""
import datetime as dt
import hashlib
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/deploy-force'


def load_deploy_force():
    loader = importlib.machinery.SourceFileLoader('deploy_force', str(SCRIPT))
    spec = importlib.util.spec_from_loader('deploy_force', loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class DeployForceTest(unittest.TestCase):
    def test_cli_refuses_arbitrary_or_invalid_commands(self):
        for args in (['id'], ['install', 'not-a-sha'], ['status', 'extra']):
            res = subprocess.run([sys.executable, '-I', str(SCRIPT), *args],
                                 capture_output=True, text=True, check=False)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('deploy-force:', res.stderr)

    def test_protected_rejects_non_root_writable_and_symlink(self):
        mod = load_deploy_force()
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / 'unit'
            p.write_text('data')
            # Non-root owner fails protected()
            with self.assertRaises(ValueError):
                mod.protected(p)
            # Fake root stat with group-writable mode fails
            fake_stat = mock.Mock(st_uid=0, st_mode=stat.S_IFREG | 0o664)
            with mock.patch.object(Path, 'lstat', return_value=fake_stat):
                with self.assertRaises(ValueError):
                    mod.protected(p)

    def test_install_rolls_back_on_systemd_failure(self):
        mod = load_deploy_force()
        rev = 'a' * 40
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = root / 'srv'
            config = root / 'etc'
            units = root / 'units'
            backups = root / 'backups'
            staged = base / 'staged' / rev
            (staged / 'hosts/core/systemd').mkdir(parents=True)
            (base / 'releases').mkdir(parents=True)
            config.mkdir(parents=True)
            units.mkdir(parents=True)
            backups.mkdir(parents=True)

            # Old state to be restored on failure
            old_release = base / 'releases' / ('b' * 40)
            old_release.mkdir(parents=True)
            (base / 'current').symlink_to(old_release)
            (config / 'steward-pin').write_text(('b' * 40) + '\n')

            unit_hashes = {}
            for name in mod.UNIT_NAMES:
                (units / name).write_text('old-' + name)
                new_bytes = ('new-' + name).encode()
                (staged / 'hosts/core/systemd' / name).write_bytes(new_bytes)
                unit_hashes[name] = hashlib.sha256(new_bytes).hexdigest()

            manifest = {'revision': rev, 'units': unit_hashes}
            (config / 'release-manifest.json').write_text(json.dumps(manifest))

            def fake_command(argv, **kwargs):
                if argv[:2] == ['/usr/bin/systemctl', 'daemon-reload'] and not getattr(fake_command, 'failed', False):
                    fake_command.failed = True
                    raise subprocess.CalledProcessError(1, argv)
                return subprocess.CompletedProcess(argv, 0)

            release_mod = importlib.util.spec_from_file_location(
                'core_role_release', str(ROOT / 'scripts/lib/core_role_release.py'))
            rm = importlib.util.module_from_spec(release_mod)
            release_mod.loader.exec_module(rm)

            with mock.patch.multiple(mod, BASE=base, CONFIG=config, UNITS_DIR=units, BACKUPS=backups), \
                 mock.patch.object(mod, 'protected', return_value=mock.Mock(st_uid=0, st_mode=stat.S_IFREG | 0o644)), \
                 mock.patch.object(mod, 'protected_parents'), \
                 mock.patch.object(mod, 'verify_checkout'), \
                 mock.patch.object(mod, 'module', return_value=rm), \
                 mock.patch.object(mod, 'command', side_effect=fake_command):
                with self.assertRaises(RuntimeError) as ctx:
                    mod.install(rev)
            self.assertIn('prior files restored', str(ctx.exception))
            self.assertEqual((config / 'steward-pin').read_text(), ('b' * 40) + '\n')
            self.assertEqual(os.readlink(base / 'current'), str(old_release))
            for name in mod.UNIT_NAMES:
                self.assertEqual((units / name).read_text(), 'old-' + name)

    def test_change_audit_rolls_back_on_failure(self):
        mod = load_deploy_force()
        calls = []

        def fake_run(argv, **kwargs):
            if argv[1] == 'is-enabled':
                return subprocess.CompletedProcess(argv, 0, stdout='disabled\n', stderr='')
            if argv[1] == 'is-active':
                return subprocess.CompletedProcess(argv, 0, stdout='inactive\n', stderr='')
            raise AssertionError(f'unexpected run: {argv}')

        def fake_command(argv, **kwargs):
            calls.append(argv)
            if argv == ['/usr/bin/systemctl', 'enable', '--now', 'host-maintenance-audit.timer']:
                raise subprocess.CalledProcessError(1, argv)
            return subprocess.CompletedProcess(argv, 0)

        with mock.patch.object(mod.subprocess, 'run', side_effect=fake_run), \
             mock.patch.object(mod, 'command', side_effect=fake_command):
            with self.assertRaises(RuntimeError) as ctx:
                mod.change_audit(True)
        self.assertIn('prior state restored', str(ctx.exception))
        self.assertIn(['/usr/bin/systemctl', 'disable', 'host-maintenance-audit.timer'], calls)
        self.assertIn(['/usr/bin/systemctl', 'stop', 'host-maintenance-audit.timer'], calls)

    def test_status_accepts_inactive_timer_exit_3(self):
        mod = load_deploy_force()
        with mock.patch.object(mod.os, 'geteuid', return_value=0), \
             mock.patch.object(mod.sys, 'argv', ['deploy-force', 'status']), \
             mock.patch.object(mod.subprocess, 'run',
                               return_value=subprocess.CompletedProcess(['systemctl'], 3)):
            mod.main()

        with mock.patch.object(mod.os, 'geteuid', return_value=0), \
             mock.patch.object(mod.sys, 'argv', ['deploy-force', 'status']), \
             mock.patch.object(mod.subprocess, 'run',
                               return_value=subprocess.CompletedProcess(['systemctl'], 1)):
            with self.assertRaises(subprocess.CalledProcessError):
                mod.main()

    def test_install_cleans_up_temp_release_on_copy_failure(self):
        mod = load_deploy_force()
        rev = 'c' * 40
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = root / 'srv'
            config = root / 'etc'
            units = root / 'units'
            backups = root / 'backups'
            staged = base / 'staged' / rev
            (staged / 'hosts/core/systemd').mkdir(parents=True)
            (base / 'releases').mkdir(parents=True)
            config.mkdir(parents=True)
            units.mkdir(parents=True)
            backups.mkdir(parents=True)
            (config / 'release-manifest.json').write_text(json.dumps({'revision': rev, 'units': {}}))

            def fail_temp_verify(path, revision):
                if '.tmp-' in path.name:
                    raise ValueError('interrupted copy')

            release_mod = importlib.util.spec_from_file_location(
                'core_role_release', str(ROOT / 'scripts/lib/core_role_release.py'))
            rm = importlib.util.module_from_spec(release_mod)
            release_mod.loader.exec_module(rm)

            with mock.patch.multiple(mod, BASE=base, CONFIG=config, UNITS_DIR=units, BACKUPS=backups), \
                 mock.patch.object(mod, 'protected', return_value=mock.Mock(st_uid=0, st_mode=stat.S_IFREG | 0o644)), \
                 mock.patch.object(mod, 'protected_parents'), \
                 mock.patch.object(mod, 'verify_checkout', side_effect=fail_temp_verify), \
                 mock.patch.object(mod, 'module', return_value=rm):
                with self.assertRaises(ValueError):
                    mod.install(rev)
            self.assertFalse((base / 'releases' / rev).exists())
            self.assertEqual(list((base / 'releases').iterdir()), [])


if __name__ == '__main__':
    unittest.main()

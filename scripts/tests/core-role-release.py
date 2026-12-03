#!/usr/bin/env python3
import hashlib
from pathlib import Path
import runpy
import tempfile
import unittest

lib = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'lib/core_role_release.py'))
verify, units = lib['verify_release'], lib['UNITS']


class ReleaseManifestTest(unittest.TestCase):
    def test_exact_unit_hashes_and_revision(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            unitdir = root / 'hosts/core/systemd'
            unitdir.mkdir(parents=True)
            for unit in units:
                (unitdir / unit).write_text(unit)
            manifest = {'revision': 'a' * 40, 'units': {u: hashlib.sha256(u.encode()).hexdigest() for u in units}}
            verify(manifest, 'a' * 40, root)
            with self.assertRaises(ValueError):
                verify(manifest, 'b' * 40, root)
            (unitdir / next(iter(units))).write_text('modified')
            with self.assertRaises(ValueError):
                verify(manifest, 'a' * 40, root)

    def test_rejects_missing_extra_and_invalid_digests(self):
        with tempfile.TemporaryDirectory() as temp:
            for manifest in ({'revision': 'a' * 40, 'units': {}},
                             {'revision': 'a' * 40, 'units': {u: 'x' * 64 for u in units}},
                             {'revision': 'a' * 40, 'units': {**{u: '0' * 64 for u in units}, 'extra': '0' * 64}}):
                with self.assertRaises(ValueError):
                    verify(manifest, 'a' * 40, temp)


if __name__ == '__main__':
    unittest.main()

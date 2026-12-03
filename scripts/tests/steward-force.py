#!/usr/bin/env python3
import os
from pathlib import Path
import runpy
import stat
import subprocess
import sys
import tempfile
import unittest

script = Path(__file__).resolve().parents[1] / 'steward-force'
trusted_tree = runpy.run_path(str(script))['trusted_tree']


class ReleaseBoundaryTest(unittest.TestCase):
    def test_release_rejects_writable_and_symlink_entries(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            payload = root / 'file'
            payload.write_text('content')
            owner = os.getuid()
            trusted_tree(root, owner)
            payload.chmod(0o666)
            with self.assertRaises(ValueError):
                trusted_tree(root, owner)
            payload.chmod(0o644)
            (root / 'link').symlink_to(payload)
            with self.assertRaises(ValueError):
                trusted_tree(root, owner)

    def test_rejects_direct_arbitrary_command(self):
        result = subprocess.run([sys.executable, '-I', str(script), 'id'],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('refused', result.stderr)


if __name__ == '__main__':
    unittest.main()

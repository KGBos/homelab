#!/usr/bin/env python3
from pathlib import Path
import runpy
import unittest

arguments = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'core-role-login'))['arguments']


class LoginTest(unittest.TestCase):
    def test_only_own_forced_command(self):
        path = '/usr/local/libexec/core-role-ssh'
        self.assertEqual(arguments('steward', ['-c', path + ' steward']), [path, 'steward'])
        for account, argv in [('steward', []), ('steward', ['-c', 'id']),
                              ('steward', ['-c', path + ' deployer']),
                              ('deployer', ['-c', path + ' deployer;id']),
                              ('leon', ['-c', path + ' steward'])]:
            with self.subTest(account=account, argv=argv), self.assertRaises(ValueError):
                arguments(account, argv)


if __name__ == '__main__':
    unittest.main()

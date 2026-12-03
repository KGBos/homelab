#!/usr/bin/env python3
import datetime as dt
from pathlib import Path
import runpy
import unittest

validate = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'lib/core_role_grant.py'))['validate']


class GrantTest(unittest.TestCase):
    def test_window_and_scope(self):
        grant = {'host': 'core', 'action': 'install', 'target': 'a' * 40,
                 'not_before': '2026-12-03T12:00:00Z', 'not_after': '2026-12-03T13:00:00Z',
                 'approval_reference': 'record/123'}
        now = dt.datetime(2026, 12, 3, 12, 30, tzinfo=dt.timezone.utc)
        validate(grant, 'install', 'a' * 40, now)
        for action, target, when in [('install', 'b' * 40, now), ('enable-audit', 'a' * 40, now),
                                     ('install', 'a' * 40, now + dt.timedelta(hours=2))]:
            with self.subTest(action=action, target=target, when=when), self.assertRaises(ValueError):
                validate(grant, action, target, when)
        grant['not_before'] = '2026-12-03T12:00:00'
        with self.assertRaises(ValueError):
            validate(grant, 'install', 'a' * 40, now)


if __name__ == '__main__':
    unittest.main()

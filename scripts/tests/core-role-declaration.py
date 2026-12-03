#!/usr/bin/env python3
import base64
from pathlib import Path
import runpy
import unittest

module = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'lib/core_role_declaration.py'))
validate = module['validate']
authorized_key_lines = module['authorized_key_lines']


def key(byte):
    kind = b'ssh-ed25519'
    blob = len(kind).to_bytes(4, 'big') + kind + (32).to_bytes(4, 'big') + bytes([byte]) * 32
    return 'ssh-ed25519 ' + base64.b64encode(blob).decode('ascii')


class DeclarationTest(unittest.TestCase):
    def setUp(self):
        self.declaration = {'steward': [{'seat': 'steward', 'public_key': key(1)}],
                            'deployer': [{'seat': 'warden', 'public_key': key(2)}]}

    def test_valid_seat_keys(self):
        result = validate(self.declaration)
        self.assertEqual(result['steward'][0]['seat'], 'steward')
        self.assertEqual(len(result['deployer'][0]['sha256']), 64)
        line = authorized_key_lines(self.declaration)['steward'][0]
        self.assertTrue(line.startswith('restrict,command="/usr/local/libexec/core-role-ssh steward" '))
        self.assertTrue(line.endswith(' steward@steward'))

    def test_rejects_duplicate_keys_and_seats(self):
        self.declaration['deployer'][0]['public_key'] = key(1)
        with self.assertRaises(ValueError):
            validate(self.declaration)
        self.declaration['deployer'][0] = {'seat': 'steward', 'public_key': key(2)}
        with self.assertRaises(ValueError):
            validate(self.declaration)

    def test_rejects_options_comments_and_invalid_blob(self):
        for value in ('command=evil ' + key(1), key(1) + ' comment',
                      'ssh-ed25519 ' + base64.b64encode(b'bad-key').decode(),
                      'ssh-ed25519 !!!'):
            self.declaration['steward'][0]['public_key'] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                validate(self.declaration)


if __name__ == '__main__':
    unittest.main()

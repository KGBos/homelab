#!/usr/bin/env python3
"""Exercise the SSH command parser without invoking sudo or touching a host."""
import pathlib
import runpy
import os
import subprocess
import sys
import unittest

script = pathlib.Path(__file__).resolve().parents[1] / "core-role-ssh"
parse = runpy.run_path(str(script))["command"]


class ForcedCommandTest(unittest.TestCase):
    def test_allowed(self):
        for verb in ("check", "status", "latest"):
            self.assertEqual(parse("steward", verb)[-1], verb)
        run_id = "12345678-1234-4234-8234-123456789abc"
        self.assertEqual(parse("steward", "plan " + run_id)[-2:], ["plan", run_id])
        for verb in ("status", "enable-audit", "disable-audit"):
            self.assertEqual(parse("deployer", verb)[-1], verb)
        self.assertEqual(parse("deployer", "install " + "a" * 40)[-2:], ["install", "a" * 40])

    def test_refuses_commands_and_shell_metacharacters(self):
        for role, original in (("steward", "id"), ("steward", "plan"),
                               ("steward", "plan 12345678-1234-4234-8234-123456789abc;id"),
                               ("steward", "install " + "a" * 40),
                               ("deployer", "check"), ("deployer", "status;id"),
                               ("deployer", "install " + "a" * 39),
                               ("deployer", "install " + "a" * 40 + "\nid"),
                               ("deployer", "install " + "A" * 40),
                               ("deployer", "sudo -l"), ("root", "status")):
            with self.subTest(role=role, original=original), self.assertRaises(ValueError):
                parse(role, original)

    def test_process_refuses_without_executing_sudo(self):
        for role, original in (("steward", "id"), ("deployer", "status;id"),
                               ("deployer", "install " + "a" * 40 + " --force")):
            env = {**os.environ, "SSH_ORIGINAL_COMMAND": original}
            result = subprocess.run([sys.executable, "-I", str(script), role],
                                    env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("command refused", result.stderr)


if __name__ == "__main__":
    unittest.main()

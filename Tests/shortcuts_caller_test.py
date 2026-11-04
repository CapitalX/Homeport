"""Run with python3 Tests/shortcuts_caller_test.py; all credentials stay in temp HOME."""
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest


class ShortcutsCallerTests(unittest.TestCase):
    def test_create_rotate_preserve_and_refuse_invalid_files(self):
        script = Path(__file__).resolve().parents[1] / "pipeline/shortcuts-caller.sh"
        with tempfile.TemporaryDirectory() as home:
            env = dict(os.environ, HOME=home)
            env.pop("HOMEPORT_SHORTCUTS_FILE", None)
            path = Path(home) / "Library/Application Support/homeport/shortcuts.json"

            def run(*args):
                return subprocess.run([str(script), *args], env=env, capture_output=True, text=True)

            result = run("example-controller", "example-node")
            self.assertEqual(result.returncode, 0)
            token = result.stdout.strip()
            self.assertTrue(len(token) == 64 and all(c in "0123456789abcdef" for c in token))
            self.assertEqual(len(result.stdout.splitlines()), 1)
            self.assertFalse(token in result.stderr)
            doc = json.loads(path.read_text())
            entry = doc["callers"]["example-controller"]
            self.assertEqual(entry["node"], "example-node")
            self.assertTrue(entry["tokenSha256"] == hashlib.sha256(token.encode()).hexdigest())
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertFalse(token in path.read_text())
            doc["shortcuts"] = [{"name": "Example shortcut", "callers": ["example-controller"]}]
            path.write_text(json.dumps(doc))
            path.chmod(0o644)
            rotated = run("example-controller")
            self.assertEqual(rotated.returncode, 0)
            self.assertTrue(rotated.stdout.strip() != token)
            self.assertFalse(rotated.stdout.strip() in rotated.stderr)
            saved = json.loads(path.read_text())
            self.assertEqual(saved["shortcuts"], doc["shortcuts"])
            self.assertEqual(saved["callers"]["example-controller"]["node"], "example-node")
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertFalse(rotated.stdout.strip() in path.read_text())
            self.assertEqual([p.name for p in path.parent.iterdir()], ["shortcuts.json"])
            for invalid in ["not json", '{"version":true,"callers":{},"shortcuts":[]}',
                            '{"version":1,"callers":{},"shortcuts":[{"name":"A","callers":["missing"]}]}']:
                path.write_text(invalid)
                refused = run("example-controller", "example-node")
                self.assertNotEqual(refused.returncode, 0)
                self.assertEqual(refused.stdout, "")
                self.assertEqual(path.read_text(), invalid)
            path.unlink()
            path.symlink_to(path.parent / "missing")
            self.assertNotEqual(run("example-controller", "example-node").returncode, 0)
            path.unlink()
            self.assertNotEqual(run("new-controller").returncode, 0)
            self.assertFalse(path.exists())
            override = Path(home) / "alternate.json"
            env["HOMEPORT_SHORTCUTS_FILE"] = str(override)
            self.assertEqual(run("local-controller", "stdio").returncode, 0)
            self.assertTrue(override.exists())
            self.assertFalse(path.exists())


if __name__ == "__main__":
    unittest.main()

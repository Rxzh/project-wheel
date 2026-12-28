import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class CodexHooks(unittest.TestCase):
    def test_lifecycle(self):
        with tempfile.TemporaryDirectory(prefix="wheel test ") as home:
            root = Path(home)
            env = dict(os.environ, HOME=home, CODEX_HOME=home, TMUX_PANE="%3",
                       PROJECT_WHEEL_DIR=str(root / ".project-wheel"), PW_SKIP_EVENTS="")
            config = root / "hooks.json"
            original = {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "other"}]}]}}
            config.write_text(json.dumps(original))
            install = [sys.executable, "scripts/install-hooks.py", "--codex-only"]
            for _ in range(2):
                subprocess.run(install, env=env, check=True)
            hooks = json.loads(config.read_text())["hooks"]
            self.assertEqual(len(hooks["Stop"]), 2)
            wheel = root / ".project-wheel"
            registry = wheel / "codex-sessions" / "test-123.json"
            journal = wheel / "events.jsonl"
            for event, expected in [("SessionStart", "idle"), ("UserPromptSubmit", "busy"),
                                    ("PermissionRequest", "waiting"), ("PostToolUse", "busy"),
                                    ("Interrupt", "idle"), ("Stop", "idle"), ("SessionEnd", None)]:
                data = dict(session_id="test-123", cwd="/work", hook_event_name=event,
                            tool_input="SECRET", prompt="é" * 550)
                subprocess.run(hooks[event][-1]["hooks"][0]["command"], shell=True,
                               input=json.dumps(data), text=True, env=env, check=True)
                line = json.loads(journal.read_text().splitlines()[-1])
                self.assertEqual(line["agent"], "codex")
                self.assertEqual(line["tmux"], "%3")
                self.assertEqual(len(line["payload"]["prompt"]), 500)
                self.assertNotIn("SECRET", journal.read_text())
                if expected:
                    self.assertEqual(json.loads(registry.read_text())["status"], expected)
                else:
                    self.assertFalse(registry.exists())
            subprocess.run(install + ["--uninstall"], env=env, check=True)
            self.assertEqual(json.loads(config.read_text()), original)

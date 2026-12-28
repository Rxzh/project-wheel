import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


def task(**extra):
    return dict(id="a", type="shell", status="running", description="build", **extra)


class BackgroundCount(unittest.TestCase):
    def emit(self, raw, no_jq):
        with tempfile.TemporaryDirectory(prefix="wheel test ") as home:
            env = dict(os.environ, HOME=home, PROJECT_WHEEL_DIR=home,
                       PW_NO_JQ="1" if no_jq else "")
            subprocess.run(["sh", "hooks/emit.sh"], input=raw, encoding="utf-8", env=env, check=True)
            return json.loads((Path(home) / "events.jsonl").read_text(encoding="utf-8"))["payload"]

    def test_same_count_with_and_without_jq(self):
        tricky = task(command='echo "}],[{" \\ , "background_tasks": [1,2,3] é',
                      nested={"list": [1, [2, 3], {}], "none": []})
        cases = [
            ("missing", {}, 0),
            ("null", {"background_tasks": None}, 0),
            ("zero", {"background_tasks": []}, 0),
            ("one", {"background_tasks": [task()]}, 1),
            ("two", {"background_tasks": [task(), task()]}, 2),
            ("several", {"background_tasks": [task() for _ in range(12)]}, 12),
            ("tricky", {"background_tasks": [tricky, task(), tricky]}, 3),
        ]
        for name, extra, expected in cases:
            data = dict(session_id="s", cwd="/work", hook_event_name="Stop",
                        last_assistant_message='Set "background_tasks": [1, 2] <BG> }]', **extra,
                        session_crons=[{"id": "c"}, {"id": "d"}])
            for layout in (dict(separators=(",", ":")), dict(indent=2, ensure_ascii=False)):
                raw = json.dumps(data, **layout)
                for no_jq in (False, True):
                    if not no_jq and not shutil.which("jq"):
                        continue
                    with self.subTest(name, no_jq=no_jq, layout=layout):
                        payload = self.emit(raw, no_jq)
                        self.assertEqual(payload["bg"], expected)
                        self.assertEqual(payload["last_assistant_message"], data["last_assistant_message"])


if __name__ == "__main__":
    unittest.main()

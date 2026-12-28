import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest

EMIT = Path(__file__).resolve().parent.parent / "hooks" / "emit.sh"


class Hook(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="wheel test ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.dir = self.home / "wheel"
        self.journal = self.dir / "events.jsonl"

    def emit(self, payload, jq=True, **env):
        """Run the hook as an agent would, and return the line it added."""
        full = dict(os.environ, HOME=str(self.home), PROJECT_WHEEL_DIR=str(self.dir),
                    TMUX_PANE="%3", CLAUDE_CODE_ENTRYPOINT="cli", PW_NO_JQ="" if jq else "1")
        full.update(env)
        raw = payload if isinstance(payload, str) else json.dumps(payload, ensure_ascii=False)
        run = subprocess.run(["sh", str(EMIT)], input=raw.encode(), env=full, capture_output=True)
        self.assertEqual(run.returncode, 0, "a hook must never fail")
        self.stdout = run.stdout.decode()
        lines = self.journal.read_bytes().splitlines() if self.journal.exists() else []
        return json.loads(lines[-1].decode()) if lines else None

    def registry(self, cid="c-1"):
        return json.loads((self.dir / "agy-sessions" / (cid + ".json")).read_text())


class Both:
    """What the app relies on, with jq and with the textual fallback."""
    jq = True

    def claude(self, event, **more):
        return self.emit(dict(hook_event_name=event, session_id="s-1", cwd="/work/my app", **more), jq=self.jq)

    def agy(self, event, **more):
        return self.emit(dict(hookEventName=event, conversationId="c-1", cwd="/work", **more), jq=self.jq)

    def test_claude_event(self):
        line = self.claude("UserPromptSubmit", prompt='Say "hé" \\ then\nstop')
        self.assertIsInstance(line["ts"], int)
        self.assertTrue(line["host"])
        self.assertEqual((line["tmux"], line["entry"]), ("%3", "cli"))
        self.assertNotIn("agent", line)
        payload = line["payload"]
        self.assertEqual(payload["hook_event_name"], "UserPromptSubmit")
        self.assertEqual(payload["session_id"], "s-1")
        self.assertEqual(payload["cwd"], "/work/my app")
        self.assertEqual(payload["prompt"], 'Say "hé" \\ then\nstop')
        self.assertEqual(self.stdout, "", "output would reach the conversation")

    def test_claude_event_details(self):
        for event, key, value in [("SessionStart", "source", "compact"),
                                  ("PermissionRequest", "tool_name", "Bash"),
                                  ("Notification", "notification_type", "idle_prompt"),
                                  ("Stop", "last_assistant_message", "Done")]:
            with self.subTest(event):
                self.assertEqual(self.claude(event, **{key: value})["payload"][key], value)

    def test_entrypoint_is_reported(self):
        payload = dict(hook_event_name="Stop", session_id="s-1", cwd="/w")
        self.assertEqual(self.emit(payload, self.jq, CLAUDE_CODE_ENTRYPOINT="sdk-cli")["entry"], "sdk-cli")
        self.assertEqual(self.emit(payload, self.jq, CLAUDE_CODE_ENTRYPOINT='a"b\\')["entry"], "ab")

    def test_tool_data_stays_out_and_files_are_private(self):
        self.claude("PostToolUse", tool_name="Bash", tool_input={"command": "SECRET"}, tool_response="SECRET")
        self.assertNotIn("SECRET", self.journal.read_text())
        self.assertEqual(stat.S_IMODE(self.journal.stat().st_mode), 0o600)

    def test_long_text_is_truncated(self):
        self.assertEqual(self.claude("UserPromptSubmit", prompt="x" * 2000)["payload"]["prompt"], "x" * 500)

    def test_agy_events(self):
        for event, more, mapped, status, bg in [
                ("SessionStart", {}, "SessionStart", "idle", None),
                ("PreInvocation", {"lastUserInput": "Hello"}, "UserPromptSubmit", "busy", None),
                ("PostToolUse", {}, "PostToolUse", "busy", None),
                ("Stop", {"fullyIdle": False}, "Stop", "shell", 1),
                ("Stop", {"fullyIdle": True}, "Stop", "idle", 0),
                ("Stop", {"terminationReason": "ERROR", "fullyIdle": True}, "StopFailure", "idle", 0)]:
            with self.subTest(event=event, **more):
                line = self.agy(event, **more)
                self.assertEqual(json.loads(self.stdout), {}, "agy expects a JSON answer")
                self.assertEqual(line["agent"], "agy")
                self.assertEqual(line["payload"]["hook_event_name"], mapped)
                self.assertEqual(line["payload"]["session_id"], "c-1")
                self.assertEqual(line["payload"]["cwd"], "/work")
                self.assertEqual(line["payload"].get("bg"), bg)
                self.assertEqual(line["payload"].get("prompt"), more.get("lastUserInput"))
                entry = self.registry()
                self.assertEqual((entry["sessionId"], entry["agent"], entry["kind"], entry["status"]),
                                 ("c-1", "agy", "interactive", status))
                self.assertEqual(entry["statusUpdatedAt"], line["ts"] * 1000)

    def test_agy_remote_control_link(self):
        log = self.home / ".gemini" / "antigravity-cli" / "log" / "cli-1.log"
        log.parent.mkdir(parents=True)
        started = "conversation c-1\nproject ID: proj-1\n[remote-control-abc-v2] Starting V2 remote control connection\n"
        url = "https://antigravity.google.com/r/abc-v2?p=c%2Fc-1%3Fproject%3Dproj-1"
        log.write_text(started)
        self.assertEqual(self.agy("PreInvocation")["remoteUrl"], url)
        self.assertEqual(self.registry()["remoteUrl"], url)
        log.write_text(started + "Remote control disabled\n")
        self.assertEqual(self.agy("PostToolUse")["remoteUrl"], url, "the log is not read on PostToolUse")
        self.assertFalse(self.agy("Stop").get("remoteUrl"))

    def test_nested_keys_do_not_replace_the_session(self):
        nested = {"session_id": "other", "cwd": "/other", "conversationId": "c-2",
                  "text": 'a \\" }] \\', "list": [{"cwd": "/other"}]}
        payload = self.claude("PostToolUse", tool_input=nested, tool_response=[nested])["payload"]
        self.assertEqual((payload["hook_event_name"], payload["session_id"], payload["cwd"]),
                         ("PostToolUse", "s-1", "/work/my app"))

    def test_agy_nested_keys_do_not_replace_the_conversation(self):
        nested = {"conversationId": "c-2", "cwd": "/other", "fullyIdle": False, "terminationReason": "ERROR"}
        line = self.agy("Stop", fullyIdle=True, details=nested)
        self.assertEqual(line["payload"], dict(hook_event_name="Stop", session_id="c-1", cwd="/work", bg=0))
        self.assertEqual(self.registry()["status"], "idle")

    def test_agy_directory_defaults_to_the_workspace(self):
        line = self.emit(dict(hookEventName="Stop", conversationId="c-1", workspacePaths=["/w s", "/b"]), self.jq)
        self.assertEqual(line["payload"]["cwd"], "/w s")
        self.assertEqual(self.registry()["cwd"], "/w s")

    def test_agy_stop_is_not_confused_by_other_fields(self):
        line = self.agy("Stop", terminationReason="DONE", fullyIdle=True, other=False, last="ERROR")
        self.assertEqual((line["payload"]["hook_event_name"], line["payload"]["bg"]), ("Stop", 0))

    def test_truncation_keeps_whole_characters_in_any_locale(self):
        payload = dict(hook_event_name="UserPromptSubmit", session_id="s-1", prompt="a" + "é😀" * 400)
        for locale in ("C", "en_US.UTF-8"):
            with self.subTest(locale):
                self.assertEqual(self.emit(payload, self.jq, LC_ALL=locale)["payload"]["prompt"],
                                 payload["prompt"][:500])

    def test_journal_is_bounded(self):
        self.dir.mkdir()
        self.journal.write_text("".join('{"n":%d,"pad":"%s"}\n' % (i, "x" * 400) for i in range(6000)))
        self.claude("Stop")
        lines = self.journal.read_text().splitlines()
        self.assertEqual(len(lines), 4000)
        self.assertEqual(json.loads(lines[0])["n"], 2001)
        self.assertEqual(json.loads(lines[-1])["payload"]["session_id"], "s-1")


class WithJq(Both, Hook):
    def test_background_tasks_are_counted(self):
        self.assertEqual(self.claude("Stop", background_tasks=[{}, {}])["payload"]["bg"], 2)
        self.assertEqual(self.claude("Stop")["payload"]["bg"], 0)

    def test_malformed_input_writes_nothing(self):
        self.assertIsNone(self.emit("not json"))


class WithoutJq(Both, Hook):
    jq = False


if __name__ == "__main__":
    unittest.main()

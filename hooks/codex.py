"""Codex command hook. Only persist fields used by Project Wheel."""
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time


def owner():
    # A hook may be launched through a shell. Find the long-lived CLI.
    if os.name == "nt":
        return 0, "cli"
    pid = os.getppid()
    for _ in range(12):
        if pid <= 1:
            break
        row = subprocess.run(["ps", "-p", str(pid), "-o", "ppid=,command="],
                             capture_output=True, text=True).stdout.strip().split(None, 1)
        if len(row) != 2:
            break
        parent, command = row
        if re.search(r"^(?:/.*?/)?codex(?: |$)", command):
            if re.search(r"\bcodex (exec|review)\b", command):
                return pid, "sdk-exec"
            return pid, "chatgpt" if "app-server" in command else "cli"
        pid = int(parent)
    return 0, "cli"


def main():
    data = json.load(sys.stdin)
    sid = data.get("session_id", "")
    if data.get("agent_id") or not re.fullmatch(r"[a-zA-Z0-9_-]{1,160}", sid):
        return
    try:
        pid, entry = owner()
    except (OSError, ValueError):
        pid, entry = 0, "cli"
    if entry == "sdk-exec":
        return
    os.umask(0o077)
    root = Path(os.getenv("PROJECT_WHEEL_DIR") or Path.home() / ".project-wheel")
    directory = root / "codex-sessions"
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / (sid + ".json")
    event = data["hook_event_name"]
    now = time.time()
    pane = os.getenv("TMUX_PANE", "")
    payload = {key: data[key][:500] for key in
               ("hook_event_name", "session_id", "source", "prompt", "last_assistant_message", "tool_name")
               if isinstance(data.get(key), str)}
    payload["cwd"] = data.get("cwd") or os.getcwd()
    if event == "SessionEnd":
        path.unlink(missing_ok=True)
    else:
        status = {"SessionStart": "idle", "Stop": "idle", "Interrupt": "idle",
                  "PermissionRequest": "waiting"}.get(event, "busy")
        record = dict(sessionId=sid, agent="codex", kind="interactive", pid=pid,
                      cwd=payload["cwd"], tmux=pane, entrypoint=entry,
                      status=status, statusUpdatedAt=int(now * 1000))
        with tempfile.NamedTemporaryFile(mode="w", dir=directory, delete=False) as tmp:
            json.dump(record, tmp)
        os.replace(tmp.name, path)
    line = dict(ts=now, host=socket.gethostname().split(".")[0], agent="codex",
                tmux=pane, entry=entry, payload=payload)
    journal = root / "events.jsonl"
    with journal.open("a", encoding="utf-8") as f:
        f.write(json.dumps(line, ensure_ascii=False) + "\n")
    if journal.stat().st_size > 2000000:
        with journal.open("rb") as f:
            lines = f.readlines()
        journal.write_bytes(b"".join(lines[-4000:]))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError):
        pass  # A monitoring failure must never block a turn.

#!/usr/bin/env python3
"""Install (or remove with --uninstall) the Project Wheel hooks for Claude Code
(~/.claude/settings.json) and Antigravity CLI (~/.gemini/config/hooks.json).
Idempotent; keeps any other hooks; writes a backup.

Usage: install-hooks.py [--uninstall] [--claude-only | --agy-only]
The hook script is copied to ~/.project-wheel/emit.sh so the settings entry
does not depend on where this repo lives.
"""
import json, os, shutil, sys, time

CLAUDE_EVENTS = [
    "SessionStart", "SessionEnd", "UserPromptSubmit", "Stop", "StopFailure",
    "PermissionRequest", "Notification", "PostToolUse",
]
HOME = os.path.expanduser("~")
WHEEL_DIR = os.path.join(HOME, ".project-wheel")
HOOK_DST = os.path.join(WHEEL_DIR, "emit.sh")
COMMAND = '"$HOME/.project-wheel/emit.sh"'
CLAUDE_SETTINGS = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR", os.path.join(HOME, ".claude")), "settings.json")
AGY_HOOKS = os.path.join(os.environ.get("GEMINI_CONFIG_DIR", os.path.join(HOME, ".gemini", "config")), "hooks.json")


def is_ours(group):
    return any("project-wheel/emit.sh" in h.get("command", "") for h in group.get("hooks", []))


def write_json_atomic(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, path)


def install_claude(uninstall):
    settings = {}
    if os.path.exists(CLAUDE_SETTINGS):
        with open(CLAUDE_SETTINGS) as f:
            settings = json.load(f)
        shutil.copy2(CLAUDE_SETTINGS, CLAUDE_SETTINGS + ".project-wheel-backup-%d" % time.time())
    elif uninstall:
        return

    hooks = settings.get("hooks", {})
    for event in list(hooks):
        hooks[event] = [g for g in hooks[event] if not is_ours(g)]
        if not hooks[event]:
            del hooks[event]

    if not uninstall:
        events = [e for e in CLAUDE_EVENTS if e not in os.environ.get("PW_SKIP_EVENTS", "").split(",")]
        for event in events:
            hooks.setdefault(event, []).append(
                {"hooks": [{"type": "command", "command": COMMAND, "timeout": 5}]}
            )

    if hooks:
        settings["hooks"] = hooks
    else:
        settings.pop("hooks", None)

    write_json_atomic(CLAUDE_SETTINGS, settings)
    print(("removed from " if uninstall else "installed in ") + CLAUDE_SETTINGS)


def install_agy(uninstall):
    hooks = {}
    if os.path.exists(AGY_HOOKS):
        with open(AGY_HOOKS) as f:
            hooks = json.load(f)
        shutil.copy2(AGY_HOOKS, AGY_HOOKS + ".project-wheel-backup-%d" % time.time())
    elif uninstall:
        return

    hooks.pop("project-wheel", None)

    if not uninstall:
        handler = {"type": "command", "command": COMMAND, "timeout": 5}
        hooks["project-wheel"] = {
            "SessionStart": [handler],
            "PreInvocation": [handler],
            "PostToolUse": [{"matcher": "*", "hooks": [handler]}],
            "Stop": [handler],
        }

    write_json_atomic(AGY_HOOKS, hooks)
    print(("removed from " if uninstall else "installed in ") + AGY_HOOKS)


def main():
    uninstall = "--uninstall" in sys.argv
    claude_only = "--claude-only" in sys.argv
    agy_only = "--agy-only" in sys.argv

    if not uninstall:
        os.makedirs(WHEEL_DIR, exist_ok=True)
        src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "hooks", "emit.sh")
        if os.path.exists(src):
            shutil.copy2(src, HOOK_DST)
        os.chmod(HOOK_DST, 0o755)

    if not agy_only:
        install_claude(uninstall)
    if not claude_only:
        install_agy(uninstall)


if __name__ == "__main__":
    main()

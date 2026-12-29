# Project Wheel

Menu-bar app for macOS that shows every Claude Code, Codex and Antigravity CLI (`agy`)
session you have running, local or on remote machines, and which ones are waiting
for you.

## Codex

Run `python3 scripts/install-hooks.py --codex-only` with Python 3.8+ on each
machine running Codex. In Codex, review and trust the Project Wheel commands
with [`/hooks`](https://learn.chatgpt.com/docs/hooks), then start or resume a
thread. Add `--uninstall` to remove the registrations.

Connect the remote machine in ChatGPT on the Mac and list its SSH alias in
`remotes` as usual. Project Wheel uses the host ID remembered by ChatGPT for
the thread when available. Otherwise it opens the thread by ID alone. If ChatGPT
cannot resolve it, set `"codexHostIds": {"lab": "<ChatGPT host ID>"}` in
`~/.project-wheel/config.json` using the SSH alias as key and the `hostId`
from a working thread link as value. This setting takes precedence.

Local CLI sessions use the terminal or tmux. Without a detectable process ID
(including on Windows), entries expire after 12 hours without an event if
Codex misses SessionEnd.

## How it works

- **Hooks.** `hooks/emit.sh` is registered as a Claude Code hook (`~/.claude/settings.json`)
  and an Antigravity CLI hook (`~/.gemini/config/hooks.json`) on each machine.
  Codex uses `hooks/codex.py` via `$CODEX_HOME/hooks.json` (default `~/.codex/hooks.json`).
  Each hook appends one JSON line per event (prompt submitted, turn finished, permission
  requested, session start/end) to `~/.project-wheel/events.jsonl`.
  Unattended sessions are left out: scheduled tasks, and headless runs
  (`claude -p`, Agent SDK) that scripts and apps start.
- **Local sessions.** The app tails the local journal and reads
  `~/.claude/sessions/*.json` (Claude Code) and `~/.project-wheel/agy-sessions/*.json`
  (`agy`) and `~/.project-wheel/codex-sessions/*.json` (Codex) for liveness, pid and tmux pane.
- **Remote sessions.** For each host in `~/.project-wheel/config.json`, the app
  keeps one SSH connection open that streams the remote journal and, every few
  seconds, a snapshot of the remote session registries. It reconnects on failure.
  Hosts are names from `~/.ssh/config`, so ProxyJump works. The remote login
  shell must be bash (on Windows: OpenSSH Server with Git Bash as DefaultShell;
  the hook works without `jq` there).
- **Switching.** Clicking a local session selects its tmux pane and raises the
  window showing it, in Terminal, iTerm2, Ghostty or VS Code (see
  [Terminal apps](#terminal-apps)). Remote Claude sessions open Claude Desktop, on the
  session itself when it has a remote-control id. Remote Codex threads open
  in ChatGPT via `codex://threads/<id>`. Remote `agy` sessions open
  their Remote Control link in Safari (reusing an existing tab when possible;
  optional per-host URLs can be set via `"agyRemoteUrls"` in
  `~/.project-wheel/config.json`).
- **Places on the wheel.** Each project keeps its direction on the wheel whatever
  its status, and finds it again when it comes back (`~/.project-wheel/wheel.json`).
  The wheel holds eight projects per page: scroll or press Tab for the next page.
  A dot per page at the bottom of the centre takes the colour of the most urgent
  project waiting there. A project on a later page moves up when an earlier page
  has room. Esc closes the wheel.
  The wheel is drawn in Liquid Glass on macOS 26 and later, in a standard blurred
  material before.
- **Attached windows.** ⌃⌥A captures the frontmost window and opens the wheel in
  attach mode: the centre names the window (app, title, current project) and
  choosing a sector attaches it to that project (choosing its current project
  detaches it). A window belongs to one project at most. Attachments live in
  `~/.project-wheel/windows.json`, keyed on `local:` or `remote:` plus the
  session's directory, and disappear once the window or its app is gone.
- **Focus mode.** On a switch (wheel or menu), the app hides every app that has
  no window attached to the project (except Terminal for a local session, Claude
  for a remote one), raises the attached windows, then brings the session
  forward so it ends on top. Toggle it with « Mode focus » in the menu (on by
  default). This needs the Accessibility permission, asked for on the first ⌃⌥A;
  without it switching works as before. Release builds keep the same signature, so
  the permission survives updates; a local build is ad-hoc signed unless a
  "ProjectWheel Local Signing" certificate is in the keychain, and then each
  rebuild may require granting the permission again.

- **Free projects and names.** "Nouveau projet" in the menu creates a project
  with no session behind it: only attached windows. Any project can be renamed
  (pencil on hover, or right-click); free projects can be deleted, which detaches
  their windows. Stored in `~/.project-wheel/projects.json`.

- **Layouts.** Right-click a project, "Enregistrer la disposition des fenêtres":
  the position and size of its session window and attached windows are stored
  per display configuration (`~/.project-wheel/layouts.json`) and restored on
  each switch.
- **Background work.** A session whose turn ended while background tasks are
  still running shows "Tourne en fond", not "À toi".
- **Dead sessions.** A terminal session with no registry entry is dropped after
  30 seconds, and the sessions of a remote that stays unreachable for a minute
  are dropped until it reconnects. The ↻ button in the menu starts over from the
  journals and registries and reconnects the remotes at once.
- **Diagnostics.** `~/.project-wheel/app.log` records attachments, raises and layouts.

## Terminal apps

What a switch, and a saved layout, can reach for a local session:

| App | Raises | Layout | Needs |
| --- | --- | --- | --- |
| Terminal | window and tab | yes | Automation permission |
| iTerm2 | window, tab and split pane | yes | Automation permission |
| Ghostty | window, tab and split | yes | Ghostty 1.4, `macos-applescript` left on, Automation permission |
| VS Code | window only | yes | Accessibility permission |

macOS asks for the Automation permission on the first switch to each app.
Saving or restoring a layout needs the Accessibility permission in every app.

VS Code has no way to find or select a terminal from outside, so the window is
picked by its title: the one with the session's folder, or a parent of it, open.
This relies on the default `window.title` and separator, and on the window being
on the current Space.

When the window cannot be told apart (older Ghostty, two VS Code windows on
folders of the same name…), the app comes forward as it is, and the session's
window is left out of the layout. A detached tmux session still opens in
Terminal, and with iTerm2's tmux integration (`tmux -CC`) the window raised is
the one that started it.

## Install

Requires macOS 14 or later (Apple Silicon or Intel).

1. Download `ProjectWheel-<version>.zip` from the
   [latest release](https://github.com/Rxzh/project-wheel/releases/latest) and unzip it.
2. Move `ProjectWheel.app` to `/Applications`. The app is not notarized, so clear
   the quarantine flag before the first launch:
   `xattr -dr com.apple.quarantine /Applications/ProjectWheel.app`
3. Install the hooks on each machine running an agent, from the unzipped folder:
   `python3 scripts/install-hooks.py`
4. Optionally list remote hosts (see below), then open the app.

## Build from source

```sh
python3 scripts/install-hooks.py     # on each machine (add --uninstall to remove)
echo '{"remotes":["myserver"]}' > ~/.project-wheel/config.json
./scripts/build-app.sh && open build/ProjectWheel.app
```

Builds with the Command Line Tools alone (no Xcode); `--universal` builds for
both Apple Silicon and Intel. Debug the derived state with
`build/ProjectWheel.app/Contents/MacOS/ProjectWheel --dump`.

Tests: `swift test` for the session rules (needs Xcode) and
`python3 -m unittest discover -s Tests` for the hooks (needs `jq`).

## Roadmap

1. ~~Hooks and journal, local and remote~~
2. ~~Menu-bar list with status~~
3. ~~Radial wheel on ⌃⌥Space (hold, aim, release; quick tap keeps it open), reminder card in the centre~~
4. ~~Focus mode: windows attached by hand (⌃⌥A), raised on a switch, the rest hidden~~
5. ~~Saved window layouts per display configuration~~

## License

MIT, see [LICENSE](LICENSE).

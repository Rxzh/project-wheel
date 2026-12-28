#!/bin/sh
# Project Wheel hook: append one slim JSON line per Claude Code or Antigravity
# CLI (agy) hook event to a per-machine journal. The Mac app tails this file
# (locally, or over SSH for remote machines). Must stay fast and never fail.
#
# Only the fields the app needs are kept, with long strings truncated: tool
# inputs and outputs never reach the journal, and the file is private (0600).
umask 077
dir="${PROJECT_WHEEL_DIR:-$HOME/.project-wheel}"
journal="$dir/events.jsonl"
mkdir -p "$dir" 2>/dev/null
ts=$(date +%s)
host=$(hostname -s 2>/dev/null || hostname)
raw=$(cat)

# Reads a JSON object and prints it on one line, with the strings (keys
# included) of nested objects and arrays emptied, so that a textual search only
# finds top-level keys. The paths in workspacePaths are kept. Splitting on
# quotes, and dropping most of a long string (a field is cut at 500 characters,
# 3000 bytes at most), keeps this fast on large tool outputs.
top_level() {
  tr -d '\n\r' | LC_ALL=C awk '
    BEGIN { RS = "\"" }
    NR > 1 {
      if (in_string && escaped) {
        if (show) printf "\""
        if (size > 3000) show = 0
      }
      else {
        printf "\""
        in_string = !in_string
        if (in_string) { show = depth == 1 || (depth == 2 && key == "workspacePaths"); size = 0; text = $0 }
        else if (depth == 1) key = text
      }
    }
    in_string {
      if (show) printf "%s", $0
      size += length($0)
      escaped = match($0, /\\+$/) ? RLENGTH % 2 : 0
      next
    }
    { printf "%s", $0; depth += gsub(/[[{]/, "&") - gsub(/[]}]/, "&") }'
}

# Without jq (e.g. Git Bash on Windows), fields are extracted textually from
# $flat. string_after prints the JSON string that follows a pattern, cut at 500
# characters without breaking an escape or a UTF-8 sequence, so it can be
# re-emitted verbatim. It works on bytes, hence the C locale.
string_after() {
  printf '%s\n' "$flat" | LC_ALL=C sed -nE "s/.*$1\"(([^\"\\\\]|\\\\.)*)\".*/\1/p" | LC_ALL=C awk '{
    n = length($0)
    i = 1
    for (c = 0; c < 500 && i <= n; c++) {
      if (substr($0, i, 1) == "\\") {
        # \n, \u00e9, or a pair such as \ud83d\ude00
        i += substr($0, i + 1, 1) != "u" ? 2 : (substr($0, i + 2, 2) ~ /^[dD][89abAB]/ ? 12 : 6)
      } else {
        i++
        while (i <= n && substr($0, i, 1) >= "\200" && substr($0, i, 1) < "\300") i++
      }
    }
    printf "%s", substr($0, 1, i - 1)
  }'
}
field() { string_after "\"$1\" *: *"; }

# Detect Antigravity CLI (agy) payload: camelCase "hookEventName" + "conversationId".
case "$raw" in
  *\"hookEventName\"*)
    # Always emit a valid JSON object for agy hooks.
    printf '{}\n'

    # Walk up the process tree to find the agy CLI (or its language server) PID.
    agy_pid=0
    p=$$
    i=0
    while [ "$i" -lt 16 ] && [ "$p" -gt 1 ]; do
      comm=$(ps -o comm= -p "$p" 2>/dev/null | awk '{print $1}')
      base=$(basename "$comm" 2>/dev/null)
      case "$base" in
        agy|agy-cli) agy_pid=$p; break ;;
        language_server*) [ "$agy_pid" -eq 0 ] && agy_pid=$p ;;
      esac
      pp=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
      [ -z "$pp" ] && break
      p=$pp
      i=$((i + 1))
    done

    agy_dir="$dir/agy-sessions"
    mkdir -p "$agy_dir" 2>/dev/null

    # Remote-control link of this conversation, when it has been turned on with
    # /remote-control:
    #   https://antigravity.google.com/r/<instance>?p=c%2F<conversation>%3Fproject%3D<project>
    # The instance is a per-process id with a version suffix ("…-v2"); without
    # the p parameter the page lists every remote-controlled session.
    # agy exposes that id nowhere but in its log, so read it there: the
    # newest log that mentions the conversation, and in it the last time remote
    # control was started (or stopped). Skipped on PostToolUse, which fires often:
    # the link found at the last prompt is in the registry entry.
    one=$(printf '%s' "$raw" | top_level)
    cid0=$(printf '%s' "$one" | sed -nE 's/.*"conversationId" *: *"([0-9A-Za-z-]+)".*/\1/p')
    ev0=$(printf '%s' "$one" | sed -nE 's/.*"hookEventName" *: *"([A-Za-z]+)".*/\1/p')
    rc_url=""
    [ -n "$cid0" ] && [ -f "$agy_dir/$cid0.json" ] && \
      rc_url=$(sed -nE 's/.*"remoteUrl" *: *"([^"]*)".*/\1/p' "$agy_dir/$cid0.json" 2>/dev/null | head -n 1)
    if [ -n "$cid0" ] && [ "$ev0" != "PostToolUse" ] && cd "$HOME/.gemini/antigravity-cli/log" 2>/dev/null; then
      log=$(grep -l "conversation $cid0" $(ls -t cli-*.log 2>/dev/null | head -n 5) /dev/null 2>/dev/null | head -n 1)
      if [ -n "$log" ]; then
        inst=$(grep -E 'Starting V2 remote control connection|Remote control disabled' "$log" 2>/dev/null | tail -n 1 \
          | sed -nE 's/.*\[remote-control-([0-9A-Za-z-]+)\] Starting.*/\1/p')
        proj=$(grep 'project ID' "$log" 2>/dev/null | tail -n 1 | sed -nE 's/.*project ID[^:]*: *([0-9A-Za-z_.-]+).*/\1/p')
        if [ -n "$inst" ]; then
          rc_url="https://antigravity.google.com/r/$inst?p=c%2F$cid0%3Fproject%3D${proj:-default-cli-project}"
        else
          rc_url=""
        fi
      fi
    fi

    if [ -z "$PW_NO_JQ" ] && command -v jq >/dev/null 2>&1; then
      printf '%s' "$raw" | jq -c --argjson ts "$ts" --arg host "$host" --arg tmux "${TMUX_PANE:-}" --arg rc "$rc_url" '
        def clip: if type == "string" then .[0:500] else null end;
        def mapped_event:
          if .hookEventName == "PreInvocation" then "UserPromptSubmit"
          elif .hookEventName == "Stop" and .terminationReason == "ERROR" then "StopFailure"
          else .hookEventName end;
        {ts: $ts, host: $host, tmux: $tmux, agent: "agy",
         remoteUrl: (if $rc != "" then $rc else null end),
         payload: ({
           hook_event_name: mapped_event,
           session_id: .conversationId,
           cwd: (.cwd // (.workspacePaths[0] // "")),
           prompt: (if .hookEventName == "PreInvocation" then (.lastUserInput | clip) else null end),
           bg: (if .hookEventName == "Stop" then (if .fullyIdle == false then 1 else 0 end) else null end)
         } | with_entries(select(.value != null)))}
        | with_entries(select(.value != null))' >> "$journal" 2>/dev/null

      cid=$(printf '%s' "$raw" | jq -r '.conversationId // empty' 2>/dev/null)
      if [ -n "$cid" ]; then
        printf '%s' "$raw" | jq -c --argjson pid "$agy_pid" --argjson ms "$((ts * 1000))" --arg tmux "${TMUX_PANE:-}" --arg rc "$rc_url" '
          def reg_status:
            if .hookEventName == "PreInvocation" or .hookEventName == "PostToolUse" then "busy"
            elif .hookEventName == "Stop" and .fullyIdle == false then "shell"
            else "idle" end;
          {sessionId: .conversationId,
           agent: "agy",
           kind: "interactive",
           pid: $pid,
           cwd: (.cwd // (.workspacePaths[0] // "")),
           tmux: $tmux,
           status: reg_status,
           statusUpdatedAt: $ms,
           remoteUrl: $rc}' > "$agy_dir/$cid.json.tmp" 2>/dev/null && mv "$agy_dir/$cid.json.tmp" "$agy_dir/$cid.json" 2>/dev/null
      fi
    else
      # Fallback without jq (e.g. Git Bash on Windows)
      flat=$(printf '%s' "$raw" | top_level)
      ev=$(field hookEventName)
      cid=$(field conversationId)
      cwd=$(field cwd)
      [ -z "$cwd" ] && cwd=$(string_after '"workspacePaths" *: *\[ *')
      mapped="$ev"
      extra=""
      reg_st="idle"
      case "$ev" in
        PreInvocation)
          mapped="UserPromptSubmit"
          extra=",\"prompt\":\"$(field lastUserInput)\""
          reg_st="busy"
          ;;
        PostToolUse)
          reg_st="busy"
          ;;
        Stop)
          [ "$(field terminationReason)" = "ERROR" ] && mapped="StopFailure"
          if printf '%s' "$flat" | grep -qE '"fullyIdle" *: *false'; then
            extra=",\"bg\":1"; reg_st="shell"
          else
            extra=",\"bg\":0"
          fi
          ;;
      esac
      printf '{"ts":%s,"host":"%s","tmux":"%s","agent":"agy","remoteUrl":"%s","payload":{"hook_event_name":"%s","session_id":"%s","cwd":"%s"%s}}\n' \
        "$ts" "$host" "${TMUX_PANE:-}" "$rc_url" "$mapped" "$cid" "$cwd" "$extra" >> "$journal" 2>/dev/null
      if [ -n "$cid" ]; then
        printf '{"sessionId":"%s","agent":"agy","kind":"interactive","pid":%s,"cwd":"%s","tmux":"%s","status":"%s","statusUpdatedAt":%s,"remoteUrl":"%s"}\n' \
          "$cid" "$agy_pid" "$cwd" "${TMUX_PANE:-}" "$reg_st" "$((ts * 1000))" "$rc_url" > "$agy_dir/$cid.json.tmp" 2>/dev/null && mv "$agy_dir/$cid.json.tmp" "$agy_dir/$cid.json" 2>/dev/null
      fi
    fi
    ;;

  *)
    # Claude Code hook payload (snake_case).
    # How the session was started: "cli", "claude-desktop", or "sdk-cli" and the
    # like for headless runs (claude -p, Agent SDK), which the app leaves out.
    entry=$(printf '%s' "${CLAUDE_CODE_ENTRYPOINT:-}" | tr -cd 'A-Za-z0-9_-')
    if [ -z "$PW_NO_JQ" ] && command -v jq >/dev/null 2>&1; then
      printf '%s' "$raw" | jq -c --argjson ts "$ts" --arg host "$host" --arg tmux "${TMUX_PANE:-}" --arg entry "$entry" '
        def clip: if type == "string" then .[0:500] else null end;
        {ts: $ts, host: $host, tmux: $tmux, entry: $entry,
         payload: ({hook_event_name, session_id, cwd, source, reason,
                    notification_type, tool_name, session_title,
                    prompt: (.prompt | clip),
                    last_assistant_message: (.last_assistant_message | clip),
                    bg: ((.background_tasks // []) | length)}
                   | with_entries(select(.value != null)))}' >> "$journal" 2>/dev/null
    else
      # No jq (e.g. Git Bash on Windows): extract the same fields textually.
      flat=$(printf '%s' "$raw" | top_level)
      # Number of entries in background_tasks: mark the array, reduce every string
      # and then every nested object or array to one letter, and count what is
      # left between the commas. Missing, null or empty gives 0.
      bg_count() {
        items=$(printf '%s' "$flat" | LC_ALL=C sed -nE \
          -e 's/"background_tasks"[[:space:]]*:[[:space:]]*\[/<BG>/' -e 't found' -e 'd' -e ':found' \
          -e 's/"([^"\\]|\\.)*"/s/g' -e 's/.*<BG>//' \
          -e ':nested' -e 's/\{[^][{}]*\}|\[[^][{}]*\]/s/g' -e 't nested' \
          -e 's/\].*//' -e 's/[[:space:]]//g' -e 's/[^,]+/s/g' -e 's/,//g' -e 'p')
        echo "${#items}"
      }
      event=$(field hook_event_name)
      extra=""
      case "$event" in
        UserPromptSubmit) extra=",\"prompt\":\"$(field prompt)\"" ;;
        Stop) extra=",\"last_assistant_message\":\"$(field last_assistant_message)\",\"bg\":$(bg_count)" ;;
        PermissionRequest) extra=",\"tool_name\":\"$(field tool_name)\"" ;;
        Notification) extra=",\"notification_type\":\"$(field notification_type)\"" ;;
        SessionStart) extra=",\"source\":\"$(field source)\"" ;;
      esac
      printf '{"ts":%s,"host":"%s","tmux":"%s","entry":"%s","payload":{"hook_event_name":"%s","session_id":"%s","cwd":"%s"%s}}\n' \
        "$ts" "$host" "${TMUX_PANE:-}" "$entry" "$event" "$(field session_id)" "$(field cwd)" "$extra" >> "$journal" 2>/dev/null
    fi
    ;;
esac

# Keep the journal bounded: past ~2 MB, keep the most recent 4000 lines.
size=$(wc -c < "$journal" 2>/dev/null || echo 0)
if [ "$size" -gt 2000000 ]; then
  tail -n 4000 "$journal" > "$journal.tmp" 2>/dev/null && cat "$journal.tmp" > "$journal"
  rm -f "$journal.tmp"
fi
exit 0

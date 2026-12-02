#!/usr/bin/env bash
# Antigravity CLI (agy) lifecycle hook: keep a status file shaped like Claude
# Code's ~/.claude/sessions/*.json, so scripts/agents.sh can list agy the same way.
#
#   status.sh <event>   <event> is the hook event this command is registered for
#
# Reads the hook payload on stdin (conversationId, cwd, ...) and writes
# <status dir>/<pid>.json, where <pid> is the agy process that owns this hook.
# Rings the bell when the agent stops or asks a question, and refreshes the picker
# cache when the status changes.
#
# agy parses a hook's stdout as JSON, and PreToolUse and Stop require a
# `decision`. The neutral answer is printed first, from the event name given as
# an argument, so it never depends on the payload or on jq. Never fails.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

event="${1:-}"
case "$event" in
PreToolUse) printf '{"decision":"allow"}\n' ;; # hand the call on to agy's own policy
Stop)       printf '{"decision":"stop"}\n' ;;  # anything but "continue" lets it stop
*)          printf '{}\n' ;;
esac

# Set HATCH_DEBUG_LOG=/path to trace what each invocation saw and did.
log() { [ -n "${HATCH_DEBUG_LOG:-}" ] && printf '%s agy %s\n' "$(date '+%H:%M:%S')" "$*" >>"$HATCH_DEBUG_LOG" 2>/dev/null; return 0; }

# The picker lists only agents that live in a tmux pane. This also keeps the hook
# silent in the Antigravity app and IDE, which read the same hooks.json.
[ -n "${TMUX:-}" ] || exit 0

input="$(cat 2>/dev/null)"

# Which agy process owns this hook? Walk up the parent chain (the hook may run
# under an intermediate sh -c) until the command name is agy's. The official
# installer names the binary `agy`; Homebrew's wrapper execs `antigravity`.
pid="$PPID"
agy_pid=""
tty=""
for _ in 1 2 3 4 5; do
  [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null || break
  read -r ppid_ tty_ comm_ <<EOF_PS
$(ps -o ppid=,tty=,comm= -p "$pid" 2>/dev/null)
EOF_PS
  case "${comm_##*/}" in
  agy | antigravity | antigravity-cli) agy_pid="$pid"; tty="$tty_"; break ;;
  esac
  pid="$ppid_"
done
log "event=$event agy_pid=${agy_pid:-none} tty=${tty:-none} chain-from=$PPID"
[ -n "$agy_pid" ] || exit 0

# No controlling tty ("??" on macOS, "?" on Linux): a headless run (agy -p,
# agy acp), which has no pane to jump to.
case "$tty" in '' | '?' | '??') exit 0 ;; esac

dir="${AGY_HATCH_STATUS_DIR:-$HOME/.gemini/antigravity-cli/hatch-status}"
file="${dir:?}/${agy_pid:?}.json"

case "$event" in
SessionStart)  status=idle ;;
PreInvocation) status=busy ;;    # fires before every model call
PreToolUse)    status=waiting ;; # registered for ask_question only
Stop)          status=idle ;;
*) exit 0 ;;
esac

sid="$(printf '%s' "$input" | jq -r '.conversationId // empty' 2>/dev/null)"

# PreInvocation repeats many times within one turn: nothing to do once the file
# already says this conversation is busy.
if [ "$status" = busy ] && [ -f "$file" ] &&
  [ "$(jq -r '[.status, .sessionId] | @tsv' "$file" 2>/dev/null)" = "busy"$'\t'"$sid" ]; then
  exit 0
fi

# The directory the agent works in. A conversation without a workspace reports
# none, so fall back to the pane's own directory: agents.sh drops a record with
# an empty cwd.
cwd="$(printf '%s' "$input" | jq -r '.cwd // "" | if . == "" then empty else . end' 2>/dev/null)"
[ -n "$cwd" ] || cwd="$(printf '%s' "$input" | jq -r '.workspacePaths[0] // empty' 2>/dev/null)"
[ -n "$cwd" ] || cwd="$(tmux display-message -p -t "${TMUX_PANE:-}" '#{pane_current_path}' 2>/dev/null)"
[ -n "$cwd" ] || cwd="$HOME"

# agy has no session-end event, so files of processes that are gone pile up here.
# agents.sh ignores them anyway; this just keeps the directory from growing.
for stale in "$dir"/*.json; do
  [ -f "$stale" ] || continue
  spid="${stale##*/}"; spid="${spid%.json}"
  case "$spid" in *[!0-9]*) continue ;; esac
  kill -0 "$spid" 2>/dev/null || rm -f "${stale:?}" 2>/dev/null
done

# Start time in the exact shape agents.sh compares against, so a recycled pid
# is never mistaken for a live agent. Linux: field 22 of /proc/<pid>/stat.
# Elsewhere: ps lstart in UTC, single-spaced.
start=""
if [ -r "/proc/$agy_pid/stat" ]; then
  IFS= read -r stat_ <"/proc/$agy_pid/stat" 2>/dev/null
  # shellcheck disable=SC2086 # deliberate split past the ") " that ends the comm field
  set -- ${stat_##*) }
  [ $# -ge 20 ] && start="${20}"
else
  start="$(TZ=UTC LC_ALL=C ps -o lstart= -p "$agy_pid" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//')"
fi
[ -n "$start" ] || exit 0

mkdir -p "$dir" 2>/dev/null || exit 0
tmp="${dir:?}/.${agy_pid:?}.$$"
if jq -n --argjson pid "$agy_pid" --arg status "$status" --arg sid "$sid" --arg cwd "$cwd" \
  --argjson now "$(( $(date +%s) * 1000 ))" --arg start "$start" \
  '{kind: "interactive", agent: "agy", pid: $pid, status: $status, sessionId: $sid, cwd: $cwd,
    statusUpdatedAt: $now, procStart: $start}' >"$tmp" 2>/dev/null; then
  mv -f "$tmp" "$file" 2>/dev/null && log "wrote $file status=$status"
else
  log "jq failed for $file"
  rm -f "${tmp:?}" 2>/dev/null
fi

# Ring when it is your turn: the agent asked a question, or it stopped on its
# own. Not when you stopped it yourself.
case "$event" in
PreToolUse) "$DIR/../bell.sh" 2>/dev/null ;;
Stop)
  reason="$(printf '%s' "$input" | jq -r '.terminationReason // empty' 2>/dev/null)"
  [ "$reason" = USER_CANCELED ] || "$DIR/../bell.sh" 2>/dev/null
  ;;
esac
"$DIR/../refresh-cache.sh" 2>/dev/null
exit 0

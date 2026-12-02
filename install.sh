#!/usr/bin/env bash
# Wire tmux-agent-hatch into ~/.tmux.conf, ~/.codex/hooks.json,
# ~/.claude/settings.json and ~/.gemini/config/hooks.json. Idempotent: every step
# is skipped when already done.
#
#   install.sh            do everything (Antigravity only when agy is installed)
#   install.sh --tmux     only the tmux side
#   install.sh --codex    only the Codex hooks
#   install.sh --claude   only the Claude Code hooks
#   install.sh --agy      only the Antigravity CLI hooks
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMUX_CONF="${TMUX_CONF:-$HOME/.tmux.conf}"
CODEX_HOOKS="${CODEX_HOME:-$HOME/.codex}/hooks.json"
CLAUDE_SETTINGS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
AGY_HOOKS="${AGY_HOOKS:-$HOME/.gemini/config/hooks.json}"

for t in tmux fzf jq; do
  command -v "$t" >/dev/null 2>&1 || { echo "missing: $t" >&2; exit 1; }
done

backup() { cp "$1" "$1.bak-$(date +%Y%m%d%H%M%S)"; }

# render_hooks <template>: the template with __HATCH_DIR__ filled in.
render_hooks() { sed "s|__HATCH_DIR__|$DIR|g" "$1"; }

# merge_hooks <target> <template> <jq path to the hooks object>
# Creates <target> from the template, or appends our matcher groups to each
# event already there. Skips when <target> already mentions this checkout.
merge_hooks() {
  local target="$1" template="$2" path="$3" ours
  ours="$(render_hooks "$template")"
  if [ ! -f "$target" ]; then
    mkdir -p "$(dirname "$target")"
    if [ "$path" = '.hooks' ]; then
      printf '%s\n' "$ours" >"$target"
    else
      printf '%s\n' "$ours" | jq "{hooks: .hooks}" >"$target"
    fi
    echo "created $target"
  elif grep -qF "$DIR/hooks/" "$target"; then
    echo "already configured: $target"
  else
    backup "$target"
    jq --argjson ours "$(printf '%s' "$ours" | jq .hooks)" \
      "$path = (($path // {}) as \$cur | \$ours | to_entries | reduce .[] as \$e (\$cur; .[\$e.key] = ((.[\$e.key] // []) + \$e.value)))" \
      "$target" >"$target.tmp" && mv -f "$target.tmp" "$target"
    echo "merged hooks into $target (backup kept)"
  fi
}

do_tmux() {
  if ! grep -qF 'hatch.tmux.conf' "$TMUX_CONF" 2>/dev/null; then
    printf '\n# tmux-agent-hatch\nHATCH_DIR="%s"\nsource-file "$HATCH_DIR/hatch.tmux.conf"\n' "$DIR" >>"$TMUX_CONF"
    echo "appended to $TMUX_CONF"
  else
    echo "already configured: $TMUX_CONF"
  fi
  if tmux info >/dev/null 2>&1; then
    tmux source-file "$TMUX_CONF" && echo "reloaded running tmux server"
  fi
}

do_codex() {
  merge_hooks "$CODEX_HOOKS" "$DIR/hooks/codex/hooks.json" '.hooks'
  echo "Codex asks you to trust new hooks once: start codex and confirm, or run /hooks inside it."
}

do_claude() {
  merge_hooks "$CLAUDE_SETTINGS" "$DIR/hooks/claude/hooks.json" '.hooks'
}

# Antigravity keeps its hooks in one file shared by the CLI, the app and the IDE,
# as an object of named hook sets. Ours goes in under its own name, next to
# whatever is already there.
do_agy() {
  local ours
  ours="$(render_hooks "$DIR/hooks/agy/hooks.json")"
  if [ ! -f "$AGY_HOOKS" ]; then
    mkdir -p "$(dirname "$AGY_HOOKS")"
    printf '%s\n' "$ours" >"$AGY_HOOKS"
    echo "created $AGY_HOOKS"
  elif grep -qF "$DIR/hooks/" "$AGY_HOOKS"; then
    echo "already configured: $AGY_HOOKS"
  else
    backup "$AGY_HOOKS"
    jq --argjson ours "$ours" '. + $ours' "$AGY_HOOKS" >"$AGY_HOOKS.tmp" && mv -f "$AGY_HOOKS.tmp" "$AGY_HOOKS"
    echo "merged hooks into $AGY_HOOKS (backup kept)"
  fi
  echo "Antigravity sessions already running pick the hooks up when restarted; /hooks inside agy lists them."
}

case "${1:-all}" in
--tmux) do_tmux ;;
--codex) do_codex ;;
--claude) do_claude ;;
--agy) do_agy ;;
all | --all)
  do_tmux; do_codex; do_claude
  if command -v agy >/dev/null 2>&1; then
    do_agy
  else
    echo "skipped the Antigravity hooks (agy not found); run install.sh --agy once it is installed"
  fi
  ;;
*) echo "usage: install.sh [--tmux|--codex|--claude|--agy]" >&2; exit 2 ;;
esac

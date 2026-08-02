#!/bin/sh
# agent-resume Claude Code SessionStart hook.
#
# The PATH shim can be bypassed — cmux's claude wrapper, a shell alias, an
# absolute path — and a bypassed launch never lands in sessions.tsv, so
# `agent-resume` can only fall back to directory recency, which cannot tell
# two panes in one directory apart. This hook runs INSIDE claude at session
# start no matter how it was launched, and (re)binds the session to this pane
# in the ledger. Resuming a session in a pane re-binds that pane to it.
#
# Wired by `agent-resume install` into ~/.claude/settings.json:
#   hooks.SessionStart -> {type: "command", command: ".../record-session.sh"}
# stdin: hook JSON {"session_id": ..., "cwd": ..., "source": "startup|resume|clear|compact"}
#
# SessionStart hook stdout is injected into the model's context, so this
# script must never print anything.

HOME_DIR="${AGENT_RESUME_HOME:-$HOME/.config/agent-resume}"

json="$(cat 2>/dev/null || true)"
sid="$(printf '%s' "$json" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
cwd="$(printf '%s' "$json" | sed -n 's/.*"cwd"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
[ -n "$sid" ] && [ -n "$cwd" ] || exit 0

# Skip non-interactive runs (claude -p / SDK / stream-json drivers): they
# create real session files but must not steal this pane's binding. The hook's
# parent is the claude process itself, so its argv tells us the launch mode.
pcmd="$(ps -o command= -p "${PPID:-0}" 2>/dev/null || true)"
if printf '%s' "$pcmd" | grep -Eq -- ' (-p|--print)( |$)| --output-format '; then
  exit 0
fi

# Per-pane terminal identity. Keep in sync with the copies in bin/agent-resume
# and lib/shim.sh.
term_id() {
  for _v in TMUX_PANE CMUX_SURFACE_ID ITERM_SESSION_ID KITTY_WINDOW_ID WT_SESSION TERM_SESSION_ID STY; do
    eval "_tval=\${$_v:-}"
    if [ -n "$_tval" ]; then printf '%s\n' "$_tval"; return 0; fi
  done
  # Controlling tty, ours or an ancestor's: a hook process spawned by the
  # agent has no controlling terminal of its own, but its parent (the agent,
  # sitting in the pane) does — and it is the same pty the pane shell has.
  for _tpid in $$ "${PPID:-0}"; do
    _tty="$(ps -o tty= -p "$_tpid" 2>/dev/null | tr -d ' ')"
    case "$_tty" in ""|"?"|"??"|"-") : ;; *) printf '%s\n' "$_tty"; return 0 ;; esac
  done
  return 0
}
tid="$(term_id)"
# No terminal identity (daemon, desktop app, CI) -> cannot pane-bind; recording
# it would only pollute the directory-recency fallback.
[ -n "$tid" ] || exit 0

ledger="$HOME_DIR/sessions.tsv"
# This pane's newest entry already records this session (e.g. the shim just
# wrote it, or a compact re-fired the hook) -> nothing to do.
if [ -f "$ledger" ]; then
  last_sid="$(awk -F'\t' -v t="$tid" '$5==t {line=$4} END{print line}' "$ledger" 2>/dev/null)"
  [ "$last_sid" = "$sid" ] && exit 0
fi
mkdir -p "$HOME_DIR" 2>/dev/null || exit 0
{ printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s 2>/dev/null || echo 0)" "claude" "$cwd" "$sid" "$tid" \
    >> "$ledger"; } 2>/dev/null || true
exit 0

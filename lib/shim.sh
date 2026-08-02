#!/bin/sh
# agent-resume shim.
#
# One copy of this file is installed per agent under
# $AGENT_RESUME_HOME/shims/<agent> (e.g. .../shims/claude). It discovers which
# agent it is from its own name, loads that adapter, then decides:
#
#   fresh interactive run   -> launch with a baked --session-id <uuid> so
#                              tmux-resurrect can restore the exact conversation.
#   existing --session-id   -> flip to --resume <uuid> (covers restore replays
#                              AND kills the "Session ID already in use" error).
#   everything else         -> exec the real binary unchanged.
#
# It is a strict pass-through on any doubt: it must never break the real CLI.

self="$(basename "$0")"
HOME_DIR="${AGENT_RESUME_HOME:-$HOME/.config/agent-resume}"
adapter="$HOME_DIR/adapters/$self.conf"

# Resolve the REAL binary: first match on PATH that is NOT our shim dir or a
# known wrapper shim that would bounce back into agent-resume.
resolve_real() {
  _shimdir="$HOME_DIR/shims"
  _OIFS=$IFS; IFS=:
  for _d in $PATH; do
    case "$_d" in
      "$_shimdir"|"") continue ;;
      */cmux-cli-shims|*/cmux-cli-shims/*) continue ;;
      */cmux.app/Contents/Resources/bin) continue ;;
    esac
    if [ -x "$_d/$self" ]; then IFS=$_OIFS; printf '%s\n' "$_d/$self"; return 0; fi
  done
  IFS=$_OIFS; return 1
}
REAL="$(resolve_real)" || { echo "agent-resume: cannot find real '$self' on PATH" >&2; exit 127; }

# No adapter -> behave like the real binary.
[ -f "$adapter" ] || exec "$REAL" "$@"
# shellcheck disable=SC1090
. "$adapter"

contains() { _n="$1"; shift; for _a in "$@"; do [ "$_a" = "$_n" ] && return 0; done; return 1; }
has_any()  { _list="$1"; shift; for _f in $_list; do contains "$_f" "$@" && return 0; done; return 1; }

# Per-pane terminal identity: the first pane-scoped env var the terminal or
# multiplexer provides, else the controlling tty. agent-resume matches on this
# at resume time, so several panes in ONE directory each get their own session
# back. Keep in sync with the copies in bin/agent-resume and record-session.sh.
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

session_exists() {
  [ -n "$AGENT_SESSION_DIR" ] || return 1
  [ -d "$AGENT_SESSION_DIR" ] || return 1
  _session_name="${AGENT_SESSION_FILE_PREFIX:-}$1.$AGENT_SESSION_EXT"
  find "$AGENT_SESSION_DIR" -name "$_session_name" -print 2>/dev/null | head -n1 | grep -q .
}

# Extract the value following AGENT_NEWID_FLAG, if present.
newid_value() {
  [ -n "$AGENT_NEWID_FLAG" ] || return 1
  _prev=""
  for _a in "$@"; do
    [ "$_prev" = "$AGENT_NEWID_FLAG" ] && { printf '%s\n' "$_a"; return 0; }
    _prev="$_a"
  done
  return 1
}

# --- decision ---------------------------------------------------------------

# 1) A launch-time id was supplied (e.g. resurrect replaying our saved command).
#    If that session already exists, flip to a resume so it doesn't error.
if sid="$(newid_value "$@")"; then
  if session_exists "$sid"; then
    # Rebuild argv, flipping the newid flag that immediately precedes $sid to
    # the resume flag. Rotates each arg front-to-back to preserve order and
    # any embedded spaces (no word-splitting, no sed on the whole line).
    n=$#; i=0; flipped=0
    while [ "$i" -lt "$n" ]; do
      cur="$1"; shift; i=$((i + 1))
      if [ "$flipped" = "0" ] && [ "$cur" = "$AGENT_NEWID_FLAG" ] && [ "${1:-}" = "$sid" ]; then
        cur="$AGENT_RESUME_FLAG"; flipped=1
      fi
      set -- "$@" "$cur"
    done
  fi
  exec "$REAL" "$@"
fi

# 2) User already asked to resume/continue, or it's non-interactive -> pass through.
# AGENT_RESUME_FORCE_TTY=1 lets the test suite exercise the fresh-run path with
# stdout captured.
interactive=1
[ -t 1 ] || [ "${AGENT_RESUME_FORCE_TTY:-}" = "1" ] || interactive=0
if has_any "$AGENT_CONTINUE_FLAGS" "$@" || has_any "$AGENT_PRINT_FLAGS" "$@" || [ "$interactive" = "0" ]; then
  exec "$REAL" "$@"
fi

# 3) Fresh interactive run: bake an id if this agent supports it.
if [ "${AGENT_SUPPORTS_NEWID:-0}" = "1" ] && [ -n "$AGENT_NEWID_FLAG" ]; then
  if command -v uuidgen >/dev/null 2>&1; then
    newid="$(uuidgen | tr 'A-Z' 'a-z')"
  else
    newid="$(cat /proc/sys/kernel/random/uuid 2>/dev/null)"
  fi
  if [ -n "$newid" ]; then
    # The session normally lives in $PWD, but a worktree launch (e.g.
    # `claude --worktree dfd`) runs in AGENT_WORKTREE_DIR/<name> under the repo
    # root instead. Record THAT path, or a later plain launch from this
    # directory would shadow the worktree session (and vice versa). A bare
    # worktree flag gets an agent-generated name we cannot know, so skip the
    # ledger; the baked id still lets resurrect replay the exact command.
    ledger_cwd="$PWD"; skip_ledger=0
    if [ -n "${AGENT_WORKTREE_FLAGS:-}" ] && [ -n "${AGENT_WORKTREE_DIR:-}" ]; then
      _wt=""; _wt_prev=""; _wt_flagged=0
      for _x in "$@"; do
        # shellcheck disable=SC2086  # flag list is intentionally word-split
        if [ -n "$_wt_prev" ] && contains "$_wt_prev" $AGENT_WORKTREE_FLAGS; then
          case "$_x" in -*) ;; *) _wt="$_x" ;; esac
        fi
        # shellcheck disable=SC2086
        if contains "$_x" $AGENT_WORKTREE_FLAGS; then _wt_flagged=1; fi
        for _f in $AGENT_WORKTREE_FLAGS; do
          case "$_x" in "$_f"=*) _wt="${_x#"$_f"=}"; _wt_flagged=1 ;; esac
        done
        _wt_prev="$_x"
      done
      if [ -n "$_wt" ]; then
        _top="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"
        [ -n "$_top" ] || _top="$PWD"
        ledger_cwd="$_top/$AGENT_WORKTREE_DIR/$_wt"
      elif [ "$_wt_flagged" = "1" ]; then
        skip_ledger=1
      fi
    fi
    # record this launch so `agent-resume` can resume it later:
    # epoch <tab> agent <tab> cwd <tab> session-id <tab> terminal-id
    if [ "$skip_ledger" = "0" ]; then
      { printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s 2>/dev/null || echo 0)" "$self" "$ledger_cwd" "$newid" "$(term_id)" \
          >> "$HOME_DIR/sessions.tsv"; } 2>/dev/null || true
    fi
    exec "$REAL" "$AGENT_NEWID_FLAG" "$newid" "$@"
  fi
fi

exec "$REAL" "$@"

#!/bin/sh
# agent-resume shim.
#
# One copy of this file is installed per agent under
# $AGENT_RESUME_HOME/shims/<binary> (e.g. .../shims/claude). It discovers which
# agent it is from its own name, loads that adapter, then decides:
#
#   fresh interactive run   -> launch with a baked --session-id <uuid> so
#                              tmux-resurrect can restore the exact conversation.
#   existing --session-id   -> flip to --resume <uuid> (covers restore replays
#                              AND kills the "Session ID already in use" error).
#   no id at launch time    -> run it in the foreground and bind the session it
#                              actually opened to this pane when it exits.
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

# An agent can live inside a shared binary (rovodev is `acli rovodev run`), in
# which case the shim is named after the binary and there is no adapter of that
# name. Fall back to whichever adapter claims this binary.
if [ ! -f "$adapter" ]; then
  for _cand in "$HOME_DIR"/adapters/*.conf; do
    [ -f "$_cand" ] || continue
    if grep -q "^AGENT_BIN=\"$self\"" "$_cand" 2>/dev/null; then adapter="$_cand"; break; fi
  done
fi

# No adapter -> behave like the real binary.
[ -f "$adapter" ] || exec "$REAL" "$@"
# shellcheck disable=SC1090
. "$adapter"
# The ledger is keyed by agent, not by binary: `acli` records as `rovodev`.
AGENT_NAME="$(basename "$adapter" .conf)"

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

file_mtime() { # file -> epoch seconds (macOS/BSD, then GNU)
  _stat_time="$(stat -f '%m' "$1" 2>/dev/null || true)"
  case "$_stat_time" in
    ""|*[!0-9]*) _stat_time="$(stat -c '%Y' "$1" 2>/dev/null || true)" ;;
  esac
  case "$_stat_time" in ""|*[!0-9]*) printf '0\n' ;; *) printf '%s\n' "$_stat_time" ;; esac
}

# Is a session with this id still on disk? Agents store one file per session
# (claude, codex) or one directory per session (rovodev). Keep in sync with the
# copy in bin/agent-resume.
session_exists() {
  [ -n "${AGENT_SESSION_DIR:-}" ] || return 1
  [ -d "$AGENT_SESSION_DIR" ] || return 1
  if [ -n "${AGENT_SESSION_META_FILE:-}" ]; then
    find "$AGENT_SESSION_DIR" -type d -name "$1" -print 2>/dev/null | head -n1 | grep -q .
  else
    _session_name="${AGENT_SESSION_FILE_PREFIX:-}$1.${AGENT_SESSION_EXT:-}"
    find "$AGENT_SESSION_DIR" -name "$_session_name" -print 2>/dev/null | head -n1 | grep -q .
  fi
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

# Does the arg list carry a bare positional? For agents where that means a
# one-shot instruction (`acli rovodev run "fix the build"`), it is the same
# thing as print mode. A word that is the value of a flag does not count.
has_positional() {
  _skip=0
  for _a in "$@"; do
    if [ "$_skip" = "1" ]; then _skip=0; continue; fi
    case "$_a" in
      -*) for _f in ${AGENT_VALUE_FLAGS:-}; do
            [ "$_a" = "$_f" ] && _skip=1
          done ;;
      *)  return 0 ;;
    esac
  done
  return 1
}

TAB="$(printf '\t')"

# Newest mtime anywhere inside a session's directory. The metadata file is
# written once at creation, so on its own it would rank a long-running session
# as untouched. Keep in sync with the copy in bin/agent-resume.
newest_mtime_in_dir() { # dir
  _best="$(file_mtime "$1")"
  for _e in "$1"/*; do
    [ -e "$_e" ] || continue
    _t="$(file_mtime "$_e")"
    [ "$_t" -gt "$_best" ] && _best="$_t"
  done
  printf '%s\n' "$_best"
}

# dir<TAB>mtime for every session in the store. Taken before and after the run:
# the session this pane used is the one whose entry changed. A plain "modified
# since launch" test cannot do that, because whole-second timestamps make a
# session opened in the same second as the launch look identical to one opened
# a moment earlier.
session_snapshot() {
  [ -n "${AGENT_SESSION_META_FILE:-}" ] || return 0
  [ -n "${AGENT_SESSION_DIR:-}" ] && [ -d "$AGENT_SESSION_DIR" ] || return 0
  find "$AGENT_SESSION_DIR" -type f -name "$AGENT_SESSION_META_FILE" -print 2>/dev/null \
  | while IFS= read -r _m; do
      _md="$(dirname "$_m")"
      printf '%s%s%s\n' "$_md" "$TAB" "$(newest_mtime_in_dir "$_md")"
    done
}

bind_on_exit() { # snapshot file taken before the run
  _before="$1"
  [ -n "${AGENT_SESSION_DIR:-}" ] && [ -d "$AGENT_SESSION_DIR" ] || return 0
  [ -n "${AGENT_SESSION_META_FILE:-}" ] || return 0
  _tid="$(term_id)"
  # No terminal identity (daemon, CI) -> nothing to bind to.
  [ -n "$_tid" ] || return 0

  _after="$(mktemp "${TMPDIR:-/tmp}/agent-resume.XXXXXX")" || return 0
  session_snapshot > "$_after"
  _pick=""; _pick_t=0
  while IFS="$TAB" read -r _d _t; do
    [ -n "$_d" ] || continue
    _was="$(awk -F"$TAB" -v d="$_d" '$1==d {print $2}' "$_before" 2>/dev/null)"
    [ "$_was" = "$_t" ] && continue          # this run never opened it
    if [ "$_t" -ge "$_pick_t" ]; then _pick="$_d"; _pick_t="$_t"; fi
  done < "$_after"
  rm -f "$_after"
  [ -n "$_pick" ] || return 0
  _meta="$_pick/$AGENT_SESSION_META_FILE"

  _sid="$(basename "$_pick")"
  printf '%s\n' "$_sid" | grep -Eq "^${AGENT_ID_REGEX:-.+}$" || return 0

  # Prefer the workspace the session records over $PWD: they differ for a
  # worktree run, and the recorded one is where the session can be resumed.
  _cwd="$(tr '\n' ' ' < "$_meta" \
          | sed 's/"[[:space:]]*:[[:space:]]*"/":"/g' \
          | sed -n 's/.*"'"${AGENT_SESSION_CWD_KEY:-cwd}"'":"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$_cwd" ] || _cwd="$PWD"

  _ledger="$HOME_DIR/sessions.tsv"
  # This pane's newest entry already names this session -> nothing to do.
  if [ -f "$_ledger" ]; then
    _last="$(awk -F'\t' -v t="$_tid" '$5==t {line=$4} END{print line}' "$_ledger" 2>/dev/null)"
    [ "$_last" = "$_sid" ] && return 0
  fi
  mkdir -p "$HOME_DIR" 2>/dev/null || return 0
  { printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s 2>/dev/null || echo 0)" \
      "$AGENT_NAME" "$_cwd" "$_sid" "$_tid" >> "$_ledger"; } 2>/dev/null || true
}

# --- decision ---------------------------------------------------------------

# 0) This shim may own only one subcommand of a shared binary (`acli rovodev
#    run`). Everything else that binary does is none of our business, so bail
#    out before looking at a single flag. The matched words are shifted off so
#    the rest of the logic sees a normal arg list, and run_real puts them back.
if [ -n "${AGENT_SUBCOMMAND:-}" ]; then
  _n=0
  for _w in $AGENT_SUBCOMMAND; do
    _n=$((_n + 1))
    _got=""; eval "_got=\${$_n:-}"
    [ "$_got" = "$_w" ] || exec "$REAL" "$@"
  done
  shift "$_n"
fi
run_real() { # exec the real binary, restoring any subcommand we shifted off
  # shellcheck disable=SC2086
  exec "$REAL" ${AGENT_SUBCOMMAND:-} "$@"
}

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
  run_real "$@"
fi

# 2) Non-interactive -> pass through, it must never claim this pane.
# AGENT_RESUME_FORCE_TTY=1 lets the test suite exercise the fresh-run path with
# stdout captured.
interactive=1
[ -t 1 ] || [ "${AGENT_RESUME_FORCE_TTY:-}" = "1" ] || interactive=0
noninteractive=0
has_any "${AGENT_PRINT_FLAGS:-}" "$@" && noninteractive=1
[ "$interactive" = "0" ] && noninteractive=1
if [ "${AGENT_POSITIONAL_IS_PRINT:-0}" = "1" ] && has_positional "$@"; then noninteractive=1; fi
[ "$noninteractive" = "1" ] && run_real "$@"

# 3) An agent that cannot be handed an id at launch: run it in the foreground
#    and bind the session it opened to this pane once it exits. This covers a
#    resume (`--restore`) too — the pane that resumes a session owns it.
if [ "${AGENT_BIND_ON_EXIT:-0}" = "1" ]; then
  before="$(mktemp "${TMPDIR:-/tmp}/agent-resume.XXXXXX" 2>/dev/null)" || before=""
  [ -n "$before" ] || run_real "$@"
  session_snapshot > "$before"
  # shellcheck disable=SC2086
  "$REAL" ${AGENT_SUBCOMMAND:-} "$@"
  status=$?
  bind_on_exit "$before"
  rm -f "$before"
  exit "$status"
fi

# 4) User already asked to resume/continue -> pass through untouched.
if has_any "${AGENT_CONTINUE_FLAGS:-}" "$@"; then
  run_real "$@"
fi

# 5) Fresh interactive run: bake an id if this agent supports it.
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
      { printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s 2>/dev/null || echo 0)" "$AGENT_NAME" "$ledger_cwd" "$newid" "$(term_id)" \
          >> "$HOME_DIR/sessions.tsv"; } 2>/dev/null || true
    fi
    run_real "$AGENT_NEWID_FLAG" "$newid" "$@"
  fi
fi

run_real "$@"

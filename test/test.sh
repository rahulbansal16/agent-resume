#!/bin/sh
# Self-contained tests for the shim + pre-restore hook. No real claude, no tmux.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

export HOME="$WORK/home"
export AGENT_RESUME_HOME="$WORK/home/.config/agent-resume"
mkdir -p "$AGENT_RESUME_HOME/shims" "$AGENT_RESUME_HOME/adapters" \
         "$HOME/.claude/projects/proj" "$HOME/.codex/sessions/2026/07/23" \
         "$WORK/realbin"

cp "$ROOT/adapters/claude.conf" "$AGENT_RESUME_HOME/adapters/"
cp "$ROOT/adapters/codex.conf" "$AGENT_RESUME_HOME/adapters/"
cp "$ROOT/lib/shim.sh" "$AGENT_RESUME_HOME/shims/claude"
cp "$ROOT/lib/shim.sh" "$AGENT_RESUME_HOME/shims/codex"
cp "$ROOT/lib/pre-restore-hook.sh" "$AGENT_RESUME_HOME/pre-restore-hook.sh"
cp "$ROOT/lib/post-restore-hook.sh" "$AGENT_RESUME_HOME/post-restore-hook.sh"
chmod +x "$AGENT_RESUME_HOME/shims/claude" "$AGENT_RESUME_HOME/shims/codex" \
         "$AGENT_RESUME_HOME/pre-restore-hook.sh" "$AGENT_RESUME_HOME/post-restore-hook.sh"

# fake real claude: echoes the args it was called with
cat > "$WORK/realbin/claude" <<'EOF'
#!/bin/sh
echo "REAL:$*"
EOF
chmod +x "$WORK/realbin/claude"

# fake real codex: echoes the args it was called with
cat > "$WORK/realbin/codex" <<'EOF'
#!/bin/sh
echo "REAL_CODEX:$*"
EOF
chmod +x "$WORK/realbin/codex"

export PATH="$AGENT_RESUME_HOME/shims:$WORK/realbin:/usr/bin:/bin"

pass=0; fail=0
check() { # name, expected, actual
  if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
  else fail=$((fail+1)); printf '  FAIL %s\n     expected: [%s]\n     actual:   [%s]\n' "$1" "$2" "$3"; fi
}

EXIST="11111111-1111-1111-1111-111111111111"
MISS="22222222-2222-2222-2222-222222222222"
: > "$HOME/.claude/projects/proj/$EXIST.jsonl"

echo "shim:"
# 1. existing --session-id -> flipped to --resume
out="$(claude --session-id "$EXIST" 2>&1)"
check "existing session-id flips to resume" "REAL:--resume $EXIST" "$out"

# 2. missing --session-id -> passthrough unchanged
out="$(claude --session-id "$MISS" 2>&1)"
check "missing session-id passes through" "REAL:--session-id $MISS" "$out"

# 3. explicit --resume passes through
out="$(claude --resume abc 2>&1)"
check "explicit resume passes through" "REAL:--resume abc" "$out"

# 4. non-interactive fresh run (stdout piped) -> no id baked
out="$(claude 2>&1)"
check "non-interactive fresh passes through" "REAL:" "$out"

# 5. print mode passes through
out="$(claude -p hi 2>&1)"
check "print mode passes through" "REAL:-p hi" "$out"

# 6. worktree launch: ledger records the worktree path, not the launch dir.
#    (AGENT_RESUME_FORCE_TTY exercises the fresh-run path with stdout captured;
#    no git repo here, so the shim's repo-root lookup falls back to $PWD.)
LED="$AGENT_RESUME_HOME/sessions.tsv"
WTPROJ="$HOME/wtproj"; mkdir -p "$WTPROJ"
out="$(cd "$WTPROJ" && AGENT_RESUME_FORCE_TTY=1 claude --worktree dfd 2>&1)"
case "$out" in
  REAL:--session-id*--worktree\ dfd) pass=$((pass+1)); echo "  ok   worktree launch still bakes a session id" ;;
  *) fail=$((fail+1)); echo "  FAIL worktree launch: $out" ;;
esac
WT_SID="$(printf '%s' "$out" | grep -oE '[0-9a-f-]{36}' | head -1)"
check "worktree launch recorded under the worktree dir" \
  "$WTPROJ/.claude/worktrees/dfd" "$(tail -1 "$LED" | cut -f3)"
check "worktree ledger entry has the baked id" "$WT_SID" "$(tail -1 "$LED" | cut -f4)"

# 7. bare --worktree (agent-generated name): dir unknowable -> no ledger entry
n_before="$(grep -c . "$LED")"
out="$(cd "$WTPROJ" && AGENT_RESUME_FORCE_TTY=1 claude --worktree 2>&1)"
check "bare --worktree writes no ledger entry" "$n_before" "$(grep -c . "$LED")"
: > "$LED"

# 8. cmux shims before the real binary are skipped to avoid wrapper recursion
mkdir -p "$WORK/cmux-cli-shims/ABCDEF"
cat > "$WORK/cmux-cli-shims/ABCDEF/claude" <<'EOF'
#!/bin/sh
echo "CMUX:$*"
EOF
chmod +x "$WORK/cmux-cli-shims/ABCDEF/claude"
out="$(PATH="$AGENT_RESUME_HOME/shims:$WORK/cmux-cli-shims/ABCDEF:$WORK/realbin:/usr/bin:/bin" claude -p hi 2>&1)"
check "cmux shim is skipped when resolving real binary" "REAL:-p hi" "$out"

echo "pre-restore hook:"
mkdir -p "$HOME/.local/share/tmux/resurrect"
LAST="$HOME/.local/share/tmux/resurrect/session-1.txt"
{
  printf 'pane\tmain\t1\tzsh\t1\t\t0\t\t:%s/proj\t1\tclaude\t999\t:claude --session-id %s\n' "$HOME" "$EXIST"
  printf 'pane\tmain\t2\tzsh\t0\t\t1\t\t:%s/proj\t0\tclaude\t998\t:claude --session-id %s\n' "$HOME" "$MISS"
} > "$LAST"
ln -sf "$LAST" "$HOME/.local/share/tmux/resurrect/last"

sh "$AGENT_RESUME_HOME/pre-restore-hook.sh"

if grep -q -- "--resume $EXIST" "$LAST"; then pass=$((pass+1)); echo "  ok   existing id rewritten to --resume"
else fail=$((fail+1)); echo "  FAIL existing id not rewritten"; fi
if grep -q -- "--session-id $MISS" "$LAST"; then pass=$((pass+1)); echo "  ok   missing id left as --session-id"
else fail=$((fail+1)); echo "  FAIL missing id was wrongly rewritten"; fi

echo "post-restore hook:"
# realistic resurrect pane format: session=$2 window=$3 pane_index=$6 cmd=$NF
PL="$HOME/.local/share/tmux/resurrect/postrestore.txt"
{
  printf 'pane\twork\t0\t1\t:*\t0\tClaude\t:%s/proj\t1\t2.1.210\t:/bin/claude --resume %s\n' "$HOME" "$EXIST"
  printf 'pane\twork\t0\t1\t:*\t1\tzsh\t:%s/proj\t0\tzsh\t:/bin/zsh\n' "$HOME"
} > "$PL"
ln -sf "$PL" "$HOME/.local/share/tmux/resurrect/last"

# fake tmux: answer has-session, log send-keys
TMUXLOG="$WORK/tmux.log"; : > "$TMUXLOG"
mkdir -p "$WORK/faketmux"
cat > "$WORK/faketmux/tmux" <<EOF
#!/bin/sh
case "\$1" in
  has-session) exit 0 ;;
  send-keys) shift; echo "\$*" >> "$TMUXLOG" ;;
esac
EOF
chmod +x "$WORK/faketmux/tmux"

PATH="$WORK/faketmux:$PATH" sh "$AGENT_RESUME_HOME/post-restore-hook.sh"

if grep -q -- "-t work:0.0 /bin/claude --resume $EXIST Enter" "$TMUXLOG"; then
  pass=$((pass+1)); echo "  ok   relaunches claude --resume in the exact pane"
else
  fail=$((fail+1)); echo "  FAIL wrong/no send-keys:"; cat "$TMUXLOG"
fi
if [ "$(grep -c . "$TMUXLOG" 2>/dev/null || echo 0)" = "1" ]; then
  pass=$((pass+1)); echo "  ok   ignored the non-agent pane"
else
  fail=$((fail+1)); echo "  FAIL should have sent exactly one command"
fi

echo "resume command:"
mkdir -p "$HOME/proj" "$HOME/proj2"
LED="$AGENT_RESUME_HOME/sessions.tsv"
{
  printf '100\tclaude\t%s/proj\told-0000-0000-0000-000000000000\n' "$HOME"
  printf '200\tclaude\t%s/proj\t%s\n' "$HOME" "$EXIST"          # newest, file exists
  printf '150\tclaude\t%s/proj2\t%s\n' "$HOME" "$MISS"          # only entry, file missing
} > "$LED"

# 1. bare resume picks the newest recorded session whose file exists
out="$(cd "$HOME/proj" && sh "$ROOT/bin/agent-resume" 2>&1)"
case "$out" in
  *"REAL:--resume $EXIST"*) pass=$((pass+1)); echo "  ok   bare resume picks newest recorded session" ;;
  *) fail=$((fail+1)); echo "  FAIL bare resume: $out" ;;
esac

# 2. when the recorded session file is gone, fall back to --continue
out="$(cd "$HOME/proj2" && sh "$ROOT/bin/agent-resume" 2>&1)"
case "$out" in
  *"REAL:--continue"*) pass=$((pass+1)); echo "  ok   missing session falls back to --continue" ;;
  *) fail=$((fail+1)); echo "  FAIL resume fallback: $out" ;;
esac

# 3. a directory with NO recorded session + agent name -> native --continue,
#    NOT another directory's session
mkdir -p "$HOME/nowhere"
out="$(cd "$HOME/nowhere" && sh "$ROOT/bin/agent-resume" claude 2>&1)"
case "$out" in
  *"REAL:--continue"*) pass=$((pass+1)); echo "  ok   unknown dir uses native --continue (not another dir)" ;;
  *"$EXIST"*) fail=$((fail+1)); echo "  FAIL leaked another directory's session: $out" ;;
  *) fail=$((fail+1)); echo "  FAIL unknown dir: $out" ;;
esac

# 4. bare resume in a dir with nothing recorded -> error, resumes nothing
if (cd "$HOME/nowhere" && sh "$ROOT/bin/agent-resume" >/dev/null 2>&1); then
  fail=$((fail+1)); echo "  FAIL bare resume should error when nothing is recorded"
else
  pass=$((pass+1)); echo "  ok   bare resume errors when nothing recorded here"
fi

# 5. a worktree session launched from this dir competes by recency and is
#    resumed back INTO its worktree via the worktree flag
WT_EXIST="77777777-7777-7777-7777-777777777777"
: > "$HOME/.claude/projects/proj/$WT_EXIST.jsonl"
printf '300\tclaude\t%s/proj/.claude/worktrees/dfd\t%s\n' "$HOME" "$WT_EXIST" >> "$LED"
out="$(cd "$HOME/proj" && sh "$ROOT/bin/agent-resume" 2>&1)"
case "$out" in
  *"REAL:--resume $WT_EXIST --worktree dfd"*) pass=$((pass+1)); echo "  ok   newest worktree session resumes with --worktree" ;;
  *) fail=$((fail+1)); echo "  FAIL worktree resume from launch dir: $out" ;;
esac

# 6. from inside the worktree itself, plain resume (cwd already matches)
mkdir -p "$HOME/proj/.claude/worktrees/dfd"
out="$(cd "$HOME/proj/.claude/worktrees/dfd" && sh "$ROOT/bin/agent-resume" 2>&1)"
case "$out" in
  *"REAL:--resume $WT_EXIST --worktree"*) fail=$((fail+1)); echo "  FAIL resume inside worktree re-added --worktree: $out" ;;
  *"REAL:--resume $WT_EXIST"*) pass=$((pass+1)); echo "  ok   resume inside the worktree needs no flag" ;;
  *) fail=$((fail+1)); echo "  FAIL resume inside worktree: $out" ;;
esac

# 7. a sibling directory must not see this worktree's session
out="$(cd "$HOME/proj2" && sh "$ROOT/bin/agent-resume" 2>&1)"
case "$out" in
  *"$WT_EXIST"*) fail=$((fail+1)); echo "  FAIL worktree session leaked into a sibling dir: $out" ;;
  *) pass=$((pass+1)); echo "  ok   worktree session does not leak into sibling dirs" ;;
esac
# drop the worktree entry so later sections see the original ledger
grep -v "$WT_EXIST" "$LED" > "$LED.t" && mv "$LED.t" "$LED"

echo "codex discovery:"
CODEX_DIR="$HOME/codex-project"
OTHER_DIR="$HOME/other-codex-project"
mkdir -p "$CODEX_DIR" "$OTHER_DIR"
CODEX_ID="33333333-3333-3333-3333-333333333333"
EXEC_ID="44444444-4444-4444-4444-444444444444"
SUB_ID="55555555-5555-5555-5555-555555555555"
OTHER_ID="66666666-6666-6666-6666-666666666666"
CODEX_BASE="$HOME/.codex/sessions/2026/07/23"

printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s","source":"cli"}}\n' \
  "$CODEX_ID" "$CODEX_DIR" > "$CODEX_BASE/rollout-2026-07-23T10-00-00-$CODEX_ID.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s","source":"exec"}}\n' \
  "$EXEC_ID" "$CODEX_DIR" > "$CODEX_BASE/rollout-2026-07-23T11-00-00-$EXEC_ID.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s","source":{"subagent":"review"}}}\n' \
  "$SUB_ID" "$CODEX_DIR" > "$CODEX_BASE/rollout-2026-07-23T12-00-00-$SUB_ID.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s","source":"cli"}}\n' \
  "$OTHER_ID" "$OTHER_DIR" > "$CODEX_BASE/rollout-2026-07-23T13-00-00-$OTHER_ID.jsonl"
touch -t 202607231000 "$CODEX_BASE/rollout-2026-07-23T10-00-00-$CODEX_ID.jsonl"
touch -t 202607231100 "$CODEX_BASE/rollout-2026-07-23T11-00-00-$EXEC_ID.jsonl"
touch -t 202607231200 "$CODEX_BASE/rollout-2026-07-23T12-00-00-$SUB_ID.jsonl"
touch -t 202607231300 "$CODEX_BASE/rollout-2026-07-23T13-00-00-$OTHER_ID.jsonl"
# A ledger-backed Claude launch exists here, but the Codex session is newer.
printf '100\tclaude\t%s\t%s\n' "$CODEX_DIR" "$EXIST" >> "$LED"

# 5. bare resume discovers the latest interactive Codex session in this cwd.
out="$(cd "$CODEX_DIR" && sh "$ROOT/bin/agent-resume" 2>&1)"
case "$out" in
  *"REAL_CODEX:resume $CODEX_ID"*) pass=$((pass+1)); echo "  ok   bare resume discovers exact codex session" ;;
  *) fail=$((fail+1)); echo "  FAIL bare codex discovery: $out" ;;
esac

# 6. explicit codex selection uses the same exact-id discovery.
out="$(cd "$CODEX_DIR" && sh "$ROOT/bin/agent-resume" codex 2>&1)"
case "$out" in
  *"REAL_CODEX:resume $CODEX_ID"*) pass=$((pass+1)); echo "  ok   named codex resume discovers exact session" ;;
  *) fail=$((fail+1)); echo "  FAIL named codex discovery: $out" ;;
esac

# 7. newer exec/sub-agent sessions and sessions from another cwd are ignored.
case "$out" in
  *"$EXEC_ID"*|*"$SUB_ID"*|*"$OTHER_ID"*)
    fail=$((fail+1)); echo "  FAIL codex discovery selected a non-interactive/other-cwd session: $out" ;;
  *) pass=$((pass+1)); echo "  ok   ignores exec, sub-agent, and other-directory sessions" ;;
esac

echo "install isolation:"
# A tmux config the user has "spent two years tuning": install must not disturb
# any of it, and must not inline its own settings into it.
TCONF="$HOME/.tmux.conf"
cat > "$TCONF" <<'EOF'
set -g prefix C-a
set -g mouse on
bind h select-pane -L
EOF
MINE="$(cat "$TCONF")"

out="$(sh "$ROOT/bin/agent-resume" install --no-shell --dry-run 2>&1)"
case "$out" in
  *"nothing written"*) pass=$((pass+1)); echo "  ok   dry-run announces it writes nothing" ;;
  *) fail=$((fail+1)); echo "  FAIL dry-run banner missing: $out" ;;
esac
case "$out" in
  *"source-file"*) pass=$((pass+1)); echo "  ok   dry-run prints the exact line it would add" ;;
  *) fail=$((fail+1)); echo "  FAIL dry-run did not show the source-file line" ;;
esac
check "dry-run leaves ~/.tmux.conf byte-identical" "$MINE" "$(cat "$TCONF")"

# Real install, with tmux plugin fetching skipped (no network in tests).
sh "$ROOT/bin/agent-resume" install --no-shell >/dev/null 2>&1 || true

check "user's tmux lines survive install" "$MINE" \
  "$(awk '/^# >>> agent-resume >>>$/{exit} {print}' "$TCONF")"

added="$(awk '/^# >>> agent-resume >>>$/{f=1;next} /^# <<< agent-resume <<<$/{f=0} f && $0 !~ /^#/ && NF' "$TCONF")"
check "adds exactly one non-comment line to ~/.tmux.conf" "1" "$(printf '%s\n' "$added" | grep -c .)"
case "$added" in
  *"source-file"*"$AGENT_RESUME_HOME/tmux.conf"*) pass=$((pass+1)); echo "  ok   that line only sources our own file" ;;
  *) fail=$((fail+1)); echo "  FAIL unexpected line: $added" ;;
esac
if grep -q "resurrect-hook-post-restore-all\|continuum-restore" "$TCONF"; then
  fail=$((fail+1)); echo "  FAIL our settings were inlined into the user's config"
else
  pass=$((pass+1)); echo "  ok   no agent-resume settings inlined into the user's config"
fi
if grep -q "resurrect-hook-post-restore-all" "$AGENT_RESUME_HOME/tmux.conf" 2>/dev/null; then
  pass=$((pass+1)); echo "  ok   settings live in our own tmux.conf"
else
  fail=$((fail+1)); echo "  FAIL our tmux.conf is missing the hooks"
fi
if grep -q "@@AGENT_RESUME_HOME@@" "$AGENT_RESUME_HOME/tmux.conf" 2>/dev/null; then
  fail=$((fail+1)); echo "  FAIL template placeholder left unexpanded"
else
  pass=$((pass+1)); echo "  ok   paths expanded, no placeholder left"
fi
check "backs up the config before first touch" "$MINE" "$(cat "$TCONF.bak.agent-resume")"

# Upgrading from the pre-0.3.0 layout: the old inline block must be replaced by
# the one-liner, not duplicated alongside it.
{ printf '%s\n' "$MINE"
  printf '# >>> agent-resume >>>\nset -g @continuum-restore '"'"'on'"'"'\nset -g @resurrect-hook-post-restore-all '"'"'/old/path.sh'"'"'\n# <<< agent-resume <<<\n'
} > "$TCONF"
sh "$ROOT/bin/agent-resume" install --no-shell >/dev/null 2>&1 || true
if grep -q "continuum-restore" "$TCONF"; then
  fail=$((fail+1)); echo "  FAIL old inline block survived the upgrade"
else
  pass=$((pass+1)); echo "  ok   old inline block replaced by the source line"
fi
check "upgrade keeps one marker block" "1" "$(grep -c '^# >>> agent-resume >>>$' "$TCONF")"

# Uninstall must return the file to exactly what the user had.
sh "$ROOT/bin/agent-resume" uninstall >/dev/null 2>&1 || true
check "uninstall restores the user's config exactly" "$MINE" "$(cat "$TCONF")"
if [ -f "$AGENT_RESUME_HOME/tmux.conf" ]; then
  fail=$((fail+1)); echo "  FAIL uninstall left our tmux.conf behind"
else
  pass=$((pass+1)); echo "  ok   uninstall removes our tmux.conf"
fi

echo ""
echo "passed=$pass failed=$fail"
[ "$fail" = "0" ]

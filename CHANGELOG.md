# Changelog

All notable changes to this project are documented here. Format loosely follows
[Keep a Changelog](https://keepachangelog.com/); versions follow SemVer.

## [Unreleased]

## [0.5.0] - 2026-08-06

Third agent: Atlassian's Rovo Dev CLI, with the same per-pane binding claude
gets rather than the best-effort treatment codex has.

### Added
- **Rovo Dev CLI support** (`adapters/rovodev.conf`), with the same per-pane
  binding claude gets. Rovo Dev is not a binary of its own — it is
  `acli rovodev run`, one subcommand of the Atlassian CLI — and it chooses its
  own session ids, so neither of the existing mechanisms applied:
  - **`AGENT_SUBCOMMAND`** lets an adapter own one subcommand of a shared
    binary. The rovodev shim installs on PATH as `acli` and matches the first
    two arguments before inspecting anything else, so `acli jira`,
    `acli confluence`, `acli admin` and `acli rovodev auth` `exec` into the
    real binary untouched.
  - **`AGENT_BIND_ON_EXIT`** binds a session the shim could not name in
    advance. It snapshots `~/.rovodev/sessions` either side of the run and
    records whichever session that run actually opened or touched against this
    pane — including on a `--restore` run, so the pane that resumes a session
    owns it. The snapshot is compared entry by entry rather than against a
    launch timestamp, because whole-second mtimes cannot tell a session opened
    during the run from one opened in the same second just before it.
  - **`AGENT_POSITIONAL_IS_PRINT` / `AGENT_VALUE_FLAGS`** recognise
    `acli rovodev run "<instruction>"` as a one-shot, so it never claims the
    pane's binding, without mistaking `--restore <uuid>` for an instruction.
  - Ledger entries are filed under the workspace the session records rather
    than `$PWD`, so a `--worktree` run is bound to the worktree it ran in.
  - `sessions.persistenceDir` in `~/.rovodev/config.yml` is honoured.
- **Directory-shaped session stores.** Discovery and the
  session-still-exists check now handle one directory per session
  (`<sessions>/<uuid>/metadata.json`) alongside one file per session, via
  `AGENT_SESSION_META_FILE`, `AGENT_SESSION_CWD_KEY` and
  `AGENT_SESSION_ID_FROM`. Freshness comes from the newest file anywhere in
  the session directory, since `metadata.json` is written once at creation.
  Metadata matching tolerates pretty-printed JSON.

### Fixed
- **Adapter values leaked between adapters.** Adapters are key=value files
  sourced into one shell and none of them sets every key, so during discovery
  (which walks them all) a value from the previously sourced adapter stayed
  visible to the next — codex's `AGENT_SESSION_FILE_PREFIX` would have been
  applied to any adapter that omits it. Each adapter now loads into a cleared
  namespace.

## [0.4.1] - 2026-08-02

### Fixed
- **The SessionStart hook silently recorded nothing in cmux panes.** Claude
  Code spawns hook processes without a controlling terminal, so the hook's
  `ps -o tty=` tty fallback came up empty; cmux panes set none of the
  pane-scoped env vars `term_id()` checked, so the hook hit its
  no-terminal-identity guard and exited without recording. Two fixes to
  `term_id()` (all three copies): `CMUX_SURFACE_ID` — cmux's per-pane id,
  inherited by the pane shell and by claude's hook children alike — joins the
  env-var chain, and the tty fallback now also tries the parent process
  (the agent itself holds the pane's pty even when its hook child does not).

## [0.4.0] - 2026-08-02

True per-pane binding. Previously "per-pane" restore relied on tmux-resurrect
replaying each pane's saved launch command; the `agent-resume` command itself
only knew directories, so two panes working in the same directory resolved to
the same (newest) session — and a launch that bypassed the PATH shim (cmux's
claude wrapper, a shell alias, an absolute path) was never recorded at all.

### Added
- **Terminal/pane identity in the ledger.** Every recorded launch now stores a
  fifth column: the pane-scoped terminal id (`TMUX_PANE`, `ITERM_SESSION_ID`,
  `KITTY_WINDOW_ID`, `WT_SESSION`, `TERM_SESSION_ID`, `STY`, else the
  controlling tty). `agent-resume` prefers the newest entry recorded from the
  *current pane* over the directory's newest, so several panes in one
  directory each resume their own conversation. Unknown panes fall back to the
  old directory-recency behavior; old 4-column ledgers keep working.
- **Claude `SessionStart` recording hook.** `install` wires one
  `hooks.SessionStart` entry into `~/.claude/settings.json` pointing at
  `record-session.sh`. It runs inside claude itself, so sessions are recorded
  (and panes re-bound on resume/clear) no matter how claude was launched —
  including cmux's wrapper shim, aliases, and absolute paths, which all bypass
  the PATH shim. Non-interactive runs (`-p`/`--print`/stream-json drivers) and
  processes with no terminal identity (daemons, desktop app) are skipped so
  they can't steal a pane's binding. Skip with `install --no-hook`; `uninstall`
  removes the entry; `doctor` reports whether it is wired. Editing
  `settings.json` uses node and refuses to touch a file it cannot parse.

### Fixed
- **cmux panes resumed the wrong session.** cmux prepends its own `claude`
  shim ahead of agent-resume's, so launches inside cmux were invisible to the
  ledger and `agent-resume` fell back to a stale directory entry. The
  SessionStart hook records these launches; pane identity picks the right one.

## [0.3.1] - 2026-08-02

### Fixed
- **`claude --worktree` sessions resumed the wrong conversation.** Claude runs a
  `--worktree <name>` session in `<repo>/.claude/worktrees/<name>`, not in the
  launch directory, but the shim recorded the launch directory in the ledger. A
  worktree session therefore competed with plain sessions under the wrong key:
  a later plain `claude` in the repo shadowed it, and `agent-resume` inside the
  worktree found nothing. The shim now records the worktree path (repo root via
  `git rev-parse --show-toplevel`, both `--worktree <name>`/`-w <name>` and
  `--worktree=<name>` forms). `agent-resume` in the repo directory still sees
  its worktrees' sessions, ranks them by recency alongside plain ones, and
  resumes them back into the worktree by re-adding `--worktree <name>`;
  `agent-resume` inside a worktree resumes plainly. A bare `--worktree` (agent-
  generated name) writes no ledger entry since the path is unknowable — the
  baked `--session-id` still makes tmux-resurrect replay exact.
- Adapters can now declare `AGENT_WORKTREE_FLAGS` and `AGENT_WORKTREE_DIR`;
  only `claude.conf` sets them.

## [0.3.0] - 2026-07-25

Install no longer writes its settings into your tmux config. Prompted by
feedback that the real concern for anyone living in tmux is not setup difficulty,
it is what an installer does to a config they have spent years tuning.

- **Isolated tmux config.** All agent-resume settings now live in
  `~/.config/agent-resume/tmux.conf`. `~/.tmux.conf` gets exactly one line, a
  guarded `source-file`, inside the existing removable markers. Previously the
  full ~25-line block was inlined into the user's config.
- The source line uses `if-shell` to test for the file first, so deleting
  `~/.config/agent-resume` leaves tmux starting cleanly instead of erroring on a
  missing file. Verified against tmux 3.6a.
- **`install --dry-run`** (also `-n`) prints the exact lines it would add, the
  files they go in, and whether each file is new, appended to, or has an existing
  block replaced, then exits without writing. Both blocks are generated before
  the branch, so dry-run output is byte-identical to what a real install writes.
- **First-touch backups.** `~/.tmux.conf` and the shell rc are copied to
  `<file>.bak.agent-resume` before the first modification. An existing backup is
  never overwritten, so it stays the pre-install original.
- `uninstall` now also deletes `~/.config/agent-resume/tmux.conf` and reports the
  backups it left behind. Returning `~/.tmux.conf` to byte-identical is asserted
  in the test suite.
- Upgrading from an earlier version replaces the old inline block rather than
  leaving both, and `doctor` flags a stale inline block if one is found.
- Tests: 17 to 31, covering dry-run inertness, single-line footprint, no
  inlined settings, placeholder expansion, backup fidelity, upgrade migration,
  and uninstall restoration.

## [0.2.3] - 2026-07-25

First release to carry the 0.2.2 Codex fix to npm: 0.2.2 was committed but never
tagged or published, so `npm` went straight from 0.2.1 to 0.2.3.

- Docs: README and `--help` now lead with the problem the tool actually solves,
  several panes in one repo each holding a different conversation, and drop the
  incorrect claim that `claude --continue` resolves by *global* recency (it is
  scoped to the current directory, which is precisely why per-pane binding is
  needed). Documents that tmux restore is pane-exact while `agent-resume` is
  directory-exact.
- Fix: `agent-resume help` no longer prints the first lines of the script body.

## [0.2.2] - 2026-07-23

- Fix: bare `agent-resume` and `agent-resume codex` now discover the newest
  interactive Codex session recorded for the current directory and resume its
  exact id. Codex `exec` runs, sub-agent rollouts, and sessions belonging to
  other directories are excluded.

## [0.2.1] - 2026-07-16

- Fix: `agent-resume` in a directory with no recorded session no longer resumes
  a *different* directory's session (that reintroduced the global-recency bug
  the tool exists to fix). It now falls back to the agent's native `--continue`
  when an agent is named, or errors with guidance for a bare invocation.

## [0.2.0] - 2026-07-16

- **New: `agent-resume` resumes the last session on demand.** Run `agent-resume`
  (bare) to resume the most recent agent session in the current directory, or
  `agent-resume <agent>` (e.g. `claude`, `codex`) to target one. The shim now
  records each launched session to a ledger (`~/.config/agent-resume/sessions.tsv`),
  and the command runs `<agent> --resume <that-id>` — no picker, no remembering
  ids. Falls back to the agent's own "resume last" (`claude --continue`,
  `codex resume --last`) when there's no recorded session. Adapters gain an
  optional `AGENT_RESUME_LAST` field.

## [0.1.3] - 2026-07-16

- **Fix: Claude sessions now actually resume after a reboot.** tmux-resurrect
  could not relaunch Claude because Claude renames its process to its version
  number (e.g. `2.1.210`), so restored panes came back as a bare shell in the
  right directory but with no conversation. Added a **post-restore hook** that
  types `claude --resume <session-id>` into each restored agent pane, and
  stopped listing the agents in `@resurrect-processes` (resurrect handles
  directory + shell; agent-resume handles the agent relaunch). Verified end to
  end with a real Claude session.

## [0.1.2] - 2026-07-16

- Fix: the CLI now reads its version from `package.json` (single source of
  truth) instead of a hardcoded constant that drifted (0.1.1 self-reported as
  0.1.0).

## [0.1.1] - 2026-07-16

- Fix: resolve the CLI's own path through symlinks so `install` works when the
  binary is an npm global bin (previously failed with `cp: .../lib/shim.sh: No
  such file or directory`).
- Self-contained tmux setup: `install` now fetches tmux-resurrect and
  tmux-continuum into `~/.config/agent-resume/tmux-plugins` and loads them
  directly, so **tpm is no longer required**. `doctor` checks for them there.
- Release automation moved to npm Trusted Publishing (OIDC) — no stored tokens,
  no secrets, no OTP.

## [0.1.0] - 2026-07-16

Initial release.

- Per-agent shim that bakes a `--session-id` on fresh interactive runs and flips
  an existing `--session-id` to `--resume` (so restored panes resume the exact
  conversation, and the "Session ID already in use" error is eliminated).
- tmux-resurrect pre-restore hook that rewrites saved `--session-id <uuid>` to
  `--resume <uuid>` for sessions that still exist.
- `install` / `uninstall` / `doctor` / `status` CLI.
- Adapters for `claude` (full) and `codex` (best-effort); new agents are one
  TOML-style file, no code changes.
- Zero runtime dependencies (POSIX sh); tests run without tmux or a real agent.

[Unreleased]: https://github.com/rahulbansal16/agent-resume/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/rahulbansal16/agent-resume/compare/v0.4.1...v0.5.0
[0.2.2]: https://github.com/rahulbansal16/agent-resume/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/rahulbansal16/agent-resume/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/rahulbansal16/agent-resume/compare/v0.1.3...v0.2.0
[0.1.3]: https://github.com/rahulbansal16/agent-resume/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/rahulbansal16/agent-resume/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/rahulbansal16/agent-resume/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/rahulbansal16/agent-resume/releases/tag/v0.1.0

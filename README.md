# rz

`rz` saves and restores native [Ghostty](https://ghostty.org/) workspaces on
macOS. A snapshot records windows, tabs, terminal surfaces, split directions and
pane bounds, working directories, focus, window geometry, non-empty scrollback,
Codex conversation IDs, Amp thread
IDs, Claude Code session IDs, and Pi sessions.

`rz` is a small native executable written in Rust. Snapshots created by the
earlier Ruby releases remain fully compatible.

Direct restores create the complete replacement workspace before closing the old
Ghostty windows. Use `--keep-existing` when you want an additive restore instead.

## Install

Install with [Homebrew](https://brew.sh/) from
[Marian’s tap](https://github.com/marianposaceanu/homebrew-tap):

```sh
brew tap marianposaceanu/tap
brew install rz
```

To upgrade to the latest release:

```sh
brew update
brew upgrade rz
```

Saving workspaces and checking for duplicate sessions with `--keep-existing`
require Ghostty 1.4 or newer on macOS. Snapshots saved with earlier versions
remain readable. Turn on the AppleScript API in Ghostty's configuration.

```ini
macos-applescript = true
```

Grant Accessibility permission to the terminal that runs `rz` if you want it to
restore window geometry and confirm Ghostty's **Close Window?** sheet.

## Use

```sh
rz                              # open the interactive manager to save or restore

rz --save work                  # save a named workspace
rz --save work --no-scrollback  # faster save without terminal history
rz --save work --current-window # save only the front Ghostty window

rz --restore                    # restore the newest snapshot directly
rz --session work               # restore the newest snapshot named work
rz --session work --dry-run     # preview a restore
rz --keep-existing              # restore without closing existing windows

rz --list                       # list snapshots
rz --list 3                     # inspect snapshot number 3
rz --clean                      # remove snapshots older than seven days
rz --clean 30d                  # choose another maximum age
rz --version                    # print the installed version
rz --ui                         # explicit alias for the interactive manager
```

Start a shell-scoped automatic snapshot watcher with:

```sh
rz --watch backup --every 15m
rz --watch-status
rz --watch-stop
```

The watcher stops when its owning shell exits. It saves the current Ghostty
window by default; pass `--all-windows` to save the complete app.

Snapshots and watcher state live under
`~/.local/state/ghostty-rz`. Override that location with `RZ_STATE_DIR`.

Every output header shows the running `rz` version. Save output and `--list`
include snapshot sizes and total storage on disk, compact agent counts, and pane
counts per tab. `--list NUMBER` shows the saved pane bounds and creating version.

### Interactive manager

Running `rz` with no flags opens a [Ratatui](https://ratatui.rs/) workspace and
storage manager, with navigation and styling inspired by
[mextdisplay](https://github.com/marianposaceanu/mextdisplay).

- Use the arrows or `j`/`k` to select snapshots, `/` to search names, directories,
  agents, and session IDs, and `o` to cycle newest, largest, and name sorting.
- Left/right arrows browse saved tabs. Wide terminals show a split-layout preview;
  Page Up/Down scroll the details.
- `Enter` restores into new windows. `R` replaces existing windows after a
  confirmation. The manager exits before restoring.
- `s` saves a named workspace with exact layouts and LZ4 scrollback.
- `Tab` switches to storage, showing allocated disk usage and scrollback savings.
  `d` previews deleting one snapshot; `c` previews cleanup by age across all
  snapshots. Confirm with `y` or cancel with Escape. Agent conversation files
  stay in their own storage locations.
- `r` refreshes, Escape clears a search, and `q` or Ctrl+C exits.

The manager needs an interactive terminal of at least 64 columns by 20 rows.
`rz --ui` also opens the manager. Use `rz --restore` to restore the newest snapshot
directly, or `rz --session NAME` to restore a named snapshot.

### Scrollback storage

Scrollback is compressed with fast LZ4 by default. Watchers skip scrollback for
fast automatic saves. Compression and playback are built into `rz`; no external compressor
is required. Files use the standard LZ4 frame format with a content checksum.
The save summary shows the original and compressed sizes. Snapshot metadata stays
readable in `state.json` alongside `scrollback/*.txt.lz4` files.

Older snapshots with plain-text scrollback remain restorable. `--no-scrollback`
continues to skip terminal history entirely. Pi, Codex, Amp, and Claude conversation
files remain in their own storage locations; snapshot sizes do not include them.

### Split layouts

For tabs with multiple panes, `rz` reads pane bounds through macOS Accessibility,
reconstructs left/right and top/bottom splits, and adjusts each divider while
restoring. Nested and mixed layouts are supported. Capture temporarily selects
tabs to measure their panes, then restores the original selection.

Grant Accessibility permission to the terminal running `rz`. Unzoom panes before
saving so every pane can be measured. Exact pane bounds can be reproduced at the
saved window size; changed displays, window constraints, and Ghostty's minimum
pane sizes can prevent a match. `rz` reports unavailable layouts and failed divider
adjustments. Snapshots created before this support lack split geometry; save a
fresh snapshot to preserve the layout.

When a terminal is running Codex, [Amp](https://ampcode.com/), Claude Code, or [Pi](https://pi.dev/),
`rz` matches the foreground agent to its pane using the terminal device (TTY).
Panes can share titles and working directories. Suspended jobs still count
when checking for duplicates during a restore. If no pane reports a TTY, the
save fails. If only some panes lack a TTY or a match is ambiguous, `rz` warns
and saves those panes without an agent to resume.

Restore uses `codex resume` for a Codex conversation, `amp threads continue` for
an Amp thread, `claude --resume` for a Claude Code session, and `pi --session` with the
exact saved session file for Pi. If the same session is
still running during an additive restore, `rz` opens a plain shell instead of
starting a duplicate.

`rz` runs `codex resume <id>` without configuration overrides so Codex can
reconnect to its shared server. That server can keep conversations open briefly
after Ghostty quits. If Codex says a conversation is open in another app, check
for another active client. If the previous client just quit, wait for the server
to release the conversation and press `r` in the affected pane. To skip startup
update prompts, set `check_for_update_on_startup = false` in `~/.codex/config.toml`.

Only interactive terminal CLIs are detected. Codex conversations are looked up in
`~/.codex/state_*.sqlite` and matched to the running TUIs as a set. Recent Codex
versions keep thread writer locks open in the shared app server; `rz` prefers
these live threads over stale startup conversations and can identify an idle
resumed thread even before its next message. Otherwise it looks for a thread
created when the process started, then per directory in start order against the
most recently updated threads, then, for a session resumed from another
directory, the newest thread touched since the process started, which is only
attached to a terminal whose title is that thread's directory name. Subagent and
`codex exec` threads are skipped, a thread named on a command line (`codex resume
<id>`) is reserved for that process, and `-C` is honoured. The older open rollout
file remains a fallback. Claude Code sessions come from
`~/.claude/sessions/<pid>.json`; background sessions and sessions started by an
IDE or the SDK are ignored.

### Pi sessions

Install the bundled Pi extension once:

```sh
rz --install-pi-extension
```

Run `/reload` in already-open Pi terminals, or restart Pi. Then save and restore
workspaces with the usual `rz` commands. Run the installer again after an `rz`
upgrade to update the extension.

Pi replaces its process command line and does not keep its session file open, so
the extension records the active session file, ID, working directory, and process
start time under `~/.pi/agent/rz-sessions/`. It updates the mapping when sessions
start, switch, fork, or reload, and removes it on shutdown. `PI_CODING_AGENT_DIR`
overrides the Pi configuration directory for both the installer and session lookup.

Custom Pi session IDs and storage directories work because restore uses the
exact file path. Restore skips ephemeral (`--no-session`), noninteractive and
RPC sessions. Keep the original Pi session files available for restore.
If a Pi session cannot be identified, the snapshot includes a warning instead of
guessing a conversation.

## Limits

When split geometry is unavailable, additional surfaces restore as right-hand
splits. Scrollback is replayed as text,
not as a running process. `rz` can resume detected Codex conversations, Amp
threads, Claude Code sessions, and tracked Pi sessions, but it cannot reconstruct
arbitrary programs. A Codex conversation resumed through the picker is only
recognised once it has either acquired a live writer lock or received a message.
Codex matching is still heuristic when several conversations share a directory.
If a running Codex terminal cannot be identified, the snapshot includes a warning.

## Development

Build and test from source with Rust 1.88 or later:

```sh
cargo build --release
cargo test
cargo clippy --all-targets --all-features -- -D warnings
node --test test/pi-session-tracker.test.mjs
```

## License

[MIT](LICENSE)

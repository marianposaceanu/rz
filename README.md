# rz

`rz` saves and restores [Ghostty](https://ghostty.org/) workspaces on macOS.
A snapshot captures windows, tabs, split panes, working directories, focus and
scrollback. You can also resume Codex, Claude Code, [Amp](https://ampcode.com/)
and [Pi](https://pi.dev/) sessions.

## Install

Saving snapshots and using `--keep-existing` require **Ghostty 1.4 or later**.
`rz` can still restore older snapshots, including those from the Ruby releases.

1. Install `rz` from [Marian's tap](https://github.com/marianposaceanu/homebrew-tap)
   with [Homebrew](https://brew.sh/).

   ```sh
   brew tap marianposaceanu/tap
   brew install rz
   ```

2. Enable AppleScript in your Ghostty configuration.

   ```ini
   macos-applescript = true
   ```

3. Grant your terminal **Accessibility** permission in macOS so `rz` can measure
   panes, resize windows and confirm Ghostty's "Close Window?" prompt.

To upgrade, run `brew update` followed by `brew upgrade rz`.
`rz` 1.0 keeps the same commands and snapshot format as 0.7.

## Save and restore

Save all windows as `work`, list snapshots, then inspect the newest one.

```sh
rz --save work
rz --list
rz --list 1
```

`-s` and `-l` are shortcuts for `--save` and `--list`. Add `--current-window`
to save only the front window or `--no-scrollback` to skip terminal history.

**Restoring replaces open windows by default.** `rz` opens the saved windows first.
Use `--session` to select a snapshot by name, timestamp or ID.

| Action | Newest snapshot | Newest snapshot named `work` |
| --- | --- | --- |
| Preview only (`-n`) | `rz --dry-run` | `rz --session work --dry-run` |
| Keep open windows (`-k`) | `rz --keep-existing` | `rz --session work --keep-existing` |
| Replace open windows (`-r`) | `rz --restore` | `rz --session work` |

Run `rz` for help or `rz --version` to check your version.

### Split panes

Unzoom panes before saving. `rz` switches tabs to measure each pane, then
returns to the original tab. If the layout is missing, extra panes open
to the right. Display changes and minimum pane sizes can affect the fit.

## Automatic snapshots

Save the front window every 15 minutes without scrollback.

```sh
rz --watch backup --every 15m
```

The watcher tracks that window until the shell exits. Add `--all-windows`
to track every window. Run `rz --watch-status` or `rz --watch-stop` in the
shell that started the watcher.

## Agent sessions

`rz` uses each pane's terminal device (TTY) to identify its foreground agent,
even when panes share titles and directories. If a match is ambiguous, `rz`
warns you and saves the pane without a session. If no pane reports a TTY,
the save fails.

| Agent | Resume command | Session source |
| --- | --- | --- |
| Codex | `codex resume <id>` | Command line, SQLite or open rollout file |
| Claude Code | `claude --resume <id>` | Interactive CLI record in `~/.claude/sessions/<pid>.json` |
| Amp | `amp threads continue <id>` | Command line or open thread log |
| Pi | `pi --session <file>` | File tracked by the [Pi extension](#pi-extension) |

With `--keep-existing`, `rz` opens a shell if the session is already running
or suspended. `rz` doesn't restart other programs.

### Codex

If Codex says "This conversation is open in another app", check for another
active client. If you just quit Ghostty, wait for the shared server to release
the conversation, then press <kbd>r</kbd> in the affected pane.

<details>
<summary>How <code>rz</code> matches Codex conversations</summary>

`rz` reserves IDs from `codex resume <id>` and uses the directory set by `-C`.
It matches other conversations in `~/.codex/state_*.sqlite` by directory and
start time, preferring those with active writer locks. It skips subagents
and `codex exec`.

Matches can be uncertain when several conversations share a directory. After
you use the Codex picker, `rz` may need a writer lock or a new message to
identify the conversation.

`rz` resumes Codex without configuration overrides so it can reconnect to the
shared server. To skip startup update prompts, set
`check_for_update_on_startup = false` in `~/.codex/config.toml`.

</details>

### Pi extension

Run `rz --install-pi-extension` after installing or upgrading `rz`.
In open Pi terminals, run `/reload` or restart Pi.

Keep the original session files. The extension records their paths in
`~/.pi/agent/rz-sessions/`. Set `PI_CODING_AGENT_DIR` to use a different
Pi configuration directory. Ephemeral (`--no-session`), noninteractive and
RPC sessions can't resume.

## Storage and cleanup

`rz --list` shows disk usage. Snapshots and watcher state live under
`~/.local/state/ghostty-rz`. Set `RZ_STATE_DIR` to change the location.

Each snapshot contains `state.json` and any saved scrollback in
`scrollback/*.txt.lz4`. `rz` replays both LZ4 and older uncompressed files
as plain text. Snapshots exclude agent conversation files.

Preview cleanup with `rz --clean --dry-run`. Run `rz --clean` to delete
snapshots older than seven days. Use `rz --clean 30d` for a 30-day cutoff.

## Development

[Spinel](https://github.com/matz/spinel/tree/2026.12.22.1) compiles the Ruby
sources into one macOS executable. A small C adapter handles terminal width,
the executable path and LZ4 scrollback. The binary includes the AppleScript
files and the Pi extension.

Spinel's build needs the Xcode command line tools and Ruby with Prism.
Run these commands from the repository root to build `target/rz`.

```sh
brew install lz4 ruby
export PATH="$(brew --prefix ruby)/bin:$PATH"
git clone --depth 1 --branch 2026.12.22.1 https://github.com/matz/spinel.git target/spinel
make -C target/spinel deps
make -C target/spinel -j4
export SPINEL="$PWD/target/spinel/bin/spinel"
make
```

Run `make test` with Ruby, Minitest and Node.js. The CLI tests use temporary
storage and a stand-in for Ghostty. Only the Pi extension tests use Node.js.

## License

[MIT](LICENSE)

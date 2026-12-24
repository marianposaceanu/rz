require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "tmpdir"
require "timeout"

# Exercise the compiled program, including the native adapter. Never invoke
# Ghostty or inspect the developer's conversations, windows or watcher files.
class RZTest < Minitest::Test
  RZ = File.expand_path("../target/rz", __dir__)
  HEADER = %w[window_index window_id window_name window_x window_y window_width window_height
              tab_index tab_id tab_name tab_selected terminal_index terminal_id terminal_name
              terminal_focused working_directory scrollback_path tty pane_x pane_y pane_width pane_height].freeze
  IDS = (1..6).map { |i| "00000000-0000-7000-8000-00000000000#{i}" }.freeze

  def setup
    @root = Dir.mktmpdir("rz-test")
    @env = {
      "HOME" => @root,
      "PATH" => @root,
      "RZ_STATE_DIR" => @root,
      "RZ_PRINT_APPLESCRIPT" => "1"
    }
    executable("osascript", <<~'SH')
      case "$2" in
        *"get version"*) echo "1.4.0" ;;
        *"first window as text"*) echo w1 ;;
        *"get tty of every terminal"*) echo "/dev/ttys1, /dev/ttys2, /dev/ttys3, /dev/ttys4" ;;
        *"Capture the Ghostty state"*)
          shift 3
          echo "$*" > "$HOME/arguments"
          /bin/cat "$HOME/rows" ;;
        *) echo "Unexpected script" >&2; exit 99 ;;
      esac
    SH
    executable("ps", <<~'SH')
      case "$*" in
        -axwwo*) /bin/cat "$HOME/jobs" ;;
        *etime=*) echo "${TEST_ELAPSED:-00:01}" ;;
        *lstart=*) /bin/cat "$HOME/owner" ;;
        *command=*) exec /bin/ps "$@" ;;
        *) exit 99 ;;
      esac
    SH
    executable("lsof", 'echo n/tmp')
    write("owner", "start")
    write("jobs", "100 ttys1 S+ /bin/zsh")
    capture(row(1))
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_help_and_version_do_not_create_state
    assert_equal cli("--help"), cli
    assert_includes cli, "rz --session work --dry-run"
    refute_includes cli, "--ui"
    assert_equal "rz 1.0.0\n", cli("-V")
    refute File.exist?(File.join(@root, "snapshots"))
  end

  def test_conflicting_actions_and_invalid_values
    ["-s ../unsafe", "-s work -n", "--save work --current-window --window-id w1",
     "--clean -r", "--clean --watch-stop", "--clean -k", "-l --session work", "-l -n",
     "--no-scrollback", "--current-window", "--every 15m", "--ui", "--watch work",
     "--watch work --every 5s", "--watch work --every 15m --current-window --all-windows",
     "--watch-worker too few", "-l 0", "-l 01", "-l abc", "--clean 0", "--clean NaN"].each do |args|
      assert_includes cli(*args.split, success: false), "ERROR"
    end
  end

  def test_options_distinguish_attached_values_from_missing_values
    save("--no-scrollback")
    assert_equal cli("-l", "1"), cli("-l=1")
    assert_includes cli("--session", "--keep-existing", success: false), "missing value for --session"
  end

  def test_duration_spellings
    { "2.days" => "2 days", "2weeks" => "14 days", "12h" => "12 hours", ".5h" => "30 minutes",
      "1.5.hours" => "90 minutes", "1.5" => "2 seconds", "1h 30m" => "90 minutes",
      "1500ms" => "2 seconds", "2wks" => "14 days" }.each do |arg, value|
      assert_includes cli("--clean", arg, "-n"), value
    end
  end

  def test_selectors_sort_by_instant_and_ignore_links_and_staging
    times = {
      "old" => "2026-11-22T14:00:00+03:00",
      "newer" => "2026-11-22T12:00:00Z",
      ".staging" => "2026-11-23T12:00:00Z"
    }
    tab = { index: 1, terminals: [{ index: 1 }] }
    times.each do |id, time|
      write(
        "snapshots/#{id}/state.json",
        version: 1,
        id: id,
        saved_at: time,
        timestamp: "ts-#{id}",
        name: "work",
        windows: [{ index: 1, tabs: [tab] }]
      )
    end
    File.symlink("newer", File.join(@root, "snapshots/linked"))
    assert_includes cli("-l"), "2 snapshots"
    assert_includes cli("-l1"), "newer"
    assert_equal cli("-n"), cli("--session=work", "--dry-run")
    assert_equal cli("-rkn"), cli("--session", "newer", "-k", "-n")
    assert_equal cli("--session", "old", "-n"), cli("--session", "ts-old", "-n")
    cli("--session", "linked", success: false)
    cli("--list", "3", success: false)
  end

  def test_cleanup_keeps_new_corrupt_and_linked_data
    { "old" => "2000-01-01T00:00:00Z", "new" => "2999-01-01T00:00:00Z", "invalid" => "unknown" }.each do |id, time|
      write("snapshots/#{id}/state.json", version: 1, id: id, saved_at: time)
    end
    write("snapshots/broken/state.json", "{")
    external = write("external/proof", "outside")
    File.symlink(File.dirname(external), File.join(@root, "snapshots/old/link"))
    File.symlink(File.dirname(external), File.join(@root, "snapshots/symlink"))
    preview = cli("-n", "--clean", "7d")
    assert_includes preview, "CANDIDATE"
    assert_includes preview, "kept invalid"
    assert_includes preview, "kept broken"
    assert File.directory?(File.join(@root, "snapshots/old"))
    assert_includes cli("--clean"), "PURGED"
    assert_equal %w[broken invalid new symlink], Dir.children(File.join(@root, "snapshots")).sort
    assert_equal "outside", File.read(external)
  end

  def test_snapshot_is_private_and_disk_usage_ignores_symlinks
    snapshot = save("--no-scrollback")
    directory = File.join(@root, "snapshots", snapshot["id"])
    assert_equal 0700, File.stat(directory).mode & 0777
    assert_equal 0600, File.stat(File.join(directory, "state.json")).mode & 0777
    history = File.join(directory, "scrollback")
    link = File.join(history, "link")
    File.symlink(write("outside", "a" * 100_000), link)
    listing = cli("--list")
    File.binwrite(File.join(@root, "outside"), "b" * 200_000)
    assert_equal listing, cli("--list")
  end

  def test_failed_capture_never_publishes_partial_data
    ["wrong header", HEADER.join("\t"), [HEADER, row(1).take(15)].map { |r| r.join("\t") }.join("\n")].each do |tsv|
      write("rows", tsv)
      cli("--save", "broken", success: false)
      assert_empty Dir.children(File.join(@root, "snapshots"))
    end
  end

  def test_unrestorable_snapshots_fail_before_generating_a_script
    record = { version: 1, id: "incomplete", saved_at: "2026-01-01T00:00:00Z" }
    path = "snapshots/incomplete/state.json"
    write(path, record.merge(version: 2))
    assert_includes cli("-r", success: false), "unsupported snapshot version 2"
    write(path, record.merge(windows: []))
    assert_includes cli("-n", success: false), "snapshot has no windows"
    write(path, record.merge(windows: [{ tabs: [] }]))
    assert_includes cli("-l1", success: false), "snapshot has an empty window"
  end

  def test_nested_splits_focus_and_quoting
    capture(row(3, frame: [401, 301, 400, 299]), row(1, cwd: "/tmp/a'b"), row(2, frame: [401, 0, 400, 300]))
    snapshot = save("--current-window", "--no-scrollback")
    assert_equal "1.0.0", snapshot["rz_version"]
    assert_equal 1, snapshot["version"]
    assert_equal "--no-scrollback --window-id w1", File.read(File.join(@root, "arguments")).strip
    assert_equal '"東京"', first_tab(snapshot)["name"]
    assert_empty snapshot["warnings"]
    script = cli("-r")
    assert_operator script.index("direction right"), :<, script.index("direction down")
    assert_operator script.index("rzResizeSplit(rzTerminal1_1_1"), :<, script.index("direction down")
    assert_includes script, "focus rzTerminal1_1_1"
    assert_includes script, "until [ -e"
    assert_includes script, "close_window"
    assert_includes script, %q{set_tab_title:\"東京\"}
    assert_includes script, %q{to "/tmp/a'b"}
    refute_includes cli("-k"), "close_window"
    assert_includes cli("-l", "1"), "left/right + top/bottom"
  end

  def test_restore_reports_the_result_from_ghostty
    snapshot = save("--no-scrollback")
    executable("osascript", <<~'SH')
      case "$2" in
        *"new surface configuration"*) echo "Window size limited" ;;
        *) exit 99 ;;
      esac
    SH
    @env["RZ_PRINT_APPLESCRIPT"] = "0"
    output = cli("--restore")
    assert_includes output, "WORKSPACE RESTORED"
    assert_includes output, snapshot["id"]
    assert_includes output, "Window size limited"
  end

  def test_missing_geometry_warns_and_invalid_layout_stops_restore
    capture(row(1, frame: []), row(2, frame: []))
    snapshot = save
    assert_match(/unavailable/, snapshot["warnings"].join)
    assert_includes cli("-r"), "direction right"
    first_tab(snapshot)["layout"] = { "type" => "leaf", "terminal" => 1 }
    write("snapshots/#{snapshot["id"]}/state.json", snapshot)
    assert_includes cli("-r", success: false), "invalid split layout"
    first_tab(snapshot)["terminals"] = []
    write("snapshots/#{snapshot["id"]}/state.json", snapshot)
    assert_includes cli("-r", success: false), "empty tab"
  end

  def test_scrollback_streams_bytes_and_rejects_bad_frames
    bytes = ("\e[32mπ test\0\e[0m\n" * 20_000).b
    file = write("terminal's history.txt", bytes)
    capture(row(1, history: file))
    snapshot = save
    pane = first_tab(snapshot)["terminals"].first
    path = File.join(@root, "snapshots", snapshot["id"], pane["scrollback_file"])
    assert_equal bytes.size, snapshot["scrollback_bytes"]
    assert_operator snapshot["scrollback_stored_bytes"], :<, bytes.size / 10
    assert_equal bytes, cli("--replay-scrollback", path).b
    assert_equal bytes, cli("--replay-scrollback", file).b
    assert_includes cli("-r"), "--replay-scrollback"
    File.binwrite(path, "invalid LZ4")
    cli("--replay-scrollback", path, success: false)
  end

  def test_replays_the_frame_from_the_homebrew_formula
    data = ["04224d186440a70e000080727a207363726f6c6c6261636b0a0000000057759989"].pack("H*")
    assert_equal "rz scrollback\n", cli("--replay-scrollback", write("history.lz4", data))
  end

  def test_only_foreground_jobs_are_captured_but_suspended_jobs_block_duplicates
    write("jobs", <<~PS)
      1 ttys1 Ss+ login
      2 ttys1 T codex resume #{IDS[0]}
      3 ttys1 S+ /bin/codex resume #{IDS[1]}
      4 ttys2 S+ codex app-server
      5 ttys2 S+ codex exec ignored
      6 ttys9 S+ codex resume #{IDS[2]}
    PS
    capture(row(1, tty: 2), row(2, tty: 1, frame: [401, 0, 400, 600]))
    snapshot = save
    panes = first_tab(snapshot)["terminals"]
    assert_nil panes.first["codex_session_id"]
    assert_equal IDS[1], panes.last["codex_session_id"]
    detected = snapshot["detected_codex_sessions"].map { |session| session["pid"] }
    assert_equal [3], detected
    assert_empty snapshot["warnings"]
    panes.first["codex_session_id"] = IDS[0]
    write("snapshots/#{snapshot["id"]}/state.json", snapshot)
    assert_equal 2, cli("-k").scan("Codex session already running").size
    script = cli("-r")
    assert_equal 2, script.scan("codex resume").size
    refute_includes script, "codex -c"
  end

  def test_ambiguous_ttys_and_unrelated_paths_are_never_assigned
    write("jobs", "1 ttys1 S+ codex resume #{IDS[0]}\n2 ttys2 S+ codex resume #{IDS[1]}")
    capture(row(1, tty: 1), row(2, tty: 1), row(3, tty: 2, cwd: "/different"))
    snapshot = save
    assert_empty codex_ids(snapshot).compact
    warnings = snapshot["warnings"].join
    assert_includes warnings, "multiple panes"
    assert_includes warnings, "does not match"
  end

  def test_skips_competing_agents_and_duplicate_conversations
    write("jobs", <<~PS)
      1 ttys1 S+ codex resume #{IDS[0]}
      2 ttys1 S+ amp threads continue T-#{IDS[1]}
      3 ttys2 S+ codex resume #{IDS[2]}
      4 ttys3 S+ codex resume #{IDS[2]}
    PS
    capture(row(1), row(2), row(3))
    snapshot = save
    panes = first_tab(snapshot)["terminals"]
    assert_equal [nil, IDS[2], nil], codex_ids(snapshot)
    assert_nil panes.first["amp_thread_id"]
    assert_includes snapshot["warnings"].join, "multiple agents"
    assert_includes snapshot["warnings"].join, "already assigned"
  end

  def test_missing_session_warnings_are_specific_to_the_agent_and_terminal
    write("jobs", <<~PS)
      10 ttys1 S+ pi
      11 ttys2 S+ codex
      12 ttys2 S+ codex
      13 ttys3 S+ codex
      14 ttys3 S+ codex resume #{IDS[0]}
    PS
    capture(row(1), row(2), row(3))
    snapshot = save
    assert_equal [nil, nil, IDS[0]], codex_ids(snapshot)
    warnings = snapshot["warnings"].grep(/\A(?:Pi|Codex) on /)
    assert_equal 2, warnings.size
    assert_includes warnings.first, "Pi on ttys1"
    assert_includes warnings.last, "Codex on ttys2"
  end

  def test_stale_daemon_lock_cannot_claim_a_new_codex_process
    write("jobs", "10 ttys1 S+ codex")
    lock = write(".codex/thread-writer-locks/#{IDS[0]}.lock", "")
    File.utime(1, 1, lock)
    executable("lsof", <<~SH)
      case "$*" in
        *"+d "*) echo "n#{File.realpath(lock)}" ;;
        *) echo n/tmp ;;
      esac
    SH
    codex_threads <<~SQL
      ('#{IDS[0]}','/tmp',1,1,'codex-tui','cli',0);
    SQL
    snapshot = save
    assert_nil codex_ids(snapshot).first
    assert_includes snapshot["warnings"].join, "no active conversation"
  end

  def test_codex_matches_live_resumes_without_stealing_other_windows
    write("jobs", <<~PS)
      10 ttys1 S+ codex
      11 ttys2 T codex resume #{IDS[0]}
      12 ttys3 S+ codex --cd "/tmp/project dir"
      13 ttys4 S+ codex
    PS
    capture(row(1), row(2, tty: 3, title: "project dir"), row(3, tty: 4, title: "elsewhere"))
    write(".codex/state_9.sqlite", "ignore this older database")
    # The other-directory resume must be newer than the running process, even on a slow host.
    @env["TEST_ELAPSED"] = "01:00"
    now = Time.now.to_i
    started_at = now - 60
    lock = write(".codex/thread-writer-locks/#{IDS[1]}.lock", "")
    executable("lsof", <<~SH)
      case "$*" in
        *"+d "*) echo "n#{File.realpath(lock)}"; exit 1 ;;
        *) echo n/tmp ;;
      esac
    SH
    codex_threads <<~SQL
      ('#{IDS[0]}','/tmp',#{now},#{now},'codex-tui','cli',0),
      ('#{IDS[1]}','/tmp',1,1,'codex-tui','cli',0),
      ('#{IDS[2]}','/tmp/project dir',#{started_at},#{now},'codex-tui','cli',0),
      ('#{IDS[3]}','/elsewhere',2,#{now},'codex-tui','cli',0),
      ('#{IDS[4]}','/tmp',#{now},#{now},'codex-tui','exec',0),
      ('#{IDS[5]}','/tmp',#{now},#{now},'codex-tui','{}',0);
    SQL
    snapshot = save("--current-window", "--no-scrollback")
    assert_equal IDS[1..3], codex_ids(snapshot), snapshot["warnings"].inspect
    assert_equal 3, snapshot["detected_codex_sessions"].size
  end

  def test_matches_fresh_sessions_and_preserves_a_shared_directory
    write("jobs", "1 ttys1 S+ codex\n2 ttys2 S+ codex\n3 ttys3 S+ codex")
    executable("ps", <<~'SH')
      case "$*" in
        -axwwo*) /bin/cat "$HOME/jobs" ;;
        *etime*) echo "00:0$4:00" ;;
      esac
    SH
    now = Time.now.to_i
    codex_threads <<~SQL
      ('#{IDS[0]}','/tmp',#{now - 60},#{now},'codex-tui','cli',0),
      ('#{IDS[1]}','/tmp',2,#{now},'codex-tui','cli',0),
      ('#{IDS[2]}','/tmp',1,#{now - 1},'codex-tui','cli',0);
    SQL
    capture(row(1), row(2), row(3))
    snapshot = save
    assert_equal IDS[0..2], codex_ids(snapshot)
  end

  def test_amp_claude_and_pi_use_their_own_session_files
    write("jobs", "10 ttys1 S+ amp\n11 ttys2 S+ claude\n12 ttys3 S+ pi")
    executable("lsof", <<~SH)
      case "$*" in
        *cwd*) echo n/tmp ;;
        *) echo n/tmp/.cache/amp/logs/threads/T-#{IDS[0]}.log ;;
      esac
    SH
    write(".claude/sessions/11.json", pid: 11, sessionId: IDS[1], kind: "interactive", entrypoint: "cli")
    path = write("Pi's session.jsonl", type: "session", id: IDS[2])
    write(
      ".pi/agent/rz-sessions/12.json",
      pid: 12,
      startedAt: Time.now.to_i - 1,
      sessionId: IDS[2],
      sessionFile: path,
      cwd: "/tmp/project"
    )
    capture(row(1), row(2), row(3))
    snapshot = save
    amp, claude, pi = first_tab(snapshot)["terminals"]
    assert_equal "T-#{IDS[0]}", amp["amp_thread_id"]
    assert_equal IDS[1], claude["claude_session_id"]
    assert_equal path, pi["pi_session_file"]
    assert_equal "/tmp/project", pi["working_directory"]
    plan = cli("-r")
    assert_includes plan, "threads continue"
    assert_includes plan, "claude --resume"
    assert_includes plan, "Pi session file missing"
    assert_equal 3, cli("-k").scan("already running").size
  end

  def test_ignores_stale_pi_and_noninteractive_claude
    write("jobs", "11 ttys1 S+ claude\n12 ttys2 S+ pi")
    write(".claude/sessions/11.json", pid: 11, sessionId: IDS[0], kind: "sdk", entrypoint: "cli")
    file = write("session.jsonl", type: "session", id: IDS[1])
    write(".pi/agent/rz-sessions/12.json", pid: 12, startedAt: 1, sessionId: IDS[1], sessionFile: file, cwd: "/tmp")
    capture(row(1), row(2))
    snapshot = save
    assert_empty snapshot["detected_pi_sessions"]
    assert_empty snapshot["detected_claude_sessions"]
    assert_includes snapshot["warnings"].join, "--install-pi-extension"
  end

  def test_embedded_pi_extension_only_replaces_managed_files
    @env["PI_CODING_AGENT_DIR"] = "~/custom"
    2.times { cli("--install-pi-extension") }
    file = File.join(@root, "custom/extensions/rz-session-tracker.ts")
    assert_equal File.binread(File.expand_path("../libexec/pi-session-tracker.ts", __dir__)), File.binread(file)
    File.write(file, "personal")
    cli("--install-pi-extension", success: false)
    assert_equal "personal", File.read(file)
  end

  def test_current_window_watcher_stops_on_request
    cli("--watch", "front", "--every", "15m")
    begin
      snapshot = first_watch_snapshot
      assert_equal "window", snapshot["scope"]["type"]
      refute snapshot["scrollback_captured"]
      assert_includes cli("--watch-status"), "running"
      assert_includes cli("--watch", "duplicate", "--every", "20s", success: false), "already owns watcher"
    ensure
      cli("--watch-stop")
    end
    assert_watcher_stopped
  end

  def test_all_window_watcher_stops_when_its_shell_is_replaced
    cli("--watch", "all", "--every", "15m", "--all-windows")
    begin
      snapshot = first_watch_snapshot
      assert_equal "all_windows", snapshot["scope"]["type"]
      refute snapshot["scrollback_captured"]
      assert_includes cli("--watch-status"), "running"
      assert_includes cli("--watch", "duplicate", "--every", "20s", success: false), "already owns watcher"
    ensure
      write("owner", "new process")
    end
    assert_watcher_stopped
  end

  private

  def write(name, data)
    path = File.join(@root, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, data.is_a?(Hash) ? JSON.generate(data) : data)
    path
  end

  def executable(name, body)
    File.chmod(0700, write(name, "#!/bin/sh\nset -eu\n#{body}\n"))
  end

  def row(index, tty: index, cwd: "/tmp", title: "work", history: "", frame: [0, 0, 400, 600])
    [1, "w1", "Work", -12, 0, 801, 600, 1, "t1", '"東京"', true, index, "p#{index}", title,
     index == 1, cwd, history, "/dev/ttys#{tty}", *frame]
  end

  def capture(*rows)
    write("rows", [HEADER, *rows].map { |r| r.join("\t") }.join("\n"))
  end

  def cli(*args, success: true)
    out, err, status = Open3.capture3(@env, RZ, *args, chdir: @root, unsetenv_others: true)
    assert_equal success, status.success?, "#{args.inspect} (#{status}): #{err} #{out[0, 150]}"
    success ? out : err
  end

  def save(*args)
    cli("--save", "work", *args)
    file = Dir[File.join(@root, "snapshots/work_*/state.json")].fetch(0)
    JSON.parse(File.read(file))
  end

  def first_tab(snapshot)
    snapshot["windows"].first["tabs"].first
  end

  def codex_ids(snapshot)
    first_tab(snapshot)["terminals"].map { |pane| pane["codex_session_id"] }
  end

  def codex_threads(rows)
    FileUtils.mkdir_p(File.join(@root, ".codex"))
    sql = <<~SQL
      CREATE TABLE threads (id TEXT, cwd TEXT, created_at INTEGER, updated_at INTEGER,
                            originator TEXT, source TEXT, archived INTEGER);
      INSERT INTO threads VALUES #{rows}
    SQL
    assert system("/usr/bin/sqlite3", File.join(@root, ".codex/state_10.sqlite"), sql)
  end

  def watch_path
    File.join(@root, "watchers/shell-#{Process.pid}.json")
  end

  def first_watch_snapshot
    id = Timeout.timeout(8) do
      loop do
        state = JSON.parse(File.read(watch_path))
        break state["last_snapshot_id"] if state["last_snapshot_id"]

        sleep 0.05
      end
    end
    path = File.join(@root, "snapshots", id, "state.json")
    JSON.parse(File.read(path))
  end

  def assert_watcher_stopped
    Timeout.timeout(8) { sleep 0.05 while File.exist?(watch_path) }
    assert_includes cli("--watch-status"), "No active watcher"
  end
end

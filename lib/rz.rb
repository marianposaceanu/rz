require "fileutils"
require "json"
require "open3"
require "securerandom"
require "socket"
require "time"

class RZ
  VERSION = "1.0.0".freeze
  CAPTURE = File.read(File.expand_path("../libexec/snapshot-capture.applescript", __dir__)).freeze
  GEOMETRY = File.read(File.expand_path("../libexec/split-geometry.applescript", __dir__)).freeze
  UUID = /
    [0-9a-f]{8}            # Find a UUID inside a command or filename.
    (?:-[0-9a-f]{4}){3}    # Three four-digit groups.
    -[0-9a-f]{12}          # Final group.
  /ix.freeze
  POSITIVE_INDEX = /\A[1-9]\d*\z/.freeze
  SESSION_FIELDS = {
    "codex" => "codex_session_id",
    "amp" => "amp_thread_id",
    "claude" => "claude_session_id",
    "pi" => "pi_session_id"
  }.freeze

  def initialize
    @home = ENV.fetch("HOME")
    state_dir = ENV.fetch("RZ_STATE_DIR", File.join(@home, ".local/state/ghostty-rz"))
    root = File.expand_path(state_dir)
    @snapshots = File.join(root, "snapshots")
    @watchers = File.join(root, "watchers")
    @executable = File.realpath(RZ::Native.rz_executable)
    @print_applescript = ENV.fetch("RZ_PRINT_APPLESCRIPT", "") == "1"
    @script_dir = ENV.fetch("RZ_SCRIPT_DIR", nil)

    processes = ProcessTable.new
    @pi_tracker = PiTracker.new(@home, processes: processes)
    @sessions = AgentSessions.new(@home, processes: processes, pi_tracker: @pi_tracker)
  end

  def run(argv)
    if argv.first == "--watch-worker"
      watch_worker(argv.drop(1))
    else
      dispatch(Options.new(argv))
    end
    0
  rescue StandardError => error
    box("ERROR", [error.message], error: true)
    1
  end

  private

  def dispatch(options)
    case options.action
    when "help"
      puts Options::HELP
    when "version"
      puts "rz #{VERSION}"
    when "list"
      list(options.snapshot_number)
    when "clean"
      clean(options.cleanup_age, dry_run: options.flag?("dry-run"))
    when "install-pi-extension"
      install_pi
    when "replay-scrollback"
      replay_scrollback(options["replay-scrollback"])
    when "save"
      save(
        options["save"],
        current_window: options.flag?("current-window"),
        window_id: options["window-id"],
        scrollback: !options.flag?("no-scrollback")
      )
    when "watch"
      start_watch(options["watch"], options.watch_interval, all_windows: options.flag?("all-windows"))
    when "watch-status", "watch-stop"
      watch_status(stop: options.action == "watch-stop")
    when "restore"
      restore(options["session"], dry_run: options.flag?("dry-run"), keep_existing: options.flag?("keep-existing"))
    end
  end

  def replay_scrollback(path)
    failed = Native.rz_replay(path, path.end_with?(".lz4") ? 1 : 0)
    raise "could not replay saved scrollback" unless failed.zero?
  end

  def install_pi
    path = @pi_tracker.install
    lines = [
      label("INSTALLED", path),
      label("NEXT", "Run /reload in existing Pi terminals, or start Pi again.")
    ]
    box("PI SESSION SUPPORT", lines)
  end

  def restore(selector, dry_run:, keep_existing:)
    snapshot = resolve(selector)
    validate_snapshot(snapshot)
    return preview(snapshot, keep_existing: keep_existing) if dry_run

    running = keep_existing ? @sessions.discover(terminal_ttys) : []
    plan = RestorePlan.new(
      snapshot["path"],
      executable: @executable,
      home: @home,
      keep_existing: keep_existing,
      running: running
    )
    script = plan.build(snapshot)
    return puts(script) if @print_applescript

    output = Shell.run("osascript", "-e", script)
    status = if keep_existing
               "Restored into new Ghostty window(s); existing windows kept"
             else
               "Restored; previous Ghostty window(s) scheduled to close"
             end
    lines = [
      label("SNAPSHOT", snapshot["id"]),
      label("LAYOUT", layout_summary(snapshot)),
      label("STATUS", status)
    ]
    plan.duplicates.uniq.each { |text| lines << label("WARNING", text) }
    lines << label("WARNING", output) unless output.empty?
    box("WORKSPACE RESTORED", lines)
  end
end

require_relative "rz/native"
require_relative "rz/shell"
require_relative "rz/atomic_file"
require_relative "rz/options"
require_relative "output"
require_relative "store"
require_relative "summary"
require_relative "rz/process_table"
require_relative "rz/pi_tracker"
require_relative "rz/codex_threads"
require_relative "rz/agent_sessions"
require_relative "capture"
require_relative "watch"
require_relative "layout"
require_relative "rz/restore_plan"

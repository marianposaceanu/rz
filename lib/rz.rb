require "fileutils"
require "json"
require "open3"
require "securerandom"
require "socket"
require "time"

class RZ
  require_relative "rz/output"
  include Output

  VERSION = "1.0.0".freeze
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
    @store = SnapshotStore.new(File.join(root, "snapshots"))
    @printer = SnapshotPrinter.new(@store)
    @executable = File.realpath(RZ::Native.rz_executable)
    @print_applescript = ENV.fetch("RZ_PRINT_APPLESCRIPT", "") == "1"
    @ghostty = Ghostty.new
    @watcher = Watcher.new(File.join(root, "watchers"), executable: @executable, ghostty: @ghostty, store: @store)

    processes = ProcessTable.new
    @pi_tracker = PiTracker.new(@home, processes: processes)
    @sessions = AgentSessions.new(@home, processes: processes, pi_tracker: @pi_tracker)
  end

  def run(argv)
    if argv.first == "--watch-worker"
      @watcher.run_worker(argv.drop(1))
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
      @printer.list(options.snapshot_number)
    when "clean"
      clean(options.cleanup_age, dry_run: options.flag?("dry-run"))
    when "install-pi-extension"
      install_pi
    when "replay-scrollback"
      replay_scrollback(options["replay-scrollback"])
    when "save"
      save(options)
    when "watch"
      @watcher.start(options["watch"], options.watch_interval, all_windows: options.flag?("all-windows"))
    when "watch-status", "watch-stop"
      @watcher.status(stop: options.action == "watch-stop")
    when "restore"
      restore(options["session"], dry_run: options.flag?("dry-run"), keep_existing: options.flag?("keep-existing"))
    end
  end

  def save(options)
    capture = WorkspaceCapture.new(@store, ghostty: @ghostty, sessions: @sessions)
    snapshot = capture.save(
      options["save"],
      current_window: options.flag?("current-window"),
      window_id: options["window-id"],
      scrollback: !options.flag?("no-scrollback")
    )
    @printer.saved(snapshot)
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
    snapshot = @store.resolve(selector)
    snapshot.validate!
    return @printer.preview(snapshot, keep_existing: keep_existing) if dry_run

    running = keep_existing ? @sessions.discover(@ghostty.terminal_ttys) : []
    plan = RestorePlan.new(
      snapshot.path,
      executable: @executable,
      home: @home,
      keep_existing: keep_existing,
      running: running
    )
    script = plan.build(snapshot)
    return puts(script) if @print_applescript

    output = @ghostty.execute(script)
    warnings = plan.duplicates.uniq
    warnings << output unless output.empty?
    @printer.restored(snapshot, keep_existing: keep_existing, warnings: warnings)
  end

  def clean(seconds, dry_run:)
    result = @store.clean(seconds, dry_run: dry_run)
    @printer.cleaned(result, seconds, dry_run: dry_run)
  end
end

require_relative "rz/native"
require_relative "rz/shell"
require_relative "rz/atomic_file"
require_relative "rz/options"
require_relative "rz/ghostty"
require_relative "rz/snapshot"
require_relative "rz/snapshot_store"
require_relative "rz/snapshot_printer"
require_relative "rz/process_table"
require_relative "rz/pi_tracker"
require_relative "rz/codex_threads"
require_relative "rz/agent_sessions"
require_relative "rz/workspace_capture"
require_relative "rz/watcher"
require_relative "rz/split_layout"
require_relative "rz/restore_plan"

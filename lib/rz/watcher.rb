class RZ::Watcher
  include RZ::Output

  WATCH_TOKEN = /\A[0-9a-f]{32}\z/.freeze
  MIN_INTERVAL = 10
  CURRENT_WINDOW = "current-window".freeze
  ALL_WINDOWS = "all-windows".freeze

  def initialize(directory, executable:, ghostty:, store:)
    @directory = directory
    @executable = executable
    @ghostty = ghostty
    @store = store
  end

  def start(name, seconds, all_windows:)
    @ghostty.version
    owner = Process.ppid
    marker = shell_started_at(owner)
    raise "could not identify the owning shell" if marker.empty?

    FileUtils.mkdir_p(@directory)
    path = state_path(owner)
    previous = read_state(path)
    if active?(previous)
      raise "this shell already owns watcher #{previous["name"].inspect}; run rz --watch-status"
    end

    window = all_windows ? nil : @ghostty.front_window_id
    scope = all_windows ? ALL_WINDOWS : CURRENT_WINDOW
    token = SecureRandom.hex(16)
    log = File.join(@directory, "shell-#{owner}.log")
    state = {
      "version" => 1,
      "token" => token,
      "name" => name,
      "interval_seconds" => seconds,
      "owner_pid" => owner,
      "owner_started_at" => marker,
      "scope" => scope,
      "started_at" => Time.now.iso8601(6),
      "log_path" => log
    }
    state["window_id"] = window if window
    File.open(log, "a", 0600) do |file|
      state["worker_pid"] = Process.spawn(
        @executable, "--watch-worker", token, name, seconds.to_s,
        owner.to_s, marker, scope, window || "-", path,
        in: "/dev/null", out: file, err: file, pgroup: true
      )
    end
    RZ::AtomicFile.write(path, JSON.pretty_generate(state))

    lines = [
      label("NAME", name),
      label("EVERY", interval_label(seconds)),
      label("SCOPE", window ? "bound to Ghostty window #{window}" : "all Ghostty windows"),
      label("MODE", "fast snapshots; scrollback skipped"),
      label("OWNER", "shell PID #{owner}; watcher stops when this shell exits"),
      label("LOG", log)
    ]
    box("WATCHER STARTED", lines)
  end

  def status(stop:)
    path = state_path(Process.ppid)
    state = read_state(path)
    title = stop ? "WATCHER STOPPED" : "WATCHER STATUS"
    return box(title, ["No active watcher belongs to this shell."]) unless active?(state)
    return stop_worker(path, state) if stop

    window = state["window_id"]
    lines = [
      label("STATUS", "running"),
      label("NAME", state["name"]),
      label("EVERY", interval_label(state["interval_seconds"])),
      label("SCOPE", window ? "Ghostty window #{window}" : "all Ghostty windows"),
      label("WORKER", "PID #{state["worker_pid"]}"),
      label("STARTED", display_time(state["started_at"])),
      label("LAST SAVE", display_time(state["last_success_at"] || "pending")),
      label("SNAPSHOT", state["last_snapshot_id"] || "pending"),
      label("NEXT SAVE", display_time(state["next_attempt_at"] || "pending")),
      label("LAST ERROR", state["last_error"] || "none"),
      label("LOG", state["log_path"])
    ]
    box("WATCHER STATUS", lines)
  end

  def run_worker(args)
    raise "invalid watcher arguments" unless args.size == 8

    token, name, seconds, owner, marker, scope, window, path = args
    RZ::Snapshot.validate_name!(name)
    owner = Integer(owner, 10)
    seconds = Integer(seconds, 10)
    expected_scope = window == "-" ? ALL_WINDOWS : CURRENT_WINDOW
    raise "invalid watcher token" unless token.match?(WATCH_TOKEN)
    raise "invalid watcher interval" if seconds < MIN_INTERVAL
    raise "invalid watcher state path" unless path == state_path(owner)
    raise "invalid watcher scope" if scope != expected_scope

    @stopping = false
    %w[HUP INT TERM].each { |signal| Signal.trap(signal) { @stopping = true } }
    state = wait_for_state(path, token)
    return unless state

    save_command = [@executable, "--save", name, "--no-scrollback"]
    save_command.concat(["--window-id", window]) unless window == "-"
    begin
      while !@stopping && owner_alive?(owner, marker)
        break unless owns_state?(path, token)

        state["last_attempt_at"] = Time.now.iso8601(6)
        state.delete("last_error")
        RZ::AtomicFile.write(path, JSON.pretty_generate(state))

        success = system(*save_command)
        record_save(state, name, seconds, success: success)
        break unless owns_state?(path, token)

        RZ::AtomicFile.write(path, JSON.pretty_generate(state))
        break unless wait_for_next_save(seconds, owner, marker)
      end
    ensure
      File.unlink(path) if owns_state?(path, token)
    end
  end

  private

  def state_path(owner)
    File.join(@directory, "shell-#{owner}.json")
  end

  def read_state(path)
    JSON.parse(File.read(path)) if File.file?(path)
  rescue StandardError
    nil
  end

  def shell_started_at(pid)
    RZ::Shell.probe("ps", "-p", pid.to_s, "-o", "lstart=")
  end

  def owner_alive?(pid, marker)
    return false if pid <= 1 || marker.to_s.empty?

    Process.kill(0, pid)
    marker == shell_started_at(pid)
  rescue SystemCallError
    false
  end

  def active?(state)
    return false unless state
    return false if state["owner_pid"] != Process.ppid

    pid = state["worker_pid"]
    token = state["token"].to_s
    return false unless pid.is_a?(Integer)
    return false unless pid.between?(2, 2_147_483_647)
    return false unless token.match?(WATCH_TOKEN)
    return false unless owner_alive?(Process.ppid, state["owner_started_at"])

    command_line = RZ::Shell.probe("ps", "-ww", "-p", pid.to_s, "-o", "command=")
    command_line.include?("--watch-worker #{token} ")
  end

  def owns_state?(path, token)
    read_state(path)&.fetch("token") == token
  end

  def interval_label(seconds)
    return "#{seconds / 3600}h" if seconds % 3600 == 0
    return "#{seconds / 60}m" if seconds % 60 == 0

    "#{seconds}s"
  end

  def stop_worker(path, state)
    pid = state["worker_pid"]
    Process.kill("TERM", pid)
    50.times do
      break unless owns_state?(path, state["token"])

      sleep 0.1
    end
    title = active?(state) ? "WATCHER STOP REQUESTED" : "WATCHER STOPPED"
    box(title, [label("NAME", state["name"]), label("WORKER", "PID #{pid}")])
  end

  def wait_for_state(path, token)
    # The parent publishes state only after it knows the child's PID.
    40.times do
      break if owns_state?(path, token)

      sleep 0.05
    end
    state = read_state(path)
    return unless state
    return if state["token"] != token || state["worker_pid"] != Process.pid

    state
  end

  def record_save(state, name, seconds, success:)
    now = Time.now
    if success
      state["last_success_at"] = now.iso8601(6)
      state["last_snapshot_id"] = @store.resolve(name).id
    else
      state["last_error"] = "save failed at #{now.iso8601(6)}; see watcher log"
    end
    state["next_attempt_at"] = (now + seconds).iso8601(6)
  end

  def wait_for_next_save(seconds, owner, marker)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until @stopping
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return true if remaining <= 0

      sleep [remaining, 1.0].min
      return false unless owner_alive?(owner, marker)
    end
    false
  end
end

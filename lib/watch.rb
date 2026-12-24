class Rz
  def watch_path(owner)
    File.join(@watchers, "shell-#{owner}.json")
  end

  def read_watch(path)
    JSON.parse(File.read(path)) if File.file?(path)
  rescue StandardError
    nil
  end

  def owner_start(pid)
    probe("ps", "-p", pid.to_s, "-o", "lstart=")
  end

  def owner_alive(pid, marker)
    return false if pid <= 1 || marker.to_s.empty?
    Process.kill(0, pid)
    marker == owner_start(pid)
  rescue SystemCallError
    false
  end

  def active_watch(state)
    return false unless state && state["owner_pid"] == Process.ppid
    pid = state["worker_pid"]
    token = state["token"].to_s
    return false unless pid.is_a?(Integer) && pid.between?(2, 2147483647) && token.match?(/\A[0-9a-f]{32}\z/)
    owner_alive(Process.ppid, state["owner_started_at"]) &&
      probe("ps", "-ww", "-p", pid.to_s, "-o", "command=").include?("--watch-worker #{token} ")
  end

  def interval_label(seconds)
    return "#{seconds / 3600}h" if seconds % 3600 == 0
    return "#{seconds / 60}m" if seconds % 60 == 0
    "#{seconds}s"
  end

  def start_watch(name, seconds, all_windows:)
    ghostty_version
    owner = Process.ppid
    marker = owner_start(owner)
    raise "could not identify the owning shell" if marker.empty?
    FileUtils.mkdir_p(@watchers)
    path = watch_path(owner)
    previous = read_watch(path)
    if active_watch(previous)
      raise "this shell already owns watcher #{previous["name"].inspect}; run rz --watch-status"
    end
    window = all_windows ? nil : current_window_id
    scope = all_windows ? "all-windows" : "current-window"
    token = SecureRandom.hex(16)
    log = File.join(@watchers, "shell-#{owner}.log")
    state = { "version" => 1, "token" => token, "name" => name, "interval_seconds" => seconds,
              "owner_pid" => owner, "owner_started_at" => marker, "scope" => scope,
              "started_at" => Time.now.iso8601(6), "log_path" => log }
    state["window_id"] = window if window
    File.open(log, "a", 0600) do |file|
      state["worker_pid"] = Process.spawn(@executable, "--watch-worker", token, name, seconds.to_s,
                                         owner.to_s, marker, scope, window || "-", path,
                                         in: "/dev/null", out: file, err: file, pgroup: true)
    end
    atomic_write(path, JSON.pretty_generate(state))
    box("WATCHER STARTED", [label("NAME", name), label("EVERY", interval_label(seconds)),
      label("SCOPE", window ? "bound to Ghostty window #{window}" : "all Ghostty windows"),
      label("MODE", "fast snapshots; scrollback skipped"),
      label("OWNER", "shell PID #{owner}; watcher stops when this shell exits"), label("LOG", log)])
  end

  def watch_status(stop:)
    path = watch_path(Process.ppid)
    state = read_watch(path)
    unless active_watch(state)
      return box(stop ? "WATCHER STOPPED" : "WATCHER STATUS", ["No active watcher belongs to this shell."])
    end
    pid = state["worker_pid"]
    window = state["window_id"]
    if stop
      Process.kill("TERM", pid)
      50.times do
        break unless read_watch(path)&.fetch("token") == state["token"]
        sleep 0.1
      end
      title = active_watch(state) ? "WATCHER STOP REQUESTED" : "WATCHER STOPPED"
      return box(title, [label("NAME", state["name"]), label("WORKER", "PID #{pid}")])
    end
    box("WATCHER STATUS", [label("STATUS", "running"), label("NAME", state["name"]),
      label("EVERY", interval_label(state["interval_seconds"])),
      label("SCOPE", window ? "Ghostty window #{window}" : "all Ghostty windows"),
      label("WORKER", "PID #{pid}"), label("STARTED", display_time(state["started_at"])),
      label("LAST SAVE", display_time(state["last_success_at"] || "pending")),
      label("SNAPSHOT", state["last_snapshot_id"] || "pending"),
      label("NEXT SAVE", display_time(state["next_attempt_at"] || "pending")),
      label("LAST ERROR", state["last_error"] || "none"), label("LOG", state["log_path"])])
  end

  def watch_worker(args)
    raise "invalid watcher arguments" unless args.size == 8
    token, name, seconds, owner, marker, scope, window, path = args
    validate_name(name)
    owner = Integer(owner, 10)
    seconds = Integer(seconds, 10)
    raise "invalid watcher token" unless token.match?(/\A[0-9a-f]{32}\z/)
    raise "invalid watcher interval" if seconds < 10
    raise "invalid watcher state path" unless path == watch_path(owner)
    raise "invalid watcher scope" unless scope == (window == "-" ? "all-windows" : "current-window")
    @stopping = false
    %w[HUP INT TERM].each { |signal| Signal.trap(signal) { @stopping = true } }
    # The parent publishes state only after it knows the child's PID.
    40.times do
      break if read_watch(path)&.fetch("token") == token
      sleep 0.05
    end
    state = read_watch(path)
    return unless state && state["token"] == token && state["worker_pid"] == Process.pid
    save = [@executable, "--save", name, "--no-scrollback"]
    save.concat(["--window-id", window]) unless window == "-"
    begin
      while !@stopping && owner_alive(owner, marker)
        break unless read_watch(path)&.fetch("token") == token
        state["last_attempt_at"] = Time.now.iso8601(6)
        state.delete("last_error")
        atomic_write(path, JSON.pretty_generate(state))
        success = system(*save)
        now = Time.now
        if success
          state["last_success_at"] = now.iso8601(6)
          state["last_snapshot_id"] = resolve(name)["id"]
        else
          state["last_error"] = "save failed at #{now.iso8601(6)}; see watcher log"
        end
        state["next_attempt_at"] = (now + seconds).iso8601(6)
        break unless read_watch(path)&.fetch("token") == token
        atomic_write(path, JSON.pretty_generate(state))
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        until @stopping
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if remaining <= 0
          sleep [remaining, 1.0].min
          return unless owner_alive(owner, marker)
        end
      end
    ensure
      File.unlink(path) if read_watch(path)&.fetch("token") == token
    end
  end
end

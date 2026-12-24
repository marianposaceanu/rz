class Rz
  UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i
  AMP_THREAD = /T-#{UUID}/i
  RESUME = /\bresume\s+(#{UUID})/i
  ROLLOUT = /\s(\/.*rollout-[^ ]+-(#{UUID})\.jsonl)\s*$/
  HELPERS = %w[exec e app-server mcp-server debug login logout]

  def terminal_ttys
    output = command("osascript", "-e", 'tell application "Ghostty" to get tty of every terminal')
    output.split(", ").map do |tty|
      raise "Ghostty did not report a terminal TTY. Check that Ghostty is at least 1.4." unless tty.start_with?("/dev/")
      tty.delete_prefix("/dev/")
    end
  end

  def started_at(pid)
    elapsed = probe("ps", "-o", "etime=", "-p", pid.to_s)
    parts = /\A(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)\z/.match(elapsed)
    return unless parts
    Time.now.to_i - (((parts[1].to_i * 24 + parts[2].to_i) * 60 + parts[3].to_i) * 60 + parts[4].to_i)
  end

  def processes(ttys)
    jobs = []
    command("ps", "-axwwo", "pid=,tty=,stat=,command=").each_line do |line|
      fields = /^\s*(\d+)\s+(\S+)\s+(\S+)\s+(.+)$/.match(line)
      next unless fields && ttys.include?(fields[2])
      pid, tty, status, cmd = fields.captures
      executable, subcommand = cmd.split
      agent = File.basename(executable)
      next unless FIELDS.key?(agent)
      next if agent == "codex" && HELPERS.include?(subcommand)
      job = { "pid" => pid.to_i, "tty" => tty, "agent" => agent, "command" => cmd,
              "foreground" => status.include?("+") }
      if agent != "pi"
        cwd = probe("lsof", "-nP", "-a", "-p", pid, "-d", "cwd", "-Fn")
        job["cwd"] = cwd[/^n(\/.*)$/, 1]
      end
      jobs << job
    end
    jobs
  end

  def tracked_pi(pid)
    data = JSON.parse(File.read(File.join(pi_dir, "rz-sessions", "#{pid}.json")))
    start = started_at(pid)
    return unless data["pid"] == pid && start && (data.fetch("startedAt") - start).abs <= 3
    id = data.fetch("sessionId")
    path = data.fetch("sessionFile")
    return if id.empty? || !path.start_with?("/") || !data.fetch("cwd").start_with?("/")
    header = JSON.parse(File.open(path, "rb") { |f| f.read(16384).lines.first })
    return data if header["type"] == "session" && header["id"] == id
  rescue StandardError
    nil
  end

  def claude_id(pid)
    data = JSON.parse(File.read(File.join(@home, ".claude/sessions", "#{pid}.json")))
    return unless data["pid"] == pid && data["kind"] == "interactive" && data["entrypoint"] == "cli"
    id = data.fetch("sessionId")
    id if id.is_a?(String) && id[UUID] == id
  rescue StandardError
    nil
  end

  def amp_id(pid)
    ids = []
    probe("lsof", "-nP", "-p", pid.to_s, "-Fn").each_line do |line|
      ids << line[AMP_THREAD] if line.include?("/.cache/amp/logs/threads/") && line.rstrip.end_with?(".log")
    end
    ids = ids.compact.uniq
    ids.first if ids.size == 1
  end

  def resolve_agent(job)
    pid = job["pid"]
    case job["agent"]
    when "pi"
      record = tracked_pi(pid)
      return unless record
      job["cwd"] = record["cwd"]
      job["session_file"] = record["sessionFile"]
      job["session_id"] = record["sessionId"]
    when "codex"
      job["session_id"] ||= open_rollout(pid)
    when "claude"
      job["session_id"] = claude_id(pid)
    when "amp"
      job["session_id"] = job["command"][AMP_THREAD] || amp_id(pid)
    end
    job.except("foreground", "start", "directory") if job["session_id"] && job["cwd"]
  end

  def running_sessions(ttys, captured)
    jobs = processes(ttys)
    # Reserve conversations across all windows and suspended jobs before filtering.
    match_codex(jobs.select { |job| job["agent"] == "codex" })
    sessions = []
    warnings = []
    missing = []
    jobs.each do |job|
      tty = job["tty"]
      next if captured && (!job["foreground"] || !captured.include?(tty))
      session = resolve_agent(job)
      if session
        sessions << session
      elsif job["agent"] == "pi"
        action = if File.file?(File.join(pi_dir, "extensions/rz-session-tracker.ts"))
                   "Run /reload in Pi, then save again. Ephemeral sessions cannot resume."
                 else
                   "Run rz --install-pi-extension, then /reload in Pi and save again."
                 end
        warnings << "Pi on #{tty} was not saved. #{action}"
      elsif job["agent"] == "codex"
        missing << tty
      end
    end
    missing.uniq.sort.each do |tty|
      next if sessions.any? { |s| s["tty"] == tty && s["agent"] == "codex" }
      warnings << "Codex on #{tty} was not saved: no active conversation could be identified. Finish startup prompts or resume a conversation, then save again."
    end
    [sessions, warnings]
  end

  def assign_sessions(rows, sessions)
    claimed = []
    warnings = []
    by_terminal = {}
    sessions.each do |session|
      tty = session["tty"]
      agent = session["agent"]
      id = session["session_id"]
      matches = rows.select { |row| row["tty"] == "/dev/#{tty}" }
      row = matches.first
      reason = if matches.empty?
                 "no pane with the matching TTY"
               elsif matches.size > 1
                 "multiple panes report the same TTY"
               elsif sessions.count { |s| s["tty"] == tty } > 1
                 "multiple agents share this TTY"
               elsif agent == "codex" && !codex_directory_matches(row, session["cwd"])
                 "the Codex conversation directory does not match the pane"
               elsif claimed.include?([agent, id])
                 "conversation already assigned"
               end
      if reason
        unit = agent == "amp" ? "thread" : "session"
        warnings << "#{agent.capitalize} #{unit} #{id} on #{tty} was not matched: #{reason}. It will not auto-resume."
      else
        by_terminal[row["terminal_id"]] = session
        claimed << [agent, id]
      end
    end
    [by_terminal, warnings]
  end
end

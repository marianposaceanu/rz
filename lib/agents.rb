class RZ
  UUID = /
    [0-9a-f]{8}            # Find a UUID inside a command or filename.
    (?:-[0-9a-f]{4}){3}    # Three four-digit groups.
    -[0-9a-f]{12}          # Final group.
  /ix.freeze
  AMP_THREAD = /T-#{UUID}/i.freeze
  ELAPSED_TIME = /
    \A (?:(\d+)-)?  # Optional days at the start of ps etime.
    (?:(\d+):)?     # Hours are absent for short-lived jobs.
    (\d+):(\d+) \z  # Minutes and seconds must finish the field.
  /x.freeze
  PROCESS_ROW = /
    ^ \s* (\d+) \s+     # PID at the start of a ps row.
    (\S+) \s+ (\S+) \s+ # TTY and process status.
    (.+) $              # The rest of the line is the command with arguments.
  /x.freeze
  CWD_RECORD = /^n(\/.*)$/.freeze
  PI_START_TOLERANCE_SECONDS = 3
  MISSING_TTY = "Ghostty did not report a terminal TTY. Check that Ghostty is at least 1.4.".freeze

  private

  def terminal_ttys
    output = Shell.run("osascript", "-e", 'tell application "Ghostty" to get tty of every terminal')
    output.split(", ").map do |tty|
      raise MISSING_TTY unless tty.start_with?("/dev/")

      tty.delete_prefix("/dev/")
    end
  end

  def started_at(pid)
    elapsed = Shell.probe("ps", "-o", "etime=", "-p", pid.to_s)
    parts = ELAPSED_TIME.match(elapsed)
    return unless parts

    days, hours, minutes, seconds = parts.captures.map(&:to_i)
    Time.now.to_i - (days * 86_400 + hours * 3600 + minutes * 60 + seconds)
  end

  def processes(ttys)
    jobs = []
    output = Shell.run("ps", "-axwwo", "pid=,tty=,stat=,command=")
    output.each_line do |line|
      fields = PROCESS_ROW.match(line)
      next unless fields

      pid, tty, status, command_line = fields.captures
      next unless ttys.include?(tty)

      executable, subcommand = command_line.split
      agent = File.basename(executable)
      next unless SESSION_FIELDS.key?(agent)
      next if agent == "codex" && CODEX_HELPERS.include?(subcommand)

      job = {
        "pid" => pid.to_i,
        "tty" => tty,
        "agent" => agent,
        "command" => command_line,
        "foreground" => status.include?("+")
      }
      if agent != "pi"
        cwd = Shell.probe("lsof", "-nP", "-a", "-p", pid, "-d", "cwd", "-Fn")
        job["cwd"] = cwd[CWD_RECORD, 1]
      end
      jobs << job
    end
    jobs
  end

  def tracked_pi(pid)
    record = File.join(@pi_dir, "rz-sessions", "#{pid}.json")
    data = JSON.parse(File.read(record))
    start = started_at(pid)
    return if data["pid"] != pid || !start
    return if (data.fetch("startedAt") - start).abs > PI_START_TOLERANCE_SECONDS

    id = data.fetch("sessionId")
    path = data.fetch("sessionFile")
    return if id.empty?
    return unless path.start_with?("/")
    return unless data.fetch("cwd").start_with?("/")

    first_line = File.open(path, "rb") { |file| file.read(16_384).lines.first }
    header = JSON.parse(first_line)
    data if header["type"] == "session" && header["id"] == id
  rescue StandardError
    nil
  end

  def claude_id(pid)
    record = File.join(@home, ".claude/sessions", "#{pid}.json")
    data = JSON.parse(File.read(record))
    return if data["pid"] != pid
    return if data["kind"] != "interactive" || data["entrypoint"] != "cli"

    id = data.fetch("sessionId")
    id if id.is_a?(String) && id[UUID] == id
  rescue StandardError
    nil
  end

  def amp_id(pid)
    ids = []
    Shell.probe("lsof", "-nP", "-p", pid.to_s, "-Fn").each_line do |line|
      next unless line.include?("/.cache/amp/logs/threads/")

      ids << line[AMP_THREAD] if line.rstrip.end_with?(".log")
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

  def running_sessions(ttys, captured: nil, warnings: [])
    jobs = processes(ttys)
    # Suspended jobs and jobs in other windows still own their conversations.
    codex_jobs = jobs.select { |job| job["agent"] == "codex" }
    match_codex(codex_jobs)

    sessions = []
    missing = []
    jobs.each do |job|
      tty = job["tty"]
      if captured
        next unless job["foreground"]
        next unless captured.include?(tty)
      end

      session = resolve_agent(job)
      if session
        sessions << session
      elsif job["agent"] == "pi"
        warnings << missing_pi_message(tty)
      elsif job["agent"] == "codex"
        missing << tty
      end
    end

    missing.uniq.sort.each do |tty|
      next if sessions.any? { |session| session["tty"] == tty && session["agent"] == "codex" }

      warnings << "Codex on #{tty} was not saved: no active conversation could be identified. " \
                  "Finish startup prompts or resume a conversation, then save again."
    end
    sessions
  end

  def missing_pi_message(tty)
    action = if File.file?(@pi_extension)
               "Run /reload in Pi, then save again. Ephemeral sessions cannot resume."
             else
               "Run rz --install-pi-extension, then /reload in Pi and save again."
             end
    "Pi on #{tty} was not saved. #{action}"
  end

  def assign_sessions(rows, sessions, warnings:)
    panes_by_tty = rows.group_by { |row| row["tty"] }
    jobs_by_tty = sessions.group_by { |session| session["tty"] }
    claimed = {}
    by_terminal = {}

    sessions.each do |session|
      tty = session["tty"]
      agent = session["agent"]
      id = session["session_id"]
      matches = panes_by_tty.fetch("/dev/#{tty}", [])
      key = [agent, id]
      reason = assignment_conflict(session, matches, jobs_by_tty[tty], claimed[key])
      if reason
        unit = agent == "amp" ? "thread" : "session"
        warnings << "#{agent.capitalize} #{unit} #{id} on #{tty} was not matched: #{reason}. It will not auto-resume."
        next
      end

      by_terminal[matches.first["terminal_id"]] = session
      claimed[key] = true
    end
    by_terminal
  end

  def assignment_conflict(session, matches, jobs, claimed)
    return "no pane with the matching TTY" if matches.empty?
    return "multiple panes report the same TTY" if matches.size > 1
    return "multiple agents share this TTY" if jobs.size > 1
    if session["agent"] == "codex" && !codex_directory_matches?(matches.first, session["cwd"])
      return "the Codex conversation directory does not match the pane"
    end

    "conversation already assigned" if claimed
  end
end

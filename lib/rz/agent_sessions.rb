class RZ::AgentSessions
  AMP_THREAD = /T-#{RZ::UUID}/i.freeze

  def initialize(home, processes: nil, pi_tracker: nil)
    @home = home
    @processes = processes || RZ::ProcessTable.new
    @pi_tracker = pi_tracker || RZ::PiTracker.new(home, processes: @processes)
    @codex = RZ::CodexThreads.new(home, processes: @processes)
  end

  def install_pi_tracker
    @pi_tracker.install
  end

  def discover(ttys, captured: nil, warnings: [])
    jobs = @processes.agents_on(ttys)
    # Suspended jobs and jobs in other windows still own their conversations.
    codex_jobs = jobs.select { |job| job["agent"] == "codex" }
    @codex.assign!(codex_jobs)

    sessions = []
    missing = []
    jobs.each do |job|
      tty = job["tty"]
      if captured
        next unless job["foreground"]
        next unless captured.include?(tty)
      end

      session = session_for(job)
      if session
        sessions << session
      elsif job["agent"] == "pi"
        warnings << @pi_tracker.missing_session_message(tty)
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

  def match_panes(rows, sessions, warnings:)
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

  private

  def claude_session_id(pid)
    record = File.join(@home, ".claude/sessions", "#{pid}.json")
    data = JSON.parse(File.read(record))
    return if data["pid"] != pid
    return if data["kind"] != "interactive" || data["entrypoint"] != "cli"

    id = data.fetch("sessionId")
    id if id.is_a?(String) && id[RZ::UUID] == id
  rescue StandardError
    nil
  end

  def amp_thread_id(pid)
    ids = []
    RZ::Shell.probe("lsof", "-nP", "-p", pid.to_s, "-Fn").each_line do |line|
      next unless line.include?("/.cache/amp/logs/threads/")

      ids << line[AMP_THREAD] if line.rstrip.end_with?(".log")
    end
    ids = ids.compact.uniq
    ids.first if ids.size == 1
  end

  def session_for(job)
    pid = job["pid"]
    case job["agent"]
    when "pi"
      record = @pi_tracker.session_for(pid)
      return unless record

      job["cwd"] = record["cwd"]
      job["session_file"] = record["sessionFile"]
      job["session_id"] = record["sessionId"]
    when "codex"
      job["session_id"] ||= @codex.open_rollout_id(pid)
    when "claude"
      job["session_id"] = claude_session_id(pid)
    when "amp"
      job["session_id"] = job["command"][AMP_THREAD] || amp_thread_id(pid)
    end
    job.except("foreground", "start", "directory") if job["session_id"] && job["cwd"]
  end

  def assignment_conflict(session, matches, jobs, claimed)
    return "no pane with the matching TTY" if matches.empty?
    return "multiple panes report the same TTY" if matches.size > 1
    return "multiple agents share this TTY" if jobs.size > 1
    if session["agent"] == "codex" && !@codex.directory_matches?(matches.first, session["cwd"])
      return "the Codex conversation directory does not match the pane"
    end

    "conversation already assigned" if claimed
  end
end

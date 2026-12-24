class RZ::ProcessTable
  ELAPSED_TIME = /\A(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)\z/.freeze
  PROCESS_ROW = /^ \s* (\d+) \s+ (\S+) \s+ (\S+) \s+ (.+) $/x.freeze
  CWD_RECORD = /^n(\/.*)$/.freeze

  def started_at(pid)
    elapsed = RZ::Shell.probe("ps", "-o", "etime=", "-p", pid.to_s)
    parts = ELAPSED_TIME.match(elapsed)
    return unless parts

    days, hours, minutes, seconds = parts.captures.map(&:to_i)
    Time.now.to_i - (days * 86_400 + hours * 3600 + minutes * 60 + seconds)
  end

  def agents_on(ttys)
    jobs = []
    output = RZ::Shell.run("ps", "-axwwo", "pid=,tty=,stat=,command=")
    output.each_line do |line|
      fields = PROCESS_ROW.match(line)
      next unless fields

      pid, tty, status, command_line = fields.captures
      next unless ttys.include?(tty)

      executable, subcommand = command_line.split
      agent = File.basename(executable)
      next unless RZ::SESSION_FIELDS.key?(agent)
      next if agent == "codex" && RZ::CodexThreads::HELPERS.include?(subcommand)

      job = {
        "pid" => pid.to_i,
        "tty" => tty,
        "agent" => agent,
        "command" => command_line,
        "foreground" => status.include?("+")
      }
      if agent != "pi"
        cwd = RZ::Shell.probe("lsof", "-nP", "-a", "-p", pid, "-d", "cwd", "-Fn")
        job["cwd"] = cwd[CWD_RECORD, 1]
      end
      jobs << job
    end
    jobs
  end
end

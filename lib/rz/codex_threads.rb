class RZ::CodexThreads
  HELPERS = %w[exec e app-server mcp-server debug login logout].freeze
  TOLERANCE_SECONDS = 10
  RESUME = /\bresume\s+(#{RZ::UUID})/i.freeze
  ROLLOUT = /
    \s (\/.*rollout-[^ ]+-  # Absolute path after the lsof columns.
    (#{RZ::UUID}) \.jsonl)      # Capture the conversation ID before the extension.
    \s* $                   # Only trailing whitespace may follow the filename.
  /x.freeze
  DIRECTORY_OPTION = /
    (?:^|\s) (?:-C|--cd)       # An option at the start or after a space.
    (?:=|\s+)                  # Accept --cd=dir and --cd dir.
    ("[^"]+"|'[^']+'|\S+)      # Quoted directory or one nonempty word.
  /x.freeze
  DATABASE_NAME = /\Astate_\d+\.sqlite\z/.freeze
  TITLE_SPINNER = /\A[⠀-⣿]/.freeze

  def initialize(home, processes:)
    @directory = File.join(home, ".codex")
    @processes = processes
  end

  def assign!(jobs)
    reserved = []
    pending = []
    jobs.each do |job|
      id = job["command"][RESUME, 1]
      if id
        reserved << id.downcase
        job["session_id"] = id
      elsif job["cwd"]
        job["directory"] = working_directory(job)
        job["start"] = @processes.started_at(job["pid"])
        pending << job if job["start"]
      end
    end
    return if pending.empty?

    pending = pending.sort_by { |job| [job["start"], job["pid"]] }
    threads = available_threads(pending.first["start"], reserved)
    pending.each { |job| match_startup(job, threads) }

    remaining = pending.reject { |job| job["session_id"] }
    match_shared_directories(remaining, threads)
    match_cross_directory_resumes(remaining, threads)
  end

  def directory_matches?(row, cwd)
    return true if row["working_directory"] == cwd

    name = File.basename(cwd)
    title = row["terminal_name"].strip
    return true if title == name
    return false unless row["working_directory"].empty?
    return true if title.end_with?("| #{name}")
    return true if title.match?(TITLE_SPINNER) && title.end_with?(" #{name}")

    codex_title = title.downcase.include?("codex") || title.include?("Action Required")
    codex_title && title.include?(name)
  end

  def open_rollout_id(pid)
    files = []
    RZ::Shell.probe("lsof", "-nP", "-p", pid.to_s).each_line do |line|
      match = ROLLOUT.match(line)
      next unless match

      path, id = match.captures
      files << [File.mtime(path), id] if File.file?(path)
    end
    files.max_by(&:first)&.last
  end

  private

  def writer_locks
    path = File.join(@directory, "thread-writer-locks")
    return {} unless File.directory?(path)

    directory = File.realpath(path)
    # lsof can return status 1 alongside valid records for open files.
    output = Open3.capture3("lsof", "-nP", "-a", "-c", "codex", "-Fn", "+d", directory).first
    locks = {}
    output.each_line do |line|
      file = line.chomp.delete_prefix("n")
      next unless File.dirname(file) == directory
      next unless file.end_with?(".lock")

      id = File.basename(file, ".lock")
      locks[id] = File.mtime(file).to_i if id[RZ::UUID] == id && File.file?(file)
    end
    locks
  rescue SystemCallError
    {}
  end

  def database_path
    return unless File.directory?(@directory)

    files = Dir.children(@directory).grep(DATABASE_NAME)
    latest = files.max_by { |name| name[/\d+/].to_i }
    File.join(@directory, latest) if latest
  end

  def available_threads(since, reserved)
    database = database_path
    return [] unless database

    locks = writer_locks
    # The shared server may hold an idle conversation whose last update predates this process.
    # Only UUIDs validated by writer_locks enter the SQLite IN list.
    ids = locks.keys.map { |id| "'#{id}'" }.join(",")
    live = ids.empty? ? "" : " OR id IN (#{ids})"
    query = <<~SQL
      SELECT id, cwd, created_at, updated_at, originator, source
      FROM threads
      WHERE archived = 0 AND (updated_at >= #{since - TOLERANCE_SECONDS}#{live})
    SQL
    data = RZ::Shell.probe("/usr/bin/sqlite3", "-readonly", "-json", "-cmd", ".timeout 1500", database, query)
    return [] if data.empty?

    threads = JSON.parse(data).select do |thread|
      !reserved.include?(thread["id"].downcase) && interactive_thread?(thread)
    end
    threads.each { |thread| thread["lock"] = locks[thread["id"]] }
    threads.sort_by { |thread| [thread["lock"] ? 0 : 1, -thread["updated_at"].to_i] }
  end

  def interactive_thread?(thread)
    source = thread["source"].to_s
    return false if source == "exec" || source.start_with?("{")

    ["", "codex-tui"].include?(thread["originator"].to_s)
  end

  def eligible_since?(thread, start)
    thread["updated_at"].to_i >= start || thread["lock"].to_i >= start - TOLERANCE_SECONDS
  end

  def claim!(job, thread, threads)
    job["session_id"] = thread["id"]
    threads.delete(thread)
  end

  def working_directory(job)
    directory = job["command"][DIRECTORY_OPTION, 1]
    return job["cwd"] unless directory

    directory = directory[1...-1] if directory.start_with?('"', "'")
    File.expand_path(directory, job["cwd"])
  end

  def match_startup(job, threads)
    start = job["start"]
    local = threads.select { |thread| thread["cwd"] == job["directory"] }
    # A live resume can supersede a thread created at startup.
    live = local.any? { |thread| thread["lock"] && eligible_since?(thread, start) }
    fresh = local.select do |thread|
      next false if live && !thread["lock"]

      (thread["created_at"].to_i - start).abs <= TOLERANCE_SECONDS
    end
    claim!(job, fresh.first, threads) if fresh.size == 1
  end

  def match_shared_directories(jobs, threads)
    jobs.group_by { |job| job["directory"] }.each do |directory, group|
      earliest = group.first["start"]
      local = threads.select { |thread| thread["cwd"] == directory && eligible_since?(thread, earliest) }
      recent = local.first(group.size).sort_by { |thread| thread["created_at"].to_i }
      recent.each_with_index { |thread, index| claim!(group[index], thread, threads) }
    end
  end

  def match_cross_directory_resumes(jobs, threads)
    jobs.each do |job|
      next if job["session_id"]

      thread = threads.find { |candidate| candidate["updated_at"].to_i >= job["start"] }
      next unless thread

      job["cwd"] = thread["cwd"]
      claim!(job, thread, threads)
    end
  end
end

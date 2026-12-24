class Rz
  TOLERANCE = 10

  def codex_directory_matches(row, cwd)
    return true if row["working_directory"] == cwd
    name = File.basename(cwd)
    title = row["terminal_name"].strip
    return true if title == name
    return false unless row["working_directory"].empty?
    title.end_with?("| #{name}") ||
      (title.match?(/\A[⠀-⣿]/) && title.end_with?(" #{name}")) ||
      ((title.downcase.include?("codex") || title.include?("Action Required")) && title.include?(name))
  end

  def open_rollout(pid)
    files = []
    probe("lsof", "-nP", "-p", pid.to_s).each_line do |line|
      match = ROLLOUT.match(line)
      files << [File.mtime(match[1]), match[2]] if match && File.file?(match[1])
    end
    files.max_by(&:first)&.last
  end

  def writer_locks
    path = File.join(@home, ".codex/thread-writer-locks")
    return {} unless File.directory?(path)
    directory = File.realpath(path)
    # lsof can return status 1 alongside valid records for open files.
    output = Open3.capture3("lsof", "-nP", "-a", "-c", "codex", "-Fn", "+d", directory).first
    locks = {}
    output.each_line do |line|
      file = line.chomp.delete_prefix("n")
      next unless File.dirname(file) == directory && file.end_with?(".lock")
      id = File.basename(file, ".lock")
      locks[id] = File.mtime(file).to_i if id[UUID] == id && File.file?(file)
    end
    locks
  rescue SystemCallError
    {}
  end

  def codex_threads(since, reserved)
    directory = File.join(@home, ".codex")
    return [] unless File.directory?(directory)
    files = Dir.children(directory).grep(/\Astate_\d+\.sqlite\z/)
    db = files.max_by { |name| name[/\d+/].to_i }
    return [] unless db
    locks = writer_locks
    ids = locks.keys.map { |id| "'#{id}'" }.join(",")
    live = ids.empty? ? "" : " OR id IN (#{ids})"
    query = "SELECT id, cwd, created_at, updated_at, originator, source FROM threads " \
            "WHERE archived = 0 AND (updated_at >= #{since - TOLERANCE}#{live})"
    data = probe("/usr/bin/sqlite3", "-readonly", "-json", "-cmd", ".timeout 1500", File.join(directory, db), query)
    return [] if data.empty?
    JSON.parse(data).select do |thread|
      id = thread["id"]
      thread["lock"] = locks[id]
      source = thread["source"].to_s
      !reserved.include?(id.downcase) && ["", "codex-tui"].include?(thread["originator"].to_s) &&
        source != "exec" && !source.start_with?("{")
    end
  end

  def eligible(thread, start)
    thread["updated_at"].to_i >= start || thread["lock"].to_i >= start - TOLERANCE
  end

  def claim(job, thread, threads)
    job["session_id"] = thread["id"]
    threads.delete(thread)
  end

  def match_codex(jobs)
    reserved = []
    pending = []
    jobs.each do |job|
      cmd = job["command"]
      id = cmd[RESUME, 1]
      if id
        reserved << id.downcase
        job["session_id"] = id
      elsif job["cwd"]
        dir = cmd[/(?:^|\s)(?:-C|--cd)(?:=|\s+)("[^"]+"|'[^']+'|\S+)/, 1]
        dir = dir[1...-1] if dir && dir.start_with?('"', "'")
        job["directory"] = dir ? File.expand_path(dir, job["cwd"]) : job["cwd"]
        job["start"] = started_at(job["pid"])
        pending << job if job["start"]
      end
    end
    return if pending.empty?
    pending = pending.sort_by { |job| [job["start"], job["pid"]] }
    threads = codex_threads(pending.first["start"], reserved)
    threads = threads.sort_by { |t| [t["lock"] ? 0 : 1, -t["updated_at"].to_i] }

    # Match unambiguous startups first. A live resume can supersede a fresh thread.
    pending.each do |job|
      start = job["start"]
      local = threads.select { |t| t["cwd"] == job["directory"] }
      live = local.any? { |t| t["lock"] && eligible(t, start) }
      fresh = local.select { |t| (!live || t["lock"]) && (t["created_at"].to_i - start).abs <= TOLERANCE }
      claim(job, fresh.first, threads) if fresh.size == 1
    end

    # Pair recent threads by creation order within each shared directory.
    remaining = pending.reject { |job| job["session_id"] }
    remaining.group_by { |job| job["directory"] }.each do |directory, group|
      local = threads.select { |t| t["cwd"] == directory && eligible(t, group.first["start"]) }
      local.first(group.size).sort_by { |t| t["created_at"].to_i }.each_with_index do |thread, i|
        claim(group[i], thread, threads)
      end
    end

    # A cross-directory resume needs the conversation's own working directory.
    remaining.each do |job|
      next if job["session_id"]
      thread = threads.find { |t| t["updated_at"].to_i >= job["start"] }
      next unless thread
      job["cwd"] = thread["cwd"]
      claim(job, thread, threads)
    end
  end
end

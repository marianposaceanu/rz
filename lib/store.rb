class Rz
  def disk_size(path)
    stat = File.lstat(path)
    return 0 if stat.symlink?
    total = stat.blocks * 512
    if stat.directory?
      Dir.children(path).each { |name| total += disk_size(File.join(path, name)) }
    end
    total
  end

  def read_entry(path)
    data = JSON.parse(File.read(File.join(path, "state.json")))
    unless data.is_a?(Hash) && data["version"].is_a?(Integer) &&
           data["id"].is_a?(String) && data["saved_at"].is_a?(String)
      raise "missing or invalid snapshot metadata"
    end
    data
  rescue StandardError => error
    { "id" => File.basename(path), "read_error" => "invalid snapshot state in #{path}: #{error.message}" }
  end

  def saved_time(snapshot)
    Time.iso8601(snapshot.fetch("saved_at"))
  rescue StandardError
    nil
  end

  def entries
    return [] unless File.directory?(@snapshots)
    rows = []
    Dir.children(@snapshots).each do |name|
      next if name.start_with?(".")
      path = File.join(@snapshots, name)
      next unless File.lstat(path).directory? && File.file?(File.join(path, "state.json"))
      data = read_entry(path)
      data["path"] = path
      rows << data
    end
    rows.sort_by { |row| [saved_time(row)&.to_f || -Float::INFINITY, row["id"]] }.reverse
  end

  def validate_snapshot(snapshot)
    raise snapshot["read_error"] if snapshot["read_error"]
    raise "unsupported snapshot version #{snapshot["version"]}" unless snapshot["version"] == 1
    raise "snapshot has no windows" if snapshot.fetch("windows", []).empty?
    # Never schedule closing the original windows if a replacement would be empty.
    snapshot["windows"].each do |window|
      tabs = window.fetch("tabs", [])
      raise "snapshot has an empty window" if tabs.empty?
      raise "snapshot has an empty tab" if tabs.any? { |tab| tab.fetch("terminals", []).empty? }
    end
  end

  def resolve(selector)
    rows = entries
    raise "no saved sessions; create one with rz --save NAME" if rows.empty?
    return rows.first unless selector
    exact = rows.find { |row| File.basename(row["path"]) == selector }
    return exact if exact
    match = rows.find { |row| row["name"] == selector || row["timestamp"] == selector }
    raise "no saved session matches #{selector.inspect}; run rz --list" unless match
    match
  end

  def list(number)
    rows = entries
    location = label("LOCATION", @snapshots)
    return box("SAVED WORKSPACES", ["No snapshots found.", location]) if rows.empty?
    if number > 0
      raise "snapshot number #{number} is out of range; choose 1-#{rows.size} from rz --list" if number > rows.size
      return details(rows[number - 1], number)
    end
    lines = [storage_line(rows.size), ""]
    rows.each_with_index do |row, i|
      raise row["read_error"] if row["read_error"]
      lines << format("%02d  %s", i + 1, row["id"])
      lines << "    #{display_time(row["saved_at"])}  |  #{layout_summary(row)}  |  #{bytes(disk_size(row["path"]))}"
      lines << "    #{session_summary(panes(row), true)}"
      count = row.fetch("warnings", []).size
      lines << "    #{count} warning(s); inspect with rz --list #{i + 1}" if count > 0
      lines << ""
    end
    box("SAVED WORKSPACES", lines + ["", location])
  end

  def clean(seconds, dry_run:)
    cutoff = Time.now - seconds
    items = []
    warnings = []
    kept = 0
    entries.each do |row|
      begin
        raise row["read_error"] if row["read_error"]
        time = saved_time(row)
        raise "invalid timestamp" unless time
        if time >= cutoff
          kept += 1
          next
        end
        path = row["path"]
        unless dry_run
          raise "unsafe snapshot path" unless File.dirname(path) == @snapshots && File.lstat(path).directory?
          FileUtils.remove_entry(path)
        end
        items << label(dry_run ? "CANDIDATE" : "PURGED", "#{row["id"]}  |  #{display_time(row["saved_at"])}")
      rescue StandardError => error
        warnings << label("WARNING", "kept #{row["id"]}: #{error.message}")
      end
    end
    lines = [label("OLDER THAN", human_duration(seconds)), label("CUTOFF", cutoff.iso8601(6)),
             label(dry_run ? "TO REMOVE" : "REMOVED", "#{items.size} snapshot(s)"),
             label("KEPT", "#{kept} newer snapshot(s)"), label("LOCATION", @snapshots)]
    box(dry_run ? "CLEANUP PREVIEW" : "SNAPSHOTS CLEANED", lines + items + warnings)
  end
end

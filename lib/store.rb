class Rz
  SNAPSHOT_VERSION = 1

  private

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
    state_file = File.join(path, "state.json")
    data = JSON.parse(File.read(state_file))
    raise "missing or invalid snapshot metadata" unless snapshot_metadata?(data)

    data
  rescue StandardError => error
    { "id" => File.basename(path), "read_error" => "invalid snapshot state in #{path}: #{error.message}" }
  end

  def snapshot_metadata?(data)
    return false unless data.is_a?(Hash)
    return false unless data["version"].is_a?(Integer)

    data["id"].is_a?(String) && data["saved_at"].is_a?(String)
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
      next unless File.lstat(path).directory?
      next unless File.file?(File.join(path, "state.json"))

      data = read_entry(path)
      data["path"] = path
      rows << data
    end
    rows.sort_by { |row| [saved_time(row)&.to_f || -Float::INFINITY, row["id"]] }.reverse
  end

  def validate_snapshot(snapshot)
    raise snapshot["read_error"] if snapshot["read_error"]
    raise "unsupported snapshot version #{snapshot["version"]}" unless snapshot["version"] == SNAPSHOT_VERSION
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
      if number > rows.size
        raise "snapshot number #{number} is out of range; choose 1-#{rows.size} from rz --list"
      end

      return details(rows[number - 1], number)
    end
    lines = [storage_line(rows.size), ""]
    rows.each_with_index do |row, i|
      raise row["read_error"] if row["read_error"]

      lines << format("%02d  %s", i + 1, row["id"])
      size = bytes(disk_size(row["path"]))
      lines << "    #{display_time(row["saved_at"])}  |  #{layout_summary(row)}  |  #{size}"
      lines << "    #{session_summary(panes(row), include_empty: true)}"
      count = row.fetch("warnings", []).size
      lines << "    #{count} warning(s); inspect with rz --list #{i + 1}" if count > 0
      lines << ""
    end
    box("SAVED WORKSPACES", lines + ["", location])
  end

  def expired?(snapshot, cutoff)
    raise snapshot["read_error"] if snapshot["read_error"]

    time = saved_time(snapshot)
    raise "invalid timestamp" unless time

    time < cutoff
  end

  def remove_snapshot(path)
    raise "unsafe snapshot path" if File.dirname(path) != @snapshots
    raise "unsafe snapshot path" unless File.lstat(path).directory?

    FileUtils.remove_entry(path)
  end

  def clean(seconds, dry_run:)
    cutoff = Time.now - seconds
    title = dry_run ? "CLEANUP PREVIEW" : "SNAPSHOTS CLEANED"
    action = dry_run ? "CANDIDATE" : "PURGED"
    items = []
    warnings = []
    kept = 0

    entries.each do |row|
      begin
        if expired?(row, cutoff)
          remove_snapshot(row["path"]) unless dry_run
          items << label(action, "#{row["id"]}  |  #{display_time(row["saved_at"])}")
        else
          kept += 1
        end
      rescue StandardError => error
        warnings << label("WARNING", "kept #{row["id"]}: #{error.message}")
      end
    end

    lines = [
      label("OLDER THAN", human_duration(seconds)),
      label("CUTOFF", cutoff.iso8601(6)),
      label(dry_run ? "TO REMOVE" : "REMOVED", "#{items.size} snapshot(s)"),
      label("KEPT", "#{kept} newer snapshot(s)"),
      label("LOCATION", @snapshots)
    ]
    box(title, lines + items + warnings)
  end
end

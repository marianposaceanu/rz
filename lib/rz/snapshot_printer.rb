class RZ::SnapshotPrinter
  include RZ::Output

  def initialize(store)
    @store = store
  end

  def list(number)
    rows = @store.entries
    location = label("LOCATION", @store.directory)
    return box("SAVED WORKSPACES", ["No snapshots found.", location]) if rows.empty?

    if number > 0
      if number > rows.size
        raise "snapshot number #{number} is out of range; choose 1-#{rows.size} from rz --list"
      end

      return details(rows[number - 1], number)
    end
    lines = [storage_line(rows.size), ""]
    rows.each_with_index do |row, i|
      row.check_readable!

      lines << format("%02d  %s", i + 1, row.id)
      size = bytes(@store.disk_size(row.path))
      lines << "    #{display_time(row.metadata["saved_at"])}  |  #{layout_summary(row)}  |  #{size}"
      lines << "    #{session_summary(row.panes, include_empty: true)}"
      count = row.metadata.fetch("warnings", []).size
      lines << "    #{count} warning(s); inspect with rz --list #{i + 1}" if count > 0
      lines << ""
    end
    box("SAVED WORKSPACES", lines + ["", location])
  end

  def saved(snapshot)
    lines = [label("SNAPSHOT", snapshot.id)] + summary(snapshot) + [storage_line(@store.entries.size), ""]
    snapshot.windows.each do |window|
      window["tabs"].each do |tab|
        terms = tab["terminals"]
        lines << label("TAB #{window["index"]}.#{tab["index"]}", title(tab))
        sessions = session_summary(terms, include_empty: false)
        lines << label("", "#{count(terms.size, "pane")}#{layout_suffix(tab)} | #{sessions}")
      end
    end
    box("WORKSPACE SAVED", lines + ["", label("LOCATION", snapshot.path)] + warnings(snapshot))
  end

  def cleaned(result, seconds, dry_run:)
    title = dry_run ? "CLEANUP PREVIEW" : "SNAPSHOTS CLEANED"
    action = dry_run ? "CANDIDATE" : "PURGED"
    lines = [
      label("OLDER THAN", human_duration(seconds)),
      label("CUTOFF", result.cutoff.iso8601(6)),
      label(dry_run ? "TO REMOVE" : "REMOVED", "#{result.expired.size} snapshot(s)"),
      label("KEPT", "#{result.kept} newer snapshot(s)"),
      label("LOCATION", @store.directory)
    ]
    result.expired.each do |snapshot|
      lines << label(action, "#{snapshot.id}  |  #{display_time(snapshot.metadata["saved_at"])}")
    end
    result.warnings.each { |text| lines << label("WARNING", text) }
    box(title, lines)
  end

  def preview(snapshot, keep_existing:)
    windows = if keep_existing
                "Existing Ghostty windows will remain open"
              else
                "Existing Ghostty windows will close after restore"
              end
    lines = [
      label("STATUS", "Dry run - Ghostty will not be changed"),
      label("SNAPSHOT", snapshot.id),
      saved_line(snapshot),
      label("LAYOUT", layout_summary(snapshot)),
      label("WINDOWS", windows)
    ]
    terminals = snapshot.panes
    RZ::SESSION_FIELDS.each do |agent, key|
      ids = terminals.map { |pane| pane[key] }.compact
      unit = agent == "amp" ? "thread" : "session"
      lines << label(agent.upcase, ids.empty? ? "none" : count(ids.size, unit))
      ids.each { |id| lines << label("", id) }
    end
    lines << label("LOCATION", snapshot.path)
    lines.concat(warnings(snapshot))
    snapshot.metadata.fetch("limitations", []).each { |text| lines << label("NOTE", text) }
    box("RESTORE PREVIEW", lines)
  end

  def restored(snapshot, keep_existing:, warnings:)
    status = if keep_existing
               "Restored into new Ghostty window(s); existing windows kept"
             else
               "Restored; previous Ghostty window(s) scheduled to close"
             end
    lines = [
      label("SNAPSHOT", snapshot.id),
      label("LAYOUT", layout_summary(snapshot)),
      label("STATUS", status)
    ]
    warnings.each { |text| lines << label("WARNING", text) }
    box("WORKSPACE RESTORED", lines)
  end

  private

  def count(n, unit)
    "#{n} #{unit}#{n == 1 ? "" : "s"}"
  end

  def human_duration(seconds)
    return count(seconds / 86400, "day") if seconds % 86400 == 0
    return count(seconds / 3600, "hour") if seconds % 3600 == 0
    return count(seconds / 60, "minute") if seconds % 60 == 0

    count(seconds, "second")
  end

  def bytes(size)
    amount = size.to_f
    unit = "B"
    %w[KiB MiB GiB TiB].each do |name|
      break if amount < 1024

      amount /= 1024
      unit = name
    end
    unit == "B" ? "#{size} B" : format("%.1f %s", amount, unit)
  end

  def layout_directions(layout)
    return [] if layout["type"] == "leaf"

    [layout["direction"]] + layout_directions(layout.fetch("first")) + layout_directions(layout.fetch("second"))
  end

  def layout_suffix(tab)
    return "" unless tab["layout"]

    directions = layout_directions(tab["layout"])
    names = []
    names << "left/right" if directions.include?("horizontal")
    names << "top/bottom" if directions.include?("vertical")
    names.empty? ? " | single pane" : " | #{names.join(" + ")}"
  end

  def layout_summary(snapshot)
    [
      count(snapshot.windows.size, "window"),
      count(snapshot.tabs.size, "tab"),
      count(snapshot.panes.size, "pane")
    ].join(" | ")
  end

  def session_summary(terminals, include_empty:)
    parts = []
    RZ::SESSION_FIELDS.each do |agent, key|
      n = terminals.count { |pane| pane[key] }
      parts << "#{agent.capitalize} #{n}" if include_empty || n > 0
    end
    parts.empty? ? "no saved agent sessions" : parts.join(include_empty ? " | " : ", ")
  end

  def storage_line(n)
    label("STORAGE", "#{count(n, "snapshot")} | #{bytes(@store.disk_size)} on disk")
  end

  def scrollback_summary(snapshot)
    return "skipped" unless snapshot.metadata["scrollback_captured"]

    files = snapshot.panes.count { |pane| pane["scrollback_file"] }
    return "none" if files.zero?

    original = snapshot.metadata["scrollback_bytes"]
    stored = snapshot.metadata["scrollback_stored_bytes"]
    text = count(files, "file")
    return "#{text} | plain text" if original.nil? || stored.nil?

    saving = original.zero? ? 0.0 : 100.0 * (1.0 - stored.to_f / original)
    change = format("%.1f%% %s", saving.abs, saving >= 0 ? "smaller" : "larger")
    "#{text} | LZ4 | #{bytes(original)} -> #{bytes(stored)} (#{change})"
  end

  def summary(snapshot)
    window = snapshot.metadata.fetch("scope", {})["window_id"]
    [
      label("SCOPE", window ? "Ghostty window #{window}" : "all Ghostty windows"),
      label("LAYOUT", layout_summary(snapshot)),
      label("SESSIONS", session_summary(snapshot.panes, include_empty: true)),
      label("SCROLLBACK", scrollback_summary(snapshot)),
      label("SIZE", "#{bytes(@store.disk_size(snapshot.path))} on disk")
    ]
  end

  def saved_line(snapshot)
    label("SAVED", "#{display_time(snapshot.metadata["saved_at"])}  |  Ghostty #{snapshot.metadata["ghostty_version"]}")
  end

  def warnings(snapshot)
    snapshot.metadata.fetch("warnings", []).map { |text| label("WARNING", text) }
  end

  def title(item)
    text = item["name"].to_s.strip
    text.empty? ? "(untitled)" : text
  end

  def details(snapshot, number)
    snapshot.validate!
    lines = [
      label("NUMBER", format("%02d", number)),
      label("SNAPSHOT", snapshot.id),
      saved_line(snapshot)
    ]
    lines.concat(summary(snapshot))
    version = snapshot.metadata["rz_version"].to_s
    lines << label("SAVED BY", "rz #{version}") unless version.empty?
    snapshot.windows.each do |window|
      lines << ""
      lines << window_heading(window)
      window.fetch("tabs", []).each { |tab| append_tab_details(lines, window["index"], tab) }
    end
    box("WORKSPACE DETAILS", lines + warnings(snapshot) + ["", label("LOCATION", snapshot.path)])
  end

  def window_heading(window)
    text = "#{window["index"]}  #{title(window)}"
    size = window["size"]
    position = window["position"]
    text += "  |  #{size["width"]}x#{size["height"]}" if size
    text += " at #{position["x"]},#{position["y"]}" if position
    label("WINDOW", text)
  end

  def append_tab_details(lines, window_index, tab)
    prefix = "#{window_index}.#{tab["index"]}"
    terminals = tab.fetch("terminals", [])
    text = "#{prefix}  #{title(tab)}  |  #{count(terminals.size, "pane")}#{layout_suffix(tab)}"
    text += "  |  selected" if tab["selected"]
    lines << label("TAB", text)
    terminals.each { |pane| append_pane_details(lines, prefix, pane) }
  end

  def append_pane_details(lines, prefix, pane)
    attributes = []
    attributes << "focused" if pane["focused"]
    attributes << "scrollback" if pane["scrollback_file"]
    text = "#{prefix}.#{pane["index"]}  #{title(pane)}"
    text += "  |  #{attributes.join(", ")}" unless attributes.empty?
    lines << label("TERM", text)

    directory = pane["working_directory"].to_s
    lines << label("CWD", directory) unless directory.empty?
    frame = pane["frame"]
    if frame
      lines << label("BOUNDS", "#{frame["width"]}x#{frame["height"]} at #{frame["x"]},#{frame["y"]}")
    end
    RZ::SESSION_FIELDS.each { |agent, key| lines << label(agent.upcase, pane[key]) if pane[key] }
  end
end

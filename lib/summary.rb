class RZ
  private

  def tabs(snapshot)
    snapshot.fetch("windows", []).flat_map { |window| window.fetch("tabs", []) }
  end

  def panes(snapshot)
    tabs(snapshot).flat_map { |tab| tab.fetch("terminals", []) }
  end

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
      count(snapshot.fetch("windows", []).size, "window"),
      count(tabs(snapshot).size, "tab"),
      count(panes(snapshot).size, "pane")
    ].join(" | ")
  end

  def session_summary(terminals, include_empty:)
    parts = []
    SESSION_FIELDS.each do |agent, key|
      n = terminals.count { |pane| pane[key] }
      parts << "#{agent.capitalize} #{n}" if include_empty || n > 0
    end
    parts.empty? ? "no saved agent sessions" : parts.join(include_empty ? " | " : ", ")
  end

  def storage_line(n)
    label("STORAGE", "#{count(n, "snapshot")} | #{bytes(disk_size(@snapshots))} on disk")
  end

  def scrollback_summary(snapshot)
    return "skipped" unless snapshot["scrollback_captured"]

    files = panes(snapshot).count { |pane| pane["scrollback_file"] }
    return "none" if files.zero?

    original = snapshot["scrollback_bytes"]
    stored = snapshot["scrollback_stored_bytes"]
    text = count(files, "file")
    return "#{text} | plain text" if original.nil? || stored.nil?

    saving = original.zero? ? 0.0 : 100.0 * (1.0 - stored.to_f / original)
    change = format("%.1f%% %s", saving.abs, saving >= 0 ? "smaller" : "larger")
    "#{text} | LZ4 | #{bytes(original)} -> #{bytes(stored)} (#{change})"
  end

  def summary(snapshot)
    window = snapshot.fetch("scope", {})["window_id"]
    [
      label("SCOPE", window ? "Ghostty window #{window}" : "all Ghostty windows"),
      label("LAYOUT", layout_summary(snapshot)),
      label("SESSIONS", session_summary(panes(snapshot), include_empty: true)),
      label("SCROLLBACK", scrollback_summary(snapshot)),
      label("SIZE", "#{bytes(disk_size(snapshot["path"]))} on disk")
    ]
  end

  def saved_line(snapshot)
    label("SAVED", "#{display_time(snapshot["saved_at"])}  |  Ghostty #{snapshot["ghostty_version"]}")
  end

  def warnings(snapshot)
    snapshot.fetch("warnings", []).map { |text| label("WARNING", text) }
  end

  def preview(snapshot, keep_existing:)
    windows = if keep_existing
                "Existing Ghostty windows will remain open"
              else
                "Existing Ghostty windows will close after restore"
              end
    lines = [
      label("STATUS", "Dry run - Ghostty will not be changed"),
      label("SNAPSHOT", snapshot["id"]),
      saved_line(snapshot),
      label("LAYOUT", layout_summary(snapshot)),
      label("WINDOWS", windows)
    ]
    terminals = panes(snapshot)
    SESSION_FIELDS.each do |agent, key|
      ids = terminals.map { |pane| pane[key] }.compact
      unit = agent == "amp" ? "thread" : "session"
      lines << label(agent.upcase, ids.empty? ? "none" : count(ids.size, unit))
      ids.each { |id| lines << label("", id) }
    end
    lines << label("LOCATION", snapshot["path"])
    lines.concat(warnings(snapshot))
    snapshot.fetch("limitations", []).each { |text| lines << label("NOTE", text) }
    box("RESTORE PREVIEW", lines)
  end

  def title(item)
    text = item["name"].to_s.strip
    text.empty? ? "(untitled)" : text
  end

  def details(snapshot, number)
    validate_snapshot(snapshot)
    lines = [
      label("NUMBER", format("%02d", number)),
      label("SNAPSHOT", snapshot["id"]),
      saved_line(snapshot)
    ]
    lines.concat(summary(snapshot))
    version = snapshot["rz_version"].to_s
    lines << label("SAVED BY", "rz #{version}") unless version.empty?
    snapshot["windows"].each do |window|
      lines << ""
      lines << window_heading(window)
      window.fetch("tabs", []).each { |tab| append_tab_details(lines, window["index"], tab) }
    end
    box("WORKSPACE DETAILS", lines + warnings(snapshot) + ["", label("LOCATION", snapshot["path"])])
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
    SESSION_FIELDS.each { |agent, key| lines << label(agent.upcase, pane[key]) if pane[key] }
  end
end

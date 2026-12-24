class Rz
  FIELDS = { "codex" => "codex_session_id", "amp" => "amp_thread_id",
             "claude" => "claude_session_id", "pi" => "pi_session_id" }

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

  def display_time(value)
    Time.iso8601(value).strftime("%Y-%m-%d %H:%M:%S %:z")
  rescue StandardError
    value
  end

  def layout_summary(snapshot)
    [count(snapshot.fetch("windows", []).size, "window"), count(tabs(snapshot).size, "tab"),
     count(panes(snapshot).size, "pane")].join(" | ")
  end

  def session_summary(terminals, all)
    parts = []
    FIELDS.each do |agent, key|
      n = terminals.count { |pane| pane[key] }
      parts << "#{agent.capitalize} #{n}" if all || n > 0
    end
    parts.empty? ? "no saved agent sessions" : parts.join(all ? " | " : ", ")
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
    return "#{text} | plain text" unless original && stored
    saving = original.zero? ? 0.0 : 100.0 * (1.0 - stored.to_f / original)
    change = format("%.1f%% %s", saving.abs, saving >= 0 ? "smaller" : "larger")
    "#{text} | LZ4 | #{bytes(original)} -> #{bytes(stored)} (#{change})"
  end

  def summary(snapshot)
    window = snapshot.fetch("scope", {})["window_id"]
    [label("SCOPE", window ? "Ghostty window #{window}" : "all Ghostty windows"),
     label("LAYOUT", layout_summary(snapshot)),
     label("SESSIONS", session_summary(panes(snapshot), true)),
     label("SCROLLBACK", scrollback_summary(snapshot)),
     label("SIZE", "#{bytes(disk_size(snapshot["path"]))} on disk")]
  end

  def saved_line(snapshot)
    label("SAVED", "#{display_time(snapshot["saved_at"])}  |  Ghostty #{snapshot["ghostty_version"]}")
  end

  def warnings(snapshot)
    snapshot.fetch("warnings", []).map { |text| label("WARNING", text) }
  end

  def preview(snapshot, keep)
    lines = [label("STATUS", "Dry run - Ghostty will not be changed"),
             label("SNAPSHOT", snapshot["id"]), saved_line(snapshot),
             label("LAYOUT", layout_summary(snapshot)),
             label("WINDOWS", keep ? "Existing Ghostty windows will remain open" :
               "Existing Ghostty windows will close after restore")]
    FIELDS.each do |agent, key|
      ids = panes(snapshot).map { |pane| pane[key] }.compact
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
    lines = [label("NUMBER", format("%02d", number)), label("SNAPSHOT", snapshot["id"]), saved_line(snapshot)]
    lines.concat(summary(snapshot))
    lines << label("SAVED BY", "rz #{snapshot["rz_version"]}") unless snapshot["rz_version"].to_s.empty?
    snapshot["windows"].each do |window|
      lines << ""
      text = "#{window["index"]}  #{title(window)}"
      size = window["size"]
      position = window["position"]
      text += "  |  #{size["width"]}x#{size["height"]}" if size
      text += " at #{position["x"]},#{position["y"]}" if position
      lines << label("WINDOW", text)
      window.fetch("tabs", []).each do |tab|
        prefix = "#{window["index"]}.#{tab["index"]}"
        terminals = tab.fetch("terminals", [])
        text = "#{prefix}  #{title(tab)}  |  #{count(terminals.size, "pane")}#{layout_suffix(tab)}"
        text += "  |  selected" if tab["selected"]
        lines << label("TAB", text)
        terminals.each do |pane|
          attrs = []
          attrs << "focused" if pane["focused"]
          attrs << "scrollback" if pane["scrollback_file"]
          text = "#{prefix}.#{pane["index"]}  #{title(pane)}"
          text += "  |  #{attrs.join(", ")}" unless attrs.empty?
          lines << label("TERM", text)
          lines << label("CWD", pane["working_directory"]) unless pane["working_directory"].to_s.empty?
          frame = pane["frame"]
          lines << label("BOUNDS", "#{frame["width"]}x#{frame["height"]} at #{frame["x"]},#{frame["y"]}") if frame
          FIELDS.each { |agent, key| lines << label(agent.upcase, pane[key]) if pane[key] }
        end
      end
    end
    box("WORKSPACE DETAILS", lines + warnings(snapshot) + ["", label("LOCATION", snapshot["path"])])
  end
end

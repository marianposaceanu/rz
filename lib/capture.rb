class Rz
  HEADER = %w[window_index window_id window_name window_x window_y window_width window_height
              tab_index tab_id tab_name tab_selected terminal_index terminal_id terminal_name
              terminal_focused working_directory scrollback_path tty pane_x pane_y pane_width pane_height]
  DIMENSIONS = %w[x y width height]

  def ghostty_version
    command("osascript", "-e", 'tell application "Ghostty" to get version')
  rescue StandardError
    raise "Ghostty must be running to save a snapshot"
  end

  def current_window_id
    id = command("osascript", "-e", 'tell application "Ghostty" to return id of first window as text')
    raise "Ghostty has no front window" if id.empty?
    id
  end

  def capture_rows(scrollback, window)
    script = @script_dir ? File.read(File.join(@script_dir, "snapshot-capture.applescript")) : CAPTURE
    args = ["osascript", "-e", "#{script}\n#{GEOMETRY}", "--"]
    args << "--no-scrollback" unless scrollback
    args.concat(["--window-id", window]) if window
    lines = command(*args).lines.map(&:chomp)
    raise "unexpected Ghostty capture format" unless lines.shift == HEADER.join("\t")
    if lines.empty?
      raise "Ghostty window #{window.inspect} is no longer available" if window
      raise "Ghostty has no restorable terminal surfaces"
    end
    lines.map { |line| capture_row(line) }.sort_by { |row| row.values_at("window_index", "tab_index", "terminal_index") }
  end

  def capture_row(line)
    # Titles are literal, even when they start with a quote. Empty final fields may be trimmed.
    values = line.split("\t", -1)
    raise "malformed Ghostty capture row" unless values.size.between?(15, HEADER.size)
    row = {}
    HEADER.each_with_index do |key, index|
      value = values[index].to_s
      if key.end_with?("_index")
        raise "invalid Ghostty capture index" unless value.match?(/\A[1-9]\d*\z/)
        value = value.to_i
      elsif %w[tab_selected terminal_focused].include?(key)
        raise "invalid Ghostty capture flag" unless %w[true false].include?(value)
        value = value == "true"
      elsif key.match?(/_(?:x|y|width|height)\z/)
        value = value.empty? ? nil : Integer(value, 10)
      end
      row[key] = value
    end
    row
  end

  def compress_scrollback(rows, staging, snapshot)
    total = stored = 0
    rows.each do |row|
      source = row["scrollback_path"]
      next unless File.file?(source) && File.size(source) > 0
      file = format("scrollback/window-%02d-tab-%02d-terminal-%02d.txt.lz4",
                    row["window_index"], row["tab_index"], row["terminal_index"])
      destination = File.join(staging, file)
      raise "failed to compress scrollback" unless Platform.rz_compress(source, destination).zero?
      total += File.size(source)
      stored += File.size(destination)
      row["scrollback_file"] = file
    end
    snapshot["scrollback_bytes"] = total
    snapshot["scrollback_stored_bytes"] = stored
  end

  def identity(row, prefix)
    { "index" => row["#{prefix}_index"], "id" => row["#{prefix}_id"], "name" => row["#{prefix}_name"] }
  end

  def terminal(row, session)
    pane = identity(row, "terminal")
    pane["focused"] = row["terminal_focused"]
    pane["working_directory"] = row["working_directory"]
    pane["scrollback_file"] = row["scrollback_file"] if row["scrollback_file"]
    if session
      agent = session["agent"]
      pane["working_directory"] = session["cwd"] if agent == "pi" || row["working_directory"].empty?
      pane[FIELDS.fetch(agent)] = session["session_id"]
      pane["pi_session_file"] = session["session_file"] if agent == "pi"
    end
    if DIMENSIONS.all? { |key| row["pane_#{key}"] }
      pane["frame"] = DIMENSIONS.to_h { |key| [key, row["pane_#{key}"]] }
    end
    pane
  end

  def capture_window(rows, assignments, warnings)
    first = rows.first
    window = identity(first, "window")
    if first["window_x"] && first["window_y"]
      window["position"] = { "x" => first["window_x"], "y" => first["window_y"] }
    end
    if first["window_width"] && first["window_height"]
      window["size"] = { "width" => first["window_width"], "height" => first["window_height"] }
    end
    window["tabs"] = rows.group_by { |row| row["tab_index"] }.values.map do |group|
      tab = identity(group.first, "tab")
      tab["selected"] = group.first["tab_selected"]
      tab["terminals"] = group.map { |row| terminal(row, assignments[row["terminal_id"]]) }
      layout = infer_layout(tab["terminals"])
      if layout
        tab["layout"] = layout
      else
        warnings << "Split layout for tab #{window["index"]}.#{tab["index"]} was unavailable; unzoom panes and grant Accessibility permission before saving. It will restore as right-hand splits."
      end
      tab
    end
    window
  end

  def populate(snapshot, window, staging)
    rows = capture_rows(snapshot["scrollback_captured"], window)
    ttys = rows.map { |row| row["tty"] }.grep(/\A\/dev\//).map { |tty| tty.delete_prefix("/dev/") }.uniq
    raise "No terminal TTYs available. Saving requires Ghostty 1.4 or newer." if ttys.empty?
    discovery = []
    all_ttys = window ? terminal_ttys : ttys
    sessions = running_sessions(all_ttys, captured: ttys, warnings: discovery)
    compress_scrollback(rows, staging, snapshot) if snapshot["scrollback_captured"]
    warnings = []
    assignments = assign_sessions(rows, sessions, warnings: warnings)
    warnings << "Some panes do not have a unique terminal TTY. Their agents cannot resume." if ttys.size != rows.size
    warnings.concat(discovery)
    if rows.any? { |row| DIMENSIONS.any? { |key| !row["window_#{key}"] } }
      warnings << "window geometry unavailable; grant your shell Accessibility permission"
    end
    snapshot["windows"] = rows.group_by { |row| row["window_index"] }.values.map do |group|
      capture_window(group, assignments, warnings)
    end
    snapshot["warnings"] = warnings
    snapshot["tabs_count"] = tabs(snapshot).size
    snapshot["terminals_count"] = rows.size
    sessions = assignments.values if window
    FIELDS.each_key do |agent|
      group = sessions.select { |s| s["agent"] == agent }.sort_by { |s| s["tty"] }
      unit = agent == "amp" ? "threads" : "sessions"
      snapshot["detected_#{agent}_#{unit}"] = group.uniq { |s| s["session_id"] }
    end
  end

  def save(name, current_window:, window_id:, scrollback:)
    version = ghostty_version
    window = current_window ? current_window_id : window_id
    timestamp = Time.now.strftime("%Y%m%d-%H%M%S")
    id = "#{name}_#{timestamp}"
    path = File.join(@snapshots, id)
    raise "snapshot already exists: #{id}" if File.exist?(path)
    scope = window ? { "type" => "window", "window_id" => window } : { "type" => "all_windows" }
    limitations = [
      "Pane bounds are restored for the saved window size; macOS window constraints can limit an exact match.",
      scrollback ? "Scrollback restores as plain text output, without original styling or interactive state." :
        "Scrollback was intentionally skipped for this fast snapshot.",
      "Only Codex, Amp, Claude, and Pi sessions are resumed; arbitrary child processes are not reconstructible."
    ]
    snapshot = { "version" => 1, "id" => id, "name" => name, "timestamp" => timestamp,
                 "ghostty_version" => version, "rz_version" => VERSION, "scrollback_captured" => scrollback,
                 "scope" => scope, "limitations" => limitations }
    FileUtils.mkdir_p(@snapshots)
    staging = File.join(@snapshots, ".rz-#{SecureRandom.hex(12)}")
    Dir.mkdir(staging, 0700)
    begin
      Dir.mkdir(File.join(staging, "scrollback"))
      populate(snapshot, window, staging)
      snapshot["saved_at"] = Time.now.iso8601(6)
      atomic_write(File.join(staging, "state.json"), JSON.pretty_generate(snapshot))
      File.rename(staging, path)
    ensure
      FileUtils.remove_entry(staging) if File.directory?(staging)
    end
    snapshot["path"] = path
    saved(snapshot)
  end

  def saved(snapshot)
    lines = [label("SNAPSHOT", snapshot["id"])] + summary(snapshot) + [storage_line(entries.size), ""]
    snapshot["windows"].each do |window|
      window["tabs"].each do |tab|
        terms = tab["terminals"]
        lines << label("TAB #{window["index"]}.#{tab["index"]}", title(tab))
        lines << label("", "#{count(terms.size, "pane")}#{layout_suffix(tab)} | #{session_summary(terms, false)}")
      end
    end
    box("WORKSPACE SAVED", lines + ["", label("LOCATION", snapshot["path"])] + warnings(snapshot))
  end
end

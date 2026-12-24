class RZ::WorkspaceCapture
  DIMENSIONS = %w[x y width height].freeze

  def initialize(store, ghostty:, sessions:)
    @store = store
    @ghostty = ghostty
    @sessions = sessions
    @layout = RZ::SplitLayout.new
  end

  def save(name, current_window:, window_id:, scrollback:)
    version = @ghostty.version
    window = current_window ? @ghostty.front_window_id : window_id
    timestamp = Time.now.strftime("%Y%m%d-%H%M%S")

    snapshot = {
      "version" => RZ::Snapshot::VERSION,
      "id" => "#{name}_#{timestamp}",
      "name" => name,
      "timestamp" => timestamp,
      "ghostty_version" => version,
      "rz_version" => RZ::VERSION,
      "scrollback_captured" => scrollback,
      "scope" => window ? { "type" => "window", "window_id" => window } : { "type" => "all_windows" },
      "limitations" => snapshot_limitations(scrollback: scrollback)
    }
    @store.publish(snapshot) { |staging| capture_windows!(snapshot, window, staging) }
  end

  private

  def capture_windows!(snapshot, window, staging)
    scrollback = snapshot["scrollback_captured"]
    rows = @ghostty.capture_rows(window, scrollback: scrollback)
    ttys = captured_ttys(rows)
    discovery_warnings = []
    all_ttys = window ? @ghostty.terminal_ttys : ttys
    sessions = @sessions.discover(all_ttys, captured_ttys: ttys, warnings: discovery_warnings)
    compress_scrollback!(rows, staging, snapshot) if scrollback

    warnings = []
    sessions_by_pane = @sessions.match_panes(rows, sessions, warnings: warnings)
    if ttys.size != rows.size
      warnings << "Some panes do not have a unique terminal TTY. Their agents cannot resume."
    end
    warnings.concat(discovery_warnings)
    if rows.any? { |row| DIMENSIONS.any? { |key| !row["window_#{key}"] } }
      warnings << "window geometry unavailable; grant your shell Accessibility permission"
    end

    windows = rows.group_by { |row| row["window_index"] }
    snapshot["windows"] = windows.values.map { |group| build_window(group, sessions_by_pane, warnings) }
    snapshot["warnings"] = warnings
    snapshot["tabs_count"] = snapshot["windows"].sum { |item| item["tabs"].size }
    snapshot["terminals_count"] = rows.size
    record_sessions!(snapshot, window ? sessions_by_pane.values : sessions)
  end

  def compress_scrollback!(rows, staging, snapshot)
    total = stored = 0
    rows.each do |row|
      source = row["scrollback_path"]
      next unless File.file?(source)
      next if File.size(source).zero?

      file = format("scrollback/window-%02d-tab-%02d-terminal-%02d.txt.lz4",
                    row["window_index"], row["tab_index"], row["terminal_index"])
      destination = File.join(staging, file)
      result = RZ::Native.rz_compress(source, destination)
      raise "failed to compress scrollback" unless result.zero?

      total += File.size(source)
      stored += File.size(destination)
      row["scrollback_file"] = file
    end
    snapshot["scrollback_bytes"] = total
    snapshot["scrollback_stored_bytes"] = stored
  end

  def surface_attributes(row, prefix)
    { "index" => row["#{prefix}_index"], "id" => row["#{prefix}_id"], "name" => row["#{prefix}_name"] }
  end

  def build_pane(row, session)
    pane = surface_attributes(row, "terminal")
    pane["focused"] = row["terminal_focused"]
    pane["working_directory"] = row["working_directory"]
    pane["scrollback_file"] = row["scrollback_file"] if row["scrollback_file"]
    if session
      agent = session["agent"]
      pane["working_directory"] = session["cwd"] if agent == "pi" || row["working_directory"].empty?
      pane[RZ::SESSION_FIELDS.fetch(agent)] = session["session_id"]
      pane["pi_session_file"] = session["session_file"] if agent == "pi"
    end
    if DIMENSIONS.all? { |key| row["pane_#{key}"] }
      pane["frame"] = DIMENSIONS.to_h { |key| [key, row["pane_#{key}"]] }
    end
    pane
  end

  def build_window(rows, sessions_by_pane, warnings)
    first = rows.first
    window = surface_attributes(first, "window")
    if first["window_x"] && first["window_y"]
      window["position"] = { "x" => first["window_x"], "y" => first["window_y"] }
    end
    if first["window_width"] && first["window_height"]
      window["size"] = { "width" => first["window_width"], "height" => first["window_height"] }
    end
    tabs = rows.group_by { |row| row["tab_index"] }
    window["tabs"] = tabs.values.map { |group| build_tab(group, sessions_by_pane, warnings) }
    window
  end

  def build_tab(rows, sessions_by_pane, warnings)
    first = rows.first
    tab = surface_attributes(first, "tab")
    tab["selected"] = first["tab_selected"]
    tab["terminals"] = rows.map { |row| build_pane(row, sessions_by_pane[row["terminal_id"]]) }
    layout = @layout.infer(tab["terminals"])
    if layout
      tab["layout"] = layout
    else
      number = "#{first["window_index"]}.#{tab["index"]}"
      warnings << "Split layout for tab #{number} was unavailable; unzoom panes and grant " \
                  "Accessibility permission before saving. It will restore as right-hand splits."
    end
    tab
  end

  def captured_ttys(rows)
    devices = rows.map { |row| row["tty"] }.select { |tty| tty.start_with?("/dev/") }
    raise "No terminal TTYs available. Saving requires Ghostty 1.4 or newer." if devices.empty?

    devices.map { |tty| tty.delete_prefix("/dev/") }.uniq
  end

  def record_sessions!(snapshot, sessions)
    by_agent = sessions.group_by { |session| session["agent"] }
    RZ::SESSION_FIELDS.each_key do |agent|
      group = by_agent.fetch(agent, []).sort_by { |session| session["tty"] }
      unit = agent == "amp" ? "threads" : "sessions"
      snapshot["detected_#{agent}_#{unit}"] = group.uniq { |session| session["session_id"] }
    end
  end

  def snapshot_limitations(scrollback:)
    history = if scrollback
                "Scrollback restores as plain text output, without original styling or interactive state."
              else
                "Scrollback was intentionally skipped for this fast snapshot."
              end
    [
      "Pane bounds are restored for the saved window size; macOS window constraints can limit an exact match.",
      history,
      "Only Codex, Amp, Claude, and Pi sessions are resumed; arbitrary child processes are not reconstructible."
    ]
  end
end

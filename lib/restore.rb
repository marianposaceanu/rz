class Rz
  def restore(selector, dry_run:, keep_existing:)
    snapshot = resolve(selector)
    validate_snapshot(snapshot)
    return preview(snapshot, keep_existing: keep_existing) if dry_run

    running = keep_existing ? running_sessions(terminal_ttys) : []
    plan = RestorePlan.new(snapshot["path"], @executable, @home, keep_existing, running)
    script = plan.build(snapshot)
    return puts(script) if @print_applescript

    output = command("osascript", "-e", script)
    status = keep_existing ? "Restored into new Ghostty window(s); existing windows kept" :
                    "Restored; previous Ghostty window(s) scheduled to close"
    lines = [label("SNAPSHOT", snapshot["id"]), label("LAYOUT", layout_summary(snapshot)), label("STATUS", status)]
    plan.duplicates.uniq.each { |text| lines << label("WARNING", text) }
    lines << label("WARNING", output) unless output.empty?
    box("WORKSPACE RESTORED", lines)
  end
end

class RestorePlan
  attr_reader :duplicates

  def initialize(directory, executable, home, keep, running)
    @directory = directory
    @executable = executable
    @home = home
    @running = running
    @duplicates = []
    @ready = keep ? nil : "/tmp/ghostty-rz-#{Process.pid}-#{SecureRandom.hex(6)}.ready"
    @lines = [Rz::GEOMETRY, "set rzGeometryFailures to 0", 'tell application "Ghostty"', "activate"]
    @focus = ""
  end

  def build(snapshot)
    @lines << "set rzExistingWindowIds to id of every window" if @ready
    snapshot["windows"].each_with_index do |window, offset|
      window_var = "rzWindow#{offset + 1}"
      selected = ""
      splits = []
      window.fetch("tabs", []).each_with_index do |tab, index|
        suffix = "#{offset + 1}_#{index + 1}"
        append_tab(window_var, tab, suffix, index.zero?, splits)
        selected = "rzTab#{suffix}" if tab["selected"]
      end
      # Set the window bounds before sizing the dividers.
      append_geometry(window)
      @lines.concat(splits)
      @lines << "select tab #{selected}" unless selected.empty?
    end
    @lines << "focus #{@focus}" unless @focus.empty?
    append_close_existing_windows(@lines, @ready) if @ready
    @lines << "end tell"
    @lines << 'if rzGeometryFailures > 0 then return "Window or pane bounds could not be matched for " & rzGeometryFailures & " adjustment(s); display or size limits may apply."'
    @lines << 'return ""'
    @lines.join("\n")
  end

  def append_tab(window, tab, suffix, first_tab, splits)
    terminals = tab["terminals"]
    layout = tab["layout"]
    if layout && leaves(layout).sort != (1..terminals.size).to_a
      raise "invalid split layout in tab #{suffix}"
    end
    terminals.each_with_index { |pane, i| configure("rzConfig#{suffix}_#{i + 1}", pane) }
    first = layout ? first_terminal(layout) : 1
    config = "rzConfig#{suffix}_#{first}"
    var = "rzTab#{suffix}"
    if first_tab
      @lines << "set #{window} to new window with configuration #{config}"
      @lines << "set #{var} to selected tab of #{window}"
    else
      @lines << "set #{var} to new tab in #{window} with configuration #{config}"
    end
    terminal = "rzTerminal#{suffix}_#{first}"
    @lines << "set #{terminal} to focused terminal of #{var}"
    splits << "select tab #{var}"
    if layout
      append_split(splits, layout, suffix)
    else
      2.upto(terminals.size) do |i|
        splits << "set rzTerminal#{suffix}_#{i} to split #{terminal} direction right with configuration rzConfig#{suffix}_#{i}"
      end
    end
    unless tab["name"].to_s.empty?
      @lines << "perform action #{applescript_string("set_tab_title:#{tab["name"]}")} on #{terminal}"
    end
    index = terminals.index { |pane| pane["focused"] } || 0
    focus = "rzTerminal#{suffix}_#{index + 1}"
    splits << "focus #{focus}"
    @focus = focus if tab["selected"]
  end

  def leaves(node)
    return [node.fetch("terminal")] if node["type"] == "leaf"
    valid = node["type"] == "split" && %w[horizontal vertical].include?(node["direction"]) &&
            node["first_size"].is_a?(Integer) && node["total_size"].is_a?(Integer) &&
            node["first_size"] > 0 && node["first_size"] < node["total_size"]
    raise "invalid split layout" unless valid
    leaves(node.fetch("first")) + leaves(node.fetch("second"))
  end

  def first_terminal(node)
    node["type"] == "leaf" ? node["terminal"] : first_terminal(node["first"])
  end

  def append_split(lines, node, suffix)
    return if node["type"] == "leaf"
    first = "rzTerminal#{suffix}_#{first_terminal(node["first"])}"
    index = first_terminal(node["second"])
    second = "rzTerminal#{suffix}_#{index}"
    direction = node["direction"] == "horizontal" ? "right" : "down"
    lines << "set #{second} to split #{first} direction #{direction} with configuration rzConfig#{suffix}_#{index}"
    args = "#{first}, #{second}, rzTab#{suffix}, #{node["first_size"]}, #{node["total_size"]}, \"#{direction}\""
    lines << "if not my rzResizeSplit(#{args}) then set rzGeometryFailures to rzGeometryFailures + 1"
    append_split(lines, node["first"], suffix)
    append_split(lines, node["second"], suffix)
  end

  def append_geometry(window)
    size = window["size"]
    position = window["position"]
    return unless size && position
    dimensions = "{#{Integer(size["width"])}, #{Integer(size["height"])}}"
    origin = "{#{Integer(position["x"])}, #{Integer(position["y"])}}"
    @lines << 'tell application "System Events"'
    @lines << 'tell process "Ghostty"'
    @lines << "set size of front window to #{dimensions}"
    @lines << "set position of front window to #{origin}"
    @lines << "if (size of front window) is not #{dimensions} then set rzGeometryFailures to rzGeometryFailures + 1"
    @lines << "if (position of front window) is not #{origin} then set rzGeometryFailures to rzGeometryFailures + 1"
    @lines << "end tell"
    @lines << "end tell"
  end

  def applescript_string(value)
    escaped = value.gsub(/[\\"]/) { |c| "\\#{c}" }.tr("\r\n", " ")
    "\"#{escaped}\""
  end

  def quote(value)
    "'" + value.gsub("'") { "'\\''" } + "'"
  end

  def word(value)
    value.match?(/\A[a-zA-Z0-9_.+@\/-]+\z/) ? value : quote(value)
  end

  def configure(variable, pane)
    cwd = pane["working_directory"].to_s
    cwd = @home if cwd.empty?
    commands = ["/usr/bin/printf '\\033]7;kitty-shell-cwd://%s%s\\007' #{quote(Socket.gethostname)} #{quote(cwd)}"]
    commands << "until [ -e #{quote(@ready)} ]; do /bin/sleep 0.1; done" if @ready
    if pane["scrollback_file"]
      file = File.join(@directory, pane["scrollback_file"])
      if File.file?(file)
        reader = file.end_with?(".lz4") ? "#{word(@executable)} --replay-scrollback" : "/bin/cat --"
        commands << "#{reader} #{quote(file)}"
      end
    end
    commands << resume(pane)
    shell = "/bin/zsh -lc #{quote(commands.join("; "))}"
    @lines << "set #{variable} to new surface configuration"
    @lines << "set initial working directory of #{variable} to #{applescript_string(cwd)}"
    @lines << "set command of #{variable} to #{applescript_string(shell)}"
    @lines << "set wait after command of #{variable} to true"
  end

  def resume(pane)
    shell = "exec /bin/zsh -l"
    agent = Rz::FIELDS.keys.find { |name| pane[Rz::FIELDS[name]] }
    return shell unless agent
    id = pane[Rz::FIELDS[agent]]
    if @running.any? { |s| s["agent"] == agent && s["session_id"] == id }
      unit = agent == "amp" ? "thread" : "session"
      message = "#{agent.capitalize} #{unit} already running"
      @duplicates << "#{message}; opened a shell: #{id}"
      return "/usr/bin/printf '\\n[rz] #{message}: %s\\n' #{quote(id)}; #{shell}"
    end
    # Login shells may omit the PATH entries from the user's interactive shell.
    paths = ENV["PATH"].to_s.split(":").reject(&:empty?).map { |dir| File.join(dir, agent) }
    path = paths.find { |p| File.file?(p) && File.executable?(p) }
    binary = word(path || agent)
    if agent == "pi" && pane["pi_session_file"]
      file = quote(pane["pi_session_file"])
      return "if [ -f #{file} ]; then exec #{binary} --session #{file}; else /usr/bin/printf '\\n[rz] Pi session file missing: %s\\n' #{file}; #{shell}; fi"
    end
    action = { "codex" => "resume", "amp" => "threads continue", "pi" => "--session", "claude" => "--resume" }
    "exec #{binary} #{action[agent]} #{quote(id)}"
  end

  # Run after the caller exits so a closing window cannot interrupt rz.
  CLOSE_WINDOW = <<~APPLESCRIPT
    set rzTerminalToClose to focused terminal of selected tab of rzWindowToClose
    perform action "close_window" on rzTerminalToClose
    delay 0.2
    tell application "System Events"
      tell process "Ghostty"
        set rzDidConfirmClose to false
        repeat 10 times
          repeat with rzUiWindow in every window
            if exists sheet 1 of rzUiWindow then
              if exists static text "Close Window?" of sheet 1 of rzUiWindow then
                click button "Close" of sheet 1 of rzUiWindow
                set rzDidConfirmClose to true
                exit repeat
              end if
            end if
          end repeat
          if rzDidConfirmClose then exit repeat
          delay 0.05
        end repeat
      end tell
    end tell
    end try
  APPLESCRIPT

  def append_close_existing_windows(lines, ready_file)
    ready_path = quote(ready_file)
    ready_command = "/usr/bin/touch -- #{ready_path}; /bin/sleep 5; /bin/rm -f -- #{ready_path}"
    helper_action = "do shell script #{applescript_string(ready_command)}"

    lines << 'set rzCloseScript to "delay 1" & linefeed & "tell application \\"Ghostty\\"" & linefeed'
    lines << "repeat with rzExistingWindowId in rzExistingWindowIds"
    close = CLOSE_WINDOW.lines.map { |line| applescript_string(line.strip) }.join(" & linefeed & ")
    target = '"set rzWindowToClose to first window whose id is " & quote & (rzExistingWindowId as text) & quote'
    lines << %(set rzCloseScript to rzCloseScript & "try" & linefeed & #{target} & linefeed & #{close} & linefeed)
    lines << "end repeat"
    lines << "set rzCloseScript to rzCloseScript & \"end tell\" & linefeed & #{applescript_string(helper_action)} & linefeed"
    lines << 'do shell script "/usr/bin/nohup /usr/bin/osascript -e " & quoted form of rzCloseScript & " >/dev/null 2>&1 &"'
  end
end

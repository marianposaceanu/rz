class RZ::RestorePlan
  SHELL_WORD = /\A[a-zA-Z0-9_.+@\/-]+\z/.freeze
  RESUME_ACTIONS = {
    "codex" => "resume",
    "amp" => "threads continue",
    "pi" => "--session",
    "claude" => "--resume"
  }.freeze

  # Run after the caller exits so a closing window cannot interrupt rz.
  CLOSE_WINDOW = <<~APPLESCRIPT.freeze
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

  attr_reader :script, :warnings

  def initialize(snapshot, executable:, home:, keep_existing:, running:)
    @directory = snapshot.path
    @executable = executable
    @home = home
    @running_sessions = running
    # Login shells may omit the PATH entries from the user's interactive shell.
    @search_path = ENV.fetch("PATH", "").split(":").reject(&:empty?)
    @warnings = []
    @ready_file = keep_existing ? nil : "/tmp/ghostty-rz-#{Process.pid}-#{SecureRandom.hex(6)}.ready"
    @lines = [RZ::Ghostty::GEOMETRY, "set rzGeometryFailures to 0", 'tell application "Ghostty"', "activate"]
    @focused_terminal = ""
    @script = build_script(snapshot.windows)
  end

  private

  def build_script(windows)
    @lines << "set rzExistingWindowIds to id of every window" if @ready_file
    windows.each_with_index do |window, offset|
      window_var = "rzWindow#{offset + 1}"
      selected = ""
      splits = []
      window.fetch("tabs", []).each_with_index do |tab, index|
        suffix = "#{offset + 1}_#{index + 1}"
        append_tab(window_var, tab, suffix, splits, first_tab: index.zero?)
        selected = "rzTab#{suffix}" if tab["selected"]
      end
      # Divider sizes depend on the final window bounds.
      append_geometry(window)
      @lines.concat(splits)
      @lines << "select tab #{selected}" unless selected.empty?
    end
    @lines << "focus #{@focused_terminal}" unless @focused_terminal.empty?
    append_close_existing_windows if @ready_file
    @lines << "end tell"
    @lines << 'if rzGeometryFailures > 0 then return "Window or pane bounds could not be matched for " ' \
              '& rzGeometryFailures & " adjustment(s); display or size limits may apply."'
    @lines << 'return ""'
    @lines.join("\n")
  end

  def append_tab(window, tab, suffix, splits, first_tab:)
    terminals = tab["terminals"]
    layout = tab["layout"]
    if layout && terminal_indices(layout).sort != (1..terminals.size).to_a
      raise "invalid split layout in tab #{suffix}"
    end

    terminals.each_with_index { |pane, i| configure_pane("rzConfig#{suffix}_#{i + 1}", pane) }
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
        splits << "set rzTerminal#{suffix}_#{i} to split #{terminal} " \
                  "direction right with configuration rzConfig#{suffix}_#{i}"
      end
    end
    title = tab["name"].to_s
    if title != ""
      action = applescript_string("set_tab_title:#{title}")
      @lines << "perform action #{action} on #{terminal}"
    end
    index = terminals.index { |pane| pane["focused"] } || 0
    focus = "rzTerminal#{suffix}_#{index + 1}"
    splits << "focus #{focus}"
    @focused_terminal = focus if tab["selected"]
  end

  def terminal_indices(node)
    return [node.fetch("terminal")] if node["type"] == "leaf"
    raise "invalid split layout" unless valid_split?(node)

    terminal_indices(node.fetch("first")) + terminal_indices(node.fetch("second"))
  end

  def valid_split?(node)
    return false if node["type"] != "split"
    return false unless %w[horizontal vertical].include?(node["direction"])

    first = node["first_size"]
    total = node["total_size"]
    first.is_a?(Integer) && total.is_a?(Integer) && first.positive? && first < total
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
    return if !size || !position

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

  def shell_quote(value)
    "'" + value.gsub("'") { "'\\''" } + "'"
  end

  def shell_word(value)
    value.match?(SHELL_WORD) ? value : shell_quote(value)
  end

  def configure_pane(variable, pane)
    cwd = pane["working_directory"].to_s
    cwd = @home if cwd.empty?
    host = shell_quote(Socket.gethostname)
    commands = ["/usr/bin/printf '\\033]7;kitty-shell-cwd://%s%s\\007' #{host} #{shell_quote(cwd)}"]
    commands << "until [ -e #{shell_quote(@ready_file)} ]; do /bin/sleep 0.1; done" if @ready_file
    history = scrollback_command(pane["scrollback_file"])
    commands << history if history
    commands << resume_command(pane)

    script = commands.join("; ")
    shell = "/bin/zsh -lc #{shell_quote(script)}"
    @lines << "set #{variable} to new surface configuration"
    @lines << "set initial working directory of #{variable} to #{applescript_string(cwd)}"
    @lines << "set command of #{variable} to #{applescript_string(shell)}"
    @lines << "set wait after command of #{variable} to true"
  end

  def scrollback_command(relative_path)
    return unless relative_path

    file = File.join(@directory, relative_path)
    return unless File.file?(file)

    reader = file.end_with?(".lz4") ? "#{shell_word(@executable)} --replay-scrollback" : "/bin/cat --"
    "#{reader} #{shell_quote(file)}"
  end

  def agent_binary(agent)
    paths = @search_path.map { |directory| File.join(directory, agent) }
    path = paths.find { |candidate| File.file?(candidate) && File.executable?(candidate) }
    shell_word(path || agent)
  end

  def resume_command(pane)
    shell = "exec /bin/zsh -l"
    agent = RZ::SESSION_FIELDS.keys.find { |name| pane[RZ::SESSION_FIELDS[name]] }
    return shell unless agent

    id = pane[RZ::SESSION_FIELDS[agent]]
    duplicate = @running_sessions.any? { |session| session["agent"] == agent && session["session_id"] == id }
    if duplicate
      unit = agent == "amp" ? "thread" : "session"
      message = "#{agent.capitalize} #{unit} already running"
      @warnings << "#{message}; opened a shell: #{id}"
      return "/usr/bin/printf '\\n[rz] #{message}: %s\\n' #{shell_quote(id)}; #{shell}"
    end
    binary = agent_binary(agent)
    if agent == "pi" && pane["pi_session_file"]
      file = shell_quote(pane["pi_session_file"])
      return "if [ -f #{file} ]; then exec #{binary} --session #{file}; " \
             "else /usr/bin/printf '\\n[rz] Pi session file missing: %s\\n' #{file}; #{shell}; fi"
    end
    "exec #{binary} #{RESUME_ACTIONS.fetch(agent)} #{shell_quote(id)}"
  end

  def append_close_existing_windows
    ready_path = shell_quote(@ready_file)
    ready_command = "/usr/bin/touch -- #{ready_path}; /bin/sleep 5; /bin/rm -f -- #{ready_path}"
    helper_action = "do shell script #{applescript_string(ready_command)}"

    @lines << 'set rzCloseScript to "delay 1" & linefeed & "tell application \\"Ghostty\\"" & linefeed'
    @lines << "repeat with rzExistingWindowId in rzExistingWindowIds"
    close = CLOSE_WINDOW.lines.map { |line| applescript_string(line.strip) }.join(" & linefeed & ")
    target = '"set rzWindowToClose to first window whose id is " & quote & (rzExistingWindowId as text) & quote'
    @lines << %(set rzCloseScript to rzCloseScript & "try" & linefeed & #{target} & linefeed & #{close} & linefeed)
    @lines << "end repeat"
    ready_action = applescript_string(helper_action)
    @lines << "set rzCloseScript to rzCloseScript & \"end tell\" & linefeed & #{ready_action} & linefeed"
    @lines << 'do shell script "/usr/bin/nohup /usr/bin/osascript -e " ' \
             '& quoted form of rzCloseScript & " >/dev/null 2>&1 &"'
  end
end

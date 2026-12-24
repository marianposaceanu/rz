class RZ::Ghostty
  CAPTURE = File.read(File.expand_path("../../libexec/snapshot-capture.applescript", __dir__)).freeze
  GEOMETRY = File.read(File.expand_path("../../libexec/split-geometry.applescript", __dir__)).freeze
  HEADER = %w[window_index window_id window_name window_x window_y window_width window_height
              tab_index tab_id tab_name tab_selected terminal_index terminal_id terminal_name
              terminal_focused working_directory scrollback_path tty pane_x pane_y pane_width pane_height].freeze
  GEOMETRY_FIELD = /_(?:x|y|width|height)\z/.freeze

  MISSING_TTY = "Ghostty did not report a terminal TTY. Check that Ghostty is at least 1.4.".freeze

  def initialize
    @script_dir = ENV.fetch("RZ_SCRIPT_DIR", nil)
  end

  def execute(script)
    RZ::Shell.run("osascript", "-e", script)
  end

  def terminal_ttys
    output = execute('tell application "Ghostty" to get tty of every terminal')
    output.split(", ").map do |tty|
      raise MISSING_TTY unless tty.start_with?("/dev/")

      tty.delete_prefix("/dev/")
    end
  end

  def version
    execute('tell application "Ghostty" to get version')
  rescue StandardError
    raise "Ghostty must be running to save a snapshot"
  end

  def front_window_id
    id = execute('tell application "Ghostty" to return id of first window as text')
    raise "Ghostty has no front window" if id.empty?

    id
  end

  def capture_rows(window, scrollback:)
    script = @script_dir ? File.read(File.join(@script_dir, "snapshot-capture.applescript")) : CAPTURE
    args = ["osascript", "-e", "#{script}\n#{GEOMETRY}", "--"]
    args << "--no-scrollback" unless scrollback
    args.concat(["--window-id", window]) if window
    lines = RZ::Shell.run(*args).lines.map(&:chomp)
    raise "unexpected Ghostty capture format" unless lines.shift == HEADER.join("\t")

    if lines.empty?
      raise "Ghostty window #{window.inspect} is no longer available" if window

      raise "Ghostty has no restorable terminal surfaces"
    end
    rows = lines.map { |line| parse_row(line) }
    rows.sort_by { |row| row.values_at("window_index", "tab_index", "terminal_index") }
  end

  private

  def parse_row(line)
    # Titles are literal, even when they start with a quote. Empty final fields may be trimmed.
    values = line.split("\t", -1)
    raise "malformed Ghostty capture row" unless values.size.between?(15, HEADER.size)

    row = {}
    HEADER.each_with_index do |key, index|
      row[key] = parse_field(key, values[index].to_s)
    end
    row
  end

  def parse_field(key, value)
    if key.end_with?("_index")
      raise "invalid Ghostty capture index" unless value.match?(RZ::POSITIVE_INDEX)

      value.to_i
    elsif %w[tab_selected terminal_focused].include?(key)
      raise "invalid Ghostty capture flag" unless %w[true false].include?(value)

      value == "true"
    elsif key.match?(GEOMETRY_FIELD)
      Integer(value, 10) unless value.empty?
    else
      value
    end
  end
end

class RZ::Options
  HELP = <<~TEXT.freeze
    Save and restore native Ghostty workspaces on macOS

    Usage: rz [OPTIONS]

    Options:
      -s, --save <NAME>      Save a named workspace
          --current-window   Save only the front window (default for watchers)
          --no-scrollback    Skip terminal history for a faster save
      -l, --list [<NUMBER>]  List newest first or inspect a snapshot by number
          --clean [<AGE>]    Remove snapshots older than AGE (default 7d)
      -n, --dry-run          Preview a restore or cleanup without making changes
      -h, --help             Print help
      -V, --version          Print version

    Restore:
      -r, --restore             Replace open windows with the newest snapshot
          --session <SELECTOR>  Restore by name, timestamp or snapshot ID
      -k, --keep-existing       Restore alongside open windows

    Watch:
          --watch <NAME>      Start saving until this shell exits
          --every <INTERVAL>  Set a save interval such as 30s, 15m or 1h
          --all-windows       Watch every window
          --watch-status      Show this shell's watcher
          --watch-stop        Stop this shell's watcher

    Setup:
          --install-pi-extension  Install or update the Pi session tracker

    Examples:
      rz --save work
      rz --list 1
      rz --session work --dry-run
      rz --session work --keep-existing
  TEXT

  SHORT = {
    "s" => "save", "l" => "list", "r" => "restore", "n" => "dry-run",
    "k" => "keep-existing", "h" => "help", "V" => "version"
  }.freeze
  REQUIRED = %w[save session watch every window-id replay-scrollback].freeze
  OPTIONAL = %w[list clean].freeze
  FLAGS = %w[help version restore dry-run keep-existing current-window no-scrollback
             all-windows watch-status watch-stop install-pi-extension].freeze
  ACTIONS = %w[save list clean watch watch-status watch-stop install-pi-extension replay-scrollback].freeze
  ACTION_OPTIONS = {
    "save" => %w[no-scrollback current-window window-id],
    "watch" => %w[every current-window all-windows],
    "restore" => %w[session dry-run keep-existing],
    "clean" => %w[dry-run]
  }.freeze
  SNAPSHOT_NAME = /\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/.freeze
  DURATION_PART = /
    \A                      # Consume the next part from the start of the remaining input.
    (\d+(?:\.\d+)?|\.\d+)   # Whole or fractional amount, including .5.
    \.? \s*                 # Optional separator in forms such as 2.days.
    ([a-zµ]*) \s*           # An omitted unit means seconds. More parts may follow.
  /x.freeze
  UNITS = {
    "ns" => 1e-9, "nsec" => 1e-9, "nanos" => 1e-9,
    "us" => 1e-6, "usec" => 1e-6, "µs" => 1e-6,
    "ms" => 1e-3, "msec" => 1e-3, "millis" => 1e-3,
    "s" => 1, "sec" => 1, "second" => 1,
    "m" => 60, "min" => 60, "minute" => 60,
    "h" => 3600, "hr" => 3600, "hour" => 3600,
    "d" => 86400, "day" => 86400,
    "w" => 604800, "wk" => 604800, "week" => 604800, "month" => 2630016,
    "y" => 31557600, "yr" => 31557600, "year" => 31557600
  }.freeze

  def self.validate_name!(name)
    return if name.match?(SNAPSHOT_NAME)

    raise "invalid snapshot name #{name.inspect}; use letters, numbers, dot, underscore, or dash"
  end

  attr_reader :action

  def initialize(argv)
    @values = parse(argv)
    @action = selected_action
    validate! unless %w[help version].include?(@action)
  end

  def [](key)
    @values[key]
  end

  def flag?(key)
    @values.key?(key)
  end

  def snapshot_number
    value = @values["list"]
    return 0 if value.empty?
    raise "use a number shown by rz --list" unless value.match?(RZ::POSITIVE_INDEX)

    value.to_i
  end

  def cleanup_age
    age = @values["clean"]
    duration(age.empty? ? "7d" : age, minimum: 1)
  end

  def watch_interval
    raise "--watch requires --every" unless @values.key?("every")

    duration(@values["every"], minimum: RZ::MIN_WATCH_SECONDS)
  end

  private

  def selected_action
    return "help" if @values.empty? || flag?("help")
    return "version" if flag?("version")

    (@values.keys & ACTIONS).first || "restore"
  end

  def validate!
    allowed = ACTION_OPTIONS.fetch(@action, [])
    invalid = @values.keys - allowed - [@action]
    raise "cannot use --#{invalid.first} with --#{@action}" unless invalid.empty?

    other_window = flag?("window-id") || flag?("all-windows")
    raise "choose only one window selector" if flag?("current-window") && other_window

    RZ::Options.validate_name!(@values[@action]) if %w[save watch].include?(@action)
  end

  def duration(value, minimum:)
    rest = value.strip.downcase
    seconds = 0.0
    until rest.empty?
      match = DURATION_PART.match(rest)
      raise "invalid duration: #{value}" unless match

      unit = match[2]
      unit = "s" if unit.empty?
      factor = UNITS[unit] || UNITS[unit.delete_suffix("s")]
      raise "invalid duration: #{value}" unless factor

      seconds += match[1].to_f * factor
      rest = match.post_match
    end
    raise "duration must be at least #{minimum} seconds" if seconds.round < minimum
    raise "duration too large" if seconds >= 2**63

    seconds.round
  end

  def parse(argv)
    options = {}
    args = argv.dup
    until args.empty?
      argument = args.shift
      name, value = option_parts(argument, args)
      raise "duplicate option --#{name}" if options.key?(name)

      if REQUIRED.include?(name) || OPTIONAL.include?(name)
        value = args.shift if !value && !args.empty? && !args.first.start_with?("-")
        raise "missing value for --#{name}" if !value && REQUIRED.include?(name)
        raise "empty value for --#{name}" if value == ""
      elsif !FLAGS.include?(name) || value
        raise "unexpected argument #{argument.inspect}"
      end
      options[name] = value || ""
    end
    options
  end

  def option_parts(argument, remaining)
    return argument[2..].split("=", 2) if argument.start_with?("--")

    name = SHORT[argument[1]] if argument.start_with?("-")
    raise "unexpected argument #{argument.inspect}" unless name
    return [name, nil] if argument.size == 2

    suffix = argument[2..]
    if REQUIRED.include?(name) || OPTIONAL.include?(name)
      return [name, suffix.delete_prefix("=")]
    end

    remaining.unshift("-#{suffix}")
    [name, nil]
  end
end

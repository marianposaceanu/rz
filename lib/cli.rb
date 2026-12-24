class Rz
  HELP = <<~TEXT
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

  SHORT = { "s" => "save", "l" => "list", "r" => "restore", "n" => "dry-run",
            "k" => "keep-existing", "h" => "help", "V" => "version" }
  REQUIRED = %w[save session watch every window-id replay-scrollback]
  OPTIONAL = %w[list clean]
  FLAGS = %w[help version restore dry-run keep-existing current-window no-scrollback
             all-windows watch-status watch-stop install-pi-extension]
  ACTIONS = %w[save list clean watch watch-status watch-stop install-pi-extension replay-scrollback]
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
  }

  def duration(value, minimum)
    rest = value.strip.downcase
    seconds = 0.0
    until rest.empty?
      match = /\A(\d+(?:\.\d+)?|\.\d+)\.?\s*([a-zµ]*)\s*/.match(rest)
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

  def parse_options(argv)
    options = {}
    args = argv.dup
    until args.empty?
      arg = args.shift
      value = nil
      if arg.start_with?("--")
        name, value = arg[2..].split("=", 2)
      elsif arg.start_with?("-") && SHORT.key?(arg[1])
        name = SHORT[arg[1]]
        if arg.size > 2
          if REQUIRED.include?(name) || OPTIONAL.include?(name)
            value = arg[2..].delete_prefix("=")
          else
            args.unshift("-#{arg[2..]}")
          end
        end
      else
        raise "unexpected argument #{arg.inspect}"
      end
      raise "duplicate option --#{name}" if options.key?(name)
      if REQUIRED.include?(name) || OPTIONAL.include?(name)
        value = args.shift if !value && !args.empty? && !args.first.start_with?("-")
        raise "missing value for --#{name}" if !value && REQUIRED.include?(name)
        raise "empty value for --#{name}" if value == ""
      elsif !FLAGS.include?(name) || value
        raise "unexpected argument #{arg.inspect}"
      end
      options[name] = value || ""
    end
    options
  end

  def run(argv)
    return watch_worker(argv.drop(1)) if argv.first == "--watch-worker"
    options = parse_options(argv)
    return puts(HELP) if options.empty? || options.key?("help")
    return puts("rz #{VERSION}") if options.key?("version")

    action = (options.keys & ACTIONS).first || "restore"
    allowed = case action
              when "save" then %w[no-scrollback current-window window-id]
              when "watch" then %w[every current-window all-windows]
              when "restore" then %w[session dry-run keep-existing]
              when "clean" then %w[dry-run]
              else []
              end
    invalid = options.keys - allowed - [action]
    raise "cannot use --#{invalid.first} with --#{action}" unless invalid.empty?
    if options.key?("current-window") && (options.key?("window-id") || options.key?("all-windows"))
      raise "choose only one window selector"
    end

    value = options[action]
    dry = options.key?("dry-run")
    case action
    when "list"
      raise "use a number shown by rz --list" unless value.empty? || value.match?(/\A[1-9]\d*\z/)
      list(value.to_i)
    when "clean"
      clean(duration(value.empty? ? "7d" : value, 1), dry)
    when "install-pi-extension"
      install_pi
    when "replay-scrollback"
      failed = Platform.rz_replay(value, value.end_with?(".lz4") ? 1 : 0)
      raise "could not replay saved scrollback" unless failed.zero?
    when "save", "watch"
      validate_name(value)
      if action == "save"
        save(value, options)
      else
        raise "--watch requires --every" unless options.key?("every")
        start_watch(value, duration(options["every"], 10), options.key?("all-windows"))
      end
    when "watch-status", "watch-stop"
      watch_status(action == "watch-stop")
    when "restore"
      restore(options["session"], dry, options.key?("keep-existing"))
    end
  end

  def validate_name(name)
    return if name.match?(/\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/)
    raise "invalid snapshot name #{name.inspect}; use letters, numbers, dot, underscore, or dash"
  end
end

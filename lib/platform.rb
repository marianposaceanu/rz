require "fileutils"
require "json"
require "open3"
require "securerandom"
require "socket"
require "time"

module Platform
  ffi_func :rz_executable, [], :str
  ffi_func :rz_columns, [:int], :int
  ffi_func :wcwidth, [:int], :int
  ffi_func :rz_compress, [:str, :str], :int
  ffi_func :rz_replay, [:str, :int], :int
end

class Rz
  VERSION = "1.0.0".freeze
  CAPTURE = File.read(File.expand_path("../libexec/snapshot-capture.applescript", __dir__)).freeze
  GEOMETRY = File.read(File.expand_path("../libexec/split-geometry.applescript", __dir__)).freeze
  PI_EXTENSION = File.read(File.expand_path("../libexec/pi-session-tracker.ts", __dir__)).freeze

  def initialize
    @home = ENV.fetch("HOME")
    state_dir = ENV.fetch("RZ_STATE_DIR", File.join(@home, ".local/state/ghostty-rz"))
    root = File.expand_path(state_dir)
    @snapshots = File.join(root, "snapshots")
    @watchers = File.join(root, "watchers")
    @executable = File.realpath(Platform.rz_executable)
    @print_applescript = ENV.fetch("RZ_PRINT_APPLESCRIPT", "") == "1"
    @script_dir = ENV.fetch("RZ_SCRIPT_DIR", nil)

    pi_dir = ENV.fetch("PI_CODING_AGENT_DIR", "")
    @pi_dir = pi_dir.empty? ? File.join(@home, ".pi/agent") : File.expand_path(pi_dir)
    @pi_extension = File.join(@pi_dir, "extensions/rz-session-tracker.ts")
  end

  private

  def command(*args)
    output, error, status = Open3.capture3(*args)
    raise "#{args.first} failed: #{(output + error).strip}" unless status.success?

    output.strip
  end

  def probe(*args)
    command(*args)
  rescue StandardError
    ""
  end

  def atomic_write(path, data)
    temp = "#{path}.#{SecureRandom.hex(8)}.tmp"
    begin
      File.open(temp, "wx", 0600) do |file|
        file.write(data)
        file.flush
        file.fsync
      end
      File.rename(temp, path)
    ensure
      File.unlink(temp) if File.exist?(temp)
    end
  end

  def install_pi
    FileUtils.mkdir_p(File.dirname(@pi_extension))
    if File.exist?(@pi_extension) && !File.read(@pi_extension).start_with?("// Managed by rz.")
      raise "refusing to overwrite an unmanaged Pi extension: #{@pi_extension}"
    end

    atomic_write(@pi_extension, PI_EXTENSION)
    lines = [
      label("INSTALLED", @pi_extension),
      label("NEXT", "Run /reload in existing Pi terminals, or start Pi again.")
    ]
    box("PI SESSION SUPPORT", lines)
  end
end

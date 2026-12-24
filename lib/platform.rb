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
  VERSION = "0.7.0"
  CAPTURE = File.read(File.expand_path("../libexec/snapshot-capture.applescript", __dir__))
  GEOMETRY = File.read(File.expand_path("../libexec/split-geometry.applescript", __dir__))
  PI_EXTENSION = File.read(File.expand_path("../libexec/pi-session-tracker.ts", __dir__))

  def initialize
    @home = ENV.fetch("HOME")
    @root = File.expand_path(ENV.fetch("RZ_STATE_DIR", File.join(@home, ".local/state/ghostty-rz")))
    @snapshots = File.join(@root, "snapshots")
    @watchers = File.join(@root, "watchers")
    @executable = File.realpath(Platform.rz_executable)
  end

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

  def pi_dir
    custom = ENV["PI_CODING_AGENT_DIR"].to_s
    return File.join(@home, ".pi/agent") if custom.empty?
    File.expand_path(custom)
  end

  def install_pi
    directory = File.join(pi_dir, "extensions")
    FileUtils.mkdir_p(directory)
    path = File.join(directory, "rz-session-tracker.ts")
    if File.exist?(path) && !File.read(path).start_with?("// Managed by rz.")
      raise "refusing to overwrite an unmanaged Pi extension: #{path}"
    end
    atomic_write(path, PI_EXTENSION)
    box("PI SESSION SUPPORT", [label("INSTALLED", path),
      label("NEXT", "Run /reload in existing Pi terminals, or start Pi again.")])
  end
end

class RZ::PiTracker
  EXTENSION = File.read(File.expand_path("../../libexec/pi-session-tracker.ts", __dir__)).freeze
  START_TOLERANCE_SECONDS = 3

  def initialize(home, processes:)
    @processes = processes
    directory = ENV.fetch("PI_CODING_AGENT_DIR", "")
    @directory = directory.empty? ? File.join(home, ".pi/agent") : File.expand_path(directory)
    @extension_path = File.join(@directory, "extensions/rz-session-tracker.ts")
  end

  def install
    FileUtils.mkdir_p(File.dirname(@extension_path))
    if File.exist?(@extension_path) && !File.read(@extension_path).start_with?("// Managed by rz.")
      raise "refusing to overwrite an unmanaged Pi extension: #{@extension_path}"
    end

    RZ::AtomicFile.write(@extension_path, EXTENSION)
    @extension_path
  end

  def session_for(pid)
    record = File.join(@directory, "rz-sessions", "#{pid}.json")
    data = JSON.parse(File.read(record))
    start = @processes.started_at(pid)
    return if data["pid"] != pid || !start
    return if (data.fetch("startedAt") - start).abs > START_TOLERANCE_SECONDS

    id = data.fetch("sessionId")
    path = data.fetch("sessionFile")
    return if id.empty?
    return unless path.start_with?("/")
    return unless data.fetch("cwd").start_with?("/")

    first_line = File.open(path, "rb") { |file| file.read(16_384).lines.first }
    header = JSON.parse(first_line)
    data if header["type"] == "session" && header["id"] == id
  rescue StandardError
    nil
  end

  def missing_session_message(tty)
    action = if File.file?(@extension_path)
               "Run /reload in Pi, then save again. Ephemeral sessions cannot resume."
             else
               "Run rz --install-pi-extension, then /reload in Pi and save again."
             end
    "Pi on #{tty} was not saved. #{action}"
  end
end

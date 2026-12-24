class RZ::Snapshot
  VERSION = 1

  SNAPSHOT_NAME = /\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/.freeze

  def self.validate_name!(name)
    return if name.match?(SNAPSHOT_NAME)

    raise "invalid snapshot name #{name.inspect}; use letters, numbers, dot, underscore, or dash"
  end

  attr_reader :path, :metadata

  def initialize(path, metadata)
    @path = path
    @metadata = metadata
  end

  def id
    @metadata.fetch("id")
  end

  def windows
    @metadata.fetch("windows", [])
  end

  def tabs
    windows.flat_map { |window| window.fetch("tabs", []) }
  end

  def panes
    tabs.flat_map { |tab| tab.fetch("terminals", []) }
  end

  def saved_at
    Time.iso8601(@metadata.fetch("saved_at"))
  rescue StandardError
    nil
  end

  def older_than?(cutoff)
    check_readable!
    time = saved_at
    raise "invalid timestamp" unless time

    time < cutoff
  end

  def check_readable!
    raise @metadata["read_error"] if @metadata["read_error"]
  end

  def validate!
    check_readable!
    version = @metadata["version"]
    raise "unsupported snapshot version #{version}" unless version == VERSION
    raise "snapshot has no windows" if windows.empty?

    # Never schedule closing the original windows if a replacement would be empty.
    windows.each do |window|
      tabs = window.fetch("tabs", [])
      raise "snapshot has an empty window" if tabs.empty?
      raise "snapshot has an empty tab" if tabs.any? { |tab| tab.fetch("terminals", []).empty? }
    end
  end
end

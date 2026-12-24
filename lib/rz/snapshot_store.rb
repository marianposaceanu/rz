require "find"

class RZ::SnapshotStore
  Cleanup = Struct.new(:cutoff, :expired, :kept, :warnings)

  attr_reader :directory

  def initialize(directory)
    @directory = directory
  end

  def publish(metadata)
    path = File.join(@directory, metadata.fetch("id"))
    raise "snapshot already exists: #{metadata["id"]}" if File.exist?(path)

    FileUtils.mkdir_p(@directory)
    staging = File.join(@directory, ".rz-#{SecureRandom.hex(12)}")
    Dir.mkdir(staging, 0700)
    begin
      Dir.mkdir(File.join(staging, "scrollback"))
      yield staging
      metadata["saved_at"] = Time.now.iso8601(6)
      RZ::AtomicFile.write(File.join(staging, "state.json"), JSON.pretty_generate(metadata))
      File.rename(staging, path)
    ensure
      FileUtils.remove_entry(staging) if File.directory?(staging)
    end
    RZ::Snapshot.new(path, metadata)
  end

  def entries
    return [] unless File.directory?(@directory)

    snapshots = []
    Dir.children(@directory).each do |name|
      next if name.start_with?(".")

      path = File.join(@directory, name)
      next unless File.lstat(path).directory?
      next unless File.file?(File.join(path, "state.json"))

      snapshots << RZ::Snapshot.new(path, read_metadata(path))
    end
    snapshots.sort_by { |snapshot| [snapshot.saved_at&.to_f || -Float::INFINITY, snapshot.id] }.reverse
  end

  def resolve(selector)
    snapshots = entries
    raise "no saved sessions; create one with rz --save NAME" if snapshots.empty?
    return snapshots.first unless selector

    exact = snapshots.find { |snapshot| File.basename(snapshot.path) == selector }
    return exact if exact

    match = snapshots.find do |snapshot|
      snapshot.metadata["name"] == selector || snapshot.metadata["timestamp"] == selector
    end
    raise "no saved session matches #{selector.inspect}; run rz --list" unless match

    match
  end

  def clean(seconds, dry_run:)
    cutoff = Time.now - seconds
    expired = []
    warnings = []
    kept = 0

    entries.each do |snapshot|
      begin
        if snapshot.older_than?(cutoff)
          remove_snapshot(snapshot.path) unless dry_run
          expired << snapshot
        else
          kept += 1
        end
      rescue StandardError => error
        warnings << "kept #{snapshot.id}: #{error.message}"
      end
    end
    Cleanup.new(cutoff, expired, kept, warnings)
  end

  def disk_size(path = @directory)
    Find.find(path, ignore_error: false).sum do |entry|
      stat = File.lstat(entry)
      stat.symlink? ? 0 : stat.blocks * 512
    end
  end

  private

  def read_metadata(path)
    state_file = File.join(path, "state.json")
    data = JSON.parse(File.read(state_file))
    raise "missing or invalid snapshot metadata" unless snapshot_metadata?(data)

    data
  rescue StandardError => error
    { "id" => File.basename(path), "read_error" => "invalid snapshot state in #{path}: #{error.message}" }
  end

  def snapshot_metadata?(data)
    return false unless data.is_a?(Hash)
    return false unless data["version"].is_a?(Integer)

    data["id"].is_a?(String) && data["saved_at"].is_a?(String)
  end

  def remove_snapshot(path)
    raise "unsafe snapshot path" if File.dirname(path) != @directory
    raise "unsafe snapshot path" unless File.lstat(path).directory?

    FileUtils.remove_entry(path)
  end
end

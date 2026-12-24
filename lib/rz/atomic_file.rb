require "tempfile"

module RZ::AtomicFile
  def self.write_json(path, data) = write(path, JSON.pretty_generate(data))

  def self.write(path, data)
    Tempfile.create(".rz-", File.dirname(path)) do |file|
      file.write(data)
      file.flush
      file.fsync
      File.rename(file.path, path)
    end
  end
end

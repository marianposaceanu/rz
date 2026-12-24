module RZ::AtomicFile
  def self.write(path, data)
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
end

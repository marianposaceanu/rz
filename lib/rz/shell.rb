module RZ::Shell
  def self.run(*args)
    output, error, status = Open3.capture3(*args)
    raise "#{args.first} failed: #{(output + error).strip}" unless status.success?

    output.strip
  end

  def self.probe(*args)
    run(*args)
  rescue StandardError
    ""
  end
end

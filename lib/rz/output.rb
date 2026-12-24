module RZ::Output
  LABEL_PREFIX = /\A[A-Z0-9.][A-Z0-9. ]{0,10} {2}/.freeze

  private

  def display_time(value)
    Time.iso8601(value).strftime("%Y-%m-%d %H:%M:%S %:z")
  rescue StandardError
    value
  end

  def label(name, value)
    "#{name.ljust(11)}  #{value}"
  end

  def box(title, lines, io: $stdout)
    columns = RZ::Native.rz_columns(io.fileno)
    width = (columns > 0 ? columns.clamp(5, 92) : 92) - 4
    rule = "─" * (width + 2)
    result = ["╭#{rule}╮"]
    (["RZ v#{RZ::VERSION} :: #{title}"] + lines).each_with_index do |line, index|
      result << "├#{rule}┤" if index == 1
      wrap(line, width).each do |part|
        result << "│ #{part}#{" " * [width - display_width(part), 0].max} │"
      end
    end
    result << "╰#{rule}╯"
    io.puts result.join("\n")
  end

  def display_width(text)
    return text.bytesize if text.ascii_only?

    text.each_char.sum { |char| [RZ::Native.wcwidth(char.ord), 0].max }
  end

  def wrap(text, width)
    line = text.rstrip
    indent = line.match?(LABEL_PREFIX) ? 13 : line[/\A */].size
    indent_width = [indent, width - 1].min
    prefix = " " * indent_width
    parts = []
    while display_width(line) > width
      used = 0
      cut = 0
      space = 0
      line.each_char do |char|
        used += display_width(char)
        whitespace = char == " "
        space = cut if used == width + 1 && whitespace
        break if used > width

        cut += 1
        space = cut if whitespace
      end
      cut = space if space > indent_width && line[0, space].strip != ""
      cut = [cut, indent_width + 1].max if line.start_with?(prefix)
      cut = 1 if cut.zero?
      parts << line[0, cut].rstrip
      line = prefix + line[cut..].to_s.lstrip
    end
    parts << line
    parts
  end
end

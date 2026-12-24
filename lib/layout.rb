class Rz
  # The first valid cut separates two rectangles spanning the entire other axis.
  # Accessibility rounds pane coordinates to points and includes a thin divider.
  def bounds(terminals)
    frames = terminals.map { |pane| pane["frame"] }
    x = frames.map { |f| f["x"] }.min
    y = frames.map { |f| f["y"] }.min
    right = frames.map { |f| f["x"] + f["width"] }.max
    bottom = frames.map { |f| f["y"] + f["height"] }.max
    { "x" => x, "y" => y, "width" => right - x, "height" => bottom - y }
  end

  def infer_layout(terminals)
    return { "type" => "leaf", "terminal" => terminals.first["index"] } if terminals.size == 1
    return nil unless terminals.all? { |p| p["frame"] && p["frame"]["width"] > 0 && p["frame"]["height"] > 0 }
    full = bounds(terminals)
    [["horizontal", "x", "width", "y", "height"], ["vertical", "y", "height", "x", "width"]].each do |axis|
      direction, start, size, across, span = axis
      cuts = terminals.map { |p| p["frame"][start] + p["frame"][size] }
      cuts.uniq.sort.each do |cut|
        left, right = terminals.partition { |p| p["frame"][start] + p["frame"][size] <= cut }
        next if right.empty?
        a = bounds(left)
        b = bounds(right)
        next unless (b[start] - cut).between?(0, 2)
        next unless [a, b].all? do |side|
          (side[across] - full[across]).abs <= 1 && (side[span] - full[span]).abs <= 1
        end
        first = infer_layout(left)
        second = infer_layout(right)
        next unless first && second
        return { "type" => "split", "direction" => direction, "first_size" => a[size],
                 "total_size" => full[size], "first" => first, "second" => second }
      end
    end
    nil
  end

  def layout_directions(layout)
    return [] if layout["type"] == "leaf"
    [layout["direction"]] + layout_directions(layout.fetch("first")) + layout_directions(layout.fetch("second"))
  end

  def layout_suffix(tab)
    return "" unless tab["layout"]
    directions = layout_directions(tab["layout"])
    names = []
    names << "left/right" if directions.include?("horizontal")
    names << "top/bottom" if directions.include?("vertical")
    names.empty? ? " | single pane" : " | #{names.join(" + ")}"
  end
end

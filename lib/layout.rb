class RZ
  SPLIT_AXES = {
    "horizontal" => %w[x width y height],
    "vertical" => %w[y height x width]
  }.freeze

  private

  def bounds(terminals)
    frames = terminals.map { |pane| pane["frame"] }
    x = frames.map { |f| f["x"] }.min
    y = frames.map { |f| f["y"] }.min
    right = frames.map { |f| f["x"] + f["width"] }.max
    bottom = frames.map { |f| f["y"] + f["height"] }.max
    { "x" => x, "y" => y, "width" => right - x, "height" => bottom - y }
  end

  def usable_frame?(pane)
    frame = pane["frame"]
    frame && frame["width"].positive? && frame["height"].positive?
  end

  # Accessibility rounds coordinates to points and includes a thin divider.
  def spans_window?(side, full, across, span)
    (side[across] - full[across]).abs <= 1 && (side[span] - full[span]).abs <= 1
  end

  def infer_layout(terminals)
    return { "type" => "leaf", "terminal" => terminals.first["index"] } if terminals.size == 1
    return nil unless terminals.all? { |pane| usable_frame?(pane) }

    full = bounds(terminals)
    SPLIT_AXES.each do |direction, axis|
      start, size, across, span = axis
      cuts = terminals.map { |pane| pane["frame"][start] + pane["frame"][size] }
      cuts.uniq.sort.each do |cut|
        left, right = terminals.partition { |pane| pane["frame"][start] + pane["frame"][size] <= cut }
        next if right.empty?

        left_bounds = bounds(left)
        right_bounds = bounds(right)
        next unless (right_bounds[start] - cut).between?(0, 2)
        next unless spans_window?(left_bounds, full, across, span)
        next unless spans_window?(right_bounds, full, across, span)

        first = infer_layout(left)
        second = infer_layout(right)
        next if !first || !second

        return {
          "type" => "split",
          "direction" => direction,
          "first_size" => left_bounds[size],
          "total_size" => full[size],
          "first" => first,
          "second" => second
        }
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

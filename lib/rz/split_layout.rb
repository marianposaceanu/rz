class RZ::SplitLayout
  EDGE_TOLERANCE = 1
  DIVIDER_WIDTH = 0..2
  SPLIT_AXES = {
    "horizontal" => %w[x width y height],
    "vertical" => %w[y height x width]
  }.freeze

  def infer(terminals)
    return { "type" => "leaf", "terminal" => terminals.first["index"] } if terminals.size == 1
    return nil unless terminals.all? { |pane| usable_frame?(pane) }

    full = bounding_box(terminals)
    SPLIT_AXES.each do |direction, axis|
      start, size, across, span = axis
      edge = ->(pane) { pane["frame"].values_at(start, size).sum }
      terminals.map(&edge).uniq.sort.each do |cut|
        left, right = terminals.partition { |pane| edge.call(pane) <= cut }
        next if right.empty?

        left_bounds = bounding_box(left)
        right_bounds = bounding_box(right)
        next unless DIVIDER_WIDTH.cover?(right_bounds[start] - cut)
        next unless spans_bounds?(left_bounds, full, across, span)
        next unless spans_bounds?(right_bounds, full, across, span)

        first = infer(left)
        second = infer(right)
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

  private

  def bounding_box(terminals)
    frames = terminals.map { |pane| pane["frame"] }
    left = frames.map { |frame| frame["x"] }.min
    top = frames.map { |frame| frame["y"] }.min
    right = frames.map { |frame| frame.values_at("x", "width").sum }.max
    bottom = frames.map { |frame| frame.values_at("y", "height").sum }.max
    { "x" => left, "y" => top, "width" => right - left, "height" => bottom - top }
  end

  def usable_frame?(pane)
    frame = pane["frame"]
    frame && frame["width"].positive? && frame["height"].positive?
  end

  def spans_bounds?(side, full, across, span)
    [across, span].all? { |key| (side[key] - full[key]).abs <= EDGE_TOLERANCE }
  end
end

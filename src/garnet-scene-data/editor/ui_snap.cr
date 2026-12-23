module Garnet::Editor
  class UICanvas
    # Snapshot sibling bounds when capture begins. Only snap a free edge:
    # changing a flex child's size can also move its neighbours.
    @peers = [] of L::Rect
    @snap_x : L::Rect?
    @snap_y : L::Rect?

    private def resize_peers(frame)
      @peers.clear
      return unless guides?
      node = frame.elements.find(&.[1].==(@selected)).try(&.[0]) || return
      return unless node[U::Style].layout.absolute?
      parent = resize_parent(node) || return
      children = parent.children.to_set
      frame.elements.each do |entity, _, _, rect|
        next if entity.same?(node) || !children.includes?(entity)
        @peers << rect if rect.width > 0 && rect.height > 0
      end
    end

    # A detached container can hold absolute children without taking up
    # space of its own. Such parents are absent from the visible bounds.
    private def resize_parent(node)
      root = @root || return
      pending = [root.entity]
      until pending.empty?
        current = pending.pop
        return current if current.children.includes?(node)
        pending.concat(current.children)
      end
    end

    @guide_font : Text::FontFamily?

    # Measure only neighbours that overlap the selected row or column.
    # Distances stay in design units even when the canvas is zoomed.
    private def spans(box, horizontal)
      if horizontal
        {box.x, box.x + box.width, box.y, box.y + box.height}
      else
        {box.y, box.y + box.height, box.x, box.x + box.width}
      end
    end

    private def gaps(box, horizontal)
      start, finish, low, high = spans(box, horizontal)
      before = after = Float32::INFINITY
      @peers.each do |peer|
        near, far, a, b = spans(peer, horizontal)
        next unless a < high && b > low
        before = {before, start - far}.min if far <= start
        after = {after, near - finish}.min if near >= finish
      end
      {before, after}
    end

    private def snap(box, delta, horizontal, reverse)
      initial = horizontal ? box.width : box.height
      origin = horizontal ? box.x : box.y
      value = initial + (reverse ? -delta : delta)
      origin += initial if reverse
      return value.round.clamp(1_f32, 16384_f32) unless guides?
      nearest = 5_f32
      snapped = (value / 8).round * 8
      if balanced = balanced_size(box, horizontal, reverse, value)
        nearest = (balanced - value).abs * @scale
        snapped = balanced
      end
      @peers.each do |peer|
        start, finish, _, _ = spans(peer, horizontal)
        {start, finish, (start + finish) / 2}.each do |target|
          length = reverse ? origin - target : target - origin
          next unless length.in?(1_f32..16384_f32)
          distance = (value - length).abs * @scale
          next unless distance < nearest
          nearest = distance
          snapped = length
          if horizontal
            @snap_x = peer
          else
            @snap_y = peer
          end
        end
      end
      snapped.clamp(1_f32, 16384_f32)
    end

    private def balanced_size(box, horizontal, reverse, value)
      before, after = gaps(box, horizontal)
      return unless before.finite? && after.finite?
      initial = horizontal ? box.width : box.height
      length = initial + (reverse ? before - after : after - before)
      length if length.in?(1_f32..16384_f32) && (value - length).abs * @scale < 5
    end

    private def paint_snap(canvas, x, y, left, top, width, height)
      if guides? && @size
        rect = L::Rect.new((left - x) / @scale, (top - y) / @scale, width / @scale, height / @scale)
        paint_measurements(canvas, rect, left, top, width, height)
      end
      if peer = @snap_x
        start = {top, y + peer.y * @scale}.min
        finish = {top + height, y + (peer.y + peer.height) * @scale}.max
        canvas.fill(V::Path.rect(@drag_pins[0] ? left : left + width, start - 4, 1_f32, finish - start + 8), GUIDE)
      end
      if peer = @snap_y
        start = {left, x + peer.x * @scale}.min
        finish = {left + width, x + (peer.x + peer.width) * @scale}.max
        canvas.fill(V::Path.rect(start - 4, @drag_pins[1] ? top : top + height, finish - start + 8, 1_f32), GUIDE)
      end
    end

    private def paint_measurements(canvas, rect, left, top, width, height)
      font = @guide_font || return
      parts = ["#{distance_text(rect.width)} × #{distance_text(rect.height)}"]
      {true, false}.each do |horizontal|
        next unless horizontal ? @horizontal : @vertical
        before, after = gaps(rect, horizontal)
        next unless before.finite? || after.finite?
        gap_rule(canvas, left, top, width, height, horizontal, before, true) if before.finite?
        gap_rule(canvas, left, top, width, height, horizontal, after, false) if after.finite?
        first, last = horizontal ? {"L", "R"} : {"T", "B"}
        if (before - after).abs < 0.01_f32
          parts << "#{first} = #{last}  #{distance_text(before)}"
        else
          parts << "#{first} #{distance_text(before)}" if before.finite?
          parts << "#{last} #{distance_text(after)}" if after.finite?
        end
      end
      paint_badge(canvas, font, parts.join("   ·   "), left, top, width, height)
    end

    private def distance_text(value)
      value.round(1).to_s.rchop(".0")
    end

    private def gap_rule(canvas, left, top, width, height, horizontal, gap, before)
      distance = gap * @scale
      if horizontal
        x = before ? left - distance : left + width
        y = top + height / 2
        canvas.fill(V::Path.rect(x, y, distance, 1), ACCENT)
        canvas.fill(V::Path.rect(before ? x : x + distance, y - 4, 1, 9), ACCENT)
      else
        x = left + width / 2
        y = before ? top - distance : top + height
        canvas.fill(V::Path.rect(x, y, 1, distance), ACCENT)
        canvas.fill(V::Path.rect(x - 4, before ? y : y + distance, 9, 1), ACCENT)
      end
    end

    # Prefer empty space just outside the selection. In a dense HUD
    # try beyond neighbouring rows before obscuring another control.
    private def badge_position(x, w, h, top, height)
      above, below = top - h - 10, top + height + 10
      4.times do
        {above, below}.each do |y|
          next unless y >= 4 && y + h + 4 <= @viewport[1]
          covered = @peers.any? do |peer|
            px = @offset[0] + peer.x * @scale
            py = @offset[1] + peer.y * @scale
            px < x + w && px + peer.width * @scale > x && py < y + h && py + peer.height * @scale > y
          end
          return y unless covered
        end
        above -= h + 4
        below += h + 4
      end
      (top >= h + 14 ? top - h - 10 : top + height + 10).clamp(4_f32, @viewport[1] - h - 4)
    end

    private def paint_badge(canvas, font, text, left, top, width, height)
      label = U::Label.new(text, font, 12_f32, GUIDE)
      paragraph = label.paragraph(1024_f32)
      w, h = paragraph.width + 16, paragraph.height + 8
      return if w + 8 > @viewport[0] || h + 8 > @viewport[1]
      x = (left + (width - w)/2).clamp(4_f32, @viewport[0] - w - 4)
      y = badge_position(x, w, h, top, height)
      canvas.fill(V::Path.rect(x, y, w, h), Color.hex(0x11171e))
      canvas.save do
        canvas.translate(x + 8, y + 4)
        canvas.draw(label.drawing(1024_f32, GUIDE))
      end
    end
  end
end

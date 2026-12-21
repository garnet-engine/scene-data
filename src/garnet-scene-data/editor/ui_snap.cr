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
      parent = frame.elements.find(&.[0].children.includes?(node)).try(&.[0]) || return
      children = parent.children.to_set
      frame.elements.each do |entity, _, _, rect|
        next if entity.same?(node) || !children.includes?(entity)
        @peers << rect if rect.width > 0 && rect.height > 0
      end
    end

    private def snap(initial, delta, origin, horizontal, reverse)
      value = initial + (reverse ? -delta : delta)
      origin += initial if reverse
      return value.round.clamp(1_f32, 16384_f32) unless guides?
      nearest = 5_f32
      snapped = (value / 8).round * 8
      @peers.each do |peer|
        start = horizontal ? peer.x : peer.y
        size = horizontal ? peer.width : peer.height
        {start, start + size, start + size / 2}.each do |target|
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

    private def paint_snap(canvas, x, y, left, top, width, height)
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
  end
end

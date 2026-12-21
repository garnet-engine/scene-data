module Garnet::Editor
  class UIPlaythrough
    record ScrollTarget, id : String, test_id : String?, fraction : Float32 do
      include JSON::Serializable

      def selector
        test_id || id
      end
    end

    # A single wheel event can move a child to its limit and then move
    # its parent. The first destination is the innermost view that moved.
    record ScrollPoint, position : Tuple(Float32, Float32), targets : Array(ScrollTarget), at_ms : Int64 do
      include JSON::Serializable

      def valid?(step)
        return false unless position.all? { |v| v.finite? && v.in?(0_f32..1_f32) }
        first = targets.first? || return false
        return false unless first.id == step.id && first.test_id == step.test_id
        targets.all? { |target| !target.id.empty? && target.fraction.finite? && target.fraction.in?(0_f32..1_f32) }
      end
    end

    private def validate_scroll(version, step)
      scroll = step.scroll || return
      if version < 4 || step.slider || step.clicked? || !scroll.size.in?(1..MAX_POINTS) ||
         !scroll.all?(&.valid?(step)) || scroll.last.at_ms != step.at_ms
        raise ArgumentError.new("Invalid scroll gesture")
      end
    end

    private def capture_scroll(point, sample, frame)
      target = point.targets.first
      pages = UIPlaythrough.pages(frame)
      points = [] of ScrollPoint
      if (last = @steps.last?) && (burst = last.scroll) && burst.size < MAX_POINTS &&
         last.id == target.id && last.test_id == target.test_id && last.pages == pages &&
         point.at_ms - burst.last.at_ms <= 250 && last.actions.empty? && last.changes.empty?
        points = burst
        @steps.pop
      end
      return "Recording limit reached" if @steps.size == UITrace::LIMIT
      @version = 4 if @version < 4
      points << point
      @steps << Step.new(target.id, target.test_id, sample.actions, sample.changes, pages,
        clicked: false, at_ms: point.at_ms, scroll: points)
      nil
    end
  end

  class UICanvas
    private def scroll_offsets(frame)
      frame.accessibility.compact_map do |node|
        if (scroll = node.entity[U::Scroll]?) && frame.scroll_limit(node.entity) > 0
          {node, scroll.position.offset}
        end
      end
    end

    private def route_wheel(wheel)
      trace, frame = @trace, @frame
      return if trace.try(&.replay)
      if !trace || !frame || trace.paused?
        @router.wheel(*@cursor, wheel.delta_y, wheel.delta_x)
        return layout
      end
      before = scroll_offsets(frame)
      consumed = @router.wheel(*@cursor, wheel.delta_y, wheel.delta_x)
      if consumed.zero?
        return layout
      end
      if trace.drag
        trace.stop_playthrough("Cannot record scrolling during a slider drag")
        return layout
      end
      record_wheel(trace, frame, before, @cursor)
    end

    private def record_wheel(trace, frame, before, cursor)
      changed = before.reverse.reject { |node, offset| node.entity[U::Scroll].position.offset == offset }
      unless first = changed.first?
        trace.stop_playthrough("Scroll target unavailable") if trace.recording
        return layout
      end
      targets = changed.map do |node, _|
        entity = node.entity
        id = entity[Garnet::Name]?.try(&.value) || node.test_id || ""
        UIPlaythrough::ScrollTarget.new(id, node.test_id, entity[U::Scroll].position.offset / frame.scroll_limit(entity))
      end
      if trace.recording && targets.any?(&.id.empty?)
        trace.stop_playthrough("Scroll view needs an ID")
        return layout
      end
      box = first[0].bounds
      position = {(cursor[0] - box.x) / box.width, (cursor[1] - box.y) / box.height}
      layout(scroll: UIPlaythrough::ScrollPoint.new(position, targets, (@preview_clock.call - trace.started).total_milliseconds.to_i64))
    end

    # Derive a fresh wheel delta from the new layout. Routing through the
    # preview preserves hit testing, clipping and nested scroll consumption.
    private def replay_scroll(trace, step, points)
      frame = @frame || return trace.stop_playthrough("No preview", step.id)
      point = points[trace.replay_index]
      route_recorded_wheel(trace, frame, point) || return
      trace.replay_index += 1
      return if trace.replay_index < points.size
      if reason = step.mismatch(trace.samples.last, @frame || frame)
        return trace.stop_playthrough(reason, step.id)
      end
      trace.completed_step
    end

    private def scroll_plan(trace, frame, point)
      expected = {} of Entity => Float32
      delta = 0_f32
      cursor = nil
      point.targets.each do |target|
        node = playback_target(trace, target) || return
        entity = node.entity
        limit = frame.scroll_limit(entity)
        if !node.enabled || limit <= 0 || expected.has_key?(entity) || !(scroll = entity[U::Scroll]?)
          trace.stop_playthrough("Scroll unavailable · #{target.selector}", entity[Garnet::Name]?.try(&.value) || target.id)
          return
        end
        box = node.bounds
        cursor ||= {box.x + box.width * point.position[0], box.y + box.height * point.position[1]}
        expected[entity] = limit * target.fraction
        delta += expected[entity] - scroll.position.offset
      end
      {cursor, delta, expected} if cursor
    end

    private def route_recorded_wheel(trace, frame, point)
      cursor, delta, expected = scroll_plan(trace, frame, point) || return
      before = scroll_offsets(frame)
      consumed = @router.wheel(*cursor, delta)
      if consumed.zero?
        layout
      else
        record_wheel(trace, frame, before, cursor)
      end
      # Compare every viewport so an unrelated view cannot silently take
      # the wheel. Prefer the innermost failed target for Show.
      before.reverse_each do |node, offset|
        entity = node.entity
        if (entity[U::Scroll].position.offset - expected.fetch(entity, offset)).abs > 0.01_f32
          id = entity[Garnet::Name]?.try(&.value) || point.targets.first.id
          trace.stop_playthrough("Scroll mismatch · #{node.test_id || id}", id)
          return
        end
      end
      if consumed.zero?
        target = point.targets.first
        trace.stop_playthrough("Scroll mismatch · #{target.selector}", target.id)
        return
      end
      true
    end
  end
end

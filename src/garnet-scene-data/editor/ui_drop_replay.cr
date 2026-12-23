module Garnet::Editor
  class UIPlaythrough
    # Only the stable collection identity crosses the recording boundary.
    # Never serialize drag labels, file paths or arbitrary host payloads.
    record Drop, source : String, kind : String, item : String, collection_id : String? = nil do
      include JSON::Serializable

      def self.snapshot(drag, collections)
        return unless drag && drag.target
        payload = drag.payload
        return unless payload.kind.starts_with?("collection:") && payload.items.size == 1
        source = UI::DispatchTrace::Node.snapshot(drag.source).test_id || return
        item = payload.items.first
        new(source, payload.kind, item, collections.try(&.[source.rchop(".#{item}")]?))
      end

      # Older version 7 recordings only have the semantic selector.
      def owner
        collection_id || source.rchop(".#{item}")
      end

      def matches?(drag, entity)
        drag && drag.source.same?(entity) && drag.payload.kind == kind && drag.payload.items == [item]
      end

      def valid?
        kind.starts_with?("collection:") && !kind.lchop("collection:").blank? &&
          !item.blank? && source.ends_with?(".#{item}") && source.size > item.size + 1
      end
    end

    private def validate_drop(version, step)
      return unless drop = step.drop
      if version < 7 || step.clicked? || step.slider || step.scroll || step.key || step.selector.blank? || !drop.valid?
        raise ArgumentError.new("Invalid collection drop")
      end
    end

    private def capture_drop(drop, sample, frame)
      return "Recording limit reached" if @steps.size == UITrace::LIMIT
      event = sample.events.find!(&.kind.drop?)
      return "Drop handler failed" if event.failed || !drop.valid?
      target = event.path.last
      id = target.name || target.test_id || return "Drop target needs an ID"
      @version = 7
      @steps << Step.new(id, target.test_id, sample.actions, sample.changes, UIPlaythrough.pages(frame),
        clicked: false, at_ms: sample.at_ms, drop: drop)
      nil
    end
  end

  class UICanvas
    private def drop_point(frame, node)
      return unless node.enabled
      box = node.bounds
      point = {box.x + box.width/2, box.y + box.height/2}
      point if frame.pointer_target(*point).same?(node.entity)
    end

    # Replay the gesture atomically at release time, resolving both ends
    # against the current layout. On failure release_failed_drag cancels
    # capture without dispatching a drop or a click.
    private def replay_drop(trace, step, target, id, drop)
      frame = @frame || return trace.stop_playthrough("No preview", id)
      matches = frame.accessibility.select(&.test_id.==(drop.source))
      unless matches.size == 1 && matches.first.entity[U::Draggable]? && (origin = drop_point(frame, matches.first))
        return trace.stop_playthrough("Drop source unavailable · #{drop.source}", drop.owner)
      end
      finish = drop_point(frame, target) || return trace.stop_playthrough("Drop target unavailable · #{step.selector}", id)
      trace.replay_index = 1
      trace.replay_drag = true
      @router.move(*origin)
      @router.down
      @router.move(*finish)
      drag = @router.drag
      unless drop.matches?(drag, matches.first.entity)
        return trace.stop_playthrough("Drop source changed · #{drop.source}", drop.owner)
      end
      unless drag.try(&.target).same?(target.entity)
        return trace.stop_playthrough("Drop target changed · #{step.selector}", id)
      end
      revision = trace.revision
      @router.up
      trace.replay_drag = false
      layout
      check_drop(trace, step, id, revision)
    end

    private def check_drop(trace, step, id, revision)
      frame, sample = @frame, trace.samples.last?
      unless frame && sample && sample.sequence > revision && sample.events.any? { |event| event.kind.drop? && !event.failed }
        return trace.stop_playthrough("Drop missing · #{step.selector}", id)
      end
      if reason = step.mismatch(sample, frame)
        return trace.stop_playthrough(reason, id)
      end
      trace.completed_step
    end
  end
end

require "digest/sha256"
require "./ui_scroll_replay"
require "./ui_focus_replay"
require "./ui_gamepad"
require "./ui_drop_replay"
require "./ui_style_report"

module Garnet::Editor
  # Store semantic targets and logical slider positions across sessions.
  # A coordinate, localized caption or live entity would tie a run to one layout.
  class UIPlaythrough
    include JSON::Serializable

    MAX_POINTS = 512

    record SliderPoint, position : Tuple(Float32, Float32), value : Float32, writes : Array(String), at_ms : Int64? = nil do
      include JSON::Serializable

      def valid?
        position.all?(&.finite?) && value.finite?
      end
    end

    struct Step
      include JSON::Serializable

      getter id : String
      getter test_id : String?
      getter actions : Array(String)
      getter changes : Hash(String, String)
      getter pages : Hash(String, String)
      getter slider : Array(SliderPoint)?
      getter scroll : Array(ScrollPoint)?
      getter key : String?
      getter drop : Drop?
      getter? clicked : Bool = true
      getter at_ms : Int64?

      def initialize(@id, @test_id, @actions, @changes, @pages, @slider = nil, @clicked = true, @at_ms = nil, @scroll = nil, @key = nil, @drop = nil)
      end

      def selector
        @test_id || @id
      end

      # Slider points precede the step's release. An ordinary activation
      # has only its step time.
      def event_ms(index)
        @scroll.try(&.[index]?).try(&.at_ms) || @slider.try(&.[index]?).try(&.at_ms) || @at_ms
      end

      def mismatch(sample, frame)
        return "Expected #{describe(@actions)}, got #{describe(sample.actions)}" unless sample.actions == @actions
        unless @changes == sample.changes
          key = (@changes.keys | sample.changes.keys).find { |name| @changes[name]? != sample.changes[name]? }
          return "Different binding · #{key}"
        end
        pages = UIPlaythrough.pages(frame)
        if stack = (@pages.keys | pages.keys).find { |key| @pages[key]? != pages[key]? }
          "Expected #{@pages[stack]? || "no page"}, got #{pages[stack]? || "no page"} in #{stack}"
        end
      end

      private def describe(actions)
        actions.empty? ? "no action" : actions.join(", ")
      end
    end

    getter steps = [] of Step
    getter screen : String
    getter component : String?
    getter version = 3

    def initialize(@screen, @component)
    end

    def self.pages(frame)
      pages = {} of String => String
      frame.elements.each do |entity, id, _, _|
        if navigation = entity[UI::Declarative::Navigation]?
          pages[id] = navigation.stack.current
        end
      end
      pages
    end

    def capture(sample, frame, drop = nil) : String?
      if sample.events.any?(&.kind.drop?)
        return "Unsupported drop" unless drop
        return capture_drop(drop, sample, frame)
      end
      if point = sample.scroll
        return capture_scroll(point, sample, frame)
      end
      if (key = sample.key) && NAVIGATION_KEYS.includes?(key)
        return capture_navigation(key, sample, frame)
      end
      capture_activation(sample, frame)
    end

    private def capture_activation(sample, frame)
      clicks = sample.events.select(&.kind.click?)
      return if clicks.empty? && sample.actions.empty? && sample.changes.empty?
      return "Only control activations can be recorded" unless clicks.size == 1
      return "Recording limit reached" if @steps.size == UITrace::LIMIT
      event = clicks.first
      return "Control handler failed" if event.failed
      target = event.path.last
      return "Control needs an ID" unless id = target.name || target.test_id
      sample.key.try { |input| record_key_version(input) }
      @steps << Step.new(id, target.test_id, sample.actions, sample.changes, UIPlaythrough.pages(frame), at_ms: sample.at_ms, key: sample.key)
      nil
    end

    def path(root)
      key = Digest::SHA256.hexdigest({@screen, @component}.to_json)
      File.join(root, ".garnet", "ui-playthroughs", "#{key}.json")
    end

    def load(contents : String)
      stored = UIPlaythrough.from_json(contents)
      unless stored.version.in?(1, 2, 3, 4, 5, 6, 7) && stored.screen == @screen && stored.component == @component &&
             stored.steps.size.in?(1..UITrace::LIMIT)
        raise ArgumentError.new("Invalid playthrough for this screen")
      end
      stored.steps.each do |step|
        validate_drop(stored.version, step)
        validate_scroll(stored.version, step)
        validate_key(stored.version, step)
        next unless points = step.slider
        unless stored.version >= 2 && points.size.in?(1..MAX_POINTS) && points.all?(&.valid?)
          raise ArgumentError.new("Invalid slider gesture")
        end
      end
      stored.validate_timing if stored.version >= 3
      stored
    end

    protected def validate_timing
      previous = 0_i64
      @steps.each do |step|
        step.scroll.try &.each do |point|
          previous = checked_time(point.at_ms, previous)
        end
        step.slider.try &.each do |point|
          previous = checked_time(point.at_ms, previous)
        end
        previous = checked_time(step.at_ms, previous)
      end
    end

    private def checked_time(at, previous)
      raise ArgumentError.new("Invalid playthrough timing") unless at && at >= previous
      at
    end
  end

  class UITrace
    # Keep the live control only while the pointer is captured.
    record Drag, entity : Entity, points : Array(UIPlaythrough::SliderPoint)
    property drag : Drag?
    property replay_index = 0
    property? replay_drag = false
    property? timed = false
    property recording : UIPlaythrough?
    property replay : UIPlaythrough?
    getter completed = 0
    getter failure : String?
    getter failed_id : String?
    getter? passed = false

    def stop_playthrough(reason, id = nil)
      @timed = false
      @failure = reason
      @failed_id = id
      @drag = nil
      @recording = @replay = nil
      pause unless paused?
    end

    def completed_step
      @replay_index = 0
      @completed += 1
      if @completed == @replay.try(&.steps.size)
        @timed = false
        @passed = true
        @replay = nil
        pause
      end
    end
  end

  class UICanvas
    # Some fields apply their binding only on blur. A sample of writes alone
    # cannot tell us when a user has started editing text.
    private def stop_recording_text
      if (trace = @trace) && trace.recording
        trace.stop_playthrough("Text edits cannot be recorded")
      end
    end

    private def begin_slider(frame, x, y)
      trace = @trace || return
      return unless trace.recording
      entity = frame.pointer_target(x, y) || return
      return unless entity[U::RangeControl]?
      trace.drag = UITrace::Drag.new(entity, [] of UIPlaythrough::SliderPoint)
    end

    private def record_position(frame, trace, drag)
      entity = drag.entity
      position = frame.slider_position(entity, *@cursor)
      return trace.stop_playthrough("Slider unavailable") unless position && entity[U::Interactive].state.pressed?
      return if drag.points.last?.try(&.position) == position
      return trace.stop_playthrough("Slider recording limit reached") if drag.points.size == UIPlaythrough::MAX_POINTS
      writes = trace.samples.last.changes.keys.sort!
      drag.points << UIPlaythrough::SliderPoint.new(position, entity[U::Amount].value, writes, trace.samples.last.at_ms)
    end

    private def route_move(frame, down = false)
      trace = @trace
      return if trace.try(&.replay)
      @router.move(*@cursor)
      @router.down if down
      layout(slider_move: !!trace.try(&.drag))
      if trace && (drag = trace.drag)
        record_position(frame, trace, drag)
      end
    end

    private def finish_slider(trace, drag)
      recording = trace.recording || return
      trace.drag = nil
      return trace.stop_playthrough("Recording limit reached") if recording.steps.size == UITrace::LIMIT
      target = U::DispatchTrace::Node.snapshot(drag.entity)
      id = target.name || target.test_id || return trace.stop_playthrough("Slider needs an ID")
      frame = @frame || return trace.stop_playthrough("Slider unavailable")
      sample = trace.samples.last
      clicked = sample.events.any?(&.kind.click?)
      recording.steps << UIPlaythrough::Step.new(id, target.test_id, sample.actions, sample.changes, UIPlaythrough.pages(frame), drag.points, clicked, sample.at_ms)
    end

    private def playback_target(trace, step)
      matches = @frame.try(&.accessibility.select do |node|
        if key = step.test_id
          node.test_id == key
        else
          node.entity[Garnet::Name]?.try(&.value) == step.id
        end
      end)
      unless matches && matches.size == 1
        reason = matches && !matches.empty? ? "Ambiguous target" : "Missing target"
        trace.stop_playthrough("#{reason} · #{step.selector}", step.id)
        return
      end
      matches.first
    end

    # Fast replay dispatches one event per refresh. Timed replay advances
    # the preview to each recorded deadline before routing the event. Limit
    # catch-up work so a slow frame still leaves the Stop button responsive.
    private MAX_REPLAY_EVENTS = 8

    def replay_step
      trace = @trace || return
      run = trace.replay || return
      return replay_event(trace, run.steps[trace.completed]) unless trace.timed?
      now = @preview_clock.call
      MAX_REPLAY_EVENTS.times do
        step = run.steps[trace.completed]
        at = step.event_ms(trace.replay_index)
        return trace.stop_playthrough("Missing event time", step.id) unless at
        return advance_to(now) if (now - trace.started).total_milliseconds < at
        advance_to(trace.started + at.milliseconds)
        replay_event(trace, step)
        break unless trace.replay
      end
    ensure
      release_failed_drag(trace) if trace
    end

    private def replay_event(trace, step)
      if key = step.key
        return replay_key(trace, step, key)
      end
      if scroll = step.scroll
        return replay_scroll(trace, step, scroll)
      end
      node = playback_target(trace, step) || return
      id = node.entity[Garnet::Name]?.try(&.value) || step.id
      if drop = step.drop
        return replay_drop(trace, step, node, id, drop)
      end
      if points = step.slider
        return replay_slider(trace, step, node, id, points)
      end
      replay_activation(trace, step, node, id)
    rescue error
      trace.stop_playthrough(error.message || "Replay failed", id)
    end

    private def replay_activation(trace, step, node, id)
      revision = trace.revision
      if node.entity[U::RichCaption]? && step.actions.size == 1
        # Declarative links emit their target as the action. Find it again
        # after reflow so the pointer follows the current text and icons.
        link = step.actions.first
        point = @frame.try(&.rich_link_point(node.entity, link))
        return trace.stop_playthrough("Link unavailable · #{link}", id) unless point
        @router.move(*point)
        @router.down
        @router.up
      else
        # A mouse press establishes the starting focus for later keys.
        @router.focus_entity(node.entity) if trace.replay.try(&.version.>=(5)) && node.enabled
        unless node.enabled && @router.activate(node.entity)
          return trace.stop_playthrough("Unavailable · #{step.selector}", id)
        end
      end
      layout
      check_activation(trace, step, id, revision)
    end

    private def release_failed_drag(trace)
      return if trace.replay || trace.replay_index.zero?
      trace.replay_index = 0
      return unless trace.replay_drag?
      trace.replay_drag = false
      @router.blur
      layout
    end

    private def replay_slider(trace, step, node, id, points)
      frame = @frame || return trace.stop_playthrough("No preview", id)
      entity = node.entity
      index = trace.replay_index
      unless point = points[index]?
        @router.up
        trace.replay_drag = false
        layout
        sample = trace.samples.last
        if sample.events.any?(&.kind.click?) != step.clicked?
          return trace.stop_playthrough("Slider release changed", id)
        end
        if reason = step.mismatch(sample, @frame || frame)
          return trace.stop_playthrough(reason, id)
        end
        return trace.completed_step
      end
      target = frame.slider_point(entity, *point.position)
      return trace.stop_playthrough("Slider unavailable", id) unless node.enabled && target
      if index.zero? && !frame.pointer_target(*target).same?(entity)
        return trace.stop_playthrough("Slider covered or clipped", id)
      end
      @router.move(*target)
      trace.replay_index += 1
      if index.zero?
        trace.replay_drag = true
        @router.down
      end
      layout(slider_move: true)
      check_slider(trace, entity, id, point)
    end

    private def check_slider(trace, entity, id, point)
      writes = trace.samples.last.changes.keys.sort!
      value = entity[U::Amount].value
      return trace.stop_playthrough("Slider lost capture", id) unless entity[U::Interactive].state.pressed?
      unless (value - point.value).abs <= 0.000001_f32 * {1_f32, point.value.abs}.max
        return trace.stop_playthrough("Slider mismatch · expected #{point.value}, got #{value}", id)
      end
      unless writes == point.writes
        key = (point.writes - writes).first? || (writes - point.writes).first?
        trace.stop_playthrough("Different slider binding · #{key}", id)
      end
    end

    private def check_activation(trace, step, id, revision)
      frame, sample = @frame, trace.samples.last?
      unless frame && sample && sample.sequence > revision && sample.events.any?(&.kind.click?)
        return trace.stop_playthrough("Activation missing · #{step.selector}", id)
      end
      if reason = step.mismatch(sample, frame)
        return trace.stop_playthrough(reason, id)
      end
      trace.completed_step
    end
  end

  class UIBuilder
    @playthrough_file : String?
    @playthrough_contents : String?
    @saved_playthrough : UIPlaythrough?

    private def new_playthrough
      UIPlaythrough.new(@active_reference.to_s, @component)
    end

    private def load_playthrough
      @saved_playthrough = @playthrough_contents = @playthrough_file = nil
      project = context.session.try(&.project) || return
      recording = new_playthrough
      path = @playthrough_file = recording.path(project.root)
      return unless File.exists?(path)
      contents = @playthrough_contents = File.read(path)
      @saved_playthrough = recording.load(contents)
    rescue error
      @playthrough_file = nil
      problem(error)
    end

    private def start_playthrough(replay : UIPlaythrough? = nil, *, timed = false)
      # Start from authored entry pages and freshly bound sample values.
      @mounted = @seen = nil
      refresh
      return unless @canvas.frame && @canvas.testing?
      toggle_trace
      trace = @canvas.trace || return
      if replay
        trace.replay = replay
        trace.timed = timed
      else
        trace.recording = new_playthrough
        @canvas.entity << U::RequestFocus.new
      end
    end

    private def save_playthrough(recording)
      path = @playthrough_file || return
      current = File.read(path) if File.exists?(path)
      raise ArgumentError.new("Playthrough changed on disk. Reopen Trace.") unless current == @playthrough_contents
      Dir.mkdir_p(File.dirname(path))
      Editor.write_atomic(path, &.puts(recording.to_pretty_json))
      @canvas.trace.try(&.recording=(nil))
      load_playthrough
      note("Playthrough saved")
    rescue error
      problem(error)
    end

    private def playthrough_controls(trace, root)
      if recording = trace.recording
        count = recording.steps.size
        line = H.row
        line << H.flex_label(context.font, "Recording · #{count}", size: 12_f32, color: H::ACCENT)
        line << button(@saved_playthrough ? "Replace" : "Save", "trace-save", false, :default, count > 0) { save_playthrough(recording) }
        line << button("Discard", "trace-discard") { trace.recording = nil; @seen = nil }
        @properties << line
        recording.steps.last(TRACE_ROWS).each do |step|
          label = step.slider ? "Slider · #{step.selector}" : step.selector
          step.drop.try { |drop| label = "#{drop.source} → #{step.selector}" }
          label = "Scroll · #{step.selector}" if step.scroll
          label = "#{step.key} · #{step.selector}" if step.key
          @properties << H.text_label(context.font, label, muted: true)
        end
        return true
      elsif replay = trace.replay
        if trace.timed?
          step = replay.steps[trace.completed]
          if at = step.event_ms(trace.replay_index)
            playthrough_result("Next at #{playthrough_time(at)} · #{step.selector}", H::MUTED, "ui-replay-next")
          end
        end
        @properties << button("Stop replay · #{trace.completed} / #{replay.steps.size}", "trace-stop") do
          trace.stop_playthrough("Replay stopped")
        end
        return true
      end
      playthrough_buttons
      playthrough_status(trace, root)
      false
    end

    private def playthrough_time(ms)
      ms < 1000 ? "#{ms} ms" : "#{(ms / 1000).round(3)} s"
    end

    private def playthrough_buttons
      line = H.row(wrap: true)
      line << H.icon_label_button(context.font, Icons::RECORD, "Record", icon_color: Color.hex(0xf57c73),
        test_id: "ui-trace-record", tooltip: "Record focus, activations, scrolling and slider drags from a fresh preview", enabled: !!@playthrough_file) { start_playthrough }
      if saved = @saved_playthrough
        line << H.icon_label_button(context.font, Icons::PLAY, "Replay · #{saved.steps.size}", icon_color: H::ACTIVE_GRN,
          test_id: "ui-trace-replay", tooltip: "Replay without waiting between inputs") { start_playthrough(saved) }
        if saved.version >= 3 && (duration = saved.steps.last.at_ms)
          line << button("Timed · #{playthrough_time(duration)}", "trace-timed", false, :default) { start_playthrough(saved, timed: true) }
        end
      end
      @properties << line
    end

    private def playthrough_status(trace, root)
      if failure = trace.failure
        message = trace.failed_id ? "Step #{trace.completed + 1} · #{failure}" : failure
        playthrough_result(message, Color.hex(0xf57c73), "ui-replay-failure")
        if (id = trace.failed_id) && (UIDocument.find(root, id) || UIDocument.find(root, id.split('/').first))
          @properties << H.icon_label_button(context.font, Icons::FIT_SEL, "Show #{id}", variant: :quiet,
            icon_color: H::ACCENT, test_id: "ui-replay-show") { reveal_trace(id) }
        end
      elsif trace.passed?
        playthrough_result("Passed · #{trace.completed} #{trace.completed == 1 ? "step" : "steps"}", H::ACTIVE_GRN, "ui-replay-pass")
      end
    end

    private def playthrough_result(message, color, key)
      group = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 7_f32, min_width: 0_f32, shrink: 0_f32)))
      group << U::BoxStyle.new(fill: H::INPUT_BG, left: U::Border.new(2_f32, color), radius: 3_f32)
      group << U::Semantics.new(:status, message, test_id: key)
      group << U::Widgets.label(U::Label.new(message, context.font, 12_f32, color))
      @properties << group
    end
  end
end

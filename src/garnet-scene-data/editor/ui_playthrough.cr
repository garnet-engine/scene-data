require "digest/sha256"

module Garnet::Editor
  # Only semantic activations and their observable effects cross sessions.
  # A coordinate, localized caption or live entity would tie a run to one layout.
  class UIPlaythrough
    include JSON::Serializable

    struct Step
      include JSON::Serializable

      getter id : String
      getter test_id : String?
      getter actions : Array(String)
      getter changes : Hash(String, String)
      getter pages : Hash(String, String)

      def initialize(@id, @test_id, @actions, @changes, @pages)
      end

      def selector
        @test_id || @id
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
    getter version = 1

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

    def capture(sample, frame) : String?
      clicks = sample.events.select(&.kind.click?)
      return if clicks.empty? && sample.actions.empty? && sample.changes.empty?
      return "Only control activations can be recorded" unless clicks.size == 1
      return "Recording limit reached" if @steps.size == UITrace::LIMIT
      event = clicks.first
      return "Control handler failed" if event.failed
      target = event.path.last
      return "Control needs an ID" unless id = target.name || target.test_id
      @steps << Step.new(id, target.test_id, sample.actions, sample.changes, UIPlaythrough.pages(frame))
      nil
    end

    def path(root)
      key = Digest::SHA256.hexdigest({@screen, @component}.to_json)
      File.join(root, ".garnet", "ui-playthroughs", "#{key}.json")
    end

    def load(contents : String)
      stored = UIPlaythrough.from_json(contents)
      unless stored.version == @version && stored.screen == @screen && stored.component == @component &&
             stored.steps.size.in?(1..UITrace::LIMIT)
        raise ArgumentError.new("Invalid playthrough for this screen")
      end
      stored
    end
  end

  class UITrace
    property recording : UIPlaythrough?
    property replay : UIPlaythrough?
    getter completed = 0
    getter failure : String?
    getter failed_id : String?
    getter? passed = false

    def stop_playthrough(reason, id = nil)
      @failure = reason
      @failed_id = id
      @recording = @replay = nil
      pause unless paused?
    end

    def completed_step
      @completed += 1
      if @completed == @replay.try(&.steps.size)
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

    # Advance at most once per editor refresh. Resolve against the new frame
    # after every activation, including navigation and modal transitions.
    def replay_step
      trace = @trace || return
      run = trace.replay || return
      step = run.steps[trace.completed]
      node = playback_target(trace, step) || return
      id = node.entity[Garnet::Name]?.try(&.value) || step.id
      revision = trace.revision
      unless node.enabled && @router.activate(node.entity)
        return trace.stop_playthrough("Unavailable · #{step.selector}", id)
      end
      layout
      check_activation(trace, step, id, revision)
    rescue error
      trace.try(&.stop_playthrough(error.message || "Replay failed", id))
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

    private def start_playthrough(replay : UIPlaythrough? = nil)
      # Start from authored entry pages and freshly bound sample values.
      @mounted = @seen = nil
      refresh
      return unless @canvas.frame && @canvas.testing?
      toggle_trace
      trace = @canvas.trace || return
      if replay
        trace.replay = replay
      else
        trace.recording = new_playthrough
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
          @properties << H.text_label(context.font, step.selector, muted: true)
        end
        return true
      elsif replay = trace.replay
        @properties << button("Stop replay · #{trace.completed} / #{replay.steps.size}", "trace-stop") do
          trace.stop_playthrough("Replay stopped")
        end
        return true
      end
      line = H.row
      line << H.icon_label_button(context.font, Icons::RECORD, "Record", icon_color: Color.hex(0xf57c73),
        test_id: "ui-trace-record", tooltip: "Record activations from a fresh preview", enabled: !!@playthrough_file) { start_playthrough }
      if saved = @saved_playthrough
        line << H.icon_label_button(context.font, Icons::PLAY, "Replay · #{saved.steps.size}", icon_color: H::ACTIVE_GRN,
          test_id: "ui-trace-replay", tooltip: "Replay on this device and language") { start_playthrough(saved) }
      end
      @properties << line
      playthrough_status(trace, root)
      false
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

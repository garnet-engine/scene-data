module Garnet::Editor
  # One sample describes the dispatches and writes since the previous
  # preview layout. The layout cost belongs to the root, never to a listener.
  class UITrace
    private alias U = Garnet::UI
    # Bound the cost of keeping history when a screen contains thousands
    # of nodes. Totals include every widget, including anonymous wrappers.
    record Costs, sync : Time::Span, solve : Time::Span, paint : Time::Span,
      recorded : Int32, cached : Int32, widgets : Array(U::LayoutTrace::Entry) do
      LIMIT = 8

      def self.capture(profile : U::LayoutTrace)
        entries = profile.entries
        recorded = entries.count(&.picture.recorded?)
        cached = entries.count(&.picture.cached?)
        entries.select! { |item| item.node.name || item.node.test_id }
        entries.sort_by! { |item| -item.total.total_nanoseconds }
        new(profile.sync, profile.solve, profile.paint, recorded, cached, entries.first(LIMIT))
      end
    end

    record Sample, sequence : UInt64, events : Array(U::DispatchTrace::Entry),
      actions : Array(String), changes : Hash(String, String), focus : String?,
      duration : Time::Span, stats : Layout::TreeStats, costs : Costs

    LIMIT = 64
    @profile = U::LayoutTrace.new
    getter dispatch = U::DispatchTrace.new(LIMIT)
    getter samples = Deque(Sample).new
    getter revision = 0_u64
    @actions = [] of String
    @changes = {} of String => String
    @last = 0_u64

    def paused?
      @dispatch.paused?
    end

    def pause
      @dispatch.paused = !paused?
      @revision &+= 1
    end

    def clear
      @failure = @failed_id = nil
      @passed = false
      @dispatch.clear
      @last = @dispatch.revision
      @actions.clear
      @changes.clear
      @samples.clear
      @revision &+= 1
    end

    def command(name)
      @actions << name unless paused?
    end

    def changed(key, value)
      return if paused?
      @changes[key] = value
    end

    def pending_profile : U::LayoutTrace?
      return if paused? || (@last == @dispatch.revision && @changes.empty? && @actions.empty?)
      @profile
    end

    def record(duration, stats, focus, frame)
      profile = pending_profile || return
      events = @dispatch.entries.select { |entry| entry.sequence > @last }
      @last = @dispatch.revision
      @revision &+= 1
      @samples.shift if @samples.size == LIMIT
      @samples << Sample.new(@revision, events, @actions, @changes, focus, duration, stats, Costs.capture(profile))
      @actions = [] of String
      @changes = {} of String => String
      if reason = @recording.try(&.capture(@samples.last, frame))
        stop_playthrough(reason)
      end
    end
  end

  class UICanvas
    getter trace : UITrace?

    def toggle_trace
      return unless testing?
      @trace = @trace ? nil : UITrace.new
      @router.trace = @trace.try(&.dispatch)
      @preview_data.try(&.trace=(@trace))
    end

    private def preview_command(id) : Nil
      @action = id
      @trace.try(&.command(id))
    end
  end

  class UIBuilder
    @trace_sample : UInt64?
    @trace_page = 0
    @trace_costs = false
    TRACE_ROWS = 6

    private def toggle_trace
      unless @canvas.testing?
        @flow_open = false
        @canvas.toggle_test
        refresh
      end
      @canvas.toggle_trace
      load_playthrough if @canvas.trace
      @trace_costs = false
      @trace_sample = nil
      @trace_page = 0
      @seen = nil
    end

    private def trace_inspector(trace, root, data)
      heading(@properties, "Input trace")
      return if playthrough_controls(trace, root)
      controls = H.row(wrap: true)
      controls << button(trace.paused? ? "Resume" : "Pause", "trace-pause", trace.paused?) do
        trace.pause
        @trace_sample = nil unless trace.paused?
        @trace_page = 0
      end
      controls << button("Clear", "trace-clear") { trace.clear; @trace_page = 0; @trace_sample = nil }
      controls << button("Close", "trace-close") { toggle_trace }
      @properties << controls
      if trace.samples.empty?
        @properties << H.text_label(context.font, "Use the preview to record input.", muted: true)
        return
      end
      trace_history(trace)
      sample = trace.samples.find { |entry| entry.sequence == @trace_sample } || trace.samples.last
      trace_summary(sample)
      tabs = H.row
      tabs << trace_tab("Events", "trace-events", false)
      tabs << trace_tab("Widget costs", "trace-costs", true)
      @properties << tabs
      if @trace_costs
        trace_widget_costs(sample.costs, root)
      else
        sample.events.each { |event| trace_event(event, root) }
      end
      if node = UIDocument.find(root, @selected)
        section("Inspect") { inspect_layout(node, data) }
      end
    end

    private def trace_tab(title, key, costs)
      active = @trace_costs == costs
      tab = button(title, key, active) { @trace_costs = costs; @seen = nil }
      tab << U::BoxStyle.new(fill: H::INPUT_BG, radius: 3_f32) if active
      tab
    end

    private def trace_history(trace)
      newest = trace.samples.size - 1 - @trace_page * TRACE_ROWS
      line = H.row
      line << button("‹", "trace-newer", enabled: @trace_page > 0) { @trace_page -= 1; @seen = nil }
      count = trace.samples.size
      line << H.flex_label(context.font, count == 1 ? "1 sample" : "#{count} samples", color: H::MUTED)
      line << button("›", "trace-older", enabled: newest >= TRACE_ROWS) { @trace_page += 1; trace.pause unless trace.paused?; @seen = nil }
      @properties << line
      TRACE_ROWS.times do |index|
        break if index > newest
        sample = trace.samples[newest - index]
        event = sample.events.find(&.kind.click?) || sample.events.last?
        label = event.try(&.kind.to_s) || "Change"
        target = event.try(&.path.last.name) || event.try(&.path.last.test_id) || sample.changes.keys.first? || sample.actions.first?
        @properties << button("##{sample.sequence}  #{label}  ·  #{target}", "trace-sample:#{sample.sequence}",
          sample.sequence == (@trace_sample || trace.samples.last.sequence)) do
          trace.pause unless trace.paused?
          @trace_sample = sample.sequence
          @seen = nil
        end
      end
    end

    private def trace_summary(sample)
      stats = sample.stats
      heading(@properties, "Preview layout  ·  #{sample.duration.total_milliseconds.round(2)} ms")
      @properties << H.text_label(context.font, "#{stats.total_nodes} nodes  ·  #{stats.nodes_updated} updated  ·  #{stats.nodes_reused} reused", muted: true, size: 12_f32)
      @properties << H.text_label(context.font, "Focus   #{sample.focus || "None"}", muted: true)
      sample.actions.each { |name| @properties << H.text_label(context.font, "Action   #{name}", color: H::ACCENT) }
      sample.changes.each do |key, value|
        @properties << H.text_label(context.font, "#{key}   #{value}", color: H::ACTIVE_GRN)
        @canvas.preview_data.try(&.consumers[key]?).try(&.each do |id|
          @properties << button("Show #{id}", "trace-binding:#{key}:#{id}") { reveal_trace(id) }
        end)
      end
    end

    private def trace_widget_costs(costs, root)
      heading(@properties, "CPU time  ·  µs")
      totals = H.row(gap: 13_f32, wrap: true)
      {"Sync" => costs.sync, "Solve" => costs.solve, "Paint" => costs.paint}.each do |label, duration|
        totals << H.text_label(context.font, "#{label}  #{duration.total_microseconds.round(1)}")
      end
      @properties << totals
      @properties << H.text_label(context.font, "#{costs.recorded} recorded  ·  #{costs.cached} cached", muted: true)
      return if costs.widgets.empty?
      heading(@properties, "Most expensive widgets")
      costs.widgets.each_with_index do |item, index|
        name = item.node.name || item.node.test_id || next
        id = UIDocument.find(root, name) ? name : name.split('/').first
        group = U::Widgets.panel(U::Style.new(layout: L::Style.new(min_width: 0, shrink: 0, padding: 6, gap: 2), clip: true))
        group << U::BoxStyle.new(fill: H::INPUT_BG, radius: 3_f32)
        line = H.row(gap: 8_f32)
        line << H.flex_label(context.font, name, size: 12_f32)
        line << H.text_label(context.font, "#{item.total.total_microseconds.round(1)} µs", color: H::ACCENT)
        line << H.action_button(context.font, "Show", variant: :quiet, enabled: !!UIDocument.find(root, id),
          tooltip: "Select #{name}", test_id: "ui-trace-widget:#{index}") { reveal_trace(id) }
        group << line
        details = H.row(gap: 10_f32, wrap: true)
        details << H.text_label(context.font, "Sync  #{item.sync.total_microseconds.round(1)}", size: 11_f32, muted: true)
        details << H.text_label(context.font, "Paint  #{item.paint.total_microseconds.round(1)}", size: 11_f32, muted: true)
        details << H.spacer
        details << H.text_label(context.font, item.picture.to_s, size: 11_f32, muted: true)
        group << details
        @properties << group
      end
    end

    private def trace_event(event, root)
      heading(@properties, "#{event.kind}  ·  #{event.duration.total_microseconds.round(1)} µs")
      path = H.row(wrap: true)
      event.path.each_with_index do |item, index|
        next unless name = item.name || item.test_id
        id = UIDocument.find(root, name) ? name : name.split('/').first
        path << button(name, "trace-node:#{event.sequence}:#{index}", index == event.path.size - 1,
          enabled: !!UIDocument.find(root, id)) { reveal_trace(id) }
      end
      @properties << path
      if test_id = event.path.last.test_id
        @properties << H.text_label(context.font, "Test ID   #{test_id}", muted: true)
      end
      if point = event.local_position
        @properties << H.text_label(context.font, "Local   #{point[0].round(1)}, #{point[1].round(1)}", muted: true)
      end
      event.handlers.each do |handler|
        line = H.row
        line << H.flex_label(context.font, "#{handler.phase}  ·  #{handler.node.name || handler.node.test_id || "Control"}", size: 12_f32)
        line << H.text_label(context.font, "#{handler.duration.total_microseconds.round(1)} µs", muted: true, size: 12_f32)
        @properties << line
      end
      @properties << H.text_label(context.font, "Propagation stopped", color: H::ACCENT) if event.stopped
      @properties << H.text_label(context.font, "Default prevented", color: H::ACCENT) if event.prevented
      @properties << H.text_label(context.font, "Listener failed", color: Color.hex(0xf57c73)) if event.failed
    end

    private def reveal_trace(id)
      select_node(id)
      @canvas.toggle_test
      @sections << "Inspect"
      @frame_trace = true
    end

    @frame_trace = false

    private def reveal_selection
      @canvas.reveal_page(@selected)
      @comparison.reveal_page(@selected)
      if @frame_trace
        @canvas.frame_selection
        @frame_trace = false
      end
    end
  end
end

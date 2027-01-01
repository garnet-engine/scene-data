require "./sound_scope_reference"

module Garnet::Editor
  # Keep the probe, never its voice. A stopped scope can still zoom into
  # the final frames without retaining decoders or the graph.
  class PatchScope
    WINDOWS = {5, 25, 100, 500}
    getter window = 25
    getter node : String?
    getter ports = [] of String
    getter port = "out"
    getter trace : Audio::PatchProbe?
    property? pinned = false
    property page : Int32?
    getter owner : String?
    @cursor : Int32?
    @offset : Int32?
    getter? show_spectrum = false
    getter spectrum_first : Int64?
    @spectrum : SoundAnalyzer::Spectrum?

    def select(id, ports, port = "out")
      return if id == @node && ports == @ports && port == @port
      @page = nil
      @node = id
      @owner = id.try(&.partition('.').first)
      @ports = ports
      @port = port
      clear_trace
    end

    def clear_trace
      @reference_trace = @comparison = nil
      @trace = nil
      @spectrum = @spectrum_first = nil
      @stamp = @view = nil
      clear_cursor
    end

    def sync(selection, routes)
      validate_reference(routes)
      id = @node
      if @pinned && id && (ports = routes[id]?) && ports.includes?(@port)
        self.select(id, ports, @port)
      else
        @pinned = false
        ports = routes[selection]? || [] of String
        self.select(selection, ports) unless @node == selection && @ports == ports
      end
    end

    def target
      id = @node || return
      return if @ports.empty?
      @port == "out" ? id : "#{id}.#{@port}"
    end

    def samples?(*, signal_only = false)
      trace = @trace || return false
      trace.size > 0 && !(signal_only && trace.event?)
    end

    def next_port
      return if @ports.size < 2
      self.select(@node, @ports, @ports[(@ports.index!(@port) + 1) % @ports.size])
    end

    def next_window
      @window = WINDOWS[(WINDOWS.index!(@window) + 1) % WINDOWS.size]
      center_cursor
    end

    def attach(source)
      return unless source
      unless name = target
        source.clear_probe if source.probe
        return
      end
      reference_name = reference unless reference == name
      return if @trace && source.probe == @trace && source.reference_probe.try(&.name) == reference_name
      clear_trace
      @trace = source.probe(name, capacity: Audio::SAMPLE_RATE // 2, reference: reference_name)
      @reference_trace = source.reference_probe
    end

    private def clear_cursor
      @cursor = @offset = nil
    end

    def toggle_freeze
      trace = @trace || return
      trace.paused = !trace.paused?
      @reference_trace.try(&.paused = trace.paused?)
      clear_cursor unless trace.paused?
    end

    # Cursor and offset are indices in the frozen ring. Report absolute
    # patch frames so the readout and trigger history have the same clock.
    def cursor
      trace = @trace || return
      index = @cursor || return
      left, right = trace[index]
      {frame: trace.first_frame + index, left: left, right: right}
    end

    private def center_cursor
      trace = @trace || return
      index = @cursor || return
      frames = {@window * trace.sample_rate // 1000, trace.size}.min
      @offset = (index - frames // 2).clamp(0, trace.size - frames)
    end

    private def inspect_index(trace, index)
      return unless 0 <= index < trace.size
      trace.paused = true
      @reference_trace.try(&.paused = true)
      @cursor = index
      visible = view || return
      center_cursor unless (trace.first_frame + index - visible.first).in?(0...visible.frames)
    end

    def scrub(fraction, *, reference = false)
      visible = view || return
      trace = @trace || return
      if reference
        ref = @reference_trace || return
        shared = comparison.try(&.view) || return
        relative = (fraction * visible.frames - (shared.first - visible.first)) / shared.frames
        index = scrub_index(ref, shared, relative)
        inspect_index(trace, (ref.first_frame + index - trace.first_frame).to_i)
      else
        inspect_index(trace, scrub_index(trace, visible, fraction))
      end
    end

    private def scrub_index(trace, visible, fraction)
      start = (visible.first - trace.first_frame).to_i
      x = fraction.clamp(0.0, 1.0)
      index = start + {(x * visible.frames).to_i, visible.frames - 1}.min
      if trace.event?
        # A single pulse may occupy only a fraction of the displayed bin.
        count = visible.columns.size
        bin = {(x * count).to_i, count - 1}.min
        range = (start + bin * visible.frames // count)...(start + (bin + 1) * visible.frames // count)
        index = range.find { |i| trace[i][0] > 0 } || index
      end
      index
    end

    def step(direction)
      trace = @trace || return
      index = (@cursor || (direction < 0 ? trace.size : -1)) + direction
      while 0 <= index < trace.size
        return inspect_index(trace, index) if !trace.event? || trace[index][0] > 0
        index += direction
      end
    end

    def peak
      visible = view || return
      trace = @trace || return
      start = (visible.first - trace.first_frame).to_i
      index = (start...(start + visible.frames)).max_by do |i|
        l, r = trace[i]
        {l.abs, r.abs}.max
      end
      inspect_index(trace, index)
    end

    # Reduce each column to both extrema. A one-frame impulse must remain
    # visible even when many frames share a single display pixel.
    record Column, low_l : Float64, high_l : Float64, low_r : Float64, high_r : Float64

    class View
      getter first : Int64
      getter frames : Int32
      getter columns = [] of Column
      getter low = 0.0
      getter high = 0.0
      getter last : Tuple(Float64, Float64)
      getter last_hit : Int64?
      getter hits = 0
      getter? event : Bool

      def initialize(trace, ms, start_index = nil, *, length = nil)
        @event = trace.event?
        @frames = length || {ms * trace.sample_rate // 1000, trace.size}.min
        offset = start_index || trace.size - @frames
        @first = trace.first_frame + offset
        @last = trace[offset + @frames - 1]
        @low = @high = @last[0]
        count = {192, @frames}.min
        count.times do |i|
          start = offset + i * @frames // count
          limit = offset + (i + 1) * @frames // count
          @columns << column(trace, start, limit)
        end
      end

      private def column(trace, start, limit)
        min_l, min_r = trace[start]
        max_l, max_r = min_l, min_r
        (start...limit).each do |i|
          l, r = trace[i]
          min_l = l if l < min_l
          max_l = l if l > max_l
          min_r = r if r < min_r
          max_r = r if r > max_r
          if @event && l > 0
            @hits += 1
            @last_hit = trace.first_frame + i
          end
        end
        @low = {@low, min_l, min_r}.min
        @high = {@high, max_l, max_r}.max
        Column.new(min_l, max_l, min_r, max_r)
      end

      def snapshot
        {first: first, frames: frames, event: event?, last: last, minimum: low, maximum: high, hits: hits, last_hit: last_hit}
      end

      def label
        if @event
          return @last_hit ? "#{@hits} hits  ·  last at frame #{@last_hit}" : "No hits in view"
        end
        "L #{@last[0].round(4)}   R #{@last[1].round(4)}   ·   #{@low.round(4)} to #{@high.round(4)}"
      end
    end

    @view : View?
    @stamp : Tuple(Int64, Int32, Int32, Int32?)?

    def view
      trace = @trace || return
      return if trace.size.zero?
      key = {trace.first_frame, trace.size, @window, @offset}
      if @stamp != key
        @comparison = nil
        @stamp = key
        @view = View.new(trace, @window, @offset)
      end
      @view
    end

    def signal_trace?
      !!@trace.try { |probe| !probe.event? }
    end

    def toggle_spectrum
      @show_spectrum = !@show_spectrum
      @spectrum = @spectrum_first = nil
    end

    # Follow the newest visible samples until the designer picks a frame.
    # Cache by absolute frame so a rolling, full ring still advances.
    def spectrum
      return unless @show_spectrum
      trace = @trace || return
      return if trace.event? || trace.sample_rate != Audio::SAMPLE_RATE
      visible = view || return
      count = {SoundAnalyzer::SIZE, visible.frames}.min
      last_start = visible.first + visible.frames - count
      first = if index = @cursor
                (trace.first_frame + index - count // 2).clamp(visible.first, last_start)
              else
                last_start
              end
      result = @spectrum ||= SoundAnalyzer::Spectrum.new
      if @spectrum_first != first || result.frames != count
        offset = (first - trace.first_frame).to_i
        result.update(count) { |i| trace[offset + i] }
        @spectrum_first = first
      end
      result
    end

    def status(source)
      return "inactive" unless target
      return "waiting" unless trace
      return "held" if !source || source.finished? || source.probe != trace
      trace.try(&.paused?) ? "frozen" : "live"
    end

    def snapshot(source)
      {node: node, port: port, ports: ports, target: target, pinned: pinned?, owner: owner,
       status: status(source), window_ms: window, paused: !!trace.try(&.paused?),
       sample_rate: trace.try(&.sample_rate), view: view.try(&.snapshot), cursor: cursor,
       reference: reference, comparison: comparison.try(&.snapshot), reference_cursor: reference_cursor,
       spectrum: spectrum.try(&.snapshot.merge({first: @spectrum_first}))}
    end
  end

  class SoundMode
    @patch_scope : PatchScope?

    private def setup_patch_scope(commands)
      setup_scope_comparison(commands)
      commands.register("sound.patch_scope", "Toggle scope for selected patch node", category: "Sound", mode: "sound",
        enabled: -> { current.try(&.kind) == "soundpatch" }) { toggle_patch_scope }
      commands.register("sound.patch_scope_pin", "Pin scope or follow patch selection", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try(&.target) }) { toggle_scope_pin }
      commands.register("sound.patch_scope_locate", "Frame monitored patch node", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try(&.target) }) { locate_scope_node }
      commands.register("sound.patch_scope_inside", "Browse signals inside scoped subpatch", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try { |scope| scope_instance?(scope) } }) { toggle_scope_browser }
      commands.register("sound.patch_scope_port", "Next patch scope output", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try { |scope| scope.ports.size > 1 } }) { next_scope_port }
      commands.register("sound.patch_scope_window", "Change patch scope time window", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope }) { next_scope_window }
      commands.register("sound.patch_scope_freeze", "Freeze or resume patch scope", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.monitored_patch.try(&.probe) }) { freeze_patch_scope }
      commands.register("sound.patch_scope_previous", "Previous patch scope sample or hit", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try(&.samples?) }) { step_patch_scope(-1) }
      commands.register("sound.patch_scope_next", "Next patch scope sample or hit", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try(&.samples?) }) { step_patch_scope(1) }
      commands.register("sound.patch_scope_peak", "Inspect highest sample peak in patch scope", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try(&.samples?(signal_only: true)) }) { peak_patch_scope }
      commands.register("sound.patch_scope_spectrum", "Toggle patch node spectrum", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try(&.signal_trace?) }) { toggle_patch_spectrum }
      commands.register("sound.patch_scope_clear_peaks", "Clear patch spectrum peaks and band selection", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try { |scope| scope.show_spectrum? && scope.signal_trace? } }) { clear_patch_spectrum }
    end

    private def toggle_patch_spectrum
      @patch_scope.try(&.toggle_spectrum)
      @seen = nil
    end

    private def clear_patch_spectrum
      @patch_scope.try(&.spectrum).try(&.clear_peaks)
    end

    private def toggle_patch_scope
      if @patch_scope
        @monitor.monitored_patch.try(&.clear_probe)
        @patch_scope = nil
      else
        @patch_scope = PatchScope.new
        sync_patch_scope
      end
      @seen = nil
    end

    private def sync_patch_scope
      scope = @patch_scope || return
      graph = @footprint || return
      scope.sync(@selected, graph.scope_ports)
      scope.attach(@monitor.monitored_patch)
    end

    def select_patch_probe(document : String, id : String, port = "out")
      file = current
      unless file && file.reference == document && file.kind == "soundpatch"
        raise ArgumentError.new("Select the requested document as the open patch first")
      end
      reset_audition(file)
      ports = @footprint.try(&.scope_ports[id]?)
      raise ArgumentError.new("Select an active patch node and output port") unless ports && ports.includes?(port)
      scope = @patch_scope ||= PatchScope.new
      scope.select(id, ports, port)
      scope.page = nil
      scope.pinned = true
      scope.attach(@monitor.monitored_patch)
      @seen = nil
      scope.snapshot(@monitor.monitored_patch)
    end

    private def toggle_scope_pin
      scope = @patch_scope || return
      scope.pinned = !scope.pinned?
      sync_patch_scope
      @seen = nil
    end

    private def locate_scope_node
      id = @patch_scope.try(&.owner) || return
      choose_item(id)
      @patch_editor.try(&.frame_selection)
    end

    private def scope_instance?(scope)
      !!@footprint.try(&.instances.has_key?(scope.owner))
    end

    private def toggle_scope_browser
      scope = @patch_scope || return
      scope.page = scope.page ? nil : 0
      @seen = nil
    end

    private def freeze_patch_scope
      @patch_scope.try(&.toggle_freeze)
      @seen = nil
    end

    private def step_patch_scope(direction)
      @patch_scope.try(&.step(direction))
      @seen = nil
    end

    private def peak_patch_scope
      @patch_scope.try(&.peak)
      @seen = nil
    end

    private def next_scope_port
      @patch_scope.try(&.next_port)
      sync_patch_scope
      @seen = nil
    end

    private def next_scope_window
      @patch_scope.try(&.next_window)
      @seen = nil
    end

    private def scope_routes(gui, scope)
      gui.row(gap: 4, wrap: true, align: :center, shrink: 0) do
        button(gui, scope.reference ? "Clear ref" : "Set reference", "patch-scope-reference", !!scope.reference) { toggle_scope_reference }
        button(gui, scope.pinned? ? "Unpin" : "Pin", "patch-scope-pin", scope.pinned?) { toggle_scope_pin }
        button(gui, "Locate", "patch-scope-locate") { locate_scope_node } if scope.pinned?
        if scope_instance?(scope)
          button(gui, "Inside", "patch-scope-inside", !!scope.page) { toggle_scope_browser }
        end
      end
      page = scope.page || return
      owner = scope.owner || return
      graph = @footprint || return
      prefix = "#{owner}."
      ids = graph.scope_ports.keys.select(&.starts_with?(prefix))
      ids.unshift(owner)
      last = (ids.size - 1) // 6
      page = {page, last}.min
      gui.row(gap: 4, wrap: true, align: :center, shrink: 0) do
        ids.skip(page * 6).first(6).each do |id|
          label = id == owner ? "Instance" : id.lchop(prefix)
          button(gui, label, "patch-scope-node:#{id}", scope.node == id) do
            select_patch_probe(@reference.to_s, id)
          end
        end
        if last > 0
          button(gui, "#{page + 1}/#{last + 1} ›", "patch-scope-page") do
            scope.page = (page + 1) % (last + 1)
            @seen = nil
          end
        end
      end
    end

    private def patch_scope_panel(gui, scope)
      gui.column(padding: 8, gap: 5, shrink: 0, box: CARD) do
        gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
          gui.label("Scope  ·  #{scope.node}", size: 13)
          gui.spacer
          if scope.ports.size > 1
            button(gui, "#{scope.port} ›", "patch-scope-port") { next_scope_port }
          end
          button(gui, "#{scope.window} ms", "patch-scope-window") { next_scope_window }
          if trace = @monitor.monitored_patch.try(&.probe)
            button(gui, trace.paused? ? "Resume" : "Freeze", "patch-scope-freeze", trace.paused?) { freeze_patch_scope }
          end
        end
        if scope.target
          scope_routes(gui, scope)
          panel = gui.panel(height: 84, shrink: 0, box: CARD)
          panel << U::Semantics.new(:slider, "Inspect signal at #{scope.target}", test_id: "sound-patch-trace")
          bind_patch_cursor(panel, scope)
          panel << U::ContentPaint.new { |canvas, width, height| paint_patch_scope(canvas, width, height, scope) }
          gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) do
            if view = scope.view
              "#{scope.status(@monitor.monitored_patch).capitalize}  ·  frames #{view.first}–#{view.first + view.frames - 1}"
            else
              "Waiting for samples"
            end
          end
          gui.label(size: 11, revision: -> { @monitor.revision }) do
            scope.view.try(&.label) || "Play or preview the patch to capture samples"
          end
          scope_reference_panel(gui, scope) if scope.reference
          if scope.trace
            patch_cursor_controls(gui, scope)
          elsif can_capture_hits?
            render_hits_button(gui)
          end
        else
          gui.label("Outside the active signal path", size: 11, color: MUTED)
          button(gui, "Clear reference", "patch-scope-reference") { toggle_scope_reference } if scope.reference
        end
      end
    end

    private def bind_patch_cursor(panel, scope, *, reference = false)
      panel << U::Interactive.new
      state = panel[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          next unless kind.pointer_down? || state.pressed?
          point = event.local_position || next
          scope.scrub(point[0] / event.target_width, reference: reference) if event.target_width > 0
        end
      end
      # Keep the captured panel mounted for the entire drag.
      state.on(:pointer_up) { |_| @seen = nil }
      state.on(:pointer_cancel) { |_| @seen = nil }
    end

    private def patch_cursor_controls(gui, scope)
      event = scope.trace.try(&.event?)
      unit = event ? "hit" : "sample"
      gui.row(gap: 4, wrap: true, align: :center, shrink: 0) do
        button(gui, "‹ #{unit.capitalize}", "patch-scope-previous") { step_patch_scope(-1) }
        button(gui, "#{unit.capitalize} ›", "patch-scope-next") { step_patch_scope(1) }
        if event
          capture_hit_actions(gui) if can_capture_hits?
        else
          button(gui, "Peak", "patch-scope-peak") { peak_patch_scope }
          button(gui, "Spectrum", "patch-scope-spectrum", scope.show_spectrum?) { toggle_patch_spectrum }
        end
      end
      gui.label(size: 11, color: SIGNAL) do
        if point = scope.cursor
          value = event ? (point[:left] > 0 ? "Hit" : "No hit") : "L #{point[:left].round(5)}   R #{point[:right].round(5)}"
          "Frame #{point[:frame]}  ·  #{value}"
        else
          "Drag on the trace to inspect a frame"
        end
      end
      patch_spectrum_panel(gui, scope) if scope.show_spectrum? && !event
    end

    private def patch_spectrum_panel(gui, scope)
      gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
        gui.label("L", size: 11, color: SIGNAL)
        gui.label("R", size: 11, color: PRIMARY)
        gui.label(size: 11, color: MUTED) do
          if (result = scope.spectrum) && (start = scope.spectrum_first)
            "Frames #{start}–#{start + result.frames - 1}"
          else
            "Waiting for samples"
          end
        end
        gui.spacer
        button(gui, "Clear peaks", "patch-scope-clear-peaks") { clear_patch_spectrum }
      end
      spectrum_plot(gui, "sound-patch-spectrum", "Inspect patch frequency band") { scope.spectrum }
      gui.label(size: 11) do
        if result = scope.spectrum
          spectrum_levels(result)
        else
          "Drag on the spectrum to inspect a band"
        end
      end
      gui.label(size: 11, color: MUTED) do
        phase = scope.spectrum.try(&.correlation).try(&.round(2).to_s) || "—"
        "Correlation  #{phase}"
      end
    end

    private def paint_patch_scope(canvas, width, height, scope, *, reference = false)
      return if width < 2 || height < 4
      quad(canvas, 0, height / 2, width, 1, ScopeDraw::GRID_LINE)
      current = scope.view || return
      other = scope.comparison.try(&.view)
      view = reference ? other : current
      return unless view
      pixels = width / current.frames
      if !reference && (analysis = scope.spectrum) && analysis.frames < current.frames && (start = scope.spectrum_first)
        quad(canvas, (start - current.first) * pixels, 0, analysis.frames * pixels, height, ScopeDraw::SELECT_FILL)
      end
      range = {1.0, current.low.abs, current.high.abs}.max
      range = {range, other.low.abs, other.high.abs}.max if other
      offset = (view.first - current.first) * pixels
      paint_scope_columns(canvas, view, offset, view.frames * pixels, height, range)
      if cursor = scope.cursor
        x = (cursor[:frame] - current.first + 0.5) * pixels
        quad(canvas, x.clamp(0, width - 1), 0, 1, height, THEME.color(:foreground))
      end
    end

    private def paint_scope_columns(canvas, view, offset, width, height, range)
      step = width / view.columns.size
      if view.event?
        view.columns.each_with_index do |column, i|
          quad(canvas, offset + i * step, 3, step, height - 6, PRIMARY) if column.high_l > 0
        end
      else
        scale = (height / 4 - 2) / range
        quad(canvas, offset, height / 4, width, 1, ScopeDraw::GRID_LINE)
        quad(canvas, offset, height * 0.75, width, 1, ScopeDraw::GRID_LINE)
        view.columns.each_with_index do |column, i|
          quad(canvas, offset + i * step, height / 4 - column.high_l * scale, step, 1 + (column.high_l - column.low_l) * scale, SIGNAL)
          quad(canvas, offset + i * step, height * 0.75 - column.high_r * scale, step, 1 + (column.high_r - column.low_r) * scale, PRIMARY)
        end
      end
    end
  end
end

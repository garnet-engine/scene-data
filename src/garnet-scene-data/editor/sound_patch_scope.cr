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

    def select(id, ports)
      return if id == @node && ports == @ports
      @node = id
      @ports = ports
      @port = "out"
      @trace = nil
    end

    def target
      id = @node || return
      return if @ports.empty?
      @port == "out" ? id : "#{id}.#{@port}"
    end

    def next_port
      return if @ports.size < 2
      @port = @ports[(@ports.index!(@port) + 1) % @ports.size]
      @trace = nil
    end

    def next_window
      @window = WINDOWS[(WINDOWS.index!(@window) + 1) % WINDOWS.size]
    end

    def attach(source)
      return unless source
      unless name = target
        source.clear_probe if source.probe
        return
      end
      return if @trace && source.probe == @trace
      @trace = source.probe(name, capacity: Audio::SAMPLE_RATE // 2)
      @stamp = nil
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

      def initialize(trace, ms)
        @event = trace.event?
        @frames = {ms * trace.sample_rate // 1000, trace.size}.min
        offset = trace.size - @frames
        @first = trace.first_frame + offset
        @last = trace[trace.size - 1]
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
    @stamp : Tuple(Int64, Int32, Int32)?

    def view
      trace = @trace || return
      return if trace.size.zero?
      key = {trace.first_frame, trace.size, @window}
      if @stamp != key
        @stamp = key
        @view = View.new(trace, @window)
      end
      @view
    end

    def status(source)
      return "inactive" unless target
      return "waiting" unless trace
      return "held" if !source || source.finished? || source.probe != trace
      trace.try(&.paused?) ? "frozen" : "live"
    end

    def snapshot(source)
      {node: node, port: port, ports: ports, status: status(source), window_ms: window, paused: !!trace.try(&.paused?),
       sample_rate: trace.try(&.sample_rate), view: view.try(&.snapshot)}
    end
  end

  class SoundMode
    @patch_scope : PatchScope?

    private def setup_patch_scope(commands)
      commands.register("sound.patch_scope", "Toggle scope for selected patch node", category: "Sound", mode: "sound",
        enabled: -> { current.try(&.kind) == "soundpatch" }) { toggle_patch_scope }
      commands.register("sound.patch_scope_port", "Next patch scope output", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try { |scope| scope.ports.size > 1 } }) { next_scope_port }
      commands.register("sound.patch_scope_window", "Change patch scope time window", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope }) { next_scope_window }
      commands.register("sound.patch_scope_freeze", "Freeze or resume patch scope", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.monitored_patch.try(&.probe) }) { freeze_patch_scope }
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
      scope.select(@selected, graph.scope_ports[@selected]? || [] of String)
      scope.attach(@monitor.monitored_patch)
    end

    private def freeze_patch_scope
      trace = @patch_scope.try(&.trace) || return
      trace.paused = !trace.paused?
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
          panel = gui.panel(height: 84, shrink: 0, box: CARD)
          panel << U::Semantics.new(:image, "Signal at #{scope.target}", test_id: "sound-patch-trace")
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
        else
          gui.label("Outside the active signal path", size: 11, color: MUTED)
        end
      end
    end

    private def paint_patch_scope(canvas, width, height, scope)
      return if width < 2 || height < 4
      quad(canvas, 0, height / 2, width, 1, ScopeDraw::GRID_LINE)
      view = scope.view || return
      step = width / view.columns.size
      if view.event?
        view.columns.each_with_index do |column, i|
          quad(canvas, i * step, 3, step, height - 6, PRIMARY) if column.high_l > 0
        end
      else
        scale = (height / 4 - 2) / {1.0, view.low.abs, view.high.abs}.max
        quad(canvas, 0, height / 4, width, 1, ScopeDraw::GRID_LINE)
        quad(canvas, 0, height * 0.75, width, 1, ScopeDraw::GRID_LINE)
        view.columns.each_with_index do |column, i|
          quad(canvas, i * step, height / 4 - column.high_l * scale, step, 1 + (column.high_l - column.low_l) * scale, SIGNAL)
          quad(canvas, i * step, height * 0.75 - column.high_r * scale, step, 1 + (column.high_r - column.low_r) * scale, PRIMARY)
        end
      end
    end
  end
end

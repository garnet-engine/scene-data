module Garnet::Editor
  # A copy owns only frame numbers. It cannot keep a voice, streamed clip
  # or Scope ring alive, and playback cannot move the copied hits.
  class PatchHitCapture
    getter frames = [] of Int64
    getter source : String
    getter document : String
    getter first : Int64
    getter limit : Int64
    getter origin : String

    def initialize(@document, @source, @first, @limit, @origin)
      raise ArgumentError.new("Passage starts beyond the render limit") if @first >= @limit
    end

    def read(trace, from)
      raise ArgumentError.new("Choose a trigger output") unless trace.event?
      start = {from, @first, trace.first_frame}.max
      stop = {@limit, trace.first_frame + trace.size}.min
      (start...stop).each do |frame|
        next unless trace[(frame - trace.first_frame).to_i][0] > 0
        if @frames.size >= Audio::PatchSource::MAX_HITS
          raise ArgumentError.new("More than #{Audio::PatchSource::MAX_HITS} hits · Select a shorter range")
        end
        @frames << frame
      end
    end

    def finish
      raise ArgumentError.new("No hits in this range") if @frames.empty?
      self
    end

    def snapshot(destination)
      {document: document, source: source, origin: origin, first: first, limit: limit, frames: frames, destination: destination}
    end
  end

  class PatchHitLane
    def merge_hits(incoming, limit)
      if message = @error
        raise ArgumentError.new(message)
      end
      unless incoming.all? { |frame| 0 <= frame < limit }
        raise ArgumentError.new("Hits exceed the render · Shift the start or extend the limit")
      end
      added = incoming.uniq - @frames
      return 0 if added.empty?
      if @frames.size + added.size > Audio::PatchSource::MAX_HITS
        raise ArgumentError.new("Too many hits for #{@name}")
      end
      edit(seconds((@frames + added).sort!), added.first)
      added.size
    end
  end

  class SoundMode
    @captured_hits : PatchHitCapture?
    @capturing_hits : Job?

    private def scoped_event
      name = @patch_scope.try(&.target) || return
      name if @footprint.try(&.event_targets.includes?(name))
    end

    private def can_capture_hits?
      !@patch_render_job && can_preview_patch? && !!scoped_event
    end

    private def capture_destination
      lanes = @footprint.try(&.lanes) || return
      lanes.find { |node| node.live_trigger? && node.id == @hit_trigger }.try(&.id) ||
        lanes.find(&.live_trigger?).try(&.id)
    end

    private def can_paste_hits?
      !!@captured_hits && !@patch_render_job && can_preview_patch? && !!capture_destination
    end

    private def setup_hit_capture(commands)
      commands.register("sound.copy_scope_hits", "Copy visible Scope hits", category: "Sound", mode: "sound",
        enabled: -> { can_capture_hits? && !!@patch_scope.try(&.view).try(&.hits.positive?) }) { copy_scope_hits }
      commands.register("sound.render_patch_hits", "Capture trigger hits from the patch passage or full draft", category: "Sound", mode: "sound",
        enabled: -> { can_capture_hits? }) { render_patch_hits }
      commands.register("sound.paste_patch_hits", "Merge captured hits at their original frames", category: "Sound", mode: "sound",
        enabled: -> { can_paste_hits? }) { paste_patch_hits }
      commands.register("sound.paste_patch_hits_at_in", "Merge captured hits starting at passage In", category: "Sound", mode: "sound",
        enabled: -> { can_paste_hits? && !!@patch_window }) { paste_patch_hits(at_in: true) }
      commands.register("sound.clear_captured_hits", "Dismiss captured patch hits", category: "Sound", mode: "sound",
        enabled: -> { !!@captured_hits }) { clear_captured_hits }
    end

    private def clear_captured_hits
      @flush_patch_inputs.try(&.call)
      @captured_hits = nil
      @seen = nil
    end

    private def copy_scope_hits
      reset_audition(current)
      return unless can_capture_hits?
      scope = @patch_scope || return
      trace = scope.trace || return
      visible = scope.view || return
      copy = PatchHitCapture.new(@reference.to_s, trace.name, visible.first, visible.first + visible.frames, "scope")
      copy.read(trace, visible.first)
      @flush_patch_inputs.try(&.call)
      @captured_hits = copy.finish
      @notice = ""
      @seen = nil
    rescue error
      problem(error)
    end

    private def render_patch_hits
      file = current || return
      reset_audition(file)
      return unless can_capture_hits?
      name = scoped_event || return
      @flush_patch_inputs.try(&.call)
      patch = Audio::SoundPatch.from_json(file.document.tree)
      settings = render_settings(patch, @patch_values, @stream_all, render_limit(patch), render_hits, @render_lanes)
      plan = patch_render_plan(file, patch, settings)
      window = @patch_window
      stamp = @signal_stamp
      job = context.jobs.submit("Capture hits · #{name}", category: "audio") do |progress|
        plan.capture_hits(progress, name, window)
      end
      @capturing_hits = job
      track_patch_render(job, false)
      job.on_success do |copy|
        next if job.cancel_requested? || @capturing_hits != job || !current.try(&.document.same?(file.document))
        reset_audition(file)
        @captured_hits = copy if stamp == @signal_stamp
      end
    rescue error
      problem(error)
    end

    private def paste_patch_hits(*, at_in = false)
      file = current || return
      reset_audition(file)
      return unless can_paste_hits?
      copy = @captured_hits || return
      id = capture_destination || return
      @flush_patch_inputs.try(&.call)
      @flush_patch_inputs = nil
      axis = patch_view_axis(file.reference)
      offset = at_in ? patch_window.first - copy.frames.first : 0_i64
      lane = @hit_lanes[id]? || PatchHitLane.new(id)
      count = lane.merge_hits(copy.frames.map { |frame| frame + offset }, axis.call)
      @hit_lanes[id] = lane
      select_patch_lane(file.reference, id)
      reveal_patch_frame(lane.selected) if count > 0
      @notice = count.zero? ? "All hits already present" : "Added #{count} to #{id}"
      @seen = nil
    rescue error
      problem(error)
    end

    private def capture_hit_actions(gui)
      button(gui, "Copy visible", "copy-scope-hits") { copy_scope_hits }
      render_hits_button(gui)
    end

    private def render_hits_button(gui)
      button(gui, @patch_window ? "Render passage hits" : "Render draft hits", "render-patch-hits") { render_patch_hits }
    end

    private def captured_hits_panel(gui, patch)
      copy = @captured_hits || return
      gui.column(padding: 8, gap: 5, shrink: 0, box: CARD) do
        gui.row(gap: 4, align: :center, wrap: true, shrink: 0) do
          gui.label("#{copy.source}  ·  #{copy.frames.size} hits", size: 12, color: SIGNAL)
          gui.spacer
          button(gui, "Dismiss", "clear-captured-hits") { clear_captured_hits }
        end
        view = PatchWindow.new(copy.first, copy.limit - 1)
        plot = gui.panel(height: 30, shrink: 0, box: CARD)
        plot << U::Semantics.new(:image, "Hits from #{copy.source} at frames #{copy.frames.join(", ")}", test_id: "sound-captured-hits")
        plot << U::ContentPaint.new do |canvas, width, height|
          next if width <= 12
          quad(canvas, 6, height - 6, width - 12, 1, MUTED)
          copy.frames.each do |frame|
            quad(canvas, view.x(frame, width) - 1, 5, 2, height - 10, SIGNAL)
          end
        end
        gui.label("From #{copy.document}", size: 11, color: MUTED) if copy.document != @reference
        gui.label("#{copy.origin.capitalize}  ·  frames #{view.first}–#{view.last}", size: 11, color: MUTED)
        if can_paste_hits?
          hit_paste_controls(gui, patch.program.select(&.live_trigger?).map(&.id))
        elsif !capture_destination
          gui.label("Connect a Trigger to paste hits", size: 11, color: MUTED)
        end
      end
    end

    private def hit_paste_controls(gui, ids)
      id = capture_destination || return
      gui.row(gap: 4, wrap: true, align: :center, shrink: 0) do
        gui.label("To", size: 11, color: MUTED)
        if ids.size > 1
          button(gui, "#{id} ›", "capture-destination") do
            @flush_patch_inputs.try(&.call)
            select_patch_lane(@reference.to_s, ids[(ids.index!(id) + 1) % ids.size])
          end
        else
          gui.label(id, size: 12)
        end
      end
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Paste in place", "paste-patch-hits", true) { paste_patch_hits }
        button(gui, "Start at In", "paste-patch-hits-at-in") { paste_patch_hits(at_in: true) } if @patch_window
      end
    end
  end
end

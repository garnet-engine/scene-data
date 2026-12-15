module Garnet::Editor
  class ProfilerMode
    # Only project-relative recordings can be looked up from chat. Never
    # substitute a different recording with a matching basename.
    private def recording_name(path : String) : String?
      root = context.project_root || return
      name = Path[File.expand_path(path)].relative_to?(root)
      name = Path[File.realpath(path)].relative_to?(File.realpath(root)) if !name || name.each_part.next == ".."
      name.to_posix.to_s if name && name.each_part.next != ".."
    rescue File::Error
      nil
    end

    private def span_reference : String?
      path = context.workspace.profile_session_path || return
      name = recording_name(path) || return
      scope = @selected_range.try { |range| "#{range[0]}-#{range[1]}" } || @timeline_frame.try(&.to_s) || "all"
      if index = @selected_gpu_pass_index
        pass = @timeline_canvas.gpu_passes.find(&.index.==(index)) || return
        ModeAttachment.link("profiler", [name, scope, "gpu", pass.name, index.to_s])
      elsif item = @selected_timeline_item
        ModeAttachment.link("profiler", [name, scope, item.lane_id, item.name, item.start_ms.to_s, item.group ? "group" : "span"])
      end
    end

    private def recording_path(name : String) : String?
      return unless name.ends_with?(".gprof")
      parts = name.split('/')
      full = context.project_root || return
      parts.each_with_index do |part, index|
        return if part.empty? || part.matches?(/[\\:]|[. ]\z/)
        if part.starts_with?('.')
          return unless index == 0 && part == ".garnet" && parts[1]?.in?("profiles", "build")
        end
        full = File.join(full, part)
        return if File.symlink?(full)
      end
      full if File.file?(full)
    end

    def reveal_reference(parts : Array(String)) : Bool
      return false unless parts.size.in?(1, 4, 5, 6)
      path = recording_path(parts.first) || return false
      workspace = context.workspace
      loaded = workspace.profile_session if workspace.profile_session_path == path
      session = loaded || Garnet::Profile::Session.read(path)
      # Resolve the exact rendered sample (including synthetic submission
      # and phase bars) before touching the current recording or selection.
      selection = resolve_sample(session, parts) if parts.size > 1
      return false unless parts.size == 1 || selection
      unless loaded
        workspace.use_profile_session(path, session)
        @closed_by_user = false
        reset_selection_for_new_session
      end
      if selection
        reveal_sample(parts, selection)
      end
      bump_ui
      true
    end

    private def reference_scope(session, scope)
      return session.frames if scope == "all"
      return unless scope.matches?(/\A\d+(?:-\d+)?\z/)
      first, _, last = scope.partition('-')
      lo = first.to_u32? || return
      hi = last.empty? ? lo : last.to_u32? || return
      frames = session.frames.select { |frame| lo <= frame.index <= hi }
      frames if frames.first?.try(&.index) == lo && frames.last?.try(&.index) == hi
    end

    private def resolve_sample(session, parts) : (P::TimelineSelection | P::GpuPassItem)?
      scope = reference_scope(session, parts[1]) || return
      index = representative_frame_index(session, scope) || return
      timeline = session.timeline(index) || return
      if parts[2] == "gpu"
        return if parts.size > 5
        passes = resolve_scope_gpu_passes(session, scope, timeline, index, context.workspace)
        matches = passes.select { |pass| pass.name == parts[3] && (!parts[4]? || parts[4] == pass.index.to_s) }
        return matches.first if matches.one?
        return
      end
      resolve_span(session, timeline, parts)
    end

    private def resolve_span(session, timeline, parts)
      lane, name = parts[2], parts[3]
      lanes = enrich_flamegraph_lanes(build_cpu_lanes(session, timeline), timeline)
      entries = lanes.find(&.id.==(lane)).try(&.spans) || return
      start = parts[4]?.try(&.to_f?)
      return if parts[4]? && !start
      matches = entries.select do |span|
        span.name == name && (!start || span.start_ms == start) && (!parts[5]? || parts[5] == (span.group ? "group" : "span"))
      end
      matches.first if matches.one?
    end

    private def reveal_sample(parts, selection)
      scope = parts[1]
      if scope == "all"
        select_range(nil)
      elsif scope.includes?('-')
        first, last = scope.split('-')
        select_range({first.to_u32, last.to_u32})
      else
        select_frame(scope.to_u32)
      end
      @frame_strip.reset_view
      @timeline_canvas.zoom_fit
      @collapsed_lanes.delete(parts[2])
      select_tab(:summary)
      select_lane(parts[2])
      detail_scroll_position.offset = 0_f32
      if selection.is_a?(P::GpuPassItem)
        inspect_gpu_pass(selection.index)
      else
        select_timeline_item(selection)
      end
      refresh
      @timeline_scroll_slot.try { |scroll| scroll[U::Scroll].position.offset = @timeline_canvas.selection_offset }
    end
  end
end

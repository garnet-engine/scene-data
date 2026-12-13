require "./profiler_canvases"

module Garnet::Editor::Profiler
  # A single node in the expandable CPU call tree:
  # `Execution Context -> Phase -> System -> Nested Profile.measure -> Callers`.
  class CpuTreeNode
    getter id : String
    getter label : String
    getter badge : String
    getter detail : String?
    getter color : Garnet::Color
    getter total_ms : Float64
    getter self_ms : Float64
    getter share : Float64
    getter calls : Int32
    getter selection : TimelineSelection?
    getter children : Array(CpuTreeNode)
    getter? default_expanded : Bool

    def initialize(
      @id : String,
      @label : String,
      @badge : String,
      @color : Garnet::Color,
      @total_ms : Float64,
      @self_ms : Float64,
      @share : Float64,
      @calls : Int32 = 1,
      @detail : String? = nil,
      @selection : TimelineSelection? = nil,
      @children : Array(CpuTreeNode) = [] of CpuTreeNode,
      @default_expanded : Bool = false,
    )
    end

    def expandable? : Bool
      !@children.empty?
    end
  end

  # Builds the expandable CPU execution tree from a frame's CPU lanes, nested
  # `Profile.measure` spans, and captured caller stacks on spans & markers.
  module CpuTree
    private class SpanNest
      getter span : TimelineSelection
      getter children = [] of SpanNest

      def initialize(@span : TimelineSelection)
      end
    end

    private class CallerBucket
      getter frame : String
      property total_ms : Float64 = 0.0
      property calls : Int32 = 0
      getter children = {} of String => CallerBucket

      def initialize(@frame : String)
      end
    end

    # Constructs the ordered list of root CPU context nodes (plus any `Markers`
    # with captured call stacks) for *timeline*.
    def self.build(
      timeline : Garnet::Profile::Timeline,
      frame_sample : Garnet::Profile::FrameSample?,
      lanes : Array(RenderedLane),
      cpu_base_ms : Float64,
    ) : Array(CpuTreeNode)
      pass_map = timeline.passes.to_h { |pass| {pass.name, pass} }
      roots = [] of CpuTreeNode
      active_lanes = lanes.reject { |lane| lane.kind == :phase || lane.spans.empty? }
      sorted_lanes = active_lanes.sort_by { |lane| -lane.spans.select(&.depth.==(0)).sum(&.milliseconds) }

      sorted_lanes.each_with_index do |lane, lane_idx|
        node = build_lane_node(lane, lane_idx == 0, frame_sample, pass_map, cpu_base_ms)
        roots << node if node
      end

      if marker_node = build_markers_node(timeline.markers)
        roots << marker_node
      end
      roots
    end

    # Builds an aggregated CPU tree averaged per frame across *frames* (either
    # the full profile or a narrowed range on the Frame Strip), preserving
    # execution contexts, phases, spans, and merged caller stack trees.
    def self.build_range(
      session : Garnet::Profile::Session,
      frames : Array(Garnet::Profile::FrameSample),
      cpu_base_ms : Float64,
    ) : Array(CpuTreeNode)
      return [] of CpuTreeNode if frames.empty?
      frame_set = frames.map(&.index).to_set
      count = frames.size.to_f64

      roots = build_range_system_contexts(session, frame_set, count, cpu_base_ms)
      if render_node = build_range_render_context(session, frame_set, count, cpu_base_ms)
        roots << render_node unless roots.any? { |node| node.id == "ctx:#{RENDER_LANE}" }
      end
      if gc_node = build_range_gc_context(session, frames, frame_set, count, cpu_base_ms)
        roots << gc_node
      end
      roots.sort_by! { |node| -node.total_ms }
      if marker_node = build_range_markers_node(session, frame_set)
        roots << marker_node
      end
      roots
    end

    private def self.build_range_system_contexts(
      session : Garnet::Profile::Session,
      frame_set : Set(UInt32),
      frame_count : Float64,
      cpu_base_ms : Float64,
    ) : Array(CpuTreeNode)
      by_lane = {} of Int32 => Array(Garnet::Profile::SystemSample)
      session.systems.each do |sample|
        next unless frame_set.includes?(sample.frame)
        (by_lane[sample.lane.to_i32] ||= [] of Garnet::Profile::SystemSample) << sample
      end
      ordered = by_lane.to_a.sort_by! { |(_, samples)| -samples.sum(&.duration_ns) }
      ordered.map_with_index do |(lane_id, samples), idx|
        build_range_lane_node(session, lane_id, samples, idx == 0, frame_count, cpu_base_ms)
      end
    end

    private def self.build_range_lane_node(
      session : Garnet::Profile::Session,
      lane_id : Int32,
      samples : Array(Garnet::Profile::SystemSample),
      is_hottest : Bool,
      frame_count : Float64,
      cpu_base_ms : Float64,
    ) : CpuTreeNode
      kind = range_lane_kind(lane_id)
      label = range_lane_label(lane_id)
      avg_ms = (samples.sum(&.duration_ns) / 1e6) / frame_count
      by_phase = samples.group_by { |sample| Garnet::Profile.phase_name(sample.phase) }
      group_by_phase = kind == :cpu || (by_phase.size > 1 && kind != :render)
      children = if group_by_phase
                   ordered_phases = by_phase.to_a.sort_by! { |(_, items)| -items.sum(&.duration_ns) }
                   ordered_phases.map_with_index do |(phase, items), phase_idx|
                     phase_avg = (items.sum(&.duration_ns) / 1e6) / frame_count
                     phase_id = "ctx:#{lane_id}/phase:#{phase}"
                     span_nodes = build_range_span_nodes(session, phase_id, kind, label, items, frame_count, cpu_base_ms)
                     CpuTreeNode.new(
                       id: phase_id, label: phase, badge: "Phase", color: CanvasDraw.phase_color(phase),
                       total_ms: phase_avg, self_ms: phase_avg, share: (phase_avg / cpu_base_ms).clamp(0.0, 1.0),
                       calls: items.sum(&.runs.to_i32), detail: "#{span_nodes.size} spans · avg/f",
                       children: span_nodes, default_expanded: is_hottest && phase_idx == 0,
                     )
                   end
                 else
                   build_range_span_nodes(session, "ctx:#{lane_id}", kind, label, samples, frame_count, cpu_base_ms)
                 end
      CpuTreeNode.new(
        id: "ctx:#{lane_id}", label: label, badge: "Context", color: lane_color(kind),
        total_ms: avg_ms, self_ms: avg_ms, share: (avg_ms / cpu_base_ms).clamp(0.0, 1.0),
        calls: samples.size, detail: "avg/f across #{frame_count.to_i}f",
        children: children, default_expanded: is_hottest,
      )
    end

    private def self.build_range_span_nodes(
      session : Garnet::Profile::Session,
      parent_id : String,
      kind : Symbol,
      lane_label : String,
      samples : Array(Garnet::Profile::SystemSample),
      frame_count : Float64,
      cpu_base_ms : Float64,
    ) : Array(CpuTreeNode)
      grouped = samples.group_by(&.name)
      nodes = grouped.map do |name_idx, items|
        name = session.name(name_idx)
        phase = Garnet::Profile.phase_name(items.first.phase)
        avg_ms = (items.sum(&.duration_ns) / 1e6) / frame_count
        avg_alloc_kb = (items.sum(&.allocated_bytes) / 1024.0) / frame_count
        runs = items.sum(&.runs.to_i32)
        node_id = "#{parent_id}/span:#{name}"
        stacks = items.compact_map do |item|
          frames = session.stack_frames(item.stack_id)
          frames.empty? ? nil : {frames, (item.duration_ns / 1e6) / frame_count, item.runs.to_i32}
        end
        callers = stacks.empty? ? [] of CpuTreeNode : build_caller_nodes(node_id, stacks, avg_ms, wrap_folder: false)
        detail = range_detail(runs, avg_alloc_kb, stacks)
        color = kind == :render ? CanvasDraw::CYAN : (kind == :editor ? CanvasDraw::AMBER : CanvasDraw.phase_color(phase))
        badge = phase == "user" ? "Profile.measure" : (kind == :render ? "Render CPU" : (kind == :editor ? "Editor Host" : lane_label))
        CpuTreeNode.new(
          id: node_id, label: name, badge: badge, color: color,
          total_ms: avg_ms, self_ms: avg_ms, share: (avg_ms / cpu_base_ms).clamp(0.0, 1.0),
          calls: runs, detail: detail, children: callers, default_expanded: false,
        )
      end
      nodes.sort_by! { |node| -node.total_ms }
      significant = nodes.select { |node| node.total_ms >= 0.005 || !node.children.empty? }
      significant.empty? ? nodes : significant
    end

    private def self.range_detail(runs, avg_alloc_kb, stacks) : String
      detail_parts = ["#{runs}x"]
      detail_parts << "+#{avg_alloc_kb.round(1)} KB/f" if avg_alloc_kb >= 1.0
      detail_parts << "#{stacks.size} #{stacks.size == 1 ? "stack" : "stacks"}" unless stacks.empty?
      detail_parts.join(" · ")
    end

    private def self.build_range_render_context(
      session : Garnet::Profile::Session,
      frame_set : Set(UInt32),
      frame_count : Float64,
      cpu_base_ms : Float64,
    ) : CpuTreeNode?
      passes = session.passes.select { |pass| frame_set.includes?(pass.frame) && pass.cpu_ns > 0 }
      return if passes.empty?
      total_avg = (passes.sum(&.cpu_ns) / 1e6) / frame_count
      children = passes.group_by(&.name).map do |name_idx, items|
        name = session.name(name_idx)
        avg_ms = (items.sum(&.cpu_ns) / 1e6) / frame_count
        avg_draws = (items.sum(&.draws) / frame_count).round(0).to_i
        CpuTreeNode.new(
          id: "ctx:#{RENDER_LANE}/span:render.#{name}", label: "render.#{name}", badge: "Render CPU",
          color: CanvasDraw::CYAN, total_ms: avg_ms, self_ms: avg_ms,
          share: (avg_ms / cpu_base_ms).clamp(0.0, 1.0), calls: items.size,
          detail: avg_draws > 0 ? "~#{avg_draws}d/f" : nil,
        )
      end.sort_by! { |node| -node.total_ms }
      CpuTreeNode.new(
        id: "ctx:#{RENDER_LANE}", label: "Render (CPU)", badge: "Context", color: CanvasDraw::CYAN,
        total_ms: total_avg, self_ms: total_avg, share: (total_avg / cpu_base_ms).clamp(0.0, 1.0),
        calls: passes.size, detail: "avg/f command submit", children: children, default_expanded: false,
      )
    end

    private def self.build_range_gc_context(
      session : Garnet::Profile::Session,
      frames : Array(Garnet::Profile::FrameSample),
      frame_set : Set(UInt32),
      frame_count : Float64,
      cpu_base_ms : Float64,
    ) : CpuTreeNode?
      pauses = session.gc_pauses.select { |pause| frame_set.includes?(pause.frame) }
      return if pauses.empty?
      total_gc_ms = pauses.sum(&.duration_ns) / 1e6
      avg_gc_ms = total_gc_ms / frame_count
      avg_alloc_kb = (frames.sum(&.allocated_bytes) / frame_count / 1024.0).round(0).to_i
      CpuTreeNode.new(
        id: "ctx:-1", label: "GC Pause", badge: "Context", color: CanvasDraw::MAGENTA,
        total_ms: avg_gc_ms, self_ms: avg_gc_ms, share: (avg_gc_ms / cpu_base_ms).clamp(0.0, 1.0),
        calls: pauses.size, detail: "#{pauses.size} STW (#{CanvasDraw.format_ms(total_gc_ms)} total · +#{avg_alloc_kb} KB/f)",
        default_expanded: false,
      )
    end

    private def self.build_range_markers_node(
      session : Garnet::Profile::Session,
      frame_set : Set(UInt32),
    ) : CpuTreeNode?
      with_stacks = session.markers.select { |marker| frame_set.includes?(marker.frame) && marker.stack_id != Garnet::Profile::NO_STACK }
      return if with_stacks.empty?
      marker_spans = with_stacks.map do |marker|
        Garnet::Profile::TimelineSpan.new(session.name(marker.name), "marker", 0.0, 0.0, 1, session.stack_frames(marker.stack_id))
      end
      build_markers_node(marker_spans)
    end

    private def self.range_lane_kind(lane_id : Int32) : Symbol
      return :gc if lane_id == -1
      return :render if lane_id == RENDER_LANE
      return :editor if lane_id == EDITOR_LANE
      return :worker if lane_id > 0
      :cpu
    end

    private def self.range_lane_label(lane_id : Int32) : String
      return "GC Pause" if lane_id == -1
      return "World" if lane_id == 0
      return "Render (CPU)" if lane_id == RENDER_LANE
      return "Editor (Host/UI)" if lane_id == EDITOR_LANE
      "Job Worker #{lane_id - 1}"
    end

    # Returns the ancestor node IDs leading to *selection* so selecting a span
    # on the timeline can auto-expand its branch in the tree.
    def self.ancestor_ids_for(roots : Array(CpuTreeNode), selection : TimelineSelection) : Array(String)
      path = [] of String
      roots.each do |root|
        return path if find_path(root, selection, path)
      end
      [] of String
    end

    private def self.find_path(node : CpuTreeNode, target : TimelineSelection, path : Array(String)) : Bool
      if node.selection == target
        return true
      end
      path << node.id
      node.children.each do |child|
        return true if find_path(child, target, path)
      end
      path.pop
      false
    end

    private def self.build_lane_node(
      lane : RenderedLane,
      is_hottest : Bool,
      frame_sample : Garnet::Profile::FrameSample?,
      pass_map : Hash(String, Garnet::Profile::TimelinePass),
      cpu_base_ms : Float64,
    ) : CpuTreeNode?
      nested_roots = nest_lane_spans(lane.spans)
      return if nested_roots.empty?

      total_ms = nested_roots.sum(&.span.milliseconds)
      share = (total_ms / cpu_base_ms).clamp(0.0, 1.0)
      phases = nested_roots.map(&.span.phase).uniq!
      group_by_phase = lane.kind == :cpu || (phases.size > 1 && lane.kind != :gc && lane.kind != :render)
      children = if group_by_phase
                   build_phase_groups(lane, nested_roots, is_hottest, pass_map, cpu_base_ms)
                 else
                   build_span_group_nodes(lane, "ctx:#{lane.id}", nested_roots, pass_map, cpu_base_ms)
                 end

      CpuTreeNode.new(
        id: "ctx:#{lane.id}",
        label: lane.label,
        badge: "Context",
        color: lane_color(lane.kind),
        total_ms: total_ms,
        self_ms: total_ms,
        share: share,
        calls: nested_roots.size,
        detail: context_detail(lane, nested_roots.size, frame_sample, pass_map),
        children: children,
        default_expanded: is_hottest,
      )
    end

    private def self.build_phase_groups(
      lane : RenderedLane,
      nested_roots : Array(SpanNest),
      expand_hottest : Bool,
      pass_map : Hash(String, Garnet::Profile::TimelinePass),
      cpu_base_ms : Float64,
    ) : Array(CpuTreeNode)
      grouped = nested_roots.group_by(&.span.phase)
      ordered = grouped.to_a.sort_by { |(_, items)| -items.sum(&.span.milliseconds) }
      ordered.map_with_index do |(phase, items), idx|
        total_ms = items.sum(&.span.milliseconds)
        phase_id = "ctx:#{lane.id}/phase:#{phase}"
        children = build_span_group_nodes(lane, phase_id, items, pass_map, cpu_base_ms)
        CpuTreeNode.new(
          id: phase_id,
          label: phase,
          badge: "Phase",
          color: CanvasDraw.phase_color(phase),
          total_ms: total_ms,
          self_ms: total_ms,
          share: (total_ms / cpu_base_ms).clamp(0.0, 1.0),
          calls: items.size,
          detail: "#{items.size} #{items.size == 1 ? "span" : "spans"}",
          children: children,
          default_expanded: expand_hottest && idx == 0,
        )
      end
    end

    private def self.build_span_group_nodes(
      lane : RenderedLane,
      parent_id : String,
      nests : Array(SpanNest),
      pass_map : Hash(String, Garnet::Profile::TimelinePass),
      cpu_base_ms : Float64,
    ) : Array(CpuTreeNode)
      grouped = nests.group_by(&.span.name)
      nodes = grouped.map do |name, items|
        build_aggregated_span_node(lane, parent_id, name, items, pass_map, cpu_base_ms)
      end
      nodes.sort_by! { |node| -node.total_ms }
      significant = nodes.select { |node| node.total_ms >= 0.005 || !node.children.empty? }
      significant.empty? ? nodes : significant
    end

    private def self.build_aggregated_span_node(
      lane : RenderedLane,
      parent_id : String,
      name : String,
      items : Array(SpanNest),
      pass_map : Hash(String, Garnet::Profile::TimelinePass),
      cpu_base_ms : Float64,
    ) : CpuTreeNode
      node_id = "#{parent_id}/span:#{name}"
      primary = items.max_by(&.span.milliseconds).span
      total_ms = items.sum(&.span.milliseconds)
      runs = items.sum(&.span.runs)
      child_nests = items.flat_map(&.children)
      children = build_span_group_nodes(lane, node_id, child_nests, pass_map, cpu_base_ms)

      child_span_ms = child_nests.sum(&.span.milliseconds)
      self_ms = (total_ms - child_span_ms).clamp(0.0, total_ms)

      stacks = items.compact_map { |item| item.span.stack.empty? ? nil : {item.span.stack, item.span.milliseconds, item.span.runs} }
      unless stacks.empty?
        children.concat(build_caller_nodes(node_id, stacks, total_ms, wrap_folder: !child_nests.empty?))
      end

      CpuTreeNode.new(
        id: node_id,
        label: name,
        badge: span_badge(lane, primary),
        color: span_color(lane, primary),
        total_ms: total_ms,
        self_ms: self_ms,
        share: (total_ms / cpu_base_ms).clamp(0.0, 1.0),
        calls: runs,
        detail: span_detail(lane, primary, runs, self_ms, total_ms, !child_nests.empty?, stacks.size, pass_map),
        selection: primary,
        children: children,
        default_expanded: !child_nests.empty?,
      )
    end

    private def self.build_caller_nodes(
      parent_id : String,
      entries : Array(Tuple(Array(String), Float64, Int32)),
      span_total_ms : Float64,
      *,
      wrap_folder : Bool = false,
    ) : Array(CpuTreeNode)
      root = CallerBucket.new("root")
      entries.each do |(stack, ms, calls)|
        cursor = root
        stack.each do |frame_name|
          bucket = (cursor.children[frame_name] ||= CallerBucket.new(frame_name))
          bucket.total_ms += ms
          bucket.calls += calls
          cursor = bucket
        end
      end
      base = span_total_ms > 0.0 ? span_total_ms : 1.0
      caller_children = convert_caller_buckets("#{parent_id}/callers", root.children, base)
      return [] of CpuTreeNode if caller_children.empty?
      return caller_children unless wrap_folder

      path_count = caller_children.size
      [CpuTreeNode.new(
        id: "#{parent_id}/callers",
        label: "Callers (#{path_count} #{path_count == 1 ? "path" : "paths"})",
        badge: "Call Stack",
        color: CanvasDraw::GOLD,
        total_ms: span_total_ms,
        self_ms: 0.0,
        share: 1.0,
        calls: entries.sum(&.[2]),
        detail: "expand to trace paths leading here",
        children: caller_children,
        default_expanded: false,
      )]
    end

    private def self.convert_caller_buckets(
      prefix : String,
      buckets : Hash(String, CallerBucket),
      span_total_ms : Float64,
    ) : Array(CpuTreeNode)
      ordered = buckets.values.sort_by! { |bucket| {-bucket.total_ms, -bucket.calls} }
      ordered.map_with_index do |bucket, idx|
        node_id = "#{prefix}/#{idx}:#{bucket.frame}"
        children = convert_caller_buckets(node_id, bucket.children, span_total_ms)
        share = span_total_ms > 0.0 ? (bucket.total_ms / span_total_ms).clamp(0.0, 1.0) : 0.0
        detail = bucket.calls > 1 ? "#{bucket.calls}x" : nil
        CpuTreeNode.new(
          id: node_id,
          label: bucket.frame,
          badge: "Caller",
          color: CanvasDraw::AMBER,
          total_ms: bucket.total_ms,
          self_ms: 0.0,
          share: share,
          calls: bucket.calls,
          detail: detail,
          children: children,
          default_expanded: false,
        )
      end
    end

    private def self.build_markers_node(markers : Array(Garnet::Profile::TimelineSpan)) : CpuTreeNode?
      with_stacks = markers.reject(&.stack.empty?)
      return if with_stacks.empty?

      grouped = with_stacks.group_by(&.name)
      marker_nodes = grouped.map do |name, items|
        node_id = "markers/#{name}"
        entries = items.map { |item| {item.stack, 0.0, 1} }
        callers = build_caller_nodes(node_id, entries, 0.0)
        CpuTreeNode.new(
          id: node_id,
          label: name,
          badge: "Marker",
          color: CanvasDraw::GOLD,
          total_ms: 0.0,
          self_ms: 0.0,
          share: 0.0,
          calls: items.size,
          detail: "#{items.size}x · at #{items.first.start_ms.round(2)} ms",
          children: callers,
          default_expanded: false,
        )
      end
      CpuTreeNode.new(
        id: "markers",
        label: "Markers (#{with_stacks.size})",
        badge: "Profile.mark",
        color: CanvasDraw::GOLD,
        total_ms: 0.0,
        self_ms: 0.0,
        share: 0.0,
        calls: with_stacks.size,
        detail: "with captured call stacks",
        children: marker_nodes,
        default_expanded: false,
      )
    end

    private def self.nest_lane_spans(spans : Array(TimelineSelection)) : Array(SpanNest)
      ordered = spans.sort_by { |span| {span.start_ms, -span.milliseconds} }
      roots = [] of SpanNest
      active = [] of SpanNest
      ordered.each do |span|
        while (top = active.last?) && !contains_span?(top.span, span)
          active.pop
        end
        node = SpanNest.new(span)
        if parent = active.last?
          parent.children << node
        else
          roots << node
        end
        active << node
      end
      roots
    end

    private def self.contains_span?(parent : TimelineSelection, child : TimelineSelection) : Bool
      parent_end = parent.start_ms + parent.milliseconds
      child_end = child.start_ms + child.milliseconds
      child.start_ms >= parent.start_ms - 0.0005 && child_end <= parent_end + 0.0005
    end

    private def self.lane_color(kind : Symbol) : Garnet::Color
      case kind
      when :gc     then CanvasDraw::MAGENTA
      when :render then CanvasDraw::CYAN
      when :editor then CanvasDraw::AMBER
      when :worker then CanvasDraw::PURPLE
      when :custom then CanvasDraw::GREEN
      else              CanvasDraw::BLUE
      end
    end

    private def self.span_color(lane : RenderedLane, span : TimelineSelection) : Garnet::Color
      return CanvasDraw::MAGENTA if lane.kind == :gc
      return CanvasDraw::CYAN if lane.kind == :render
      return CanvasDraw::AMBER if lane.kind == :editor
      CanvasDraw.phase_color(span.phase)
    end

    private def self.span_badge(lane : RenderedLane, span : TimelineSelection) : String
      return "Profile.measure" if span.phase == "user"
      return "GC Pause" if lane.kind == :gc
      return "Render CPU" if lane.kind == :render
      return "Editor Host" if lane.kind == :editor
      lane.label
    end

    private def self.context_detail(
      lane : RenderedLane,
      span_count : Int32,
      frame_sample : Garnet::Profile::FrameSample?,
      pass_map : Hash(String, Garnet::Profile::TimelinePass),
    ) : String?
      case lane.kind
      when :render
        draws = pass_map.values.sum(&.draws)
        draws > 0 ? "#{draws} draws submitted" : "#{span_count} passes"
      when :gc
        if sample = frame_sample
          alloc_kb = (sample.allocated_bytes / 1024.0).round(0).to_i
          "#{sample.gc_collections} STW · +#{alloc_kb} KB"
        end
      when :worker
        if (sample = frame_sample) && sample.jobs_completed > 0
          "#{sample.jobs_completed} jobs"
        end
      else
        "#{span_count} #{span_count == 1 ? "span" : "spans"}"
      end
    end

    private def self.span_detail(
      lane : RenderedLane,
      span : TimelineSelection,
      runs : Int32,
      self_ms : Float64,
      total_ms : Float64,
      has_children : Bool,
      stack_count : Int32,
      pass_map : Hash(String, Garnet::Profile::TimelinePass),
    ) : String?
      parts = [] of String
      append_span_resource_parts(parts, lane, span, pass_map)
      parts << "#{runs}x" if runs > 1
      parts << "self #{CanvasDraw.format_ms(self_ms)}" if has_children && (total_ms - self_ms) > 0.005
      parts << "#{stack_count} #{stack_count == 1 ? "stack" : "stacks"}" if stack_count > 0
      parts.empty? ? nil : parts.join(" · ")
    end

    private def self.append_span_resource_parts(
      parts : Array(String),
      lane : RenderedLane,
      span : TimelineSelection,
      pass_map : Hash(String, Garnet::Profile::TimelinePass),
    ) : Nil
      if lane.kind == :gc
        parts << "stop-the-world"
        return
      end
      return unless lane.kind == :render || span.name.starts_with?("render.")
      pass = pass_map[span.name.lchop("render.")]? || return
      parts << "#{pass.draws}d" if pass.draws > 0
      parts << "#{pass.instances}i" if pass.instances > 0
      parts << "#{CanvasDraw.format_count(pass.triangles)} tris" if pass.triangles > 0
    end
  end
end

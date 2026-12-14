require "json"
require "./profiler_instrumentation"

module Garnet::Editor::Profiler
  # Match against current code even for old recordings with no debug symbols.
  # Neither the profile nor the agent supplies a path to open. Only visible,
  # regular Crystal files in the project and Garnet shard sources are eligible.
  class SpanSources
    record Location, origin : String, path : String, line : Int32, end_line : Int32, symbol : String,
      evidence : String, draft : Bool, code : String, truncated : Bool do
      include JSON::Serializable
    end

    record Site, location : Location, implementations : Array(Location), targets : Array(String)

    MAX_FILE = 1_048_576
    MAX_SCAN = 32 * MAX_FILE

    private class Budget
      property entries = 8000
      property bytes = MAX_SCAN

      def exhausted? : Bool
        @entries -= 1
        @bytes <= 0 || @entries < 0
      end
    end

    # A declaration index narrows the second lookup without retaining a
    # parsed tree or the contents of every implementation in the engine.
    private class Declarations
      @paths = {} of String => Set(String)

      def add(path, text)
        text.scan(/^[ \t]*(?:abstract +)?(?:class|struct|module) +(?:::)?(?:\w+::)*(\w+)/m) do |match|
          (@paths[match[1]] ||= Set(String).new) << path
        end
      end

      def candidates(targets)
        paths = Set(String).new
        targets.each do |target|
          type = target.split(/[.#]/).first.split("::").last
          if files = @paths[type]?
            paths.concat(files)
          end
        end
        paths
      end
    end

    @engine_files : Hash(String, String)?
    @engine_types = Declarations.new

    def initialize(@root : String, @engine : String? = SpanSources.engine_root)
    end

    # The engine snapshot is independent of the editor and can be built
    # off-thread before the first lookup. Project files stay live.
    def prepare : Nil
      @engine_files ||= engine_files
    end

    def self.engine_root : String?
      {ENV["GARNET_HOME"]?, File.expand_path("../../../..", __DIR__)}.each do |dir|
        next unless dir
        return File.realpath(dir) if File.file?(File.join(dir, "cli", "shard.yml"))
      end
      nil
    rescue File::Error
      nil
    end

    def resolve(name : String, phase : String, kind : Symbol = :cpu, stack = [] of String, *,
                group = false, backend : String? = nil, drafts = {} of String => String) : JSON::Any
      if group || kind == :frames
        return result("aggregate", name, "Synthetic group. Inspect the individual spans in this lane and frame.")
      end
      if kind == :gc
        return result("runtime", name, "Runtime garbage collection. Inspect allocation and GC metrics across preceding frames to investigate triggers.")
      end
      if kind == :custom
        return result("unresolved", name, "Extension lane. Check the ProfilerLane provider that supplied this span.")
      end
      label, instrument, note = classify(name, phase, kind)
      related = [] of Location
      project_types = Declarations.new
      sites = find_sites(label, phase, kind, instrument, stack, drafts, backend, related, project_types)
      sites = prefer_evidence(sites, kind, instrument)
      follow_calls(sites.first, project_types, drafts) if sites.one?
      status = sites.empty? ? "unresolved" : sites.one? ? "matched" : "ambiguous"
      result(status, label, note, sites, related)
    end

    private def find_sites(label, phase, kind, instrument, stack, drafts, backend, related, project_types)
      sites = [] of Site
      return sites if label.empty? || label.bytesize > 512
      literal = Regex.new(Regex.escape(label.inspect))
      fallback = instrument == :pass && label.in?("scene", "depth", "mask")
      frames = stack_locations(stack)
      scan_sources(kind, backend, drafts) do |origin, path, text, draft|
        project_types.add(path, text) if origin == "project"
        lines = stack_lines(frames, path)
        names = render_methods(path, label, kind, backend) if instrument == :pass && origin == "engine"
        next if !names && lines.empty? && !candidate?(text, path, literal, fallback)
        visitor = Instrumentation.new(label, phase, instrument, origin, path, text.lines, draft, lines, backend)
        parse(text, visitor)
        sites.concat(visitor.sites)
        related.concat(visitor.related(names)) if names
      rescue Crystal::SyntaxException
        # An incomplete edit in another file must not block an attachment.
        next
      end
      sites
    end

    private def parse(text, visitor)
      # The editor opens the physical file. Ignore the compiler's line
      # remapping directives while preserving the original source excerpt.
      input = text.includes?("#<loc:") ? text.gsub("#<loc:", "# loc:") : text
      Crystal::Parser.new(input).parse.accept(visitor)
    end

    private def follow_calls(site, project_types, drafts)
      return if site.targets.empty? || site.implementations.size >= 3
      origin = site.location.origin
      engine = origin == "engine"
      root = (engine ? @engine : @root) || return
      paths = (engine ? @engine_types : project_types).candidates(site.targets)
      return if paths.size > 12
      matches = [] of Location
      paths.each do |path|
        next if path == site.location.path
        collect_definitions(matches, root, path, site, drafts)
      end
      site.targets.each do |target|
        found = matches.select { |item| item.symbol == target || item.symbol.ends_with?("::#{target}") }
        site.implementations << found.first if found.one?
        break if site.implementations.size >= 3
      end
    end

    private def collect_definitions(matches, root, path, site, drafts)
      return unless file = definition_file(root, path)
      origin = site.location.origin
      draft = drafts[file]? if origin == "project"
      text = draft || File.read(file)
      return if text.bytesize > MAX_FILE || !text.valid_encoding?
      visitor = Instrumentation.new("", "", :definitions, origin, path, text.lines, !draft.nil?, [] of Int32, nil)
      parse(text, visitor)
      matches.concat(visitor.definitions_for(site.targets))
    rescue File::Error | Crystal::SyntaxException
      # The corresponding implementation may be in the middle of an edit.
    end

    # Recheck each component in case a cached file has become a symlink.
    private def definition_file(root, path)
      parts = path.split('/')
      name = parts.pop
      dir = root
      parts.each do |component|
        dir = File.join(dir, component)
        return unless File.info?(dir, false).try(&.directory?)
      end
      file = File.join(dir, name)
      return unless info = File.info?(file, false)
      file if source_file?(info, name)
    end

    # Renderer dispatch crosses shard boundaries. Verify the definitions
    # in the selected backend instead of baking line numbers into the agent.
    private def render_methods(path, label, kind, backend)
      file = File.basename(path)
      if path.starts_with?("scene-data/src/") && file == "profiler_model.cr"
        return %w[record_passes] if kind == :render
        return %w[collect_render_passes] if kind == :editor
      end
      if path.starts_with?("graphics/src/")
        return drawing_methods(file, label)
      end
      return unless backend.in?("metal", "gl", "vulkan") && path.starts_with?("renderer-#{backend}/")
      backend_methods(file, label)
    end

    private def backend_methods(file, label)
      if label.in?("2d", "editor.ui")
        return %w[render_into] if file == "renderer.cr"
        %w[begin_render pipeline_2d end_render] if file == "device.cr"
      elsif file == "mesh3d.cr" && label.in?("scene", "depth", "mask", "reflection", "scene.opaque", "scene.translucent")
        %w[render_scene_3d]
      end
    end

    private def drawing_methods(file, label)
      if label.in?("2d", "editor.ui")
        return %w[profile_2d_pass append_drawing append_view3d] if file == "drawing.cr"
        %w[coalesce_2d_passes] if file == "frame_dump.cr"
      elsif file == "frame_dump.cr" && label.in?("scene", "depth", "mask")
        %w[pass_name_for_3d]
      end
    end

    private def candidate?(text, path, literal, fallback)
      return true if fallback && path.starts_with?("graphics/src/") && text.includes?("profile_3d_pass")
      text.matches?(literal)
    end

    private def prefer_evidence(sites, kind, instrument)
      recorded = sites.select { |site| site.location.evidence == "recorded_stack" }
      return recorded unless recorded.empty?
      return sites unless instrument == :pass
      preferred = sites.select do |site|
        timer = site.location.evidence.in?("gpu_scope", "timed_pass", "timed_3d", "labelled", "phase_name_3d")
        timer == (kind == :gpu)
      end
      preferred.empty? ? sites : preferred
    end

    private def classify(name, phase, kind)
      if kind == :gpu
        {name, :pass, "GPU pass. Source is the submission or timing scope. GPU time measures device work."}
      elsif kind == :render
        note = "CPU render submission. The profiler packs these bars in submission order."
        if name == "render.2d"
          note += " Multiple 2D submissions can be combined. render_drawing_pass times drawing expansion (including nested 3D views), batching and submission. The texture reuse path times only render_into. Do not add nested CPU times together."
        end
        {name.lchop("render."), :pass, note}
      elsif kind == :editor && name.starts_with?("host.render.")
        {"editor." + name.lchop("host.render."), :pass, "Editor CPU render submission."}
      elsif kind == :editor && name.starts_with?("host.ui_world.")
        {name.lchop("host.ui_world."), :system, "Scheduled in the editor UI world."}
      elsif kind == :editor
        {name, :host, "Editor host timing block."}
      elsif phase == "user"
        {name, :measure, "Profile.measure records the elapsed time of its block."}
      elsif phase == "marker"
        {name, :mark, "Profile.mark records an instant."}
      else
        {name, :system, "Scheduled system. Duration sums all runs in the frame."}
      end
    end

    private def result(status, label, note, sites = [] of Site, related = [] of Location)
      # Budget the serialized form because escaping can expand excerpts.
      # Keep coordinates when the remaining code won't fit and leave space
      # for the selected sample, stack and timings in the 64 KiB attachment.
      remaining = 44 * 1024
      bounded = ->(location : Location) {
        bytes = location.to_json.bytesize
        if bytes > remaining
          location = location.copy_with(code: "", truncated: true)
          bytes = location.to_json.bytesize
        end
        if bytes <= remaining
          remaining -= bytes
          location
        end
      }
      JSON.parse({status: status, label: label, note: note,
                  basis: "Current source may differ from the recording. Implementations and related methods are possible code paths. Only the span has a measured duration.",
                  matches: sites.first(3).map(&.location).compact_map(&bounded), match_count: sites.size,
                  implementations: sites.one? ? sites.first.implementations.compact_map(&bounded) : [] of Location,
                  related: related.first(10).compact_map(&bounded)}.to_json)
    end

    # Recorder frames normally have the form "method (file.cr:line)".
    private def stack_locations(stack)
      stack.first(16).compact_map do |frame|
        next if frame.bytesize > 1024
        next unless match = /(?:^|\()([^()]+\.cr):(\d+)(?::\d+)?\)?$/.match(frame)
        file = match[1].tr("\\", "/")
        next if file.split('/').includes?("..")
        {file, match[2].to_i?}
      end
    end

    private def stack_lines(frames, path)
      frames.compact_map do |file, line|
        line if file == path || file == File.basename(path) || file.ends_with?("/#{path}")
      end
    end

    private def scan_sources(kind, backend, drafts, &block : String, String, String, Bool ->)
      unless kind == :editor
        scan(@root, @root, "project", drafts, Budget.new, 0, &block)
      end
      files = @engine_files ||= engine_files
      files.each do |path, text|
        if path.starts_with?("renderer-")
          next if backend.in?("gl", "metal", "vulkan") && !path.starts_with?("renderer-#{backend}/")
        end
        block.call("engine", path, text, false)
      end
    end

    # Snapshot only files that can contain instrumentation. The workspace
    # discards this cache when it closes or replaces the recording.
    private def engine_files : Hash(String, String)
      files = {} of String => String
      return files unless root = @engine
      budget = Budget.new
      Dir.children(root).sort!.each do |shard|
        next unless shard.matches?(/\A[a-z0-9][a-z0-9-]*\z/)
        dir = File.join(root, shard)
        src = File.join(dir, "src")
        next unless File.info?(dir, false).try(&.directory?) && File.info?(src, false).try(&.directory?)
        manifest = File.join(dir, "shard.yml")
        next unless File.info?(manifest, false).try(&.file?)
        next unless File.open(manifest, &.gets) == "name: garnet-#{shard}"
        scan(root, src, "engine", {} of String => String, budget, 0) do |_, path, text, _|
          @engine_types.add(path, text)
          next unless text.matches?(/schedule\s*\.add\b|Profile\.(?:measure|mark)\b|measure_host_span|with_pass_hint|gpu_scope|profile_[23]d_pass|timed_(?:pass|3d)|labelled\(|phase_name_3d|def (?:render_into|begin_render|render_scene_3d|coalesce_2d_passes|record_passes)\b/)
          files[path] = text
        end
      rescue File::Error
        next
      end
      files
    rescue File::Error
      {} of String => String
    end

    private def excluded?(name)
      name.starts_with?('.') || name.in?("lib", "bin", "assets", "spec", "vendor", "node_modules") || name.includes?(':')
    end

    private def scan(root, dir, origin, drafts, budget, depth, &block : String, String, String, Bool ->) : Nil
      return if depth > 20
      Dir.children(dir).sort!.each do |name|
        break if budget.exhausted?
        next if excluded?(name)
        path = File.join(dir, name)
        next unless info = File.info?(path, false)
        if info.directory?
          scan(root, path, origin, drafts, budget, depth + 1, &block)
        elsif source_file?(info, name)
          draft = drafts[path]? if origin == "project"
          text = draft || File.read(path)
          budget.bytes -= text.bytesize
          next if text.bytesize > MAX_FILE || !text.valid_encoding?
          block.call(origin, Path[path].relative_to(root).to_posix.to_s, text, !draft.nil?)
        end
      rescue File::Error
        next
      end
    end

    private def source_file?(info, name)
      info.file? && name.ends_with?(".cr") && info.size <= MAX_FILE
    end
  end
end

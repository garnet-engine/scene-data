require "file_utils"
require "random/secure"

module Garnet::Editor
  # Run the same Slang compiler used by the CLI. Keep its config and output
  # private to this build, never execute a tool supplied by an asset.
  module MaterialBuild
    private alias C = SceneData::MaterialGraphCompiler
    private alias G = Garnet::Graphics
    private record Stage, name : String, stage : Symbol, spirv : Bytes, metal : String,
      metal_ios : String, metal_function : String, glsl : String, essl : String, hlsl : String

    private record Report, schema : Int32, entries : Array(C::CompiledStage) do
      include JSON::Serializable
    end

    # Use the installed engine or this checkout. Never search the game directory.
    def self.engine_root : String
      File.expand_path(ENV["GARNET_HOME"]? || File.expand_path("../../../..", __DIR__))
    end

    def self.home : String?
      root = engine_root
      root if File::Info.executable?(compiler(root))
    end

    private def self.compiler(home : String) : String
      tool = File.join(home, ".garnet/tools/garnet-shader-compiler/garnet-shaders")
      {% if flag?(:win32) %}tool += ".exe"{% end %}
      tool
    end

    def self.compile(result : C::CompileResult, registry : SceneData::Registry, home : String) : Nil
      result.compiled_stages.clear
      result.target_sources.clear
      result.target_bytes.clear
      return unless result.ok?
      tool = compiler(home)
      unless File::Info.executable?(tool)
        failure(result, "Build the shader tool with garnet shaders build and set GARNET_HOME to the engine workspace")
        return
      end
      if result.textures.any? { |tex| !SceneData::MaterialAssets::SAMPLERS.has_key?(tex.binding) }
        failure(result, "Use a standard mesh sampler for shader textures")
        return
      end
      dir = File.join(Dir.tempdir, "garnet-material-#{Random::Secure.hex(12)}")
      Dir.mkdir(dir, 0o700)
      begin
        File.write(File.join(dir, "surface.slang"), result.slang)
        programs = ["surface.slang"]
        if source = result.canvas_slang
          File.write(File.join(dir, "canvas.slang"), source)
          programs << "canvas.slang"
        end
        File.write(File.join(dir, "shaders.json"), {namespace: "Garnet::MaterialPreview", crystal: "bindings", programs: programs}.to_json)
        args = ["build", dir, "--include", File.join(home, "graphics/shaders")]
        report = IO::Memory.new
        log = IO::Memory.new
        status = Process.run(tool, args + ["--stats"], output: report, error: log)
        # A previously installed compiler may predate the optional report.
        if status.exit_code == 2 && log.to_s.includes?("--stats")
          log = IO::Memory.new
          report = IO::Memory.new
          status = Process.run(tool, args, output: log, error: log)
        end
        unless status.success?
          failure(result, log.to_s.strip)
          return
        end
        install(result, registry, File.join(dir, "generated"))
        read_counts(result, report.to_s) unless report.empty?
        result.backends.replace(C::BACKENDS.map { |name| C::BackendResult.new(name, true, "Generated") })
      rescue error : IO::Error | ArgumentError | KeyError | JSON::ParseException | SceneData::Error
        failure(result, error.message || "Failed to read compiler output")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    # Only expose stages installed by this material. Handwritten Slang files
    # can contain additional entries. Never leak the temporary build path.
    def self.read_counts(result : C::CompileResult, json : String) : Nil
      result.compiled_stages.clear
      report = Report.from_json(json)
      return unless report.schema == 1
      keys = [{"surface", "fragment", result.entry_point}]
      if vertex = result.vertex_entry
        keys << {"surface", "vertex", vertex}
      end
      keys << {"canvas", "fragment", result.entry_point + "Canvas"} if result.canvas_slang
      selected = keys.map { |key| report.entries.find!(&.key.==(key)) }
      return unless selected.all? { |item| %w[vulkan metal gl].all? { |family| item.spirv.has_key?(family) } }
      result.compiled_stages.replace(selected)
    rescue JSON::ParseException | Enumerable::NotFoundError
      # Optional diagnostics must never invalidate an installed program.
      result.diagnostics << C::CompileDiagnostic.new("warning", "Cannot read compiled stage counts", code: "shader_stats")
    end

    private def self.failure(result, message)
      match = message.match(/(surface|canvas)\.slang[:(](\d+)/)
      line = match.try(&.[2].to_i)
      lines = match.try(&.[1]) == "canvas" ? result.canvas_lines : result.node_lines
      node = line.try { |number| lines.select { |_, start| start <= number }.max_by? { |_, start| start }.try(&.first) }
      diagnostic = C::CompileDiagnostic.new("error", message, line: line, node_id: node, code: "native_compile")
      result.diagnostics << diagnostic
      result.backends.replace(C::BACKENDS.map { |name| C::BackendResult.new(name, false, "Build failed", [diagnostic]) })
    end

    private def self.read_stage(root, name, entry, binding, kind = :fragment)
      dir = File.join(root, name)
      raise ArgumentError.new("Expected a #{kind} entry point") unless entry.matches?(/\A[a-zA-Z_]\w*\z/)
      manifest = JSON.parse(File.read(File.join(dir, "#{name}.json")))
      unless manifest["entries"].as_a.any? { |item| item["name"].as_s == entry && item["stage"].as_s == kind.to_s }
        raise ArgumentError.new("No #{kind} entry named #{entry}")
      end
      base = File.join(dir, entry)
      metal = File.read(base + ".metal")
      function = metal.match(/#{kind}\s+\w+\s+(\w+)\s*\(/).try(&.[1]) || entry
      stage = Stage.new(entry, kind, File.read(base + ".spv").to_slice, metal, File.read(base + ".ios.metal"), function,
        File.read(base + ".glsl"), File.read(base + ".essl"), File.read(base + ".hlsl"))
      fields = [] of G::ShaderField
      size = 0
      manifest["resources"].as_a.each do |resource|
        next unless resource["binding"].as_i == binding
        block = manifest["blocks"].as_a.find! { |item| item["name"] == resource["block"] }
        size = block["size"].as_i
        block["fields"].as_a.each do |field|
          name = field["name"].as_s
          attrs = field["attributes"]?.try { |a| G::ShaderField::Attributes.from_json(a.to_json) } || G::ShaderField::Attributes.new
          fields << G::ShaderField.new(name, field["type"].as_s, field["offset"].as_i, field["count"]?.try(&.as_i?), attrs)
        end
      end
      {stage, size, fields}
    end

    # The shader compiler pads HLSL with every varying followed by SV_Position.
    # Stock depth, debug and velocity passes expect position immediately after
    # TEXCOORD10. Keep that prefix on both sides of a custom mesh interface.
    private def self.link_mesh(stage, count)
      return stage if count.zero?
      lines = stage.hlsl.lines
      position = lines.index(&.ends_with?(" : SV_Position;")) || raise ArgumentError.new("Missing HLSL position in #{stage.name}")
      first = position - count
      unless first > 0 && lines[first - 1].ends_with?(" : TEXCOORD#{C::FIRST_INTERPOLATOR - 1};") &&
             count.times.all? { |i| lines[first + i].ends_with?(" : TEXCOORD#{C::FIRST_INTERPOLATOR + i};") }
        raise ArgumentError.new("Unexpected HLSL interpolator layout in #{stage.name}")
      end
      lines.insert(first, lines.delete_at(position))
      stage.copy_with(hlsl: lines.join('\n') + "\n")
    end

    # Draw2D reflection can omit inspector annotations. Only the packed
    # layout must match. Keep the mesh annotations on both programs.
    private def self.layout_key(fields)
      fields.map { |field| {field.name, field.type, field.offset, field.count} }
    end

    private def self.install(result, registry, dir)
      stage, size, fields = read_stage(dir, "surface", result.entry_point, 9)
      # Preserve authoring metadata, including UTF-8 labels that cannot
      # round-trip through Slang's reflection JSON.
      uniforms = result.uniforms.to_h { |uniform| {uniform.name, uniform} }
      fields.each do |field|
        if uniform = uniforms[field.name]?
          field.attributes["Group"] = [uniform.group] of Float64 | String
          field.attributes["Label"] = [uniform.label] of Float64 | String unless uniform.label.ascii_only?
        end
      end
      if result.canvas_slang
        fragment, bytes, layout = read_stage(dir, "canvas", result.entry_point + "Canvas", 4)
        tail = layout.pop?
        unless bytes == size + 16 && tail && tail.name == "mgCanvasState" && tail.offset == size && layout_key(layout) == layout_key(fields)
          raise ArgumentError.new("Canvas and mesh parameter layouts disagree for #{result.id}")
        end
        canvas = G::Fragment2D.new(fragment, bytes, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil)
      end
      if entry = result.vertex_entry
        vertex_stage, _, _ = read_stage(dir, "surface", entry, 9, :vertex)
        stage = link_mesh(stage, result.interpolators.size)
        vertex_stage = link_mesh(vertex_stage, result.interpolators.size)
        # Both entries come from the same module and share the parameter block.
        vertex = G::Vertex3D.new(vertex_stage, size, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil)
      end
      program = G::Fragment3D.new(stage, size, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil,
        reads_scene_color: result.reads_scene_color?, reads_scene_depth: result.reads_scene_depth?)
      schema = SceneData::MaterialAssets::PREFIX + result.id
      defaults = program.default_parameters
      if defaults
        values = result.uniforms.to_h { |uniform| {uniform.name, uniform.default} }
        properties = SceneData::Properties.new(values, {} of String => Garnet::Entity, registry, schema)
        defaults = SceneData::ShaderMaterials.decode(program, defaults, properties)
      end
      SceneData::MaterialAssets.register_graph_schema(registry, result.id, result.schema_fields, render_defaults: result.render_defaults)
      registry.material_samplers[schema] = result.textures
      registry.install_material_program(schema, {program, defaults}, canvas, vertex: vertex, animated: result.canvas_animated?)
      record_targets(result, stage, vertex_stage, fragment)
    end

    private def self.record_targets(result, stage, vertex_stage, fragment)
      record_target(result, "surface", stage)
      record_target(result, "surface", vertex_stage) if vertex_stage
      record_target(result, "canvas", fragment) if fragment
    end

    # Share the installed strings, including the final linked HLSL interface.
    # Only sizes go over MCP. Never include binary SPIR-V in a text view.
    private def self.record_target(result, program, stage)
      key = "#{program}:#{stage.stage}"
      sources = {"metal" => stage.metal, "ios" => stage.metal_ios, "hlsl" => stage.hlsl,
                 "glsl" => stage.glsl, "essl" => stage.essl}
      result.target_sources[key] = sources
      sizes = sources.transform_values(&.bytesize)
      sizes["vulkan"] = stage.spirv.size
      result.target_bytes[key] = sizes
    end
  end
end

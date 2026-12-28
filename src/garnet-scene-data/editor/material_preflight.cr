require "../standard_3d"
require "../standard_2d"

module Garnet::Editor
  # Check saved files against a fresh registry. Live previews may have a
  # program or texture that has never made it into the packaged assets.
  class MaterialPreflight
    alias D = Garnet::SceneData

    getter registry = D::Registry.new
    @paths = {} of String => String
    @sources = {} of String => String
    @schemas = {} of String => String
    @program_paths = {} of String => String

    def initialize(project_registry : D::Registry?)
      D::MaterialAssets.register(@registry)
      return unless project_registry
      # Code-registered programs ship in the executable, unlike graph bakes.
      project_registry.material_programs.each_key do |schema|
        next if project_registry.graph_schemas.includes?(schema) || @registry.data_schema?(schema)
        @registry.register_data(project_registry.data_schema(schema))
      end
    end

    def program(path : String, source : String) : Nil
      schema = D::MaterialProgram.load(source, @registry)
      if other = @program_paths[schema]?
        issue(path, "duplicate_program", "#{schema} is also supplied by #{other}")
      end
      @program_paths[schema] = path
    rescue error : ArgumentError | JSON::Error | TypeCastError | KeyError
      issue(path, "invalid_program", error.message || "Invalid program")
    end

    def material(id : String, path : String, source : String) : Nil
      envelope = D::DataEnvelope.parse(source)
      raise D::Error.new("Expected a material record") if envelope.table?
      @schemas[id] = envelope.schema
      @sources[id] = source
      @paths[id] = path
    rescue error : D::Error
      issue(path, "invalid_instance", "#{id}: #{error.message}")
    end

    def schemas
      @schemas.values.to_set
    end

    def validate_instances : Set(String)
      textures = Set(String).new
      resolver = D::MaterialAssets::Resolver.new(@registry, @sources)
      @sources.each_key do |id|
        schema, values = resolver.resolve(id)
        @registry.data_schema(schema).fields.each do |field|
          next unless field.reference_type == "texture"
          if texture = values[field.key]?.try(&.as_s?).try(&.presence)
            textures << texture
          end
        end
      rescue error : D::Error
        code = error.code == "unknown_schema" ? "missing_program" : "invalid_instance"
        issue(@paths[id], code, "#{id}: #{error.message}")
      end
      textures
    end

    def scene(path : String, source : String) : Nil
      root = JSON.parse(source).as_h?.try(&.["root"]?) || issue(path, "invalid_scene", "Expected a scene root")
      D::SceneImporter.each_component(root) do |owner, entry, override|
        type = entry[override ? "component" : "type"]?.try(&.as_s?)
        next unless type.in?(D::Standard2D::SpriteMaterial::ID, D::Standard2D::PostProcess::ID, D::Standard3D::SkyMaterial3D::ID, D::Standard3D::CameraMaterial3D::ID, D::MaterialAssets::MaterialComponent::ID)
        values = entry["values"]?.try(&.as_h?) || next
        mesh = type == D::MaterialAssets::MaterialComponent::ID
        assignment(path, owner, values["material"]?, mesh)
        if mesh
          values["slots"]?.try(&.as_a?).try &.each { |slot| assignment(path, owner, slot, mesh) }
        end
      end
    rescue error : JSON::ParseException
      issue(path, "invalid_scene", error.message || "Invalid JSON")
    end

    # Keep the optional particles shard out of the editor dependency tree.
    def vfx(path : String, source : String) : Nil
      data = JSON.parse(source).as_h
      return unless emitters = data["emitters"]?
      emitters.as_a.each_with_index do |raw, index|
        emitter = raw.as_h
        owner = emitter["name"]?.try(&.as_s?) || "emitter #{index}"
        {"material", "sprite_material"}.each do |key|
          next unless value = emitter[key]?
          unless value.as_s?.try(&.presence)
            issue(path, "invalid_vfx", "#{owner} needs a nonblank material ID for #{key}")
          end
          assignment(path, owner, value, key == "material")
        end
      end
    rescue error : JSON::ParseException | TypeCastError
      issue(path, "invalid_vfx", error.message || "Invalid VFX document")
    end

    private def assignment(path, owner, value, mesh) : Nil
      ref = value.try(&.as_s?).try(&.presence) || return
      schema = @schemas[ref]? || issue(path, "missing_material", "#{owner} references missing material #{ref}")
      unless mesh || @registry.material_canvases.has_key?(schema)
        issue(path, "missing_canvas", "#{owner} needs a baked Sprite or Post-Process program for #{ref}")
      end
    end

    # Resolve through Manifest so file confinement and recorded digests are
    # checked exactly as they are by the player. Unrelated media stay closed.
    def validate_package(file : String, saved : D::Registry) : Nil
      root = File.dirname(file)
      manifest = Content::Manifest.from_json(File.read(file))
      entries = manifest.assets.select { |asset| asset.kind.in?("scene", "vfx", D::MaterialAssets::KIND, D::MaterialProgram::KIND) }
      issue(file, "empty_package", "Expected a scene, vfx, material or material_program entry") if entries.empty?
      sources = manifest.resolve(root, entries.map(&.id))
      manifest.ids("texture").each { |id| @registry.asset(id, "texture") }
      entries.each do |asset|
        case asset.kind
        when D::MaterialProgram::KIND
          program(asset.path, sources[asset.id].open(&.gets_to_end))
        when D::MaterialAssets::KIND
          material(asset.id, asset.path, sources[asset.id].open(&.gets_to_end))
        end
      end
      @registry.material_bakes.each do |id, key|
        if (expected = saved.material_bakes[id]?) && key != expected
          issue(@program_paths[D::MaterialAssets::PREFIX + id], "stale_package", "Restage the saved bake for #{id}")
        end
      end
      manifest.resolve(root, validate_instances)
      entries.each do |asset|
        case asset.kind
        when "scene" then scene(asset.path, sources[asset.id].open(&.gets_to_end))
        when "vfx"   then vfx(asset.path, sources[asset.id].open(&.gets_to_end))
        end
      end
    rescue error : IO::Error | Content::Error | ArgumentError | JSON::Error | TypeCastError | KeyError
      issue(file, "missing_dependency", error.message || "Cannot resolve package assets")
    end

    private def issue(path, code, message) : NoReturn
      raise D::Error.new("#{path}: #{message}", code: "invalid_value", path: path,
        domain: D::MaterialAssets::KIND, domain_code: code)
    end
  end
end

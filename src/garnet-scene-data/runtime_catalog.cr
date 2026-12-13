module Garnet::SceneData
  # Optional read-only path for players with a packaged asset manifest.
  # Register as a World resource before startup. Model, texture and audio
  # loaders retain ownership of their resources. The catalog supplies
  # typed references, scene sources and the shared material library.
  class RuntimeCatalog
    @scenes = {} of String => String
    @root : String

    def initialize(root : String, @manifest : Content::Manifest)
      @root = File.realpath(root)
      @manifest.assets.each do |entry|
        next unless entry.kind == "scene"
        {entry.id, entry.path, entry.guid}.each do |key|
          next unless key
          if (previous = @scenes[key]?) && previous != entry.id
            raise ArgumentError.new("Ambiguous scene reference #{key}")
          end
          @scenes[key] = entry.id
        end
      end
    end

    def scene_id?(reference : String) : String?
      @scenes[reference]?
    end

    def register(registry : Registry) : Nil
      @manifest.assets.each do |entry|
        kind = entry.kind || next
        id = entry.id
        registry.asset(id, kind) unless registry.asset_kind?(id)
        if kind == "scene" && !registry.scene_asset?(id)
          registry.scene_asset(id, -> { read(id) })
        end
      end
    end

    def materials : Hash(String, String)
      @manifest.ids(MaterialAssets::KIND).to_h { |id| {id, read(id)} }
    end

    private def read(id)
      @manifest.resolve(@root, [id])[id].open(&.gets_to_end)
    end
  end
end

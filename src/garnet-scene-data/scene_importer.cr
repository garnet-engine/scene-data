module Garnet::SceneData
  # Tracks scene documents in a `Content::AssetDatabase`.
  #
  # The dependency hook lists the scene assets a document places and every
  # `Field.asset` value in its components, overrides and action arguments,
  # without building the scene. That feeds the database's reverse index, so
  # `database.dependents(texture)` includes the scenes that use it. Imports
  # check the version 1 document envelope and copy the document unchanged,
  # so a broken file fails its import instead of replacing a usable artifact.
  #
  # ```
  # database.register(Garnet::SceneData::SceneImporter.new(registry))
  # database.scan
  # registry.scene_assets(database) # registers every "scene" asset by its reference
  # ```
  #
  # Mark a JSON file as a scene with a sidecar (`database.track(path, "scene", id: ...)`),
  # or pass *extensions* such as `[".scene"]` to track matching files automatically.
  class SceneImporter < Content::Importer
    getter kind : String
    getter extensions : Array(String)

    def initialize(@registry : Registry, @kind : String = "scene", @extensions : Array(String) = [] of String)
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      text = source.open(&.gets_to_end)
      data = begin
        JSON.parse(text)
      rescue ex : JSON::ParseException
        raise Error.new("Invalid scene JSON: #{ex.message}")
      end
      unless data["version"]?.try(&.as_i?) == 1 && data["root"]?.try(&.as_h?)
        raise Error.new("Expected a version 1 scene document with a root")
      end
      output << text
    end

    def dependencies(source : Content::Source, settings : JSON::Any) : Array(String)
      found = [] of String
      document = JSON.parse(source.open(&.gets_to_end))
      if root = document["root"]?
        SceneImporter.each_component(root, found) do |_, entry, override|
          component(entry[override ? "component" : "type"]?.try(&.as_s?), entry["version"]?.try(&.as_i?), entry["values"]?, found, override)
        end
      end
      found.uniq
    rescue JSON::ParseException
      [] of String
    end

    # Walk authored changes without expanding prefabs or constructing a world.
    # The prefab itself is visited separately as a tracked scene.
    def self.each_component(value : JSON::Any, instances : Array(String)? = nil, &visit : String, JSON::Any, Bool -> Nil) : Nil
      data = value.as_h? || return
      data["instance"]?.try(&.as_s?).try { |asset| instances.try &.<<(asset) }
      owner = data["id"]?.try(&.as_s?) || "root"
      {"components", "overrides", "added_components"}.each do |key|
        data[key]?.try(&.as_a?).try &.each do |entry|
          next unless entry.as_h?
          target = entry["node"]?.try(&.as_s?)
          visit.call(target ? "#{owner}/#{target}" : owner, entry, key == "overrides")
        end
      end
      data["children"]?.try(&.as_a?).try &.each { |child| each_component(child, instances, &visit) }
      data["added_nodes"]?.try(&.as_h?).try &.each_value do |children|
        children.as_a?.try &.each { |child| each_component(child, instances, &visit) }
      end
    end

    private def component(type : String?, version : Int32?, values : JSON::Any?, found : Array(String), override : Bool) : Nil
      return unless type && version && (map = values.try(&.as_h?)) && (schema = @registry.schema?(type))
      current = @registry.upgrade(type, version, map, type, override: override)
      fields(schema.fields, current, found)
    rescue Error
    end

    private def fields(list : Array(Field), values : Hash(String, JSON::Any), found : Array(String)) : Nil
      list.each do |field|
        value(field, values[field.key]? || field.default, found)
      end
    end

    private def value(field : Field, value : JSON::Any?, found : Array(String)) : Nil
      return unless value
      case field.kind
      when .asset?
        value.as_s?.try { |id| found << id unless id.empty? }
      when .array?
        value.as_a?.try &.each { |item| value(field.element.not_nil!, item, found) }
      when .record?
        value.as_h?.try { |nested| fields(field.fields, nested, found) }
      when .action?
        if (data = value.as_h?) && (id = data["id"]?.try(&.as_s?)) && (arguments = data["values"]?.try(&.as_h?))
          @registry.action_schema?(id).try { |schema| fields(schema.fields, arguments, found) }
        end
      end
    end
  end
end

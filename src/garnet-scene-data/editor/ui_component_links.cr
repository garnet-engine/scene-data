require "digest/sha256"

module Garnet::Editor
  # Work only on the caller's private draft. The runtime still consumes a
  # complete, standalone screen. No project files are read during playback.
  class UIComponentLinks
    private alias Map = Hash(String, JSON::Any)
    private alias Templates = UI::Declarative::Templates

    alias Repairs = Hash(Tuple(String, String), String)

    class MissingTarget < ArgumentError
      getter component : String, layer : String, candidates : Array(String)

      def initialize(@component, @layer, @candidates)
        super("Restore or retarget #{@component}.#{@layer} before updating")
      end
    end

    def initialize(@data : JSON::Any, @repairs = Repairs.new)
    end

    private def library
      (@data.as_h["components"] ||= JSON.parse("{}")).as_h
    end

    private def links
      (@data.as_h["component_links"] ||= JSON.parse("{}")).as_h
    end

    def edit(name, ops)
      definition = library[name]
      old = definition.clone
      doc = UIDocument.new("ui", JSON::Any.new(@data.as_h.merge({"root" => definition["root"]})))
      doc.apply_json(ops)
      definition.as_h["root"] = doc.tree["root"]
      ops.each do |op|
        next unless op["op"] == "update_node" && (id = op["values"]["id"]?)
        rename(definition, op["id"].as_s, id.as_s)
      end
      repair(name, old, definition)
      UI::Declarative::ComponentInputs.new(definition, @data)
    end

    # Identity survives several renames between updates, without introducing
    # metadata on every widget or copying a key when duplicating a layer.
    private def rename(definition, from, to)
      return if from == to
      keys = (definition.as_h["layer_keys"] ||= JSON.parse("{}")).as_h
      keys[to] = keys.delete(from) || JSON::Any.new(from)
      definition["inputs"]?.try &.as_h.each_value do |input|
        input["targets"].as_a.each do |target|
          target.as_h["id"] = JSON::Any.new(to) if target["id"] == from
        end
      end
      definition["variants"]?.try &.as_h.each_value do |patch|
        move(patch.as_h, from, to)
      end
    end

    private def move(fields, from, to)
      return unless fields.has_key?(from)
      raise ArgumentError.new("Two overrides target '#{to}'") if fields.has_key?(to)
      fields[to] = fields.delete(from).as(JSON::Any)
    end

    private def layers(definition)
      index = Map.new
      UIDocument.walk(definition["root"]) do |node, _|
        id = node["id"].as_s
        key = definition["layer_keys"]?.try(&.[id]?.try(&.as_s)) || id
        raise ArgumentError.new("Ambiguous layer '#{key}'") if index.has_key?(key)
        index[key] = node
      end
      index
    end

    private def repair(name, old, definition, imported = Map.new)
      previous = layers(old)
      incoming = layers(definition)
      targets = Map.new
      previous.each do |key, node|
        if (replacement = incoming[key]?) && node["type"] == replacement["type"]
          targets[node["id"].as_s] = replacement
        end
      end
      definition["variants"]?.try &.as_h.each_value do |patch|
        patch.as_h.each_key do |id|
          unless incoming.any? { |_, node| node["id"] == id }
            raise ArgumentError.new("Missing variant target #{name}.#{id}")
          end
        end
      end
      each_instance(name, imported) do |instance|
        %w[overrides slots].each do |field|
          next unless patches = instance[field]?
          instance.as_h[field] = remap(patches, targets, field, name, previous, incoming)
        end
      end
    end

    private def remap(patches, targets, field, name, previous, incoming)
      result = Map.new
      patches.as_h.each do |id, patch|
        node = targets[id]?
        if !node || (field == "slots" && node["slot"]? != true)
          node = retarget(name, id, field, previous, incoming)
        end
        key = node["id"].as_s
        raise ArgumentError.new("Two #{field} target #{name}.#{key}") if result.has_key?(key)
        result[key] = patch
      end
      JSON::Any.new(result)
    end

    private def retarget(name, id, field, previous, incoming)
      old = previous.values.find { |node| node["id"] == id }
      raise ArgumentError.new("Unknown target #{name}.#{id}") unless old
      candidates = incoming.values.select do |node|
        node["type"] == old["type"] && (field != "slots" || node["slot"]? == true)
      end
      if to = @repairs[{name, id}]?
        match = candidates.find { |node| node["id"] == to }
        return match if match
      end
      raise MissingTarget.new(name, id, candidates.map(&.["id"].as_s))
    end

    # Slot content is authored outside the children's array. Include it when
    # walking dependencies and when repairing existing instance references.
    private def walk_instances(root, &)
      roots = [root]
      while tree = roots.pop?
        UIDocument.walk(tree) do |node, _|
          yield node
          node["slots"]?.try(&.as_h.each_value { |children| roots.concat(children.as_a) })
        end
      end
    end

    private def each_instance(name, imported, &)
      roots = [@data["root"]]
      library.each { |key, item| roots << item["root"] unless imported.has_key?(key) }
      roots.each do |root|
        walk_instances(root) do |node|
          yield node if node["type"] == "instance" && node["component"] == name
        end
      end
    end

    # Import the exact transitive set of definitions, never replacing an
    # unrelated local component, or one modified since the previous pull.
    def pull(reference : String, source : JSON::Any, names : String | Array(String))
      definitions = Map.new
      roots = names.is_a?(String) ? [names] : names
      roots.each { |name| collect(source, name, definitions, Set(String).new) }
      definitions.each_key { |key| check_owner(reference, key) }
      old = Map.new
      definitions.each do |key, definition|
        old[key] = library[key] if library.has_key?(key)
        library[key] = definition.clone
        links[key] = JSON.parse({source: reference, digest: digest(definition)}.to_json)
      end
      definitions.each { |key, item| repair(key, old[key]? || item, item, definitions) }
      definitions.each_key do |key|
        instance = JSON.parse({id: "preview", type: "instance", component: key}.to_json)
        Templates.new(@data).resolve(instance)
      end
    end

    private def digest(definition)
      Digest::SHA256.hexdigest(definition.to_json)
    end

    private def check_owner(reference, name)
      return unless local = library[name]?
      link = links[name]?
      unless link && link["source"] == reference && link["digest"] == digest(local)
        raise ArgumentError.new("Local component '#{name}' conflicts with #{reference}")
      end
    end

    private def collect(source, name : String, definitions, active) : Nil
      return if definitions.has_key?(name)
      raise ArgumentError.new("Recursive component '#{name}'") unless active.add?(name)
      raise ArgumentError.new("Too many nested components") if active.size > 64
      if link = source["component_links"]?.try(&.[name]?)
        raise ArgumentError.new("Link '#{name}' directly from #{link["source"]}")
      end
      definition = source["components"]?.try(&.[name]?) || raise ArgumentError.new("Missing component '#{name}'")
      walk_instances(definition["root"]) do |node|
        collect(source, node["component"].as_s, definitions, active) if node["type"] == "instance"
        if style = node["class"]?.try(&.as_s)
          shared = source["styles"][style]
          styles = (@data.as_h["styles"] ||= JSON.parse("{}")).as_h
          raise ArgumentError.new("Conflicting style '#{style}'") if styles[style]? && styles[style] != shared
          styles[style] = shared.clone
        end
      end
      active.delete(name)
      definitions[name] = definition
    end
  end
end

module Garnet::Editor
  # Inspect saved snapshots, just like the player. The same pull used by the
  # review catches missing nested dependencies and incompatible overrides.
  @[Plugin(id: "ui.component_links")]
  class UIComponentValidator < Validator
    def codes : Hash(String, String)
      {"stale_ui_component"   => "Review changes from the source screen",
       "invalid_ui_component" => "Repair a broken component link or make it local"}
    end

    def validate(database : Content::AssetDatabase, report : ProblemReport) : Nil
      screens = {} of String => JSON::Any
      database.entries("ui").each do |entry|
        screens[entry.reference] = JSON.parse(File.read(File.join(database.root, entry.path)))
      rescue error
        report.add(entry, "invalid_ui_component", :error, error.message || "Cannot read UI screen")
      end
      database.entries("ui").each do |entry|
        screen = screens[entry.reference]? || next
        begin
          verify(entry, screen, screens, report)
        rescue error
          report.add(entry, "invalid_ui_component", :error, error.message || "Invalid component link")
        end
      end
    end

    private def verify(entry, screen, screens, report)
      links = screen["component_links"]?.try(&.as_h) || return
      links.keys.group_by { |name| links[name]["source"].as_s }.each do |source, names|
        raise ArgumentError.new("Cannot link a screen to itself") if source == entry.reference
        library = screens[source]? || raise ArgumentError.new("Missing screen #{source}")
        draft = screen.clone
        UIComponentLinks.new(draft).pull(source, library, names)
        next if draft == screen
        UIDocument.new("ui", draft).validate
        report.add(entry, "stale_ui_component", :warning, "Review #{names.join(", ")} from #{source}")
      end
    end
  end
end

require "../animation_assets"
require "./modes"
require "garnet-ui"

module Garnet::Editor
  @[Plugin(id: "ui.documents")]
  class UIDocuments < DocumentPlugin
    def register(documents : SceneData::DocumentRegistry) : Nil
      documents.register(UIDocumentType.new("ui"))
      documents.register(UIDocumentType.new("theme"))
    end
  end

  class UIDocumentType < SceneData::DocumentType
    getter kind : String

    def initialize(@kind : String)
    end

    def extensions : Array(String)
      [".#{kind}.json"]
    end

    def open(registry : SceneData::Registry, source : String | JSON::Any) : SceneData::AssetDocument
      UIDocument.new(kind, source.is_a?(String) ? JSON.parse(source) : source)
    end

    def create_blank(registry : SceneData::Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : SceneData::AssetDocument
      return open(registry, UI::ThemeAsset.new.to_json) if kind == "theme"
      open(registry, {schema: UI::Declarative::SCHEMA, version: 1,
                      root: {id: "screen", type: "column", style: {width: "100%", height: "100%", padding: 24, gap: 12, background: "background"}, children: [] of String}}.to_json)
    end

    def document_schema(registry : SceneData::Registry, subschema : String? = nil) : JSON::Any
      if kind == "theme"
        return JSON.parse({type: "object", required: ["schema"], properties: {
          schema: {const: UI::ThemeAsset::SCHEMA}, base: {enum: %w[dark light]},
          colors: {type: "object"}, spacing: {type: "object"}, radii: {type: "object"}, typography: {type: "object"},
        }}.to_json)
      end
      node = {type: "object", required: %w[id type], properties: {
        id: {type: "string"}, type: {enum: UI::Declarative::Catalog::ENTRIES.keys + ["instance"]}, style: {type: "object", propertyNames: {anyOf: [{enum: UI::Declarative::Catalog::STYLE_KEYS}, {pattern: "^x-"}]}},
        action: {type: "string"}, arguments: {type: "object"},
        component: {type: "string"}, props: {type: "object"}, variant: {type: "string"}, overrides: {type: "object"},
        slot: {type: "boolean"}, slots: {type: "object", additionalProperties: {type: "array", items: {"$ref" => "#/definitions/node"}}},
        children: {type: "array", items: {"$ref" => "#/definitions/node"}},
      }}
      target = {type: "object", required: %w[id field], properties: {id: {type: "string"}, field: {type: "string"}, format: {type: "string"}}}
      input = {type: "object", required: %w[type targets], properties: {
        type: {enum: %w[string boolean number]}, default: {type: %w[string boolean number]},
        targets: {type: "array", minItems: 1, items: target},
      }}
      link = {type: "object", required: %w[source digest], properties: {
        source: {type: "string"}, digest: {type: "string"},
      }}
      component = {type: "object", required: ["root"], properties: {
        layer_keys: {type: "object", additionalProperties: {type: "string"}},
        root: {"$ref" => "#/definitions/node"}, inputs: {type: "object", additionalProperties: input}, variants: {type: "object"},
      }}
      models = UI::Declarative::ModelSchema.all.to_h do |model|
        definitions = model.definitions.transform_values do |command|
          {destination: command.destination, arguments: command.arguments.to_h { |field| {field.key, field.schema} }}
        end
        form = model.form.try(&.fields.to_h { |field| {field.key, field.schema} })
        {model.name, {fields: model.fields, form: form, commands: model.commands, definitions: definitions, scenarios: model.scenarios.keys, collections: model.collections.transform_values(&.fields)}}
      end
      widgets = UI::Declarative::Catalog::ENTRIES.transform_values do |item|
        {group: item.group, fields: item.fields, container: item.container,
         properties: item.properties.to_h { |property| {property.key, property.schema} }}
      end
      JSON.parse({type: "object", required: %w[schema root], definitions: {node: node, component: component},
                  properties: {schema: {const: UI::Declarative::SCHEMA}, model: {type: "string"}, root: {"$ref" => "#/definitions/node"}, theme: {type: "string"}, component_links: {type: "object", additionalProperties: link}, components: {type: "object", additionalProperties: {"$ref" => "#/definitions/component"}}, styles: {type: "object"}},
                  "x-models": models,
                  "x-widgets": widgets}.to_json)
    end

    def operations_schema(registry : SceneData::Registry) : JSON::Any
      fields = {"replace_document" => %w[value]}
      if kind == "theme"
        fields["set_token"] = %w[group name value]
        fields["set_base"] = %w[value]
      else
        fields.merge!({"add_node" => %w[parent node], "move_node" => %w[id parent], "remove_node" => %w[id],
                       "update_node" => %w[id values], "set_style" => %w[id values], "set_theme" => %w[value], "set_model" => %w[value]})
      end
      variants = fields.map { |op, keys| {type: "object", required: ["op"] + keys, properties: {op: {const: op}}} }
      JSON.parse({type: "array", items: {oneOf: variants}}.to_json)
    end
  end

  # Apply edits on a private copy. Keep extension fields on round trips and
  # use the game's parser to reject changes before publishing a revision.
  class UIDocument < SceneData::SnapshotAssetDocument
    getter kind : String
    @data : JSON::Any

    def initialize(@kind : String, source : JSON::Any)
      @data = source.clone
      check(@data)
    end

    def tree : JSON::Any
      @data.clone
    end

    def model_name
      @data["model"]?.try(&.as_s?) if kind == "ui"
    end

    def validate : Nil
      check(@data)
      return unless kind == "ui"
      document = UI::Declarative::Document.from_any(@data)
      validate_navigation(document.root)
      document.validate_bindings!
    rescue error : ArgumentError
      raise SceneData::Error.new(error.message || "Invalid UI document", code: "invalid_value")
    end

    # Validate resolved components and slots. A nested stack owns its own
    # buttons, even when it is itself a page in the surrounding stack.
    private def validate_navigation(node, pages = {} of String => Bool, source = "") : Nil
      if node.type == "stack"
        pages = node.children.to_h { |page| {page.id, page.flag?("modal")} }
        raise ArgumentError.new("Page ID 'back' is reserved for navigation") if pages.has_key?("back")
        initial = node.attributes["start"]?.try(&.as_s) || node.children.first.id
        raise ArgumentError.new("Choose a non-modal start page for #{node.id}") unless pages[initial]? == false
        node.children.each { |page| validate_navigation(page, pages, page.id) }
        return
      end
      if !pages.empty? && (target = node.attributes["navigate"]?.try(&.as_s)) && target != "back"
        raise ArgumentError.new("Unknown destination '#{target}' on #{node.id}") unless pages.has_key?(target)
        if source == target || (pages[source] && pages[target])
          raise ArgumentError.new("Invalid navigation from #{source} to #{target} on #{node.id}")
        end
      end
      node.children.each { |child| validate_navigation(child, pages, source) }
    end

    def metadata : Hash(String, JSON::Any)
      result = super
      if kind == "ui"
        issues = UI::Declarative::Document.from_any(@data).binding_issues
        result["binding_issues"] = JSON.parse(issues.map { |id, message| {id: id, message: message} }.to_json) if @data["model"]? || !issues.empty?
      end
      result
    end

    protected def restore(tree : JSON::Any) : Nil
      @preview_patch = nil
      @structure_revision &+= 1
      @data = tree
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      check_revision(expected_revision)
      if simple_edit?(operations)
        return edit_property(operations.first)
      end
      draft = tree
      operations.each do |op|
        check_operation_revision(op.as_h)
        if op["op"].as_s == "replace_document"
          draft = op["value"].clone
        elsif kind == "theme"
          edit_theme(draft, op)
        else
          edit_screen(draft, op)
        end
      end
      return [] of JSON::Any if draft == @data
      check(draft)
      inverse = JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => tree})
      record(@data)
      @preview_patch = nil
      @structure_revision &+= 1
      @data = draft
      [inverse]
    rescue ex : KeyError | TypeCastError | IndexError | ArgumentError | OverflowError
      raise SceneData::Error.new(ex.message || "Invalid UI edit", code: "invalid_value")
    end

    # Changes to a leaf do not invalidate the layer tree. Path copying keeps
    # sibling subtrees shared between immutable history revisions.
    getter preview_patch : Tuple(String, String | UI::Declarative::StyleSpec)?
    getter structure_revision = 0_u64

    private def simple_edit?(ops)
      return false unless kind == "ui" && ops.size == 1
      op = ops.first
      return true if op["op"].as_s == "set_style"
      op["op"].as_s == "update_node" && op["values"].as_h.each_key.none? { |key| key.in?("id", "type", "children", "component", "variant", "slots", "overrides", "props") }
    end

    private def copy_path(node, id) : JSON::Any?
      return JSON::Any.new(node.as_h.dup) if node["id"].as_s == id
      children = node["children"]?.try(&.as_a) || return
      children.each_with_index do |child, index|
        if copy = copy_path(child, id)
          siblings = children.dup
          siblings[index] = copy
          return JSON::Any.new(node.as_h.merge({"children" => JSON::Any.new(siblings)}))
        end
      end
      nil
    end

    private def edit_property(op)
      check_operation_revision(op.as_h)
      id = op["id"].as_s
      root = copy_path(@data["root"], id) || raise ArgumentError.new("Missing widget #{id}")
      draft = JSON::Any.new(@data.as_h.merge({"root" => root}))
      node = lookup(root, id)
      if op["op"].as_s == "set_style" && (style = node["style"]?)
        node.as_h["style"] = JSON::Any.new(style.as_h.dup)
      end
      edit_screen(draft, op)
      old = lookup(@data["root"], id)
      return [] of JSON::Any if node == old
      if node["type"].as_s == "instance" || node["class"]? || node["sizes"]? || node["children"]?
        check(draft)
      else
        check_nodes(node)
        UI::Declarative::NodeSpec.from_any(node)
      end
      keys = changed_keys(op, old, node)
      values = keys.to_h { |key| {key, old[key]?.try(&.clone) || JSON::Any.new(nil)} }
      inverse = JSON.parse({op: "update_node", id: id, values: values}.to_json)
      @structure_revision &+= 1 if old["style"]?.try(&.["visible"]?) != node["style"]?.try(&.["visible"]?)
      remember_patch(node, id, op, keys)
      record(@data)
      @data = draft
      [inverse]
    end

    private def changed_keys(op, old, node)
      keys = op["op"].as_s == "set_style" ? ["style"] : op["values"].as_h.keys
      keys << "arguments" if old["arguments"]? != node["arguments"]? && !keys.includes?("arguments")
      keys
    end

    private LAYOUT_KEYS = %w[width height min_width max_width min_height max_height basis
      padding padding_left padding_right padding_top padding_bottom padding_start padding_end gap grow shrink
      margin margin_left margin_right margin_top margin_bottom margin_start margin_end x y absolute pin_right pin_bottom wrap align justify writing_direction]

    private def direct_layout?(node, keys)
      node["type"].as_s.in?("column", "row", "panel", "label", "spacer", "progress", "button") &&
        !node["class"]? && !node["sizes"]? && !node["modal"]? && keys.all? { |key| LAYOUT_KEYS.includes?(key) }
    end

    # Use the same eligibility rules as a committed edit without recording
    # a temporary change or cloning the rest of the screen.
    def preview_layout(id, key, value)
      node = UIDocument.find(@data["root"], id) || return
      return unless direct_layout?(node, {key})
      style = node["style"]?.try(&.clone) || return
      style.as_h[key] = value if value
      UI::Declarative::StyleSpec.from_any(style)
    end

    private def remember_patch(node, id, op, keys)
      @preview_patch = nil
      if keys == ["text"] && node["type"].as_s == "label" && !node["bind"]? && !node["locale_key"]?
        @preview_patch = {id, node["text"]?.try(&.as_s) || ""}
      elsif op["op"].as_s == "set_style" && direct_layout?(node, op["values"].as_h.each_key)
        @preview_patch = {id, UI::Declarative::StyleSpec.from_any(node["style"]?.try(&.clone))}
      end
    end

    def self.walk(node : JSON::Any, & : JSON::Any, Int32 ->) : Nil
      pending = [{node, 0}]
      while item = pending.pop?
        current, depth = item
        yield current, depth
        current["children"]?.try(&.as_a.reverse_each { |child| pending << {child, depth + 1} })
      end
    end

    def self.find(root, id) : JSON::Any?
      walk(root) { |node, _| return node if node["id"].as_s == id }
      nil
    end

    private def check(data)
      if version = data["version"]?
        raise ArgumentError.new("Unsupported UI version") unless version.as_i == 1
      end
      if kind == "theme"
        check_theme(data)
        return
      end
      data["theme"]?.try(&.as_s)
      check_nodes(data["root"])
      UI::Declarative::Document.from_any(data)
    rescue ex : KeyError | TypeCastError | ArgumentError | OverflowError
      raise SceneData::Error.new(ex.message || "Invalid UI asset", code: "invalid_value")
    end

    private def check_nodes(root)
      ids = Set(String).new
      UIDocument.walk(root) do |node, depth|
        raise ArgumentError.new("UI hierarchy exceeds the runtime limit") if depth >= 64 || ids.size >= 9999
        id = node["id"].as_s
        raise ArgumentError.new("Enter a unique widget ID") if id.strip.empty? || !ids.add?(id)
        %w[text markup locale_key bind action test_id].each { |key| node[key]?.try(&.as_s) }
        if node["type"].as_s == "progress" && (value = node["value"]?)
          raise ArgumentError.new("Progress must be 0 to 1") unless (0.0..1.0).includes?(value.raw.as(Int64 | Float64).to_f)
        end
        check_style(node["style"]) if node["style"]?
      end
    end

    private def check_theme(data)
      data["base"]?.try(&.as_s)
      %w[colors radii spacing typography].each do |group|
        next unless map = data[group]?
        map.as_h.each_value do |value|
          next if group == "colors"
          num = value.raw.as(Int64 | Float64).to_f32
          raise ArgumentError.new("Invalid #{group} token") unless num.finite? && num >= 0
        end
      end
      UI::ThemeAsset.from_any(data).to_theme
    end

    private def check_style(style)
      style.as_h.each do |key, value|
        case key
        when "align"                                    then raise ArgumentError.new("Unknown alignment") unless value.as_s.in?("start", "end", "center", "stretch")
        when "justify"                                  then raise ArgumentError.new("Unknown justification") unless value.as_s.in?("start", "end", "center", "space_between", "space_around", "space_evenly")
        when "direction"                                then raise ArgumentError.new("Unknown direction") unless value.as_s.in?("column", "row", "row_reverse", "column_reverse")
        when "enabled", "visible", "clip"               then value.as_bool
        when "background", "foreground", "border_color" then value.as_s
        when "width", "height", "grow", "shrink", "margin", "border", "padding", "gap", "radius", "font_size"
          check_length(key, value)
        end
      end
      parsed = UI::Declarative::StyleSpec.from_any(style)
      theme = UI::Theme.dark
      parsed.to_ui_style(theme)
      parsed.to_box_style(theme)
      parsed.resolved_foreground(theme)
      parsed.resolved_font_size(theme)
    end

    private def check_length(key, value)
      if value.as_s? && key.in?("padding", "gap", "radius", "font_size")
        raise ArgumentError.new("Unknown token") unless UI::ThemeAsset::KNOWN_TOKENS.has_key?(value.as_s)
        return
      end
      num = key.in?("width", "height") ? value.to_s.rchop('%').to_f32? : value.raw.as(Int64 | Float64).to_f32
      raise ArgumentError.new("Invalid #{key}") unless num && num.finite? && (num >= 0 || key == "margin")
    end

    private def edit_theme(data, op)
      case op["op"].as_s
      when "set_base"
        data.as_h["base"] = op["value"]
      when "set_token"
        group = op["group"].as_s
        raise ArgumentError.new("Unknown token group") unless group.in?("colors", "radii", "spacing", "typography")
        tokens = data.as_h[group] ||= JSON::Any.new({} of String => JSON::Any)
        patch(tokens, op["name"].as_s, op["value"])
      else raise ArgumentError.new("Unknown theme operation")
      end
    end

    private def patch(target, key, value)
      value.raw.nil? ? target.as_h.delete(key) : (target.as_h[key] = value.clone)
    end

    private def lookup(root, id)
      UIDocument.find(root, id) || raise ArgumentError.new("Missing widget #{id}")
    end

    # Structural edits already operate on a private draft. Repair references
    # there so undo restores names, focus links and routes together.
    private def relink(root, ids, replacement = nil)
      UIDocument.walk(root) do |node, _|
        if (target = node["navigate"]?) && target != "back" && ids.includes?(target.as_s)
          patch(node, "navigate", replacement || JSON::Any.new(nil))
        end
        if node["type"]? == "stack" && (start = node["start"]?) && ids.includes?(start.as_s)
          first = node["children"].as_a.find { |page| page["modal"]? != true }
          patch(node, "start", replacement || first.try(&.["id"]) || JSON::Any.new(nil))
        end
        node["focus"]?.try { |focus| relink_focus(focus, ids, replacement) }
      end
    end

    private def relink_focus(focus, ids, replacement)
      focus.as_h.keys.each do |direction|
        patch(focus, direction, replacement || JSON::Any.new(nil)) if ids.includes?(focus[direction].as_s)
      end
    end

    private def edit_screen(data, op)
      root = data["root"]
      case action = op["op"].as_s
      when "set_model", "set_theme"
        op["value"].as_s unless op["value"].raw.nil?
        patch(data, action.lchop("set_"), op["value"])
      when "update_node", "set_style"
        update_widget(root, action, op)
      when "add_node", "move_node", "remove_node"
        node = action == "add_node" ? op["node"].clone : detach(root, op["id"].as_s)
        if action == "remove_node"
          ids = Set(String).new
          UIDocument.walk(node) { |child, _| ids << child["id"].as_s }
          relink(root, ids)
          return
        end
        # Looking up the destination after removal makes cycles impossible.
        parent = lookup(root, op["parent"].as_s)
        raise ArgumentError.new("Select a container") unless UI::Declarative::Catalog.lookup(parent["type"].as_s).container
        children = (parent.as_h["children"] ||= JSON::Any.new([] of JSON::Any)).as_a
        index = op["index"]?.try(&.as_i) || children.size
        raise ArgumentError.new("Invalid insertion index") unless (0..children.size).includes?(index)
        children.insert(index, node)
      else raise ArgumentError.new("Unknown UI operation")
      end
    end

    private def update_widget(root, action, op)
      node = lookup(root, op["id"].as_s)
      target = action == "set_style" ? (node.as_h["style"] ||= JSON::Any.new({} of String => JSON::Any)) : node
      changes = op["values"].as_h
      if action == "update_node" && changes.has_key?("action") && changes["action"] != node["action"]? && !changes.has_key?("arguments")
        node.as_h.delete("arguments")
      end
      changes.each { |key, value| patch(target, key, value) }
      if action == "update_node" && (name = op["values"]["id"]?)
        relink(root, Set{op["id"].as_s}, name)
      end
    end

    private def detach(root, id)
      UIDocument.walk(root) do |node, _|
        if children = node["children"]?.try(&.as_a)
          if index = children.index { |child| child["id"].as_s == id }
            return children.delete_at(index)
          end
        end
      end
      raise ArgumentError.new("Cannot remove or move #{id}")
    end
  end
end

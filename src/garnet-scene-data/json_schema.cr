module Garnet::SceneData
  # JSON Schemas (draft 2020-12) of the scene formats, generated from the
  # same definitions the loader validates against, so editors, CI and agents
  # can check files without running Garnet.
  #
  # - `.operations` describes a JSON array of `Operation`s, as `garnet scene
  #   apply` and the editor's MCP server take them.
  # - `.document(registry)` describes a version 1 scene document whose
  #   components are the ones *registry* knows, each with its fields.
  # - `.data_operations` and `.data(registry, id)` describe `DataOperation`s
  #   and data assets of one data schema.
  module JSONSchema
    DIALECT = "https://json-schema.org/draft/2020-12/schema"

    private NONE = [] of String

    # Fields each operation requires, and the ones it also accepts.
    OPERATION_FIELDS = {
      "set"              => { %w[node component key value], NONE },
      "unset"            => { %w[node component key], NONE },
      "set_override"     => { %w[node source component key value], NONE },
      "reset_override"   => { %w[node source component key], NONE },
      "add_component"    => { %w[node component value], NONE },
      "set_component"    => { %w[node component value], NONE },
      "remove_component" => { %w[node component], NONE },
      "add_node"         => { %w[parent node], %w[factory name index] },
      "instantiate"      => { %w[parent node asset], %w[name index] },
      "insert_node"      => { %w[parent value], %w[index] },
      "remove_node"      => { %w[node], NONE },
      "move_node"        => { %w[node parent], %w[index] },
      "reparent"         => { %w[node parent], NONE },
      "reorder"          => { %w[node offset], NONE },
      "duplicate"        => { %w[node copy], NONE },
      "rename"           => { %w[node], %w[name] },
      "set_active"       => { %w[node value], NONE },
      "restore_node"     => { %w[node value], NONE },
      "replace_document" => { %w[value], NONE },
      "revert"           => { %w[node], %w[component key] },
    }

    # The JSON type of each operation field.
    FIELD_TYPES = {
      "node" => "string", "component" => "string", "key" => "string", "parent" => "string",
      "source" => "string", "asset" => "string", "factory" => "string", "copy" => "string",
      "name" => "string", "index" => "integer", "offset" => "integer",
    }

    # A JSON array of scene operations.
    def self.operations : JSON::Any
      variants = OPERATION_FIELDS.map do |op, (required, optional)|
        properties = {"op" => object({"const" => JSON::Any.new(op)}), "revision" => object({"type" => string("integer"), "minimum" => JSON::Any.new(0_i64)})}
        (required + optional).each do |field|
          properties[field] = FIELD_TYPES[field]?.try { |type| object({"type" => string(type)}) } || object({} of String => JSON::Any)
        end
        object({
          "type"                 => string("object"),
          "properties"           => JSON::Any.new(properties),
          "required"             => strings(["op"] + required),
          "additionalProperties" => JSON::Any.new(false),
        })
      end
      object({
        "$schema"     => string(DIALECT),
        "$id"         => string("https://garnet-engine.dev/schemas/scene-operations.json"),
        "title"       => string("Garnet scene operations"),
        "description" => string("Edits applied as one undoable batch. `revision`, when present, must equal the document revision when the batch starts."),
        "type"        => string("array"),
        "items"       => object({"oneOf" => JSON::Any.new(variants)}),
      })
    end

    # A version 1 scene document with *registry*'s components.
    def self.document(registry : Registry) : JSON::Any
      components = registry.schemas.sort_by(&.id).map { |schema| component(schema) }
      component_ref = components.empty? ? object({"type" => string("object")}) : object({"oneOf" => JSON::Any.new(components)})
      node = object({
        "type"       => string("object"),
        "properties" => object({
          "id"         => object({"type" => string("string"), "minLength" => JSON::Any.new(1_i64)}),
          "name"       => object({"type" => string("string")}),
          "active"     => object({"type" => string("boolean"), "description" => string("false turns the node and its subtree off")}),
          "factory"    => factory_ids(registry),
          "instance"   => object({"type" => string("string"), "description" => string("Places another scene asset by ID")}),
          "components" => object({"type" => string("array"), "items" => component_ref}),
          "children"   => object({"type" => string("array"), "items" => object({"$ref" => string("#/$defs/node")})}),
          "overrides"  => object({"type" => string("array"), "items" => object({"type" => string("object")}),
                                 "description" => string("Field overrides of an instance: node, component, version, values")}),
          "removed_nodes" => object({"type" => string("array"), "items" => object({"type" => string("string")}),
                                     "description" => string("Source nodes an instance removes, by source-local ID")}),
          "added_nodes" => object({"type" => string("object"), "additionalProperties" => object({"type" => string("array"), "items" => object({"$ref" => string("#/$defs/node")})}),
                                   "description" => string("Nodes an instance adds, keyed by the source-local ID of their parent")}),
          "removed_components" => object({"type" => string("array"), "items" => object({"type" => string("object")}),
                                          "description" => string("Source components an instance removes: node, component")}),
          "added_components" => object({"type" => string("array"), "items" => object({"type" => string("object")}),
                                        "description" => string("Components an instance adds: node, type, version, values")}),
        }),
        "required"             => strings(["id"]),
        "additionalProperties" => JSON::Any.new(false),
      })
      object({
        "$schema"    => string(DIALECT),
        "$id"        => string("https://garnet-engine.dev/schemas/scene.json"),
        "title"      => string("Garnet scene document"),
        "type"       => string("object"),
        "properties" => object({
          "version" => object({"const" => JSON::Any.new(1_i64)}),
          "root"    => object({"$ref" => string("#/$defs/node")}),
        }),
        "required"             => strings(%w[version root]),
        "additionalProperties" => JSON::Any.new(false),
        "$defs"                => object({"node" => node}),
      })
    end

    private def self.component(schema : Schema) : JSON::Any
      properties = {} of String => JSON::Any
      required = [] of String
      schema.fields.each do |field|
        properties[field.key] = field_schema(field)
        required << field.key if field.required? && field.default.nil?
      end
      values = object({
        "type"                 => string("object"),
        "properties"           => JSON::Any.new(properties),
        "required"             => strings(required),
        "additionalProperties" => JSON::Any.new(false),
      })
      described = {
        "type"                 => string("object"),
        "title"                => string(schema.label || schema.id),
        "properties"           => object({"type" => object({"const" => string(schema.id)}), "version" => object({"type" => string("integer"), "maximum" => JSON::Any.new(schema.version.to_i64)}), "values" => values}),
        "required"             => strings(%w[type version values]),
        "additionalProperties" => JSON::Any.new(false),
      }
      schema.description.try { |text| described["description"] = string(text) }
      JSON::Any.new(described)
    end

    # Fields each data operation requires, and the ones it also accepts.
    DATA_OPERATION_FIELDS = {
      "set"              => { %w[key value], %w[row] },
      "unset"            => { %w[key], %w[row] },
      "set_row"          => { %w[value], %w[row] },
      "add_row"          => { %w[row], %w[value index] },
      "remove_row"       => { %w[row], NONE },
      "move_row"         => { %w[row index], NONE },
      "rename_row"       => { %w[row id], NONE },
      "replace_document" => { %w[value], NONE },
    }

    # A JSON array of `DataOperation`s.
    def self.data_operations : JSON::Any
      types = {"row" => "string", "key" => "string", "id" => "string", "index" => "integer"}
      variants = DATA_OPERATION_FIELDS.map do |op, (required, optional)|
        properties = {"op" => object({"const" => JSON::Any.new(op)}), "revision" => object({"type" => string("integer"), "minimum" => JSON::Any.new(0_i64)})}
        (required + optional).each do |field|
          properties[field] = types[field]?.try { |type| object({"type" => string(type)}) } || object({} of String => JSON::Any)
        end
        object({
          "type"                 => string("object"),
          "properties"           => JSON::Any.new(properties),
          "required"             => strings(["op"] + required),
          "additionalProperties" => JSON::Any.new(false),
        })
      end
      object({
        "$schema"     => string(DIALECT),
        "$id"         => string("https://garnet-engine.dev/schemas/data-operations.json"),
        "title"       => string("Garnet data operations"),
        "description" => string("Edits of a data asset applied as one undoable batch. `row` names the row in a table and is omitted for a record. `revision`, when present, must equal the document revision when the batch starts."),
        "type"        => string("array"),
        "items"       => object({"oneOf" => JSON::Any.new(variants)}),
      })
    end

    # A version 1 data document of data schema *id*, as a table or one record.
    def self.data(registry : Registry, id : String) : JSON::Any
      schema = registry.data_schema(id)
      properties = {} of String => JSON::Any
      required = [] of String
      schema.fields.each do |field|
        properties[field.key] = field_schema(field)
        required << field.key if field.required? && field.default.nil?
      end
      values = object({
        "type"                 => string("object"),
        "properties"           => JSON::Any.new(properties),
        "required"             => strings(required),
        "additionalProperties" => JSON::Any.new(false),
      })
      row = object({
        "type"                 => string("object"),
        "properties"           => object({"id" => object({"type" => string("string"), "minLength" => JSON::Any.new(1_i64)}), "values" => values}),
        "required"             => strings(%w[id]),
        "additionalProperties" => JSON::Any.new(false),
      })
      described = {
        "$schema"    => string(DIALECT),
        "$id"        => string("https://garnet-engine.dev/schemas/data/#{id}.json"),
        "title"      => string(schema.label || id),
        "type"       => string("object"),
        "properties" => object({
          "version"        => object({"const" => JSON::Any.new(1_i64)}),
          "schema"         => object({"const" => string(id)}),
          "schema_version" => object({"type" => string("integer"), "minimum" => JSON::Any.new(1_i64), "maximum" => JSON::Any.new(schema.version.to_i64)}),
          "value"          => values,
          "rows"           => object({"type" => string("array"), "items" => row}),
        }),
        "required"             => strings(%w[version schema]),
        "oneOf"                => JSON::Any.new([object({"required" => strings(%w[value])}), object({"required" => strings(%w[rows])})]),
        "additionalProperties" => JSON::Any.new(false),
      }
      schema.description.try { |text| described["description"] = string(text) }
      JSON::Any.new(described)
    end

    # The JSON Schema of one field's value.
    def self.field_schema(field : Field) : JSON::Any
      result = value_schema(field)
      field.label.try { |label| result["title"] = string(label) }
      field.doc.try { |text| result["description"] = string(text) }
      result["readOnly"] = JSON::Any.new(true) if field.read_only?
      field.default.try { |value| result["default"] = value }
      attach_garnet_extensions(result, field)
      if field.doc.nil? && (type = field.reference_type) && (field.kind.entity? || field.kind.asset?)
        result["description"] = string(field.kind.entity? ? "ID of a node with a #{type} component" : "ID of a #{type} asset")
      end
      if field.required? || !field.default.nil?
        JSON::Any.new(result)
      else
        object({"anyOf" => JSON::Any.new([JSON::Any.new(result), object({"type" => string("null")})])})
      end
    end

    private def self.attach_garnet_extensions(result : Hash(String, JSON::Any), field : Field) : Nil
      field.group.try { |group| result["x-garnet-group"] = string(group) }
      field.step.try { |step| result["x-garnet-step"] = JSON::Any.new(step) }
      field.units.try { |units| result["x-garnet-units"] = string(units) }
      if expr = field.visible_if_expr
        result["x-garnet-visible-if"] = string(expr)
      elsif cond = field.visible_if
        result["x-garnet-visible-if"] = object({"field" => string(cond[0]), "equals" => cond[1]})
      end
    end

    private def self.value_schema(field : Field) : Hash(String, JSON::Any)
      kind = field.kind
      return vector_schema(field) if kind.components
      collection_schema(field) || structured_schema(field) || scalar_schema(field)
    end

    private def self.collection_schema(field : Field) : Hash(String, JSON::Any)?
      case field.kind
      when .enum?
        {"enum" => strings(field.options || [] of String)}
      when .bit_flags?
        {"type" => string("array"), "items" => object({"enum" => strings(field.options || [] of String)}), "uniqueItems" => JSON::Any.new(true)}
      when .array?, .set?
        schema = {"type" => string("array"), "items" => field.element.try { |element| field_schema(element) } || object({} of String => JSON::Any)}
        schema["uniqueItems"] = JSON::Any.new(true) if field.kind.set?
        schema
      when .map?
        {"type" => string("object"), "additionalProperties" => field.element.try { |element| field_schema(element) } || object({} of String => JSON::Any)}
      end
    end

    private def self.structured_schema(field : Field) : Hash(String, JSON::Any)?
      case field.kind
      when .record?       then record_schema(field.fields)
      when .tagged_union? then tagged_union_schema(field)
      end
    end

    private def self.record_schema(children : Array(Field)) : Hash(String, JSON::Any)
      {"type"       => string("object"),
       "properties" => JSON::Any.new(children.to_h { |child| {child.key, field_schema(child)} }),
       "required"   => strings(children.select { |child| child.required? && child.default.nil? }.map(&.key))}
    end

    private def self.tagged_union_schema(field : Field) : Hash(String, JSON::Any)
      disc = field.tag_field || "type"
      options = (field.variants || [] of VariantField).map do |variant|
        props = {disc => object({"const" => string(variant.tag)})}
        req = [disc]
        variant.fields.each do |child|
          props[child.key] = field_schema(child)
          req << child.key if child.required? && child.default.nil?
        end
        object({"type" => string("object"), "properties" => JSON::Any.new(props), "required" => strings(req), "additionalProperties" => JSON::Any.new(false)})
      end
      {"oneOf" => JSON::Any.new(options)}
    end

    private def self.scalar_schema(field : Field) : Hash(String, JSON::Any)
      case field.kind
      when .boolean?                                           then {"type" => string("boolean")}
      when .integer?                                           then bounded({"type" => string("integer")}, field)
      when .number?, .time_span?                               then bounded({"type" => string("number")}, field)
      when .asset?, .entity?, .persistent_ref?, .gameplay_tag? then {"type" => string("string"), "minLength" => JSON::Any.new(1_i64)}
      when .tag_container?                                     then {"type" => string("array"), "items" => object({"type" => string("string"), "minLength" => JSON::Any.new(1_i64)})}
      when .action?, .curve?, .gradient?                       then {"type" => string("object")}
      else                                                          {"type" => string("string")}
      end
    end

    # Vectors are bounded per component; colors take 3 or 4 numbers.
    private def self.vector_schema(field : Field) : Hash(String, JSON::Any)
      count = (field.kind.components || 0).to_i64
      low = field.kind.color? ? 3_i64 : count
      elem_type = field.kind.i_vec2? ? "integer" : "number"
      items = field.kind.color? || field.kind.quaternion? ? {"type" => string(elem_type)} : bounded({"type" => string(elem_type)}, field)
      {"type" => string("array"), "items" => JSON::Any.new(items), "minItems" => JSON::Any.new(low), "maxItems" => JSON::Any.new(count)}
    end

    private def self.bounded(schema : Hash(String, JSON::Any), field : Field) : Hash(String, JSON::Any)
      field.minimum.try { |low| schema["minimum"] = JSON::Any.new(low) }
      field.maximum.try { |high| schema["maximum"] = JSON::Any.new(high) }
      schema
    end

    private def self.factory_ids(registry : Registry) : JSON::Any
      ids = registry.factories.sort
      ids.empty? ? object({"type" => string("string")}) : object({"enum" => strings(ids)})
    end

    private def self.object(values : Hash(String, JSON::Any)) : JSON::Any
      JSON::Any.new(values)
    end

    private def self.string(text : String) : JSON::Any
      JSON::Any.new(text)
    end

    private def self.strings(items : Enumerable(String)) : JSON::Any
      JSON::Any.new(items.map { |item| JSON::Any.new(item) })
    end
  end
end

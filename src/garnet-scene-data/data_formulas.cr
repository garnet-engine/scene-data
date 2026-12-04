require "garnet-expression"
require "./data"

module Garnet::SceneData
  # A validation, formula, reference, or lint problem in a `DataDocument`,
  # optionally pinned to one cell (`row` and `key`).
  record DataProblem,
    message : String,
    code : String = "invalid",
    severity : Symbol = :error,
    source : String = "validation",
    row : String? = nil,
    key : String? = nil do
    def path : String?
      if (row_id = row) && (col = key)
        "rows.#{row_id}.#{col}"
      elsif row_id = row
        "rows.#{row_id}"
      elsif col = key
        col
      end
    end

    def to_json_any : JSON::Any
      entry = {
        "code"     => JSON::Any.new(code),
        "severity" => JSON::Any.new(severity.to_s),
        "source"   => JSON::Any.new(source),
        "message"  => JSON::Any.new(message),
      }
      row.try { |value| entry["row"] = JSON::Any.new(value) }
      key.try { |value| entry["key"] = JSON::Any.new(value) }
      path.try { |value| entry["path"] = JSON::Any.new(value) }
      JSON::Any.new(entry)
    end
  end

  # Typed column formula and view filter compiler/evaluator for `DataDocument`,
  # backed by `Garnet::Expression`.
  #
  # Supports:
  # - Row field variables (`price`, `tier`, `id`, `vec.x`, `ref.row`, `ref.table`, nested record fields)
  # - Standard expression operators (`+`, `-`, `*`, `/`, `//`, `%`, `^`, comparisons, `and`/`&&`, `or`/`||`, `not`/`!`, `?:`, `??`)
  # - Built-in functions (`round`, `floor`, `ceil`, `min`, `max`, `clamp`, `abs`, `if`, `len`, `contains`, `lower`, `upper`, `format`, ...)
  # - Cross-table `lookup(table, row, field)` (plus `lookup_num`, `lookup_str`, `lookup_bool`)
  # - Custom pure functions contributed by `DataFunction` plugins
  # - Topological dependency ordering and cycle detection via `Garnet::Expression::DependencyGraph`
  module DataFormulas
    alias Expr = Garnet::Expression

    # A compiled formula plan for a table's `computed` column map, in topological evaluation order.
    struct CompiledFormulas
      getter order : Array(String)
      getter programs : Hash(String, Expr::Program)

      def initialize(@order : Array(String), @programs : Hash(String, Expr::Program))
      end
    end

    SCALAR_EXPR_TYPES = {
      FieldKind::Boolean       => Expr::Type::BOOL,
      FieldKind::Number        => Expr::Type::FLOAT,
      FieldKind::Text          => Expr::Type::STRING,
      FieldKind::Asset         => Expr::Type::STRING,
      FieldKind::Vector2       => Expr::Type::VEC2,
      FieldKind::Vector3       => Expr::Type::VEC3,
      FieldKind::Color         => Expr::Type::COLOR,
      FieldKind::DataReference => Expr::Type::STRING,
    }

    # Maps a `SceneData::Field` to its `Garnet::Expression::Type`, or `nil`
    # when the field kind is not directly representable as a scalar/vector/list.
    def self.expression_type(field : Field) : Expr::Type?
      base = SCALAR_EXPR_TYPES[field.kind]? || complex_expression_type(field)
      return nil unless base
      (!field.required? && field.default.nil?) ? base.or_null : base
    end

    private def self.complex_expression_type(field : Field) : Expr::Type?
      if field.kind.enum?
        Expr::Type.enum(field.key, field.options || [] of String)
      elsif field.kind.array?
        field.element.try { |item| expression_type(item) }.try { |elem| Expr::Type.list(elem.non_null) }
      end
    end

    # Builds an `Expression::Schema` exposing `id`, every field of *schema*,
    # nested record fields, and `DataReference` `.table`/`.row` paths.
    def self.build_schema(schema : Schema, functions : Expr::Functions) : Expr::Schema
      expr_schema = Expr::Schema.new(functions)
      expr_schema.variable("id", Expr::Type::STRING)
      schema.fields.each do |field|
        register_field(expr_schema, field.key, field)
      end
      expr_schema
    end

    private def self.register_field(expr_schema : Expr::Schema, prefix : String, field : Field) : Nil
      if field.kind.enum?
        enum_type = expr_schema.enum(prefix.gsub('.', '_'), field.options || [] of String)
        type = (!field.required? && field.default.nil?) ? enum_type.or_null : enum_type
        expr_schema.variable(prefix, type)
      elsif field.kind.record?
        field.fields.each do |child|
          register_field(expr_schema, "#{prefix}.#{child.key}", child)
        end
      elsif field.kind.data_reference?
        opt = !field.required? && field.default.nil?
        str_type = opt ? Expr::Type::STRING.or_null : Expr::Type::STRING
        expr_schema.variable(prefix, str_type)
        expr_schema.variable("#{prefix}.table", str_type)
        expr_schema.variable("#{prefix}.row", str_type)
      elsif type = expression_type(field)
        expr_schema.variable(prefix, type)
      end
    end

    # Builds the `Expression::Functions` registry for a table, including
    # standard built-ins, `lookup(...)`, and any extra plugin functions.
    def self.functions(registry : Registry, *,
                       lookup_type : Expr::Type = Expr::Type::FLOAT,
                       extra : Enumerable(Expr::Function) = [] of Expr::Function,
                       active_lookups : Set(String) = Set(String).new) : Expr::Functions
      funcs = Expr::Functions.standard
      extra.each { |function| funcs.register(function) }

      funcs.register("lookup", [Expr::Type::STRING, Expr::Type::STRING, Expr::Type::STRING], lookup_type, pure: false) do |args|
        perform_lookup(registry, args[0].as(String), args[1].as(String), args[2].as(String), lookup_type, active_lookups)
      end
      funcs.register("lookup_num", [Expr::Type::STRING, Expr::Type::STRING, Expr::Type::STRING], Expr::Type::FLOAT, pure: false) do |args|
        perform_lookup(registry, args[0].as(String), args[1].as(String), args[2].as(String), Expr::Type::FLOAT, active_lookups)
      end
      funcs.register("lookup_str", [Expr::Type::STRING, Expr::Type::STRING, Expr::Type::STRING], Expr::Type::STRING, pure: false) do |args|
        perform_lookup(registry, args[0].as(String), args[1].as(String), args[2].as(String), Expr::Type::STRING, active_lookups)
      end
      funcs.register("lookup_bool", [Expr::Type::STRING, Expr::Type::STRING, Expr::Type::STRING], Expr::Type::BOOL, pure: false) do |args|
        perform_lookup(registry, args[0].as(String), args[1].as(String), args[2].as(String), Expr::Type::BOOL, active_lookups)
      end
      funcs
    end

    # Compiles all column formulas in *computed*, validates target field existence,
    # types, and acyclicity, and returns the topologically sorted `CompiledFormulas`.
    def self.compile_all(registry : Registry, schema : Schema, computed : Hash(String, String), *,
                         extra : Enumerable(Expr::Function) = [] of Expr::Function,
                         active_lookups : Set(String) = Set(String).new) : CompiledFormulas
      graph = Expr::DependencyGraph.new
      programs = {} of String => Expr::Program

      computed.each do |key, source|
        field = schema.field?(key)
        unless field
          raise Error.new("Computed formula targets unknown field #{key}", code: "unknown_property",
            path: "computed.#{key}", expected: "one of #{schema.fields.join(", ", &.key)}", actual: key)
        end
        expected = expression_type(field)
        unless expected
          raise Error.new("Field #{key} (#{field.kind.label}) cannot be computed by a formula",
            code: "invalid_value", path: "computed.#{key}", actual: field.kind.label)
        end
        program = compile_formula(registry, schema, source, expected, path: "computed.#{key}",
          extra: extra, active_lookups: active_lookups)
        programs[key] = program
        deps = program.dependencies.map(&.segments.first).uniq!
        graph.set(key, deps)
      end

      order = begin
        graph.order
      rescue ex : Expr::Error
        raise wrap_error(ex, "computed.#{ex.path || ""}")
      end

      CompiledFormulas.new(order, programs)
    end

    # Compiles a single formula expression *source* expecting *expected* type.
    def self.compile_formula(registry : Registry, schema : Schema, source : String, expected : Expr::Type?, *,
                             path : String = "computed",
                             extra : Enumerable(Expr::Function) = [] of Expr::Function,
                             active_lookups : Set(String) = Set(String).new) : Expr::Program
      if source.strip.empty?
        raise Error.new("Formula at #{path} cannot be empty", code: "invalid_value", path: path)
      end
      lookup_type = infer_lookup_type(registry, source, expected)
      funcs = functions(registry, lookup_type: lookup_type, extra: extra, active_lookups: active_lookups)
      expr_schema = build_schema(schema, funcs)
      result = Expr.check(source, expr_schema, expected)
      program = result.program
      unless result.ok? && program
        raise wrap_error(result.errors.first, path)
      end
      program
    end

    # Compiles a boolean view filter expression *source*.
    def self.compile_filter(registry : Registry, schema : Schema, source : String, *,
                            path : String = "filter",
                            extra : Enumerable(Expr::Function) = [] of Expr::Function,
                            active_lookups : Set(String) = Set(String).new) : Expr::Program
      compile_formula(registry, schema, source, Expr::Type::BOOL, path: path, extra: extra, active_lookups: active_lookups)
    end

    # Evaluates *compiled* formulas on one row (*row_id*, *base_values*), mutating
    # *target* with computed results and appending any per-cell runtime errors to *problems*.
    def self.evaluate_row(schema : Schema, compiled : CompiledFormulas, row_id : String,
                          target : Registry::Values, problems : Array(DataProblem)? = nil) : Nil
      env = RowEnvironment.new(schema, row_id, target)
      compiled.order.each do |key|
        program = compiled.programs[key]? || next
        field = schema.field?(key) || next
        begin
          raw = program.evaluate(env)
          json = from_expression_value(field, raw, "rows.#{row_id}.#{key}")
          target[key] = json
        rescue ex : Expr::Error
          if list = problems
            list << DataProblem.new(ex.message || "Formula error", code: ex.code, severity: :error,
              source: "formula", row: row_id, key: key)
          else
            raise wrap_error(ex, "rows.#{row_id}.#{key}")
          end
        rescue ex : Error
          if list = problems
            list << DataProblem.new(ex.message || "Formula error", code: ex.code, severity: :error,
              source: "formula", row: row_id, key: key)
          else
            raise ex
          end
        end
      end
    end

    # Evaluates a compiled boolean filter program against a resolved row.
    def self.matches_filter?(schema : Schema, filter : Expr::Program, row_id : String, values : Registry::Values) : Bool
      env = RowEnvironment.new(schema, row_id, values)
      filter.bool(env)
    rescue Expr::Error
      false
    end

    # Converts a JSON cell value of *field* into an `Expression::Value`.
    def self.to_expression_value(field : Field, raw : JSON::Any?) : Expr::Value
      return nil if raw.nil? || raw.raw.nil?
      case field.kind
      when .boolean?        then raw.as_bool?
      when .number?         then Properties.number(raw)
      when .text?, .asset?  then raw.as_s?
      when .enum?           then raw.as_s?.try { |opt| Expr::EnumValue.new(field.key, opt) }
      when .data_reference? then raw.as_h?.try(&.["row"]?).try(&.as_s?)
      when .vector2?, .vector3?, .color?
        vector_to_expression(field.kind, raw)
      when .array?
        array_to_expression(field, raw)
      else
        nil
      end
    end

    private def self.vector_to_expression(kind : FieldKind, raw : JSON::Any) : Expr::Value
      arr = raw.as_a? || return nil
      nums = Array(Float32).new(4) { |idx| (arr[idx]?.try { |item| Properties.number(item) } || (idx == 3 ? 1.0 : 0.0)).to_f32 }
      case kind
      when .vector2? then Garnet::Math::Vec2.new(nums[0], nums[1])
      when .vector3? then Garnet::Math::Vec3.new(nums[0], nums[1], nums[2])
      when .color?   then Garnet::Color.new(nums[0], nums[1], nums[2], nums[3])
      end
    end

    private def self.array_to_expression(field : Field, raw : JSON::Any) : Expr::Value
      arr = raw.as_a? || return nil
      elem = field.element || return nil
      arr.map { |item| to_expression_value(elem, item).as(Expr::Value) }
    end

    # Converts an evaluated `Expression::Value` back to JSON matching *field*.
    def self.from_expression_value(field : Field, val : Expr::Value, path : String) : JSON::Any
      return JSON::Any.new(nil) if val.nil?
      case field.kind
      when .boolean?       then JSON::Any.new(val.as(Bool))
      when .number?        then number_from_expression(val, path)
      when .text?, .asset? then JSON::Any.new(val.as(String))
      when .enum?          then JSON::Any.new(val.is_a?(Expr::EnumValue) ? val.option : val.as(String))
      when .vector2?, .vector3?, .color?
        vector_from_expression(field.kind, val)
      when .array?
        elem = field.element || raise Error.new("Array field #{field.key} missing element", code: "invalid_value", path: path)
        JSON::Any.new(val.as(Array(Expr::Value)).map_with_index { |item, idx| from_expression_value(elem, item, "#{path}[#{idx}]") })
      else
        raise Error.new("Unsupported computed field kind #{field.kind.label} at #{path}", code: "invalid_value", path: path)
      end
    end

    private def self.number_from_expression(val : Expr::Value, path : String) : JSON::Any
      case val
      when Int64 then JSON::Any.new(val)
      when Float64
        unless val.finite?
          raise Error.new("#{path} evaluated to non-finite number #{val}", code: "invalid_value", path: path, actual: val.to_s)
        end
        whole = val == val.trunc && val >= Int64::MIN.to_f64 && val <= Int64::MAX.to_f64 && val.to_i64.to_f64 == val
        whole ? JSON::Any.new(val.to_i64) : JSON::Any.new(val)
      else
        raise Error.new("#{path} expected a number, got #{Expr.describe(val)}", code: "invalid_value", path: path)
      end
    end

    private def self.vector_from_expression(kind : FieldKind, val : Expr::Value) : JSON::Any
      case kind
      when .vector2?
        vec = val.as(Garnet::Math::Vec2)
        JSON::Any.new([JSON::Any.new(vec.x.to_f64), JSON::Any.new(vec.y.to_f64)])
      when .vector3?
        vec = val.as(Garnet::Math::Vec3)
        JSON::Any.new([JSON::Any.new(vec.x.to_f64), JSON::Any.new(vec.y.to_f64), JSON::Any.new(vec.z.to_f64)])
      else
        col = val.as(Garnet::Color)
        JSON::Any.new([JSON::Any.new(col.red.to_f64), JSON::Any.new(col.green.to_f64),
                       JSON::Any.new(col.blue.to_f64), JSON::Any.new(col.alpha.to_f64)])
      end
    end

    # Infers the return type of `lookup(table, row, field)` from literal
    # table/field arguments in *source*, falling back to *expected* or `Float`.
    private def self.infer_lookup_type(registry : Registry, source : String, expected : Expr::Type?) : Expr::Type
      ast = begin
        Expr.parse(source)
      rescue Expr::Error
        return default_lookup_type(expected)
      end
      types = Set(Expr::Type).new
      collect_lookup_types(registry, ast, types)
      return types.first if types.size == 1
      if ast.is_a?(Expr::AST::Call) && ast.callee.key == "lookup"
        return default_lookup_type(expected)
      end
      Expr::Type::FLOAT
    end

    private def self.default_lookup_type(expected : Expr::Type?) : Expr::Type
      return Expr::Type::FLOAT unless expected
      case expected.non_null.kind
      when .string?, .enum? then Expr::Type::STRING
      when .bool?           then Expr::Type::BOOL
      else                       Expr::Type::FLOAT
      end
    end

    private def self.collect_lookup_types(registry : Registry, node : Expr::AST::Node, found : Set(Expr::Type)) : Nil
      case node
      when Expr::AST::Call
        record_literal_lookup_type(registry, node, found)
        node.args.each { |arg| collect_lookup_types(registry, arg, found) }
      when Expr::AST::Binary
        collect_lookup_types(registry, node.left, found)
        collect_lookup_types(registry, node.right, found)
      when Expr::AST::Unary  then collect_lookup_types(registry, node.operand, found)
      when Expr::AST::Member then collect_lookup_types(registry, node.target, found)
      when Expr::AST::Index  then collect_lookup_types(registry, node.target, found); collect_lookup_types(registry, node.index, found)
      when Expr::AST::Ternary
        collect_lookup_types(registry, node.condition, found)
        collect_lookup_types(registry, node.then_branch, found)
        collect_lookup_types(registry, node.else_branch, found)
      when Expr::AST::ListLiteral
        node.items.each { |item| collect_lookup_types(registry, item, found) }
      end
    end

    private def self.record_literal_lookup_type(registry : Registry, node : Expr::AST::Call, found : Set(Expr::Type)) : Nil
      return unless node.callee.key == "lookup" && node.args.size == 3
      table_arg, field_arg = node.args[0], node.args[2]
      return unless table_arg.is_a?(Expr::AST::StringLiteral) && field_arg.is_a?(Expr::AST::StringLiteral)
      env = registry.find_data_envelope(table_arg.value) || return
      schema = registry.data_schema?(env.schema) || return
      field = schema.field?(field_arg.value) || return
      type = expression_type(field) || return
      found << (type.non_null.kind.enum? ? Expr::Type::STRING : type.non_null)
    end

    private def self.perform_lookup(registry : Registry, table : String, row : String, field_key : String,
                                    expected : Expr::Type, active_lookups : Set(String)) : Expr::Value
      guard_key = "#{table}.#{row}.#{field_key}"
      if active_lookups.includes?(guard_key)
        raise Expr::Error.new("Cross-table lookup cycle at #{guard_key}", code: "cycle", path: guard_key)
      end
      doc = registry.find_data_document(table)
      unless doc && doc.table?
        raise Expr::Error.new("Unknown table `#{table}` in lookup", code: "unknown_variable", path: table, actual: table)
      end
      unless doc.row_ids.includes?(row)
        raise Expr::Error.new("Unknown row `#{row}` in table `#{table}`", code: "unknown_variable", path: "#{table}.#{row}", actual: row)
      end
      field = doc.schema.field?(field_key)
      unless field
        raise Expr::Error.new("Unknown field `#{field_key}` in table `#{table}`", code: "unknown_variable", path: guard_key, actual: field_key)
      end
      active_lookups.add(guard_key)
      begin
        resolved = doc.resolved(row, active_lookups: active_lookups)
        raw = resolved[field_key]?
        coerce_lookup_value(field, raw, expected, guard_key)
      ensure
        active_lookups.delete(guard_key)
      end
    end

    private def self.coerce_lookup_value(field : Field, raw : JSON::Any?, expected : Expr::Type, path : String) : Expr::Value
      val = to_expression_value(field, raw)
      if val.nil?
        return nil if expected.optional?
        raise Expr::Error.new("Lookup #{path} returned null", code: "null_value", path: path, expected: expected.to_s, actual: "null")
      end
      case expected.non_null.kind
      when .float?  then coerce_lookup_float(val, path)
      when .int?    then coerce_lookup_int(val, path)
      when .string? then coerce_lookup_string(val)
      when .bool?
        val.is_a?(Bool) ? val : raise Expr::Error.new("Lookup #{path} expected Bool, got #{Expr.describe(val)}", code: "type_mismatch", path: path)
      else
        val
      end
    end

    private def self.coerce_lookup_float(val : Expr::Value, path : String) : Expr::Value
      case val
      when Float64 then val
      when Int64   then val.to_f64
      else              raise Expr::Error.new("Lookup #{path} expected Float, got #{Expr.describe(val)}", code: "type_mismatch", path: path)
      end
    end

    private def self.coerce_lookup_int(val : Expr::Value, path : String) : Expr::Value
      case val
      when Int64   then val
      when Float64 then val.to_i64
      else              raise Expr::Error.new("Lookup #{path} expected Int, got #{Expr.describe(val)}", code: "type_mismatch", path: path)
      end
    end

    private def self.coerce_lookup_string(val : Expr::Value) : Expr::Value
      case val
      when String          then val
      when Expr::EnumValue then val.option
      else                      val.to_s
      end
    end

    private def self.wrap_error(error : Expr::Error, path : String) : Error
      code_map = {
        "type_mismatch"        => "invalid_value",
        "invalid_arguments"    => "invalid_value",
        "optional_not_handled" => "invalid_value",
        "not_comparable"       => "invalid_value",
        "unknown_variable"     => "unknown_property",
        "unknown_option"       => "invalid_value",
        "unknown_function"     => "invalid_value",
        "unexpected_token"     => "invalid_value",
        "unexpected_end"       => "invalid_value",
        "unexpected_character" => "invalid_value",
        "division_by_zero"     => "invalid_value",
        "cycle"                => "invalid",
      }
      Error.domain("data", error.code, error.message || "Formula error",
        path: path, expected: error.expected, actual: error.actual, codes: code_map)
    end

    # Expression environment reading fields of one row in a `DataDocument`.
    class RowEnvironment < Expr::Environment
      def initialize(@schema : Schema, @row_id : String, @values : Registry::Values)
      end

      def fetch(path : Expr::Path) : Expr::Value
        segments = path.segments
        return @row_id if segments.size == 1 && segments[0] == "id"
        field = @schema.field?(segments[0]) || return nil
        raw = @values[field.key]? || field.default
        if segments.size == 1
          return DataFormulas.to_expression_value(field, raw)
        end
        if field.kind.data_reference? && segments.size == 2
          return raw.try(&.as_h?).try(&.[segments[1]]?).try(&.as_s?)
        end
        if field.kind.record?
          return fetch_record(field, raw, segments, 1)
        end
        nil
      end

      private def fetch_record(field : Field, raw : JSON::Any?, segments : Array(String), index : Int32) : Expr::Value
        map = raw.try(&.as_h?) || return nil
        child = field.fields.find(&.key.==(segments[index])) || return nil
        child_raw = map[child.key]? || child.default
        if index == segments.size - 1
          DataFormulas.to_expression_value(child, child_raw)
        elsif child.kind.record?
          fetch_record(child, child_raw, segments, index + 1)
        elsif child.kind.data_reference? && index == segments.size - 2
          child_raw.try(&.as_h?).try(&.[segments[index + 1]]?).try(&.as_s?)
        end
      end
    end
  end
end

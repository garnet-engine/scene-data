require "json"
require "garnet-runtime/profile"
require "./asset_document"

module Garnet::SceneData
  # A note attached to one frame of a recorded profiling session, stored in
  # a `.budget.json` document.
  record BudgetAnnotation, session : String, frame : Int32, text : String do
    include JSON::Serializable

    def to_json_any : JSON::Any
      JSON::Any.new({
        "session" => JSON::Any.new(session),
        "frame"   => JSON::Any.new(frame.to_i64),
        "text"    => JSON::Any.new(text),
      })
    end
  end

  # A single metric or system that exceeded its configured performance budget.
  record BudgetViolation,
    scope : String,
    metric : String,
    platform : String,
    target : Float64,
    actual : Float64,
    delta : Float64,
    severity : String,
    message : String do
    include JSON::Serializable

    def to_json_any : JSON::Any
      JSON::Any.new({
        "scope"    => JSON::Any.new(scope),
        "metric"   => JSON::Any.new(metric),
        "platform" => JSON::Any.new(platform),
        "target"   => JSON::Any.new(target.round(4)),
        "actual"   => JSON::Any.new(actual.round(4)),
        "delta"    => JSON::Any.new(delta.round(4)),
        "severity" => JSON::Any.new(severity),
        "message"  => JSON::Any.new(message),
      })
    end
  end

  # Editable `.budget.json` document (`kind: "budget"`) holding per-platform
  # performance budgets, per-system millisecond caps, a baseline `.gprof`
  # session path, and session frame annotations.
  #
  # Supported invertible operations (for `#apply_json`):
  # - `set_budget`: `{op, platform, metric, value}`
  # - `remove_budget`: `{op, platform, metric}`
  # - `set_system_budget`: `{op, platform, system, ms}`
  # - `remove_system_budget`: `{op, platform, system}`
  # - `annotate`: `{op, session, frame, text}`
  # - `remove_annotation`: `{op, session, frame}`
  # - `set_baseline`: `{op, session}` (string or null)
  # - `replace_document`: `{op, document}`
  class BudgetDocument < AssetDocument
    KIND      = "budget"
    VERSION   = 1
    PLATFORMS = ["desktop", "ios", "android", "web", "*"]
    METRICS   = [
      "frame_ms",
      "gpu_ms",
      "draws",
      "triangles",
      "gc_pause_p99_ms",
      "heap_mb",
      "resident_texture_mb",
    ]

    DEFAULT_PLATFORMS = {
      "desktop" => {
        "frame_ms"            => 16.6,
        "gpu_ms"              => 8.0,
        "draws"               => 250.0,
        "triangles"           => 500_000.0,
        "gc_pause_p99_ms"     => 2.0,
        "heap_mb"             => 256.0,
        "resident_texture_mb" => 256.0,
      },
      "ios" => {
        "frame_ms"            => 16.6,
        "gpu_ms"              => 10.0,
        "draws"               => 120.0,
        "triangles"           => 200_000.0,
        "gc_pause_p99_ms"     => 2.0,
        "heap_mb"             => 128.0,
        "resident_texture_mb" => 128.0,
      },
      "android" => {
        "frame_ms"            => 16.6,
        "gpu_ms"              => 10.0,
        "draws"               => 120.0,
        "triangles"           => 200_000.0,
        "gc_pause_p99_ms"     => 2.5,
        "heap_mb"             => 128.0,
        "resident_texture_mb" => 128.0,
      },
      "web" => {
        "frame_ms"            => 16.6,
        "gpu_ms"              => 12.0,
        "draws"               => 100.0,
        "triangles"           => 150_000.0,
        "gc_pause_p99_ms"     => 3.0,
        "heap_mb"             => 96.0,
        "resident_texture_mb" => 96.0,
      },
    }

    getter revision : UInt64 = 0_u64
    getter baseline : String? = nil
    @platforms = {} of String => Hash(String, Float64)
    @systems = {} of String => Hash(String, Float64)
    @annotations = [] of BudgetAnnotation
    @undo = [] of JSON::Any
    @redo = [] of JSON::Any

    def self.default : self
      platforms = {} of String => JSON::Any
      DEFAULT_PLATFORMS.each do |platform, metrics|
        platforms[platform] = JSON::Any.new(metrics.transform_values { |val| JSON::Any.new(val) })
      end
      new(JSON::Any.new({
        "version"     => JSON::Any.new(VERSION.to_i64),
        "baseline"    => JSON::Any.new(nil),
        "platforms"   => JSON::Any.new(platforms),
        "systems"     => JSON::Any.new({} of String => JSON::Any),
        "annotations" => JSON::Any.new([] of JSON::Any),
      }))
    end

    def initialize(source : String | JSON::Any)
      parsed = source.is_a?(String) ? parse_json(source) : source
      load_tree(parsed)
      validate
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      platforms = {} of String => JSON::Any
      @platforms.keys.sort!.each do |platform|
        metrics = @platforms[platform]
        next if metrics.empty?
        sorted = {} of String => JSON::Any
        metrics.keys.sort!.each { |metric| sorted[metric] = JSON::Any.new(metrics[metric].round(4)) }
        platforms[platform] = JSON::Any.new(sorted)
      end

      systems = {} of String => JSON::Any
      @systems.keys.sort!.each do |platform|
        entries = @systems[platform]
        next if entries.empty?
        sorted = {} of String => JSON::Any
        entries.keys.sort!.each { |system| sorted[system] = JSON::Any.new(entries[system].round(4)) }
        systems[platform] = JSON::Any.new(sorted)
      end

      notes = @annotations.sort_by { |note| {note.session, note.frame} }.map(&.to_json_any)
      JSON::Any.new({
        "version"     => JSON::Any.new(VERSION.to_i64),
        "baseline"    => @baseline.try { |path| JSON::Any.new(path) } || JSON::Any.new(nil),
        "platforms"   => JSON::Any.new(platforms),
        "systems"     => JSON::Any.new(systems),
        "annotations" => JSON::Any.new(notes),
      })
    end

    def validate : Nil
      @platforms.each do |platform, metrics|
        check_platform!(platform, "platforms.#{platform}")
        metrics.each do |metric, value|
          check_metric!(metric, "platforms.#{platform}.#{metric}")
          check_positive!(value, "platforms.#{platform}.#{metric}")
        end
      end
      @systems.each do |platform, entries|
        check_platform!(platform, "systems.#{platform}")
        entries.each do |system, value|
          if system.empty?
            raise Error.new("System name cannot be empty", code: "invalid_value", path: "systems.#{platform}")
          end
          check_positive!(value, "systems.#{platform}.#{system}")
        end
      end
      @annotations.each_with_index do |note, index|
        validate_annotation!(note, index)
      end
    end

    def platform_target(platform : String, metric : String) : Float64?
      @platforms[platform]?.try(&.[metric]?) || @platforms["*"]?.try(&.[metric]?)
    end

    def effective_platform_targets(platform : String) : Hash(String, Float64)
      result = {} of String => Float64
      @platforms["*"]?.try &.each { |metric, val| result[metric] = val }
      @platforms[platform]?.try &.each { |metric, val| result[metric] = val } unless platform == "*"
      result
    end

    def system_target(platform : String, system : String) : Float64?
      @systems[platform]?.try(&.[system]?) || @systems["*"]?.try(&.[system]?)
    end

    def effective_system_targets(platform : String) : Hash(String, Float64)
      result = {} of String => Float64
      @systems["*"]?.try &.each { |system, val| result[system] = val }
      @systems[platform]?.try &.each { |system, val| result[system] = val } unless platform == "*"
      result
    end

    def annotations_for(session : String? = nil) : Array(BudgetAnnotation)
      list = session ? @annotations.select { |note| note.session == session } : @annotations.dup
      list.sort_by! { |note| {note.session, note.frame} }
    end

    def annotation_for(session : String, frame : Int) : BudgetAnnotation?
      target_frame = frame.to_i32
      @annotations.find { |note| note.session == session && note.frame == target_frame }
    end

    # Evaluates *summary* against the effective targets for *platform*
    # (merging `"*"` wildcards with *platform*-specific overrides) and
    # returns all budget violations ordered by severity then metric name.
    def evaluate(summary : Garnet::Profile::Summary, platform : String = "desktop", *,
                 resident_texture_mb : Float64? = nil) : Array(BudgetViolation)
      violations = [] of BudgetViolation
      targets = effective_platform_targets(platform)
      check_budget(violations, "platform", "frame_ms", platform, targets["frame_ms"]?, summary.frame_milliseconds.p95)
      if gpu = summary.gpu_milliseconds
        check_budget(violations, "platform", "gpu_ms", platform, targets["gpu_ms"]?, gpu.p95)
      end
      check_budget(violations, "platform", "draws", platform, targets["draws"]?, summary.draws.max)
      check_budget(violations, "platform", "triangles", platform, targets["triangles"]?, summary.triangles.max)
      check_budget(violations, "platform", "gc_pause_p99_ms", platform, targets["gc_pause_p99_ms"]?, summary.gc_pause_milliseconds.p99)
      check_budget(violations, "platform", "heap_mb", platform, targets["heap_mb"]?, summary.heap_megabytes.max)
      if resident_texture_mb
        check_budget(violations, "platform", "resident_texture_mb", platform, targets["resident_texture_mb"]?, resident_texture_mb)
      end
      evaluate_systems(violations, summary, platform)
      violations.sort_by! { |item| {item.severity == "error" ? 0 : 1, item.scope, item.metric} }
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise Error.new("Budget document changed (revision #{@revision}, expected #{expected_revision})",
          code: "revision_conflict", expected: expected_revision.to_s, actual: @revision.to_s)
      end
      before = tree
      draft = BudgetDocument.new(before)
      inverses = [] of JSON::Any
      operations.each_with_index do |operation, index|
        inverses << draft.apply_one(operation, index)
      end
      draft.validate
      after = draft.tree
      return [] of JSON::Any if after == before
      @undo << before
      @redo.clear
      load_tree(after)
      @revision &+= 1
      inverses.reverse
    end

    def undo : Bool
      previous = @undo.pop? || return false
      @redo << tree
      load_tree(previous)
      @revision &+= 1
      true
    end

    def redo : Bool
      following = @redo.pop? || return false
      @undo << tree
      load_tree(following)
      @revision &+= 1
      true
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    protected def apply_one(operation : JSON::Any, index : Int32) : JSON::Any
      obj = operation.as_h? || raise Error.new("Operation #{index} must be an object", code: "invalid_json", path: index.to_s)
      op = obj["op"]?.try(&.as_s?) || raise Error.new("Operation #{index} needs an op", code: "missing_property", path: "#{index}.op")
      dispatch_op(op, obj, index)
    end

    private def dispatch_op(op : String, obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      case op
      when "set_budget"           then apply_set_budget(obj, index)
      when "remove_budget"        then apply_remove_budget(obj, index)
      when "set_system_budget"    then apply_set_system_budget(obj, index)
      when "remove_system_budget" then apply_remove_system_budget(obj, index)
      when "annotate"             then apply_annotate(obj, index)
      when "remove_annotation"    then apply_remove_annotation(obj, index)
      when "set_baseline"         then apply_set_baseline(obj, index)
      when "replace_document"     then apply_replace_document(obj, index)
      else
        raise Error.new("Unknown budget operation #{op}", code: "invalid_value", path: "#{index}.op",
          expected: "set_budget, remove_budget, set_system_budget, remove_system_budget, annotate, remove_annotation, set_baseline or replace_document",
          actual: op)
      end
    end

    private def apply_set_budget(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      platform = require_platform(obj, index)
      metric = require_metric(obj, index)
      value = require_positive_number(obj, "value", index)
      previous = @platforms[platform]?.try(&.[metric]?)
      (@platforms[platform] ||= {} of String => Float64)[metric] = value
      if previous
        JSON::Any.new({
          "op"       => JSON::Any.new("set_budget"),
          "platform" => JSON::Any.new(platform),
          "metric"   => JSON::Any.new(metric),
          "value"    => JSON::Any.new(previous),
        })
      else
        JSON::Any.new({
          "op"       => JSON::Any.new("remove_budget"),
          "platform" => JSON::Any.new(platform),
          "metric"   => JSON::Any.new(metric),
        })
      end
    end

    private def apply_remove_budget(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      platform = require_platform(obj, index)
      metric = require_metric(obj, index)
      previous = @platforms[platform]?.try(&.delete(metric))
      @platforms.delete(platform) if @platforms[platform]?.try(&.empty?)
      if previous
        JSON::Any.new({
          "op"       => JSON::Any.new("set_budget"),
          "platform" => JSON::Any.new(platform),
          "metric"   => JSON::Any.new(metric),
          "value"    => JSON::Any.new(previous),
        })
      else
        JSON::Any.new({
          "op"       => JSON::Any.new("remove_budget"),
          "platform" => JSON::Any.new(platform),
          "metric"   => JSON::Any.new(metric),
        })
      end
    end

    private def apply_set_system_budget(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      platform = require_platform(obj, index)
      system = require_non_empty_string(obj, "system", index)
      ms = require_positive_number(obj, "ms", index)
      previous = @systems[platform]?.try(&.[system]?)
      (@systems[platform] ||= {} of String => Float64)[system] = ms
      if previous
        JSON::Any.new({
          "op"       => JSON::Any.new("set_system_budget"),
          "platform" => JSON::Any.new(platform),
          "system"   => JSON::Any.new(system),
          "ms"       => JSON::Any.new(previous),
        })
      else
        JSON::Any.new({
          "op"       => JSON::Any.new("remove_system_budget"),
          "platform" => JSON::Any.new(platform),
          "system"   => JSON::Any.new(system),
        })
      end
    end

    private def apply_remove_system_budget(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      platform = require_platform(obj, index)
      system = require_non_empty_string(obj, "system", index)
      previous = @systems[platform]?.try(&.delete(system))
      @systems.delete(platform) if @systems[platform]?.try(&.empty?)
      if previous
        JSON::Any.new({
          "op"       => JSON::Any.new("set_system_budget"),
          "platform" => JSON::Any.new(platform),
          "system"   => JSON::Any.new(system),
          "ms"       => JSON::Any.new(previous),
        })
      else
        JSON::Any.new({
          "op"       => JSON::Any.new("remove_system_budget"),
          "platform" => JSON::Any.new(platform),
          "system"   => JSON::Any.new(system),
        })
      end
    end

    private def apply_annotate(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      session = require_non_empty_string(obj, "session", index)
      frame = require_frame(obj, index)
      text = require_non_empty_string(obj, "text", index)
      existing = annotation_for(session, frame)
      @annotations.reject! { |note| note.session == session && note.frame == frame }
      @annotations << BudgetAnnotation.new(session, frame, text)
      if existing
        JSON::Any.new({
          "op"      => JSON::Any.new("annotate"),
          "session" => JSON::Any.new(session),
          "frame"   => JSON::Any.new(frame.to_i64),
          "text"    => JSON::Any.new(existing.text),
        })
      else
        JSON::Any.new({
          "op"      => JSON::Any.new("remove_annotation"),
          "session" => JSON::Any.new(session),
          "frame"   => JSON::Any.new(frame.to_i64),
        })
      end
    end

    private def apply_remove_annotation(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      session = require_non_empty_string(obj, "session", index)
      frame = require_frame(obj, index)
      existing = annotation_for(session, frame)
      @annotations.reject! { |note| note.session == session && note.frame == frame }
      if existing
        JSON::Any.new({
          "op"      => JSON::Any.new("annotate"),
          "session" => JSON::Any.new(session),
          "frame"   => JSON::Any.new(frame.to_i64),
          "text"    => JSON::Any.new(existing.text),
        })
      else
        JSON::Any.new({
          "op"      => JSON::Any.new("remove_annotation"),
          "session" => JSON::Any.new(session),
          "frame"   => JSON::Any.new(frame.to_i64),
        })
      end
    end

    private def apply_set_baseline(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      previous = @baseline
      raw = obj["session"]?
      if raw.nil? || raw.raw.nil?
        @baseline = nil
      elsif path = raw.as_s?
        @baseline = path.presence
      else
        raise Error.new("baseline session must be a string or null", code: "invalid_value", path: "#{index}.session")
      end
      JSON::Any.new({
        "op"      => JSON::Any.new("set_baseline"),
        "session" => previous.try { |prev_path| JSON::Any.new(prev_path) } || JSON::Any.new(nil),
      })
    end

    private def apply_replace_document(obj : Hash(String, JSON::Any), index : Int32) : JSON::Any
      previous = tree
      replacement = obj["document"]?
      unless replacement && replacement.as_h?
        raise Error.new("document must be an object", code: "invalid_value", path: "#{index}.document")
      end
      load_tree(replacement)
      JSON::Any.new({"op" => JSON::Any.new("replace_document"), "document" => previous})
    end

    private def evaluate_systems(violations : Array(BudgetViolation), summary : Garnet::Profile::Summary, platform : String) : Nil
      targets = effective_system_targets(platform)
      summary.systems.each do |sys|
        check_budget(violations, "system", sys.name, platform, targets[sys.name]?, sys.milliseconds.p95)
      end
    end

    private def check_budget(violations : Array(BudgetViolation), scope : String, metric : String, platform : String,
                             target : Float64?, actual : Float64) : Nil
      return unless target
      return unless actual > target
      delta = actual - target
      severity = actual > target * 1.25 ? "error" : "warning"
      unit = metric == "draws" || metric == "triangles" ? "" : (metric.ends_with?("_mb") ? " MB" : " ms")
      message = "#{metric} (#{actual.round(2)}#{unit}) exceeded #{platform} budget #{target.round(2)}#{unit} by +#{delta.round(2)}#{unit}"
      violations << BudgetViolation.new(scope, metric, platform, target, actual, delta, severity, message)
    end

    private def parse_json(source : String) : JSON::Any
      JSON.parse(source)
    rescue ex : JSON::ParseException
      raise Error.new("Invalid budget JSON: #{ex.message}", code: "invalid_json")
    end

    private def load_tree(node : JSON::Any) : Nil
      obj = node.as_h? || raise Error.new("Budget document must be a JSON object", code: "invalid_json")
      version = obj["version"]?.try(&.as_i?) || VERSION
      if version != VERSION
        raise Error.new("Unsupported budget version #{version}", code: "invalid_value", path: "version",
          expected: VERSION.to_s, actual: version.to_s, domain: KIND, domain_code: "unsupported_version")
      end
      @baseline = obj["baseline"]?.try(&.as_s?).try(&.presence)
      @platforms = parse_nested_numbers(obj["platforms"]?, "platforms")
      @systems = parse_nested_numbers(obj["systems"]?, "systems")
      @annotations = parse_annotations(obj["annotations"]?)
    end

    private def parse_nested_numbers(raw : JSON::Any?, section : String) : Hash(String, Hash(String, Float64))
      result = {} of String => Hash(String, Float64)
      return result if raw.nil? || raw.raw.nil?
      outer = raw.as_h? || raise Error.new("#{section} must be an object", code: "invalid_value", path: section)
      outer.each do |platform, inner_raw|
        inner = inner_raw.as_h? || raise Error.new("#{section}.#{platform} must be an object", code: "invalid_value", path: "#{section}.#{platform}")
        map = {} of String => Float64
        inner.each do |key, num_raw|
          value = number_value?(num_raw) || raise Error.new("#{section}.#{platform}.#{key} must be a number", code: "invalid_value",
            path: "#{section}.#{platform}.#{key}")
          map[key] = value
        end
        result[platform] = map
      end
      result
    end

    private def parse_annotations(raw : JSON::Any?) : Array(BudgetAnnotation)
      result = [] of BudgetAnnotation
      return result if raw.nil? || raw.raw.nil?
      items = raw.as_a? || raise Error.new("annotations must be an array", code: "invalid_value", path: "annotations")
      items.each_with_index do |item, index|
        obj = item.as_h? || raise Error.new("annotation #{index} must be an object", code: "invalid_value", path: "annotations.#{index}")
        session = obj["session"]?.try(&.as_s?) || raise Error.new("annotation #{index} needs session", code: "missing_property", path: "annotations.#{index}.session")
        frame = obj["frame"]?.try(&.as_i?) || raise Error.new("annotation #{index} needs integer frame", code: "missing_property", path: "annotations.#{index}.frame")
        text = obj["text"]?.try(&.as_s?) || raise Error.new("annotation #{index} needs text", code: "missing_property", path: "annotations.#{index}.text")
        result << BudgetAnnotation.new(session, frame, text)
      end
      result
    end

    private def validate_annotation!(note : BudgetAnnotation, index : Int32) : Nil
      if note.session.empty?
        raise Error.new("annotation session cannot be empty", code: "invalid_value", path: "annotations.#{index}.session")
      end
      if note.frame < 0
        raise Error.new("annotation frame must be >= 0", code: "out_of_range", path: "annotations.#{index}.frame")
      end
      if note.text.empty?
        raise Error.new("annotation text cannot be empty", code: "invalid_value", path: "annotations.#{index}.text")
      end
    end

    private def require_platform(obj : Hash(String, JSON::Any), index : Int32) : String
      platform = obj["platform"]?.try(&.as_s?) || raise Error.new("Operation #{index} needs platform", code: "missing_property", path: "#{index}.platform")
      check_platform!(platform, "#{index}.platform")
      platform
    end

    private def require_metric(obj : Hash(String, JSON::Any), index : Int32) : String
      metric = obj["metric"]?.try(&.as_s?) || raise Error.new("Operation #{index} needs metric", code: "missing_property", path: "#{index}.metric")
      check_metric!(metric, "#{index}.metric")
      metric
    end

    private def require_non_empty_string(obj : Hash(String, JSON::Any), key : String, index : Int32) : String
      value = obj[key]?.try(&.as_s?) || raise Error.new("Operation #{index} needs #{key}", code: "missing_property", path: "#{index}.#{key}")
      raise Error.new("#{key} cannot be empty", code: "invalid_value", path: "#{index}.#{key}") if value.empty?
      value
    end

    private def require_positive_number(obj : Hash(String, JSON::Any), key : String, index : Int32) : Float64
      raw = obj[key]? || raise Error.new("Operation #{index} needs #{key}", code: "missing_property", path: "#{index}.#{key}")
      value = number_value?(raw) || raise Error.new("#{key} must be a number", code: "invalid_value", path: "#{index}.#{key}")
      check_positive!(value, "#{index}.#{key}")
      value
    end

    private def require_frame(obj : Hash(String, JSON::Any), index : Int32) : Int32
      frame = obj["frame"]?.try(&.as_i?) || raise Error.new("Operation #{index} needs integer frame", code: "missing_property", path: "#{index}.frame")
      raise Error.new("frame must be >= 0", code: "out_of_range", path: "#{index}.frame", expected: ">= 0", actual: frame.to_s) if frame < 0
      frame
    end

    private def check_platform!(platform : String, path : String) : Nil
      return if PLATFORMS.includes?(platform)
      raise Error.new("Unknown budget platform #{platform}", code: "invalid_value", path: path,
        expected: PLATFORMS.join(", "), actual: platform, domain: KIND, domain_code: "unknown_platform")
    end

    private def check_metric!(metric : String, path : String) : Nil
      return if METRICS.includes?(metric)
      raise Error.new("Unknown budget metric #{metric}", code: "invalid_value", path: path,
        expected: METRICS.join(", "), actual: metric, domain: KIND, domain_code: "unknown_metric")
    end

    private def check_positive!(value : Float64, path : String) : Nil
      return if value.finite? && value > 0.0
      raise Error.new("Budget value must be finite and > 0", code: "out_of_range", path: path,
        expected: "> 0", actual: value.to_s)
    end

    private def number_value?(raw : JSON::Any) : Float64?
      raw.as_f? || raw.as_i64?.try(&.to_f64)
    end
  end

  # `DocumentType` for `.budget.json` performance budget documents (`kind: "budget"`).
  class BudgetDocumentType < DocumentType
    def kind : String
      BudgetDocument::KIND
    end

    def extensions : Array(String)
      [".budget.json"]
    end

    def open(registry : Registry, source : String | JSON::Any) : AssetDocument
      BudgetDocument.new(source)
    end

    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      BudgetDocument.default
    end

    def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet performance budget document",
          "type": "object",
          "required": ["version"],
          "properties": {
            "version": {"type": "integer", "const": 1},
            "baseline": {"type": ["string", "null"]},
            "platforms": {
              "type": "object",
              "additionalProperties": {
                "type": "object",
                "properties": {
                  "frame_ms": {"type": "number", "exclusiveMinimum": 0},
                  "gpu_ms": {"type": "number", "exclusiveMinimum": 0},
                  "draws": {"type": "number", "exclusiveMinimum": 0},
                  "triangles": {"type": "number", "exclusiveMinimum": 0},
                  "gc_pause_p99_ms": {"type": "number", "exclusiveMinimum": 0},
                  "heap_mb": {"type": "number", "exclusiveMinimum": 0},
                  "resident_texture_mb": {"type": "number", "exclusiveMinimum": 0}
                }
              }
            },
            "systems": {
              "type": "object",
              "additionalProperties": {
                "type": "object",
                "additionalProperties": {"type": "number", "exclusiveMinimum": 0}
              }
            },
            "annotations": {
              "type": "array",
              "items": {
                "type": "object",
                "required": ["session", "frame", "text"],
                "properties": {
                  "session": {"type": "string"},
                  "frame": {"type": "integer", "minimum": 0},
                  "text": {"type": "string"}
                }
              }
            }
          }
        }
        JSON
    end

    def operations_schema(registry : Registry) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet performance budget operations",
          "type": "array",
          "items": {
            "type": "object",
            "required": ["op"],
            "properties": {
              "op": {
                "enum": [
                  "set_budget",
                  "remove_budget",
                  "set_system_budget",
                  "remove_system_budget",
                  "annotate",
                  "remove_annotation",
                  "set_baseline",
                  "replace_document"
                ]
              },
              "platform": {"enum": ["desktop", "ios", "android", "web", "*"]},
              "metric": {"enum": ["frame_ms", "gpu_ms", "draws", "triangles", "gc_pause_p99_ms", "heap_mb", "resident_texture_mb"]},
              "value": {"type": "number", "exclusiveMinimum": 0},
              "system": {"type": "string"},
              "ms": {"type": "number", "exclusiveMinimum": 0},
              "session": {"type": ["string", "null"]},
              "frame": {"type": "integer", "minimum": 0},
              "text": {"type": "string"},
              "document": {"type": "object"}
            }
          }
        }
        JSON
    end

    def importer(registry : Registry) : Content::Importer?
      Content::LoaderImporter(String).new(BudgetDocument::KIND, extensions) do |source, _settings|
        source.open(&.gets_to_end)
      end
    end

    def error_codes : Hash(String, String)
      {
        "unknown_platform"    => "The platform is not one of desktop, ios, android, web, or *",
        "unknown_metric"      => "The metric is not a supported performance budget metric",
        "unsupported_version" => "The budget document version is not supported",
      }
    end
  end
end

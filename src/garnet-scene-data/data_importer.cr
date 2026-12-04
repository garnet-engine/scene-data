module Garnet::SceneData
  # Tracks data assets (see `DataDocument`) in a `Content::AssetDatabase`.
  #
  # Imports validate the document against its registered data schema,
  # evaluate `computed` column formulas into plain values, and strip
  # editor-only `computed`, `views`, and `notes` sections from the runtime
  # artifact. A broken document fails its import instead of replacing a
  # usable artifact. The dependency hook lists `Field.asset`, `DataReference`,
  # and `enum_table` references, feeding the database's reverse index.
  #
  # ```
  # database.register(Garnet::SceneData::DataImporter.new(registry))
  # database.track("data/items.json", "data", id: "items")
  # ```
  #
  # Pass *extensions* such as `[".data"]` to track matching files automatically.
  class DataImporter < Content::Importer
    getter kind : String
    getter extensions : Array(String)

    def initialize(@registry : Registry, @kind : String = "data", @extensions : Array(String) = [] of String)
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      text = source.open(&.gets_to_end)
      envelope = DataEnvelope.parse(text)
      document = DataDocument.new(@registry, text)
      if envelope.has_extensions?
        runtime = document.to_runtime_envelope
        output << runtime.to_json_any.to_pretty_json << '\n'
      else
        output << text
      end
    end

    def dependencies(source : Content::Source, settings : JSON::Any) : Array(String)
      document = DataDocument.new(@registry, source.open(&.gets_to_end))
      fields = document.schema.fields
      found = [] of String
      fields.each do |field|
        if enum_table = field.enum_table
          found << enum_table unless enum_table.empty?
        end
      end
      if document.table?
        document.row_ids.each { |id| collect(fields, document.values(id), found) }
      else
        collect(fields, document.values, found)
      end
      found.uniq
    rescue Error
      [] of String
    end

    private def collect(fields : Array(Field), values : Hash(String, JSON::Any), found : Array(String)) : Nil
      fields.each { |field| value(field, values[field.key]? || field.default, found) }
    end

    private def value(field : Field, value : JSON::Any?, found : Array(String)) : Nil
      return unless value
      case field.kind
      when .asset?
        value.as_s?.try { |id| found << id unless id.empty? }
      when .data_reference?
        value.as_h?.try(&.["table"]?).try(&.as_s?).try { |id| found << id unless id.empty? }
      when .array?
        if (items = value.as_a?) && (element = field.element)
          items.each { |item| value(element, item, found) }
        end
      when .record?
        value.as_h?.try { |nested| collect(field.fields, nested, found) }
      end
    end
  end
end

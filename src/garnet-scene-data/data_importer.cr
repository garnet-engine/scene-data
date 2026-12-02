module Garnet::SceneData
  # Tracks data assets (see `DataDocument`) in a `Content::AssetDatabase`.
  #
  # Imports validate the document against its registered data schema and
  # copy it unchanged, so a broken file fails its import instead of
  # replacing a usable artifact. The dependency hook lists the assets its
  # `Field.asset` values name, feeding the database's reverse index.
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
      DataDocument.new(@registry, text)
      output << text
    end

    def dependencies(source : Content::Source, settings : JSON::Any) : Array(String)
      document = DataDocument.new(@registry, source.open(&.gets_to_end))
      fields = document.schema.fields
      found = [] of String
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

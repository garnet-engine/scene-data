require "garnet-ui"

module Garnet::SceneData
  # Optional project catalogs for retained widget attributes and model data.
  # Use a fresh, expanded document per mount. Authored JSON and schema
  # samples can then be shared by multiple independent language previews.
  class UIMessages
    @known = Set(String).new
    @keys = {} of String => Set(String)

    def initialize(@messages : Localization::Messages)
      @messages.locales.each do |tag|
        @keys[tag] = keys = @messages.entries(tag).keys.to_set
        @known.concat(keys)
      end
    end

    def translate_tree(node : UI::Declarative::NodeSpec, model : String, tag : String, issues = nil) : Nil
      translate_attributes(node.attributes, model, tag, issues)
      node.children.each { |child| translate_tree(child, model, tag, issues) }
    end

    # A project can opt into extra copy by key. Only existing display
    # attributes are eligible. Never rewrite actions, IDs or binding paths.
    private COPY_FIELDS = %w[accessible_name tooltip empty_text loading_text error_text format]

    def translate_attributes(node : Hash(String, JSON::Any), model, tag, issues = nil)
      id = node["id"].as_s
      COPY_FIELDS.each do |field|
        source = node[field]?.try(&.as_s?) || next
        key = "#{model}.#{id}.#{field}"
        next unless @known.includes?(key)
        token = source.includes?("{:.0f}") ? "{:.0f}" : "{}" if field == "format"
        value = optional_message(key, id, tag, issues, token) || next
        node[field] = JSON::Any.new(value)
      end
    end

    private def optional_message(key, id, tag, issues, token : String? = nil)
      args = token ? {"value" => token} : {} of String => String
      value = @messages.format(tag, key, args)
      if token && !value.includes?(token)
        issues << {id, "#{tag} · #{key} · Missing {value}"} if issues
        return
      end
      unless @keys[tag]?.try(&.includes?(key))
        issues << {id, "#{tag} · Fallback for #{key}"} if issues
      end
      value
    rescue error : KeyError | ArgumentError | Localization::Error
      issues << {id, "#{tag} · #{key} · #{error.message}"} if issues
      nil
    end

    # Translate only fields explicitly present in a project catalog. Do this
    # before the stress preview generates IDs, and never mutate model samples
    # shared by another canvas or the player.
    def sample_rows(definition, prefix, widget_id, tag, issues = nil)
      definition.samples.map do |row|
        values = row.values.dup
        definition.fields.each do |field, kind|
          next unless kind == "text"
          key = "#{prefix}.#{row.id}.#{field}"
          next unless @known.includes?(key)
          if value = optional_message(key, widget_id, tag, issues)
            values[field] = value
          end
        end
        UI::Declarative::Item.new(row.id, values, row.height)
      end
    end
  end
end

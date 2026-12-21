module Garnet::Editor
  class UIBuilder
    private def token_values(key)
      case key
      when "padding", "gap" then metric_tokens(@theme.spacing_tokens)
      when "font_size"      then metric_tokens(@theme.typography_tokens)
      when "radius"         then metric_tokens(@theme.radius_tokens)
      else                       @theme.colors.to_h { |token, color| {token.to_s, color.to_hex} }
      end
    end

    private def metric_tokens(values)
      values.to_h { |token, value| {token.to_s, "#{value.to_s.rchop(".0")} pt"} }
    end

    private def token_matches(values, query)
      term = query.strip.downcase
      name = term.tr(" ", "_")
      values.keys.select { |key| key.includes?(name) || values[key].includes?(term) }
    end

    # Only reconcile the results. The field keeps its cursor and keyboard
    # focus across keystrokes, and filtering never edits the document.
    private def tokens(key, apply)
      values = token_values(key)
      choose = ->(name : String) {
        @tokens = nil
        @seen = nil
        apply.call(name)
      }
      line = H.row
      line << H.text_label(context.font, "Find token", muted: true)
      input, search = H.text_input(context.font, grow: 1_f32, name: "Find token by name or value", test_id: "ui-find-token:#{key}") do |query|
        exact = query.strip.downcase.tr(" ", "_")
        matches = token_matches(values, query)
        if matches.includes?(exact)
          choose.call(exact)
        elsif matches.size == 1
          choose.call(matches.first)
        end
      end
      line << search
      line << H.icon_button(Icons::CLOSE_X, "Clear token search", size: 20_f32, variant: :quiet, test_id: "ui-clear-token:#{key}") { input.buffer.replace_all("") }
      panel << line
      results = H.row(wrap: true)
      names = -> {
        matches = token_matches(values, input.buffer.text)
        matches.empty? ? [""] : matches
      }
      results << U::ListOf.new(names, key: ->(name : String) { name }, revision: -> { input.buffer.revision }) do |item, _|
        name = item.value
        name.empty? ? search_note("No matching tokens") : token_button(key, name, values[name], choose)
      end
      panel << results
    end

    private def token_button(key, name, value, choose)
      title = name.tr("_", " ")
      color = value.starts_with?('#') ? swatch(key, name) : nil
      sample = button(color ? title : "#{title} · #{value}", "token:#{key}:#{name}", variant: :default) { choose.call(name) }
      sample << U::BoxStyle.new(bottom: U::Border.new(3_f32, color)) if color
      sample << FieldDoc.new("#{title} · #{value}")
      sample
    end
  end
end

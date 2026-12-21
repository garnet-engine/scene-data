module Garnet::Editor
  class UIBuilder
    private alias AssetResult = Content::AssetDatabase::Entry | String
    private SHORTCUT_LIMIT = 6

    private def project_assets(database)
      entries = database.entries("ui") + database.entries("theme")
      choose = ->(ref : String) { open_asset(ref); nil }
      if entries.size > SHORTCUT_LIMIT && context.asset_picker.provider
        asset_search(@library, entries, "asset", active_reference, choose)
        @library << button("Browse screens and themes (#{entries.size})", "browse-ui", variant: :default) do
          context.pick_asset("Open in UI Builder", kinds: %w[ui theme], &choose)
        end
      else
        entries.each { |entry| @library << asset_shortcut(entry, "asset", active_reference, choose) }
      end
    end

    private def theme_picker(data)
      heading(panel, "Screen theme")
      row = H.row(wrap: true)
      selected = data["theme"]?.try(&.as_s)
      row << button("Default", "default-theme", !selected) { edit({op: "set_theme", value: nil}) }
      panel << row
      themes = context.assets.try(&.entries("theme")) || return
      return if themes.empty?
      owner = {@active_reference, @component}
      choose = ->(ref : String) {
        edit({op: "set_theme", value: ref}) if owner == {@active_reference, @component}
        nil
      }
      if context.asset_picker.provider
        row << button("Browse themes", "pick-theme", variant: :default) do
          context.pick_asset("Choose screen theme", kinds: ["theme"], &choose)
        end
        return asset_search(panel, themes, "theme", selected, choose) if themes.size > SHORTCUT_LIMIT
      end
      themes.each { |entry| panel << asset_shortcut(entry, "theme", selected, choose) }
    end

    private def asset_shortcut(entry, key, selected, choose)
      row = H.row
      title = File.basename(entry.path, ".#{entry.kind}.json")
      title += " *" if context.session.try(&.open_document?(entry.reference)).try(&.dirty?)
      control = item(title, entry.kind, "#{key}:#{entry.reference}", entry.reference == selected) { choose.call(entry.reference) }
      control << FieldDoc.new("#{entry.reference} · #{entry.path}")
      row << control
      row
    end

    private def asset_search(host, entries, key, selected, choose)
      label = key == "theme" ? "Find theme" : "Find UI"
      row = H.row
      row << H.text_label(context.font, label, muted: true)
      input, search = H.text_input(context.font, grow: 1_f32, name: label, test_id: "ui-find-#{key}") do |query|
        term = query.strip.downcase
        unless term.empty?
          exact, partial = asset_matches(entries, term)
          matches = exact.empty? ? partial : exact
          choose.call(matches.first.reference) if matches.size == 1
        end
      end
      row << search
      row << H.icon_button(Icons::CLOSE_X, "Clear #{key} search", size: 20_f32, variant: :quiet, test_id: "ui-clear-#{key}") { input.buffer.replace_all("") }
      host << row

      results = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 3, shrink: 0)))
      source = -> { asset_results(entries, input.buffer.text.strip.downcase, selected) }
      identity = ->(entry : AssetResult) { entry.is_a?(String) ? entry : entry.guid }
      results << U::ListOf.new(source, key: identity, revision: -> { input.buffer.revision }) do |item, _|
        entry = item.value
        entry.is_a?(String) ? search_note(entry) : asset_shortcut(entry, key, selected, choose)
      end
      host << results
    end

    private def search_note(message)
      label = H.text_label(context.font, message, muted: true)
      label << U::Semantics.new(:text, message)
      label
    end

    private def asset_results(entries, term, selected)
      rows = [] of AssetResult
      if term.empty?
        entries.find(&.reference.==(selected)).try { |entry| rows << entry }
      else
        exact, partial = asset_matches(entries, term)
        total = exact.size + partial.size
        rows << "No matching assets" if total.zero?
        rows << "Showing #{SHORTCUT_LIMIT} of #{total} matches" if total > SHORTCUT_LIMIT
        rows.concat(exact.first(SHORTCUT_LIMIT))
        rows.concat(partial.first(SHORTCUT_LIMIT - exact.size)) if exact.size < SHORTCUT_LIMIT
      end
      rows
    end

    private def asset_matches(entries, term)
      matches = entries.select { |entry| entry.reference.downcase.includes?(term) || entry.path.downcase.includes?(term) }
      matches.partition { |entry| entry.reference.downcase == term || entry.path.downcase == term }
    end
  end
end

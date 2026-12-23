require "../ui_messages"

module Garnet::Editor
  # One read-only catalog snapshot shared by both device previews. Bad
  # catalogs must not prevent the other languages or source text from loading.
  class UILocales
    getter errors = [] of String
    getter tags = [] of String
    getter keys = [] of String
    getter widgets : SceneData::UIMessages?
    getter fallback : String?
    @catalogs = {} of String => Hash(String, String)
    @messages : Localization::Messages?

    def initialize(project : Project?, preferred : String? = nil)
      return unless project
      [project.root, project.asset_root].uniq.each do |base|
        dir = File.join(base, "locales")
        next if File.symlink?(dir) || !Dir.exists?(dir)
        Dir.children(dir).sort!.each { |file| load_catalog(dir, file) }
      end
      @tags = @catalogs.keys.sort!
      @keys = @catalogs.values.flat_map(&.keys).uniq!.sort!
      if first = tags.first?
        default = preferred && tags.includes?(preferred) ? preferred : (tags.includes?("en") ? "en" : first)
        use_fallback(default)
      end
    rescue error : File::Error
      @errors << "Cannot read locales · #{error.message}"
    end

    def use_fallback(tag)
      @messages = messages = Localization::Messages.new(tag, @catalogs)
      @widgets = SceneData::UIMessages.new(messages)
      @fallback = tag
    end

    private def load_catalog(dir, file)
      match = /\A([a-zA-Z0-9]+(?:[-_][a-zA-Z0-9]+)*)\.(json|po)\z/.match(file) || return
      tag = match[1].downcase.tr("_", "-")
      path = File.join(dir, file)
      return if File.symlink?(path) || !File.file?(path)
      if @catalogs.has_key?(tag) || tag == Localization::Messages::PSEUDO_LOCALE
        @errors << "Duplicate or reserved locale · #{file}"
        return
      end
      source = File.read(path)
      @catalogs[tag] = match[2] == "po" ? Localization::CatalogIO.parse_po(source) : Localization::CatalogIO.parse_json(source)
    rescue error : File::Error | ArgumentError | JSON::ParseException
      @errors << "#{file} · #{error.message}"
    end

    # Resolve on the expanded preview tree so errors can be attributed to
    # individual instances. Keep authored copy when formatting a key fails.
    def translate(node, tag, issues)
      key = node["locale_key"]?.try(&.as_s) || return
      messages = @messages || return
      id = node["id"].as_s
      value = messages.format(tag, key)
      unless @catalogs[tag].has_key?(key)
        issues << {id, "#{tag} · Fallback for #{key}"}
      end
      field = node["type"]? == "rich_text" ? "markup" : "text"
      check_links(node, tag, key, value, issues) if field == "markup"
      node.as_h[field] = JSON::Any.new(value)
    rescue error : KeyError | ArgumentError | Localization::Error
      issues << {node["id"].as_s, "#{tag} · #{key} · #{error.message}"}
    end

    private def check_links(node, tag, key, value, issues)
      source = node["markup"]?.try(&.as_s?) || node["text"]?.try(&.as_s?)
      source = fallback_copy(tag, key) if !source || source.blank?
      return unless source && source != value
      return unless source.includes?("link=") || value.includes?("link=")
      if family = node["style"]?.try(&.["font_family"]?).try(&.as_s?)
        icons = UI::Declarative::FontLibrary.fetch(family).icons
      end
      expected = link_targets(source, icons)
      actual = link_targets(value, icons)
      id = node["id"].as_s
      (expected - actual).each { |target| issues << {id, "#{tag} · Missing link · #{target}"} }
      (actual - expected).each { |target| issues << {id, "#{tag} · Unexpected link · #{target}"} }
    end

    private def fallback_copy(tag, key)
      fallback = @fallback || return
      @messages.try(&.format(fallback, key)) unless fallback == tag
    rescue KeyError | ArgumentError | Localization::Error
      # A broken reference message must not suppress a valid translation.
      nil
    end

    # A single destination can span several styles or move in translation.
    private def link_targets(markup, icons)
      targets = Set(String).new
      Text::RichText.parse_markup(markup, icons).each do |span|
        next if !span.icon? && span.text.blank?
        span.style.link.try { |target| targets << target }
      end
      targets
    end
  end

  class UIBuilder
    @catalogs = UILocales.new(nil)
    @catalog_database : UInt64?
    @locale : String?
    @compare_locale : String?
    @locale_direction : L::WritingDirection?
    @compare_direction : L::WritingDirection?
    @match_preview = false
    @key_search = ""
    @key_page = 0

    private def sync_locales(database)
      reload_locales if @catalog_database != database.try(&.object_id)
    end

    private def reload_locales
      session = context.session
      @catalog_database = session.try(&.database.object_id)
      @catalogs = UILocales.new(session.try(&.project), @catalogs.fallback)
      @locale = nil unless @catalogs.tags.includes?(@locale)
      @compare_locale = nil unless @catalogs.tags.includes?(@compare_locale)
      @key_page = 0
      @seen = nil
    end

    private def locale_settings
      {@catalogs.object_id, @catalogs.fallback, @locale, @compare_locale, @locale_direction, @compare_direction, @match_preview}
    end

    @review_menu : Entity?

    private def close_review_menu
      @review_menu.try(&.kill!)
      @review_menu = nil
    end

    private def locale_controls
      language_menu("Language", "locale", @locale, "Source", @locale_direction) { |tag| @locale = tag }
      if other = comparison_name
        language_menu(other, "compare-locale", @compare_locale, "Same language", @compare_direction) { |tag| @compare_locale = tag }
      end
      unless @catalogs.tags.empty?
        language_menu("Fallback", "fallback", @catalogs.fallback) { |tag| @catalogs.use_fallback(tag) if tag }
      end
      @review_panel << button("Reload languages", "reload-locales") { reload_locales } unless @catalogs.tags.empty? && @catalogs.errors.empty?
    end

    private def direction_options(popup, key, current)
      row = H.row
      {"auto" => nil, "ltr" => L::WritingDirection::LTR, "rtl" => L::WritingDirection::RTL}.each do |name, direction|
        row << button(direction.try(&.to_s) || "Auto", "#{key}:direction:#{name}", current == direction, :default) do
          popup << U::Shown.new(false)
          if key == "compare-locale"
            @compare_direction = direction
          else
            @locale_direction = direction
          end
        end
      end
      popup << row
      return unless key == "compare-locale" && (device = @compare)
      popup << button("Match primary size", "#{key}:match", @match_preview) do
        popup << U::Shown.new(false)
        @match_preview = !@match_preview
        @comparison.device(*(@match_preview ? preview_dimensions : device_pixels(device)))
      end
    end

    private def language_menu(title, key, current, default = nil, direction = nil, &choose : String? ->)
      anchor = nil.as(Entity?)
      caption = "#{title} · #{current || default}"
      caption += " · #{direction}" if direction
      trigger = anchor = H.icon_label_button(context.font, Icons::CHEVRON_DOWN, caption,
        variant: :quiet, icon_size: 10_f32, marked: !!default && (!!current || !!direction), test_id: "ui-#{key}") do
        close_review_menu
        count = @catalogs.tags.empty? ? 0 : @catalogs.tags.size + (default ? 1 : 0)
        options = key == "compare-locale" ? 2 : (default ? 1 : 0)
        height = ({count, 8}.min + options) * 26_f32 + 10_f32
        popup = @review_menu = U::Widgets.popover(view, anchor.as(Entity), 178_f32, height, modal: true)
        popup << U::BoxStyle.new(fill: H::CARD_BG, radius: 4_f32)
        direction_options(popup, key, direction) if default
        if count > 0
          list = U::Widgets.scroll_view(L::Style.new(grow: 1, basis: 0, min_height: 0, padding: 4))
          if default
            list << button(default, "#{key}:default", current.nil?) { popup << U::Shown.new(false); choose.call(nil) }
          end
          @catalogs.tags.each do |tag|
            list << button(tag, "#{key}:#{tag}", current == tag) { popup << U::Shown.new(false); choose.call(tag) }
          end
          popup << list
        end
        popup << U::Shown.new(true)
      end
      @review_panel << trigger
    end

    private def locale_picker(node)
      return if @catalogs.keys.empty?
      section("Translations") do
        field("Find key", @key_search, "locale-search") do |value|
          @key_search = value.strip.downcase
          @key_page = 0
          @seen = nil
        end
        matches = @key_search.empty? ? @catalogs.keys : @catalogs.keys.select(&.downcase.includes?(@key_search))
        step = 8
        controls = H.row
        controls << button("‹", "locale-prev", enabled: @key_page > 0) { @key_page -= 1; @seen = nil }
        controls << H.flex_label(context.font, "#{matches.size} keys", color: H::MUTED)
        controls << button("›", "locale-next", enabled: (@key_page + 1) * step < matches.size) { @key_page += 1; @seen = nil }
        panel << controls
        matches.skip(@key_page * step).first(step).each do |key|
          panel << button(key, "locale-key:#{key}", node["locale_key"]? == key) { update(node, "locale_key", key) }
        end
      end
    end
  end
end

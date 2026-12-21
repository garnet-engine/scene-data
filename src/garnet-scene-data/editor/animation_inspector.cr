require "garnet-ui"
require "garnet-ui-timeline"
require "garnet-ui-graph"
require "garnet-animation"
require "../animation_assets"
require "../animator"
require "./style"
require "./inspector_fields"
require "./animation_icons"
require "./animation_preview"
require "./animation_graph_projection"

module Garnet::Editor
  # Reusable inspector and parameter panel builders for `AnimationMode`.
  module AnimationInspector
    alias U = Garnet::UI
    alias L = Garnet::Layout
    alias A = Garnet::Animation
    alias TL = Garnet::UI::Timeline
    TIMELINE_PALETTE = TL::Palette.new(
      background: Garnet::Color.hex(0x1b1f25),
      row: Garnet::Color.hex(0x232830),
      row_alternate: Garnet::Color.hex(0x1f242b),
      group_row: Garnet::Color.hex(0x292f39),
      active_row: Garnet::Color.hex(0x313844),
      grid_minor: Garnet::Color.hex(0x272c34),
      grid_major: Garnet::Color.hex(0x39404b),
      text: Garnet::Color.hex(0xfbf8f2),
      dim_text: Garnet::Color.hex(0x9ca5b4),
      item: Garnet::Color.hex(0xd6dbe4),
      marker: Garnet::Color.hex(0xf6b47c),
      selected: Garnet::Color.hex(0xf6b47c),
      playhead: Garnet::Color.hex(0xf57c73),
      toggle_on: Garnet::Color.hex(0x795c4d),
      toggle_off: Garnet::Color.hex(0x2a3038),
    )

    alias UG = Garnet::UIGraph
    alias Entity = Garnet::Entity

    THEME      = U::Theme.palette(0x1e2228, 0x262a30, 0xfbf8f2, 0xb8c0ce, 0xf6b47c, 0x795c4d, 0x3b424d, 0xf5a18e)
    CARD_BG    = Garnet::Color.hex(0x232830)
    CARD_EDGE  = U::Border.new(1_f32, Garnet::Color.hex(0x343b46))
    INPUT_BG   = THEME.color(:background)
    ACCENT     = Garnet::Color.hex(0xf6b47c)
    ACTIVE_GRN = Garnet::Color.hex(0x52c480)
    MUTED      = THEME.color(:muted)
    FG         = THEME.color(:foreground)

    EASINGS = %w[linear hold ease_in ease_out ease_in_out curve]

    # Callbacks bridging inspector edits back to `AnimationMode`.
    class Callbacks
      getter apply_clip_ops : Proc(Array(JSON::Any), Nil)
      getter apply_graph_ops : Proc(Array(JSON::Any), Nil)
      getter jump_to : Proc(Float64, Nil)
      getter select_layer : Proc(String, Nil)
      getter prop_targets : Proc(String, Array(String))
      getter project_clips : Proc(Array(String))
      getter on_param_changed : Proc(Nil)
      getter on_key_pose : Proc(Nil)
      getter on_key_property : Proc(String, String, Array(Float64), Nil)
      getter on_edit_property : Proc(String, String, Array(Float64), Nil)
      getter on_add_property : Proc(SceneData::AnimatableProperty, Nil)
      getter registry : SceneData::Registry
      getter folded : Set(String)
      getter preview : AnimationPreview
      getter expand_blend : Proc(String, Nil)
      getter pick_texture : Proc(Proc(String, Nil), Nil)
      getter pick_clip : Proc(Proc(String, Nil), Nil)
      getter link_source : String?
      getter on_drive : Proc(String, Nil)
      getter report : Proc(Exception, Nil)
      getter on_toggle_picker : Proc(Nil)
      getter on_revert_pose : Proc(Nil)
      getter on_clear_events : Proc(Nil)

      def initialize(
        @apply_clip_ops : Proc(Array(JSON::Any), Nil),
        @apply_graph_ops : Proc(Array(JSON::Any), Nil),
        @jump_to : Proc(Float64, Nil),
        @select_layer : Proc(String, Nil),
        @project_clips : Proc(Array(String)),
        @on_param_changed : Proc(Nil),
        @on_key_pose : Proc(Nil),
        @on_key_property : Proc(String, String, Array(Float64), Nil),
        @on_edit_property : Proc(String, String, Array(Float64), Nil),
        @on_add_property : Proc(SceneData::AnimatableProperty, Nil),
        @registry : SceneData::Registry,
        @folded : Set(String),
        @preview : AnimationPreview,
        @expand_blend : Proc(String, Nil),
        @pick_texture : Proc(Proc(String, Nil), Nil),
        @pick_clip : Proc(Proc(String, Nil), Nil),
        @link_source : String?,
        @on_drive : Proc(String, Nil),
        @report : Proc(Exception, Nil),
        @on_toggle_picker : Proc(Nil),
        @on_revert_pose : Proc(Nil),
        @on_clear_events : Proc(Nil),
        @prop_targets : Proc(String, Array(String)) = ->(_query : String) { [] of String },
      )
      end
    end

    extend self

    # --- Shared UI Primitives -------------------------------------------------

    def text_label(font : Garnet::Text::FontFamily, text : String, *, size : Float32 = 12_f32, muted : Bool = false,
                   color : Garnet::Color? = nil) : Entity
      resolved = color || (muted ? MUTED : FG)
      U::Widgets.label(U::Label.new(text, font, size, resolved),
        U::Style.new(layout: L::Style.new(shrink: 0_f32)))
    end

    # Contain long filenames and references inside the flexible column.
    def flex_label(font, text, *, color = FG, size = 13_f32) : Entity
      U::Widgets.label(U::Label.new(text, font, size, color),
        U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_width: 0_f32,
          height: L::Length.points(18_f32)), clip: true))
    end

    private def section_rule : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(1_f32), shrink: 0_f32), background: THEME.color(:border)))
    end

    def library_heading(font, title) : Entity
      line = row(gap: 8_f32)
      line << text_label(font, title, size: 12_f32, muted: true)
      line << U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(1_f32), grow: 1_f32),
        background: THEME.color(:border)))
      line
    end

    def library_item(font, icon, name, ref, path, session, selected, detail, tint, &action : ->) : Entity
      item = U::Widgets.button(style: U::Style.new(layout: L::Style.new(direction: :row, align: :center,
        height: L::Length.points(30_f32), padding: 6_f32, grow: 1_f32, basis: 0_f32, min_width: 0_f32, gap: 7_f32), clip: true))
      style_button_entity(item, :quiet, selected, path, name, "anim-asset:#{ref}", &action)
      item << icon_glyph(icon, size: 15_f32, color: selected ? FG : tint)
      title = flex_label(font, name)
      title << U::Bind.text { session.try(&.open_document?(ref)).try(&.dirty?) ? "#{name} *" : name }
      item << title
      item << text_label(font, detail, size: 11_f32, muted: !selected) if detail
      item
    end

    def section_card(font : Garnet::Text::FontFamily, title : String, cb : Callbacks, & : Entity ->) : Entity
      key = title.sub(/ \(\d+\)$/, "")
      folded = cb.folded.includes?(key)
      section = U::Widgets.panel(U::Style.new(layout: L::Style.new(shrink: 0_f32, min_width: 0_f32), clip: true))
      header = U::Widgets.button(style: U::Style.new(layout: L::Style.new(direction: :row, align: :center,
        height: L::Length.points(33_f32), padding: 8_f32, gap: 8_f32, shrink: 0_f32), background: INPUT_BG))
      style_button_entity(header, :quiet, false, nil, title, "anim-section:#{key}") do
        cb.folded.delete(key) unless cb.folded.add?(key)
        cb.on_param_changed.call
      end
      header << icon_glyph(folded ? AnimationIcons::CHEVRON_RIGHT : AnimationIcons::CHEVRON_DOWN, size: 11_f32)
      header << flex_label(font, key, size: 14_f32)
      header << text_label(font, title[(key.size + 2)...-1], muted: true) unless key == title
      section << header
      unless folded
        body = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 10_f32, gap: 7_f32, shrink: 0_f32, min_width: 0_f32)))
        yield body
        section << body
      end
      section
    end

    def row(*, gap : Float32 = 4_f32, wrap : Bool = false) : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(
        direction: :row, align: :center, gap: gap, shrink: 0_f32, wrap: wrap,
      )))
    end

    def spacer : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 4_f32)))
    end

    private def style_button_entity(btn : Entity, variant : Symbol, marked : Bool, tooltip : String?, label : String,
                                    test_id : String?, &action : ->) : Nil
      btn << U::CursorHint.new(:hand)
      btn << Button.new
      case variant
      when :primary then btn << Primary.new
      when :quiet   then btn << Quiet.new
      when :danger  then btn << Danger.new
      end
      btn << U::Current.new if marked
      btn << FieldDoc.new(tooltip) if tooltip
      btn << U::Semantics.new(:button, tooltip || label, test_id: test_id)
      btn[U::Interactive].state.on(:click) do |event|
        event.defer { action.call }
      end
    end

    def action_button(
      font : Garnet::Text::FontFamily,
      text : String,
      *,
      variant : Symbol = :default,
      marked : Bool = false,
      enabled : Bool = true,
      tooltip : String? = nil,
      test_id : String? = nil,
      &action : ->
    ) : Entity
      btn = U::Widgets.button(U::Label.new(text, font, 11_f32, FG),
        U::Style.new(layout: L::Style.new(height: L::Length.points(26_f32), padding: 5_f32, shrink: 0_f32),
          clip: true, enabled: enabled, rounded_clip: false))
      style_button_entity(btn, variant, marked, tooltip, text, test_id, &action)
      btn
    end

    def icon_button(
      icon : Garnet::Vector::Path,
      tooltip : String,
      *,
      variant : Symbol = :default,
      marked : Bool = false,
      enabled : Bool = true,
      size : Float32 = 26_f32,
      icon_size : Float32? = nil,
      color : Garnet::Color | Symbol? = nil,
      test_id : String? = nil,
      &action : ->
    ) : Entity
      resolved_icon = icon_size || (size <= 22_f32 ? 10_f32 : 12_f32)
      pad = ((size - resolved_icon) / 2_f32).clamp(2_f32, 10_f32)
      btn = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(size), height: L::Length.points(size), padding: pad, shrink: 0_f32),
        enabled: enabled,
      ))
      btn << U::Interactive.new
      style_button_entity(btn, variant, marked, tooltip, tooltip, test_id, &action)
      tint = color || (variant == :primary ? INPUT_BG : (marked ? FG : :foreground))
      btn << U::Icon.new(icon, tint)
      btn
    end

    def icon_label_button(
      font : Garnet::Text::FontFamily,
      icon : Garnet::Vector::Path,
      text : String,
      *,
      tooltip : String? = nil,
      variant : Symbol = :default,
      marked : Bool = false,
      enabled : Bool = true,
      height : Float32 = 26_f32,
      icon_size : Float32 = 12_f32,
      icon_color : Garnet::Color | Symbol? = nil,
      test_id : String? = nil,
      &action : ->
    ) : Entity
      pad = height <= 22_f32 ? 4_f32 : 5_f32
      btn = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(
          direction: :row, align: :center, height: L::Length.points(height),
          padding: pad, gap: 5_f32, shrink: 0_f32,
        ),
        enabled: enabled,
      ))
      btn << U::Interactive.new
      style_button_entity(btn, variant, marked, tooltip, text, test_id, &action)
      fg_color = variant == :primary ? INPUT_BG : FG
      glyph_tint = icon_color || (variant == :primary ? INPUT_BG : (marked ? ACCENT : :foreground))
      btn << icon_glyph(icon, size: icon_size, color: glyph_tint)
      btn << text_label(font, text, size: 11_f32, color: fg_color)
      btn
    end

    def icon_glyph(icon : Garnet::Vector::Path, *, size : Float32 = 16_f32,
                   color : Garnet::Color | Symbol = :muted) : Entity
      glyph = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(size), height: L::Length.points(size), shrink: 0_f32),
      ))
      glyph << U::Icon.new(icon, color)
      glyph
    end

    def divider : Entity
      U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(1_f32), height: L::Length.points(16_f32), shrink: 0_f32),
        background: Garnet::Color.hex(0x3b424d),
      ))
    end

    def text_input(
      font : Garnet::Text::FontFamily,
      initial : String = "",
      *,
      width : Float32? = nil,
      grow : Float32 = 0_f32,
      name : String = "Field",
      test_id : String? = nil,
      multiline_height : Float32? = nil,
      &on_submit : String ->
    ) : Tuple(U::TextField, Entity)
      tf = U::TextField.new(initial, font, 12_f32, multiline: !multiline_height.nil?)
      height = L::Length.points(multiline_height || 27_f32)
      layout = if width
                 L::Style.new(width: L::Length.points(width), height: height, padding: 4_f32, shrink: 0_f32)
               else
                 L::Style.new(grow: grow, min_width: L::Length.points(32_f32), basis: 0_f32, height: height, padding: 4_f32)
               end
      entity = U::Widgets.text_field(tf, U::Style.new(layout: layout, background: INPUT_BG, rounded_clip: false))
      entity << U::SubmitOnEnter.new { on_submit.call(tf.buffer.text) } if multiline_height
      interaction = entity[U::Interactive].state
      entity << U::Bind.apply(-> { interaction.focused? }, -> { interaction.revision }) do |node, focused|
        node << U::BoxStyle.new(fill: :background, radius: 4_f32,
          border: U::Border.new(1_f32, focused ? :primary : :border))
      end
      entity << U::Semantics.new(:text_field, name, test_id: test_id)
      entity[U::Interactive].state.on(:click) do |event|
        event.defer { on_submit.call(tf.buffer.text) } unless event.local_position
      end
      {tf, entity}
    end

    def input_field(
      font : Garnet::Text::FontFamily,
      initial : String,
      *,
      width : Float32 = 120_f32,
      placeholder : String = "",
      test_id : String? = nil,
      &on_submit : String ->
    ) : Entity
      _, entity = text_input(font, initial, width: width, name: placeholder.empty? ? "Field" : placeholder,
        test_id: test_id, &on_submit)
      entity
    end

    # --- Clip Inspector -------------------------------------------------------

    def build_clip_inspector(
      panel : Entity,
      font : Garnet::Text::FontFamily,
      clip : A::PropertyClip,
      playhead_time : Float64,
      mirror : TL::Document,
      selection : TL::Selection,
      preview : AnimationPreview,
      registry : SceneData::Registry,
      picker_open : Bool,
      picker_query : String,
      on_picker_query : Proc(String, Nil),
      cb : Callbacks,
    ) : Nil
      if picker_open
        panel << build_property_picker_card(font, clip, preview, registry, picker_query, on_picker_query, cb)
      end
      panel << sprite_card(font, clip, playhead_time, cb) if clip.sprite
      cue = selection.ids.first?.try(&.split(':', 2).first)
      panel << build_clip_events_card(font, clip, playhead_time, cb) if cue == "event"
      panel << build_clip_markers_card(font, clip, playhead_time, cb) if cue == "marker"
      if card = build_selected_keys_card(font, clip, mirror, selection, cb)
        panel << card
      end
      panel << drivers_card(font, clip, playhead_time, cb) if clip.tracks.any? { |track| track.path.starts_with?('$') && !track.path.starts_with?(Model::RigMotion::PREFIX) }
      panel << links_card(font, clip, playhead_time, cb) unless clip.links.empty?
      build_component_property_cards(panel, font, clip, playhead_time, preview, registry, cb)
      panel << build_clip_meta_card(font, clip, playhead_time, cb)
      panel << build_clip_events_card(font, clip, playhead_time, cb) unless cue == "event"
      panel << build_clip_markers_card(font, clip, playhead_time, cb) unless cue == "marker"
    end

    # Schema-driven Component -> Property picker discovering animatable fields
    # from ALL built-in and custom components in *registry*.
    private def build_property_picker_card(
      font : Garnet::Text::FontFamily,
      clip : A::PropertyClip,
      preview : AnimationPreview,
      registry : SceneData::Registry,
      query : String,
      on_query : Proc(String, Nil),
      cb : Callbacks,
    ) : Entity
      section_card(font, cb.link_source ? "Drive from #{cb.link_source}" : "Add Property Track", cb) do |card|
        search_row = row(gap: 4_f32)
        _, field_ent = text_input(font, query, grow: 1_f32, name: "Search components & properties",
          test_id: "anim-prop-search") { |text| on_query.call(text) }
        search_row << field_ent
        search_row << icon_button(AnimationIcons::CLOSE_X, "Close property picker", test_id: "anim-prop-close") do
          cb.on_toggle_picker.call
        end
        card << search_row

        target_ids = preview.target_components.keys.to_set
        target_ids << SceneData::Transform3D::TYPE
        node = preview.binding_node
        target_ids = preview.binding_types if node
        filtered = filter_animatable_properties(clip, registry, target_ids, query, node)
        filtered.reject! { |prop| clip.links.any?(&.target.==(prop.path(node.try { |id| "@#{id}" }))) }
        if source = cb.link_source
          size = clip.sample(0.0, diagnostics: preview.diagnostics)[source]?.try(&.size)
          filtered.select! { |prop| prop.channels == size || (prop.channels == 1 && !!size) }
        end
        card << text_label(font, "No matching properties", muted: true) if filtered.empty?
        card << text_label(font, "First 30 of #{filtered.size} · refine search", muted: true) if filtered.size > 30
        append_picker_groups(card, font, filtered, target_ids, cb)
      end
    end

    private def filter_animatable_properties(
      clip : A::PropertyClip,
      registry : SceneData::Registry,
      target_ids : Set(String),
      query : String,
      node : String?,
    ) : Array(SceneData::AnimatableProperty)
      term = query.strip.downcase
      filtered = SceneData::AnimationBinding.all_animatable_properties(registry).select do |prop|
        next false unless registry.live_editable?(prop.component_id) || prop.component_id == SceneData::Transform3D::TYPE
        if node
          next false unless target_ids.includes?(prop.component_id)
          next false if clip.track?(prop.path("@#{node}"))
        else
          next false if find_track_for_property(clip, prop.component_id, prop.field_key)
        end
        term.empty? || prop_matches_query?(prop, term)
      end
      filtered.sort_by! { |prop| {target_ids.includes?(prop.component_id) ? 0 : 1, prop.component_label, prop.field_label} }
      filtered
    end

    private def prop_matches_query?(prop : SceneData::AnimatableProperty, term : String) : Bool
      prop.component_label.downcase.includes?(term) || prop.component_id.downcase.includes?(term) ||
        prop.field_label.downcase.includes?(term) || prop.field_key.downcase.includes?(term)
    end

    private def append_picker_groups(
      card : Entity,
      font : Garnet::Text::FontFamily,
      filtered : Array(SceneData::AnimatableProperty),
      target_ids : Set(String),
      cb : Callbacks,
    ) : Nil
      shown_count = 0
      filtered.group_by(&.component_id).each do |comp_id, props|
        break if shown_count >= 30
        label = props.first.component_label
        on_target = target_ids.includes?(comp_id)
        card << library_heading(font, on_target ? "#{label}  ·  On target" : label)
        props.each do |prop|
          break if shown_count >= 30
          shown_count += 1
          chosen = prop
          prow = U::Widgets.button(style: U::Style.new(layout: L::Style.new(direction: :row, align: :center,
            gap: 6_f32, height: L::Length.points(27_f32), padding: 4_f32, shrink: 0_f32)))
          style_button_entity(prow, :quiet, false, "Add #{chosen.path} (#{chosen.kind.label})",
            chosen.field_label, "anim-pick-prop:#{chosen.path}") { cb.on_add_property.call(chosen) }
          prow << icon_glyph(AnimationIcons::PLUS, size: 11_f32)
          prow << flex_label(font, chosen.field_label)
          prow << text_label(font, chosen.kind.label, size: 11_f32, muted: true)
          card << prow
        end
      end
    end

    # Renders one Inspector card per component on the target prop or referenced
    # by the clip, with a single diamond Key button on every animatable field.
    private def build_component_property_cards(
      panel : Entity,
      font : Garnet::Text::FontFamily,
      clip : A::PropertyClip,
      playhead_time : Float64,
      preview : AnimationPreview,
      registry : SceneData::Registry,
      cb : Callbacks,
    ) : Nil
      clamped = playhead_time.clamp(0.0, clip.duration)
      comp_ids = [SceneData::Transform3D::TYPE]
      preview.target_components.each_key do |cid|
        next if cid == SceneData::AnimatorData::TYPE || comp_ids.includes?(cid)
        comp_ids << cid
      end
      clip.tracks.each do |track|
        if resolved = SceneData::AnimationBinding.resolve_track_path(track.path)
          cid = resolved[1]
          comp_ids << cid unless comp_ids.includes?(cid)
        end
      end

      comp_ids.each do |cid|
        schema = registry.schema?(cid) || next
        next unless registry.live_editable?(cid) || cid == SceneData::Transform3D::TYPE
        props = SceneData::AnimationBinding.animatable_properties(schema)
        next if props.empty?
        panel << build_single_component_card(font, schema, props, clip, clamped, preview, registry, cb)
      end
    end

    private def build_single_component_card(
      font : Garnet::Text::FontFamily,
      schema : SceneData::Schema,
      props : Array(SceneData::AnimatableProperty),
      clip : A::PropertyClip,
      time : Float64,
      preview : AnimationPreview,
      registry : SceneData::Registry,
      cb : Callbacks,
    ) : Entity
      title = schema.label || schema.id
      section_card(font, title, cb) do |card|
        props.each do |prop|
          field = schema.fields.find(&.key.==(prop.field_key))
          build_schema_property_row(card, font, prop, field, clip, time, preview, registry, cb)
        end
      end
    end

    private def build_schema_property_row(
      card : Entity,
      font : Garnet::Text::FontFamily,
      prop : SceneData::AnimatableProperty,
      field : SceneData::Field?,
      clip : A::PropertyClip,
      time : Float64,
      preview : AnimationPreview,
      registry : SceneData::Registry,
      cb : Callbacks,
    ) : Nil
      comp_id = prop.component_id
      fkey = prop.field_key
      track = find_track_for_property(clip, comp_id, fkey)
      return if clip.links.any?(&.target.==(prop.path))
      if track.try(&.held?) || (track.nil? && (prop.channels == 0 || prop.kind.boolean?))
        held_property(card, font, prop, track, field, time, preview, cb)
        return
      end
      has_key = track.try do |found|
        found.keyframes.any? { |frame| (frame.time - time).abs < A::PropertyClip::TIME_EPSILON }
      end || false
      values = preview.live_property_floats(comp_id, prop.field_key, prop.kind, field, registry)

      header = row(gap: 4_f32)
      header << flex_label(font, prop.field_label, color: track ? FG : MUTED)
      if track
        tpath = track.path
        header << icon_button(AnimationIcons::DRIVER, "Drive another property from #{tpath}",
          variant: :quiet, size: 23_f32, icon_size: 15_f32, test_id: "anim-drive:#{tpath}") { cb.on_drive.call(tpath) }
        header << icon_button(AnimationIcons::CLOSE_X, "Remove #{prop.display_label} track",
          size: 22_f32, icon_size: 9_f32, color: :muted, test_id: "anim-remove-track:#{tpath}") do
          cb.apply_clip_ops.call([op("remove_track", {"path" => JSON::Any.new(tpath)})])
        end
      end
      header << icon_button(has_key ? AnimationIcons::KEYFRAME : AnimationIcons::KEYFRAME_OUTLINE,
        has_key ? "Update keyframe for #{prop.display_label} @ #{time.round(2)}s" : "Add keyframe for #{prop.display_label} @ #{time.round(2)}s",
        marked: has_key, size: 22_f32, icon_size: 10_f32,
        color: has_key ? ACCENT : :muted, test_id: "anim-key-prop:#{comp_id}.#{fkey}") do
        cb.on_key_property.call(comp_id, fkey, values)
      end
      card << header

      build_property_value_editors(card, font, prop, values, cb)
    end

    private def build_property_value_editors(
      card : Entity,
      font : Garnet::Text::FontFamily,
      prop : SceneData::AnimatableProperty,
      values : Array(Float64),
      cb : Callbacks,
    ) : Nil
      comp_id = prop.component_id
      fkey = prop.field_key
      if prop.kind.boolean?
        active = (values.first? || 0.0) >= 0.5
        card << action_button(font, active ? "True" : "False", marked: active,
          test_id: "anim-prop-val:#{comp_id}.#{fkey}") do
          cb.on_edit_property.call(comp_id, fkey, [active ? 0.0 : 1.0])
        end
        return
      end

      labels = property_axis_labels(prop.kind)
      axes = row(gap: 3_f32)
      labels.each_with_index do |axis_label, idx|
        colors = {Garnet::Color.hex(0xf09a91), Garnet::Color.hex(0x94d5aa), Garnet::Color.hex(0x91bdfa), MUTED}
        axes << text_label(font, axis_label, color: colors[idx]) unless axis_label.empty?
        cur = values[idx]? || 0.0
        _, axis_input = text_input(font, cur.round(3).to_s, grow: 1_f32, name: "#{prop.field_label} #{axis_label}",
          test_id: "anim-prop-val:#{comp_id}.#{fkey}:#{idx}") do |text|
          if parsed = text.strip.to_f64?
            cb.on_edit_property.call(comp_id, fkey, replace_axis_value(values, idx, parsed))
          end
        end
        axes << axis_input
      end
      card << axes
    end

    private def property_axis_labels(kind : SceneData::FieldKind) : Array(String)
      case kind
      when .color?                         then ["R", "G", "B", "A"]
      when .vector2?, .i_vec2?             then ["X", "Y"]
      when .vector3?, .vec3d?              then ["X", "Y", "Z"]
      when .vector4?, .quaternion?, .rect? then ["X", "Y", "Z", "W"]
      else                                      [""]
      end
    end

    private def replace_axis_value(values : Array(Float64), idx : Int32, replacement : Float64) : Array(Float64)
      updated = values.dup
      while updated.size <= idx
        updated << 0.0
      end
      updated[idx] = replacement
      updated
    end

    private def find_track_for_property(clip : A::PropertyClip, comp_id : String, field_key : String) : A::PropertyTrack?
      clip.tracks.find do |track|
        if resolved = SceneData::AnimationBinding.resolve_track_path(track.path)
          next false unless resolved[0].nil? && resolved[1] == comp_id
          next true if resolved[2] == field_key
          if comp_id == SceneData::Transform3D::TYPE
            axis_matches_group?(resolved[2], field_key)
          else
            false
          end
        end
      end
    end

    private def axis_matches_group?(axis : String, group : String) : Bool
      case group
      when "position" then axis.in?("x", "y", "z")
      when "rotation" then axis.in?("rx", "ry", "rz")
      when "scale"    then axis.in?("sx", "sy", "sz")
      else                 false
      end
    end

    private def build_clip_meta_card(font : Garnet::Text::FontFamily, clip : A::PropertyClip, playhead_time : Float64, cb : Callbacks) : Entity
      section_card(font, "Clip", cb) do |card|
        name_row = row(gap: 6_f32)
        name_row << text_label(font, "Name", muted: true)
        name_row << spacer
        name_row << input_field(font, clip.name, width: 130_f32, test_id: "anim-clip-name") do |value|
          trimmed = value.strip
          unless trimmed.empty? || trimmed == clip.name
            cb.apply_clip_ops.call([op("set_name", {"name" => JSON::Any.new(trimmed)})])
          end
        end
        card << name_row

        dur_row = row(gap: 4_f32)
        dur_row << text_label(font, "Duration", muted: true)
        dur_row << spacer
        dur_row << icon_button(AnimationIcons::MINUS, "Shorten clip by 0.5s", size: 22_f32) do
          next_dur = {clip.duration - 0.5, 0.1}.max.round(3)
          cb.apply_clip_ops.call([op("set_duration", {"duration" => JSON::Any.new(next_dur)})])
        end
        dur_row << number_box(font, clip.duration, "anim-duration") do |duration|
          cb.apply_clip_ops.call([JSON.parse({op: "set_duration", duration: duration}.to_json)])
        end
        dur_row << icon_button(AnimationIcons::PLUS, "Extend clip by 0.5s", size: 22_f32) do
          next_dur = (clip.duration + 0.5).round(3)
          cb.apply_clip_ops.call([op("set_duration", {"duration" => JSON::Any.new(next_dur)})])
        end
        dur_row << icon_button(AnimationIcons::LOOP, clip.looping? ? "Looping enabled" : "Play once",
          marked: clip.looping?, size: 22_f32, test_id: "anim-clip-loop") do
          cb.apply_clip_ops.call([op("set_loop", {"loop" => JSON::Any.new(!clip.looping?)})])
        end
        card << dur_row
        unless clip.sprite
          timing = row(wrap: true)
          timing << text_label(font, "Insert (+) or cut (−) seconds here", muted: true, size: 11_f32)
          timing << number_box(font, 0.0, "anim-splice") do |delta|
            cb.apply_clip_ops.call([JSON.parse({op: "splice_time", time: playhead_time, delta: delta}.to_json)]) unless delta.zero?
          end
          card << timing
        end
        fps = row
        fps << text_label(font, "Frames per second", muted: true)
        fps << spacer
        fps << number_box(font, clip.frame_rate, "anim-frame-rate") do |rate|
          cb.apply_clip_ops.call([JSON.parse({op: "set_frame_rate", frame_rate: rate}.to_json)])
        end
        card << fps
        preview_range(card, font, clip, cb)
        tools = row(wrap: true)
        tools << action_button(font, "Add driver", test_id: "anim-add-driver") do
          path = next_unique("$driver", clip.tracks.map(&.path).to_set)
          cb.apply_clip_ops.call([JSON.parse({op: "add_track", path: path, keyframes: [{time: 0, values: [0]}]}.to_json)])
        end
        unless clip.sprite
          tools << action_button(font, "Add sheet…", test_id: "anim-add-sheet") do
            cb.pick_texture.call(->(texture : String) {
              sheet = A::SpriteSequence.grid(texture, 1, 1, 1, 1, clip.frame_rate)
              cb.apply_clip_ops.call([JSON.parse({op: "set_sprite", sprite: sheet}.to_json)])
              nil
            })
          end
        end
        card << tools
      end
    end

    private def build_selected_keys_card(
      font : Garnet::Text::FontFamily,
      clip : A::PropertyClip,
      mirror : TL::Document,
      selection : TL::Selection,
      cb : Callbacks,
    ) : Entity?
      refs = selection.ids.compact_map do |item_id|
        item = mirror.item?(item_id) || next
        TL::ClipProjection.key_ref(item)
      end.uniq!
      return if refs.empty?

      section_card(font, refs.size == 1 ? "Keyframe" : "Selected keys (#{refs.size})", cb) do |card|
        if refs.size == 1
          ref = refs.first
          if track = clip.track?(ref.path)
            if kf = track.keyframes.find { |frame| (frame.time - ref.time).abs < A::PropertyClip::TIME_EPSILON }
              heading = row
              heading << icon_glyph(AnimationIcons::KEYFRAME, size: 11_f32, color: ACCENT)
              heading << flex_label(font, SceneData::AnimationBinding.display_label(ref.path, cb.registry))
              heading << action_button(font, "Drive…", variant: :quiet, tooltip: "Drive another property from #{ref.path}",
                test_id: "anim-key-drive") { cb.on_drive.call(ref.path) } unless kf.literal
              card << heading
              key_timing(card, font, clip, ref.path, kf, cb)
              if literal = kf.literal
                card << text_label(font, "Hold · #{literal.to_json[0, 25]}", muted: true)
              else
                build_single_key_values(card, font, ref.path, kf, cb)
                tangent_fields(card, font, ref, kf, cb)
              end
            end
          end
        end

        card << action_button(font, "Repeat after selection", test_id: "anim-repeat-keys") do
          updated = A::ClipEdits.repeat_keys(clip, refs)
          cb.apply_clip_ops.call([JSON.parse({op: "replace_document", value: updated.to_json_any}.to_json)])
        end
        keys_json = JSON::Any.new(refs.map do |key_ref|
          JSON::Any.new({"path" => JSON::Any.new(key_ref.path), "time" => JSON::Any.new(key_ref.time)})
        end)

        unless refs.any? { |entry| clip.track?(entry.path).try(&.held?) }
          easing_names = refs.compact_map { |entry| clip.track?(entry.path).try(&.keyframe?(entry.time)).try(&.easing) }.uniq!
          card << text_label(font, "Interpolation", muted: true)
          EASINGS.each_slice(3) do |options|
            ease_row = row(gap: 4_f32)
            options.each do |easing|
              button = action_button(font, easing.tr("_", " ").capitalize, marked: easing_names == [easing], test_id: "anim-easing:#{easing}") do
                cb.apply_clip_ops.call([op("set_easing", {"keys" => keys_json, "easing" => JSON::Any.new(easing)})])
              end
              button << button[U::Style].with_layout(L::Style.new(grow: 1_f32, basis: 0_f32, min_width: 0_f32, height: L::Length.points(26_f32), padding: 4_f32))
              ease_row << button
            end
            card << ease_row
          end
        end

        if refs.size > 1
          stretch = row
          stretch << text_label(font, "Time scale", muted: true)
          stretch << spacer
          stretch << number_box(font, 1.0, "anim-stretch") do |factor|
            cb.apply_clip_ops.call([JSON.parse({op: "scale_keys", keys: keys_json, factor: factor, pivot: refs.min_of(&.time)}.to_json)]) if factor > 0
          end
          card << stretch
          timing = row(wrap: true)
          %w[Reverse Distribute].each do |title|
            timing << action_button(font, title, test_id: "anim-#{title.downcase}-keys") do
              cb.apply_clip_ops.call([JSON.parse({op: "arrange_keys", keys: keys_json, mode: title.downcase}.to_json)])
            end
          end
          card << timing
          transform_key_values(card, font, keys_json, cb)
        end
        del_row = row(gap: 4_f32)
        del_row << spacer
        del_row << action_button(font, "Delete selected", variant: :danger, test_id: "anim-delete-keys") do
          cb.apply_clip_ops.call([op("remove_keys", {"keys" => keys_json})])
        end
        card << del_row
      end
    end

    private def build_single_key_values(
      card : Entity,
      font : Garnet::Text::FontFamily,
      path : String,
      kf : A::PropertyKeyframe,
      cb : Callbacks,
    ) : Nil
      labels = %w[X Y Z W]
      kf.values.each_with_index do |val, idx|
        vrow = row(gap: 4_f32)
        axis_label = kf.values.size == 1 ? "Value" : (labels[idx]? || "##{idx}")
        vrow << text_label(font, axis_label, muted: true)
        vrow << spacer
        vrow << input_field(font, val.round(5).to_s, width: 70_f32, test_id: "anim-key-val:#{idx}") do |text|
          if parsed = text.strip.to_f64?
            updated = kf.values.dup
            updated[idx] = parsed
            fields = kf.copy_with(values: updated).to_json_any.as_h
            fields["path"] = JSON::Any.new(path)
            cb.apply_clip_ops.call([op("set_keyframe", fields)])
          end
        end
        card << vrow
      end
    end

    private def build_clip_events_card(
      font : Garnet::Text::FontFamily,
      clip : A::PropertyClip,
      playhead_time : Float64,
      cb : Callbacks,
    ) : Entity
      section_card(font, "Events (#{clip.events.size})", cb) do |card|
        add_row = row(gap: 4_f32)
        add_row << text_label(font, "Name", muted: true)
        ev_field, ev_entity = text_input(font, "", grow: 1_f32, name: "Event name") do |text|
          name = text.strip
          unless name.empty?
            cb.apply_clip_ops.call([op("add_event", {
              "time" => JSON::Any.new(playhead_time.clamp(0.0, clip.duration).round(4)),
              "name" => JSON::Any.new(name),
            })])
          end
        end
        add_row << ev_entity
        add_row << action_button(font, "+ Event", test_id: "anim-add-event") do
          name = ev_field.buffer.text.strip
          unless name.empty?
            cb.apply_clip_ops.call([op("add_event", {
              "time" => JSON::Any.new(playhead_time.clamp(0.0, clip.duration).round(4)),
              "name" => JSON::Any.new(name),
            })])
          end
        end
        card << add_row

        clip.events.each_with_index do |event, index|
          erow = row(gap: 4_f32)
          etime = event.time
          ename = event.name
          erow << action_button(font, "#{etime.round(2)}s #{ename}", variant: :quiet) { cb.jump_to.call(etime) }
          erow << spacer
          erow << icon_button(AnimationIcons::CLOSE_X, "Remove event #{ename}", size: 22_f32, icon_size: 9_f32,
            color: :destructive) do
            cb.apply_clip_ops.call([op("remove_event", {"time" => JSON::Any.new(etime), "name" => JSON::Any.new(ename)})])
          end
          card << erow
          event_fields(card, font, clip, event, index, cb)
        end
      end
    end

    private def build_clip_markers_card(
      font : Garnet::Text::FontFamily,
      clip : A::PropertyClip,
      playhead_time : Float64,
      cb : Callbacks,
    ) : Entity
      section_card(font, "Markers (#{clip.markers.size})", cb) do |card|
        add_row = row(gap: 4_f32)
        add_row << text_label(font, "Label", muted: true)
        mk_field, mk_entity = text_input(font, "", grow: 1_f32, name: "Marker name") do |text|
          name = text.strip
          unless name.empty?
            cb.apply_clip_ops.call([op("add_marker", {
              "time" => JSON::Any.new(playhead_time.clamp(0.0, clip.duration).round(4)),
              "name" => JSON::Any.new(name),
            })])
          end
        end
        add_row << mk_entity
        add_row << action_button(font, "+ Marker", test_id: "anim-add-marker") do
          name = mk_field.buffer.text.strip
          unless name.empty?
            cb.apply_clip_ops.call([op("add_marker", {
              "time" => JSON::Any.new(playhead_time.clamp(0.0, clip.duration).round(4)),
              "name" => JSON::Any.new(name),
            })])
          end
        end
        card << add_row

        clip.markers.each_with_index do |marker, index|
          mrow = row(gap: 4_f32)
          mtime = marker.time
          mname = marker.name
          mrow << action_button(font, "#{mtime.round(2)}s #{mname}", variant: :quiet) { cb.jump_to.call(mtime) }
          mrow << spacer
          mrow << icon_button(AnimationIcons::CLOSE_X, "Remove marker #{mname}", size: 22_f32, icon_size: 9_f32,
            color: :destructive) do
            cb.apply_clip_ops.call([op("remove_marker", {"name" => JSON::Any.new(mname)})])
          end
          card << mrow
          edits = row(wrap: true)
          edits << number_box(font, marker.time, "anim-marker-time:#{index}") do |time|
            cb.apply_clip_ops.call([JSON.parse({op: "set_marker", name: mname, time: time}.to_json)])
          end
          edits << input_field(font, mname, width: 124_f32, test_id: "anim-marker-name:#{index}") do |text|
            cb.apply_clip_ops.call([JSON.parse({op: "set_marker", name: mname, to: text.strip}.to_json)])
          end
          card << edits
        end
      end
    end

    # --- Graph Parameters Panel (Left Dock) -----------------------------------

    def build_parameters_panel(
      panel : Entity,
      font : Garnet::Text::FontFamily,
      graph : A::AnimationGraph,
      preview : AnimationPreview,
      cb : Callbacks,
    ) : Nil
      panel << section_card(font, "Parameters (#{graph.parameters.size})", cb) do |card|
        add_row = row(gap: 3_f32, wrap: true)
        {
          {"+ Float", "float", "param"},
          {"+ Bool", "bool", "flag"},
          {"+ Int", "int", "count"},
          {"+ Trigger", "trigger", "trigger"},
        }.each do |(label, kind, base)|
          add_row << action_button(font, label, test_id: "anim-add-param:#{kind}") do
            name = next_unique(base, graph.parameters.map(&.name).to_set)
            default_val = case kind
                          when "bool" then JSON::Any.new(false)
                          when "int"  then JSON::Any.new(0_i64)
                          else             JSON::Any.new(0.0)
                          end
            cb.apply_graph_ops.call([op("set_parameter", {
              "name"    => JSON::Any.new(name),
              "kind"    => JSON::Any.new(kind),
              "default" => default_val,
            })])
          end
        end
        card << add_row

        graph.parameters.each do |param|
          card << section_rule
          card << build_parameter_row(font, param, preview, cb)
        end
      end
    end

    private def transform_key_values(card, font, keys_json, cb)
      line = row(wrap: true)
      {"Scale values" => 1.0, "Offset" => 0.0}.each do |title, initial|
        line << text_label(font, title, muted: true)
        line << number_box(font, initial, "anim-value-#{title}") do |value|
          factor = initial == 1.0 ? value : 1.0
          offset = initial == 0.0 ? value : 0.0
          cb.apply_clip_ops.call([JSON.parse({op: "transform_values", keys: keys_json, scale: factor, offset: offset}.to_json)])
        end
      end
      card << line
    end

    private def build_parameter_row(
      font : Garnet::Text::FontFamily,
      param : A::ParameterDef,
      preview : AnimationPreview,
      cb : Callbacks,
    ) : Entity
      container = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 6_f32, shrink: 0_f32)))
      header = row(gap: 4_f32)
      pname = param.name
      _, name_input = text_input(font, pname, grow: 1_f32, name: "Parameter name", test_id: "anim-param-name:#{pname}") do |new_name|
        trimmed = new_name.strip
        unless trimmed.empty? || trimmed == pname
          cb.apply_graph_ops.call([op("rename_parameter", {"name" => JSON::Any.new(pname), "to" => JSON::Any.new(trimmed)})])
        end
      end
      header << name_input
      header << text_label(font, param.kind.wire_name.capitalize, muted: true)
      header << icon_button(AnimationIcons::CLOSE_X, "Remove parameter #{pname}", size: 22_f32, icon_size: 9_f32,
        color: :destructive, test_id: "anim-remove-param:#{pname}") do
        cb.apply_graph_ops.call([op("remove_parameter", {"name" => JSON::Any.new(pname)})])
      end
      container << header
      if preview.review_index && (params = preview.displayed_parameters)
        container << text_label(font, "Recorded · #{AnimationPreview.parameter_value(params, param)}", color: ACCENT)
        return container
      end
      container << build_parameter_live_control(font, param, preview, cb)
      parameter_filter(container, font, param, cb) if param.kind.float?
      container << defaults_row(font, param, preview, cb) unless param.kind.trigger?
      container
    end

    private def build_parameter_live_control(
      font : Garnet::Text::FontFamily,
      param : A::ParameterDef,
      preview : AnimationPreview,
      cb : Callbacks,
    ) : Entity
      ctrl = row(gap: 4_f32, wrap: true)
      ctrl << text_label(font, "Live", muted: true)
      ctrl << spacer
      eval = preview.evaluator
      case param.kind
      when .float?   then add_float_param_controls(ctrl, font, param, eval, cb)
      when .bool?    then add_bool_param_controls(ctrl, font, param, eval, cb)
      when .int?     then add_int_param_controls(ctrl, font, param, eval, cb)
      when .trigger? then add_trigger_param_controls(ctrl, font, param, eval, cb)
      end
      ctrl
    end

    private def add_float_param_controls(
      ctrl : Entity, font : Garnet::Text::FontFamily, param : A::ParameterDef, eval : A::GraphEvaluator?, cb : Callbacks,
    ) : Nil
      pname = param.name
      val = eval ? eval.parameters.float(pname) : param.default_float
      ctrl << action_button(font, "-0.5", test_id: "anim-param-dec:#{pname}") do
        next_val = ((eval ? eval.parameters.float(pname) : param.default_float) - 0.5).round(2)
        eval.try &.set_float(pname, next_val)
        cb.on_param_changed.call
      end
      ctrl << number_box(font, val, "anim-live:#{pname}") do |number|
        eval.try(&.set_float(pname, number))
        cb.on_param_changed.call
      end
      ctrl << action_button(font, "+0.5", test_id: "anim-param-inc:#{pname}") do
        next_val = ((eval ? eval.parameters.float(pname) : param.default_float) + 0.5).round(2)
        eval.try &.set_float(pname, next_val)
        cb.on_param_changed.call
      end
    end

    private def add_bool_param_controls(
      ctrl : Entity, font : Garnet::Text::FontFamily, param : A::ParameterDef, eval : A::GraphEvaluator?, cb : Callbacks,
    ) : Nil
      pname = param.name
      val = eval ? eval.parameters.bool(pname) : param.default_bool
      ctrl << action_button(font, val ? "True" : "False", marked: val, test_id: "anim-param-toggle:#{pname}") do
        next_val = !(eval ? eval.parameters.bool(pname) : param.default_bool)
        eval.try &.set_bool(pname, next_val)
        cb.on_param_changed.call
      end
    end

    private def add_int_param_controls(
      ctrl : Entity, font : Garnet::Text::FontFamily, param : A::ParameterDef, eval : A::GraphEvaluator?, cb : Callbacks,
    ) : Nil
      pname = param.name
      val = eval ? eval.parameters.int(pname) : param.default_int
      ctrl << icon_button(AnimationIcons::MINUS, "Decrement #{pname}", size: 22_f32, icon_size: 10_f32,
        test_id: "anim-param-dec:#{pname}") do
        eval.try { |evaluator| evaluator.set_int(pname, evaluator.parameters.int(pname) - 1) }
        cb.on_param_changed.call
      end
      ctrl << input_field(font, val.to_s, width: 70_f32, test_id: "anim-live:#{pname}") do |text|
        if number = text.strip.to_i?
          eval.try(&.set_int(pname, number))
          cb.on_param_changed.call
        end
      end
      ctrl << icon_button(AnimationIcons::PLUS, "Increment #{pname}", size: 22_f32, icon_size: 10_f32,
        test_id: "anim-param-inc:#{pname}") do
        eval.try { |evaluator| evaluator.set_int(pname, evaluator.parameters.int(pname) + 1) }
        cb.on_param_changed.call
      end
    end

    private def add_trigger_param_controls(
      ctrl : Entity, font : Garnet::Text::FontFamily, param : A::ParameterDef, eval : A::GraphEvaluator?, cb : Callbacks,
    ) : Nil
      pname = param.name
      ctrl << action_button(font, "Fire Trigger", variant: :primary, test_id: "anim-param-fire:#{pname}") do
        eval.try &.fire_trigger(pname)
        cb.on_param_changed.call
      end
    end

    # --- Graph Inspector (Right Dock) -----------------------------------------

    def build_graph_inspector(
      panel : Entity,
      font : Garnet::Text::FontFamily,
      graph : A::AnimationGraph,
      layer_name : String,
      canvas_graph : UG::Graph,
      selection : UG::Selection,
      preview : AnimationPreview,
      cb : Callbacks,
    ) : Nil
      layer = graph.region?(layer_name) || graph.layers.first

      if preview.debugging?
        panel << trace_card(font, preview, cb) if preview.trace_frame
        panel << contributions_card(font, preview, layer, cb)
        return
      end

      if node_id = selection.nodes.first?
        if sname = AnimationGraphProjection.state_name(canvas_graph, node_id)
          if state = layer.states.find(&.name.==(sname))
            panel << build_state_card(font, graph, layer, state, cb)
          end
        end
      end

      if edge = selection.edges.first?
        if endpoints = AnimationGraphProjection.edge_endpoints(canvas_graph, edge)
          panel << build_transitions_card(font, graph, layer, endpoints[0], endpoints[1], cb)
        end
      end
      overview_cards(panel, font, graph, layer, preview, cb, selection, canvas_graph)
    end

    private def contributions_card(font, preview, layer, cb)
      section_card(font, "Property mixer", cb) do |card|
        card << text_label(font, "Current preview · μs", muted: true)
        card << text_label(font, "Mix #{(preview.mix_ns / 1000).round(1)}   Apply #{(preview.apply_ns / 1000).round(1)}")
        card << text_label(font, "Play to record, pause to inspect", muted: true) unless preview.trace_frame
        preview.contributions.group_by(&.path).each do |path, entries|
          card << text_label(font, path, color: ACCENT, size: 11_f32)
          card << text_label(font, "Base   #{entries.first.before.map(&.round(3)).join(", ")}", muted: true)
          entries.each do |entry|
            card << text_label(font, "#{entry.layer}   #{entry.after.map(&.round(3)).join(", ")}   #{(100 * entry.weight).round(1)}%", size: 11_f32)
          end
          if !preview.playing? && entries.any?(&.layer.==(layer.name))
            property_mask(card, font, layer, path, cb)
          end
        end
      end
    end

    private def property_mask(card, font, layer, path, cb)
      mask = layer.mask || A::BoneMask.new(layer.name, {} of String => Float32)
      key = "property:#{path}"
      line = row(wrap: true)
      line << text_label(font, "Mask", muted: true)
      {0, 25, 50, 75, 100}.each do |percent|
        weight = percent / 100_f32
        line << action_button(font, "#{percent}", marked: mask.weights.fetch(key, 1_f32) == weight) do
          values = mask.weights.dup
          if percent == 100
            values.delete(key)
          else
            values[key] = weight.to_f32
          end
          changed = values.empty? ? nil : mask.copy_with(weights: values).to_json_any
          cb.apply_graph_ops.call([JSON.parse({op: "set_layer_mask", layer: layer.name, mask: changed}.to_json)])
        end
      end
      card << line
    end

    private def overview_cards(panel, font, graph, layer, preview, cb, selection, canvas_graph)
      unless graph.machines.has_key?(layer.name)
        panel << build_layer_card(font, graph, layer, preview, cb)
        panel << variant_card(font, graph, preview, cb) if selection.nodes.empty? && selection.edges.empty?
      end
      panel << trace_card(font, preview, cb) if !preview.playing? && preview.trace_frame
      if selection.nodes.empty? && selection.edges.empty?
        panel << route_summary(font, layer, canvas_graph, selection, cb)
      end
    end

    private def layer_properties(card, font, layer, preview, cb) : Nil
      if active = preview.active_state(layer.name)
        status = row(wrap: true)
        status << text_label(font, "Active state", muted: true)
        status << spacer
        status << icon_glyph(AnimationIcons::PLAY, size: 12_f32, color: ACTIVE_GRN)
        if outgoing = preview.outgoing_state(layer.name)
          status << text_label(font, outgoing, muted: true)
          status << icon_glyph(AnimationIcons::CHEVRON_RIGHT, size: 10_f32)
        end
        status << text_label(font, active, color: ACTIVE_GRN, size: 13_f32)
        card << status
      end
      weight = row(gap: 6_f32)
      weight << text_label(font, "Weight", muted: true)
      slider = U::Widgets.slider(layer.weight.to_f32, step: 0.01_f32, style: U::Style.new(
        layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_width: 30_f32, height: L::Length.points(24_f32))))
      slider << U::Semantics.new(:slider, "Layer weight", test_id: "anim-layer-weight")
      commit = ->(value : Float64) {
        cb.apply_graph_ops.call([JSON.parse({op: "set_layer", name: layer.name, weight: value.clamp(0.0, 1.0)}.to_json)])
      }
      slider[U::Interactive].state.on(:pointer_up) do |event|
        event.defer { commit.call(slider[U::Amount].value.to_f64) }
      end
      weight << slider
      weight << number_box(font, layer.weight, "anim-weight-value", &commit)
      card << weight
      modes = row(wrap: true)
      modes << text_label(font, "Blending", muted: true)
      modes << spacer
      {"Override" => false, "Additive" => true}.each do |label, additive|
        modes << action_button(font, label, marked: layer.additive? == additive) do
          cb.apply_graph_ops.call([JSON.parse({op: "set_layer", name: layer.name, additive: additive}.to_json)]) unless layer.additive? == additive
        end
      end
      card << modes
    end

    private def build_layer_card(
      font : Garnet::Text::FontFamily,
      graph : A::AnimationGraph,
      layer : A::GraphLayer,
      preview : AnimationPreview,
      cb : Callbacks,
    ) : Entity
      section_card(font, "Layer  /  #{layer.name}", cb) do |card|
        layer_properties(card, font, layer, preview, cb)
        opt = row(gap: 6_f32, wrap: true)
        opt << action_button(font, "+ Add layer", test_id: "anim-add-layer") do
          lname = next_unique("layer", graph.layers.map(&.name).to_set)
          new_layer = A::GraphLayer.new(lname, "idle", [A::StateNode.new("idle", A::StateMotion.clip(cb.project_clips.call.first? || "idle"), position: {40.0, 40.0})])
          fields = new_layer.to_json_any.as_h.dup
          fields["op"] = JSON::Any.new("add_layer")
          cb.apply_graph_ops.call([JSON::Any.new(fields)])
          cb.select_layer.call(lname)
        end
        if graph.layers.size > 1
          opt << spacer
          opt << action_button(font, "Remove layer", variant: :danger) do
            cb.apply_graph_ops.call([op("remove_layer", {"name" => JSON::Any.new(layer.name)})])
          end
        end
        card << opt
      end
    end

    private def build_state_card(
      font : Garnet::Text::FontFamily,
      graph : A::AnimationGraph,
      layer : A::GraphLayer,
      state : A::StateNode,
      cb : Callbacks,
    ) : Entity
      section_card(font, "State  /  #{state.name}", cb) do |card|
        name_row = row(gap: 6_f32)
        name_row << text_label(font, "Name", muted: true)
        name_row << spacer
        sname = state.name
        name_row << input_field(font, sname, width: 130_f32, test_id: "anim-state-name") do |value|
          trimmed = value.strip
          unless trimmed.empty? || trimmed == sname
            cb.apply_graph_ops.call([op("rename_state", {
              "layer" => JSON::Any.new(layer.name),
              "name"  => JSON::Any.new(sname),
              "to"    => JSON::Any.new(trimmed),
            })])
          end
        end
        card << name_row
        lifecycle_fields(card, font, state, layer, cb)

        init_row = row(gap: 6_f32)
        is_init = layer.initial_state == state.name
        init_row << action_button(font, is_init ? "Initial State" : "Set Initial",
          marked: is_init, enabled: !is_init, test_id: "anim-set-initial") do
          cb.apply_graph_ops.call([op("set_initial_state", {
            "layer" => JSON::Any.new(layer.name),
            "state" => JSON::Any.new(state.name),
          })])
        end
        card << init_row

        state_machine_fields(card, font, graph, layer, state, cb)
        build_state_motion_controls(card, font, graph, layer, state, cb) unless state.machine
      end
    end

    private def state_machine_fields(card, font, graph, layer, state, cb)
      patch = ->(values : Hash(String, JSON::Any)) {
        edit = JSON.parse({op: "set_state", layer: layer.name, name: state.name}.to_json)
        JSON::Any.new(edit.as_h.merge(values))
      }
      card << text_label(font, "Note", muted: true)
      card << input_field(font, state.comment || "", width: 202_f32, test_id: "anim-note") do |value|
        cb.apply_graph_ops.call([patch.call({"comment" => JSON::Any.new(value)})])
      end
      line = row(wrap: true)
      if machine = state.machine
        line << action_button(font, "Open #{machine}", test_id: "anim-open-machine") { cb.select_layer.call(machine) }
        line << action_button(font, "History", marked: state.history, tooltip: "Resume the last active child on re-entry") do
          cb.apply_graph_ops.call([patch.call({"history" => JSON::Any.new(!state.history)})])
        end
        line << action_button(font, "Detach", tooltip: "Use the original motion again") do
          cb.apply_graph_ops.call([patch.call({"machine" => JSON::Any.new(nil), "history" => JSON::Any.new(false)})])
        end
      else
        line << action_button(font, "Create subgraph", test_id: "anim-create-machine") do
          name = next_unique(state.name, (graph.layers.map(&.name) + graph.machines.keys).to_set)
          child = A::GraphLayer.new(name, state.name, [A::StateNode.new(state.name, state.motion)])
          op = child.to_json_any.as_h
          op["op"] = JSON::Any.new("set_machine")
          cb.apply_graph_ops.call([JSON::Any.new(op), patch.call({"machine" => JSON::Any.new(name)})])
          cb.select_layer.call(name)
        end
        graph.machines.each_key do |name|
          next if name == layer.name
          line << action_button(font, "Use #{name}") { cb.apply_graph_ops.call([patch.call({"machine" => JSON::Any.new(name)})]) }
        end
      end
      card << line
    end

    private def variant_card(font, graph, preview, cb)
      section_card(font, "Animation sets", cb) do |card|
        line = row(wrap: true)
        line << action_button(font, "Original", marked: preview.animation_set.nil?) { preview.animation_set = nil; cb.select_layer.call(graph.layers.first.name) }
        graph.sets.each_key do |name|
          line << action_button(font, name, marked: name == preview.animation_set) { preview.animation_set = name; cb.select_layer.call(graph.layers.first.name) }
        end
        card << line
        card << text_label(font, "New set name", muted: true)
        card << input_field(font, "", width: 182_f32, test_id: "anim-set-new") do |value|
          name = value.strip
          unless name.empty? || graph.sets.has_key?(name)
            cb.apply_graph_ops.call([JSON.parse({op: "set_animation_set", name: name, overrides: {} of String => String}.to_json)])
            preview.animation_set = name
          end
        end
        if (name = preview.animation_set) && (overrides = graph.sets[name]?)
          slots = (graph.layers + graph.machines.values).flat_map(&.states).reject(&.machine).flat_map do |state|
            data = state.motion.to_json_any
            data["samples"]?.try(&.as_a.map(&.["clip"].as_s)) || [data["clip"].as_s]
          end
          slots.uniq.each do |slot|
            card << text_label(font, slot, muted: true)
            card << clip_selector(font, overrides.fetch(slot, slot), "anim-slot:#{slot}", cb) do |ref|
              values = overrides.dup
              if ref == slot
                values.delete(slot)
              else
                values[slot] = ref
              end
              cb.apply_graph_ops.call([JSON.parse({op: "set_animation_set", name: name, overrides: values}.to_json)])
            end
          end
        end
      end
    end

    private def build_transitions_card(
      font : Garnet::Text::FontFamily,
      graph : A::AnimationGraph,
      layer : A::GraphLayer,
      from_state : String?,
      to_state : String,
      cb : Callbacks,
    ) : Entity
      heading = "#{from_state || "Any State"} -> #{to_state}"
      section_card(font, "Transitions: #{heading}", cb) do |card|
        matches = [] of Tuple(Int32, A::Transition)
        layer.transitions.each_with_index do |transition, idx|
          matches << {idx, transition} if transition.from == from_state && transition.to == to_state
        end

        card << action_button(font, "+ Add Transition", test_id: "anim-add-transition") do
          fields = {
            "layer"         => JSON::Any.new(layer.name),
            "to"            => JSON::Any.new(to_state),
            "duration"      => JSON::Any.new(0.2),
            "conditions"    => JSON::Any.new([] of JSON::Any),
            "has_exit_time" => JSON::Any.new(!from_state.nil?),
            "exit_time"     => JSON::Any.new(from_state.nil? ? 0.0 : 0.9),
          }
          fields["from"] = JSON::Any.new(from_state) if from_state
          cb.apply_graph_ops.call([op("add_transition", fields)])
        end

        matches.each do |(idx, transition)|
          card << build_single_transition_block(font, graph, layer, idx, transition, cb)
        end
      end
    end

    private def build_single_transition_block(
      font : Garnet::Text::FontFamily,
      graph : A::AnimationGraph,
      layer : A::GraphLayer,
      idx : Int32,
      transition : A::Transition,
      cb : Callbacks,
    ) : Entity
      box = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
      box << U::BoxStyle.new(fill: INPUT_BG, radius: 4_f32, border: CARD_EDGE)

      top = row(gap: 4_f32)
      top << text_label(font, "Fade (s)", size: 11_f32)
      top << number_box(font, transition.duration, "anim-fade:#{idx}") do |duration|
        cb.apply_graph_ops.call([JSON.parse({op: "set_transition", layer: layer.name, index: idx, duration: duration}.to_json)])
      end
      top << spacer
      top << icon_button(AnimationIcons::CLOSE_X, "Remove transition", size: 22_f32, icon_size: 9_f32,
        color: :destructive, test_id: "anim-remove-transition:#{idx}") do
        cb.apply_graph_ops.call([op("remove_transition", {
          "layer" => JSON::Any.new(layer.name),
          "index" => JSON::Any.new(idx.to_i64),
        })])
      end
      box << top

      exit_row = row(gap: 4_f32)
      exit_row << action_button(font, transition.has_exit_time ? "Exit Time: #{transition.exit_time.round(2)}" : "Exit Time: Off",
        marked: transition.has_exit_time, test_id: "anim-transition-exit:#{idx}") do
        cb.apply_graph_ops.call([op("set_transition", {
          "layer"         => JSON::Any.new(layer.name),
          "index"         => JSON::Any.new(idx.to_i64),
          "has_exit_time" => JSON::Any.new(!transition.has_exit_time),
        })])
      end
      if transition.has_exit_time
        exit_row << number_box(font, transition.exit_time, "anim-exit:#{idx}") do |fraction|
          cb.apply_graph_ops.call([JSON.parse({op: "set_transition", layer: layer.name, index: idx, exit_time: fraction}.to_json)])
        end
      end
      box << exit_row
      box << text_label(font, "1.0 = one source cycle", muted: true, size: 10_f32) if transition.has_exit_time
      transition_settings(box, font, layer, idx, transition, cb)
      transition_preview(box, font, layer, idx, cb)

      build_transition_conditions(box, font, graph, layer, idx, transition, cb)
      box
    end

    private def build_transition_conditions(
      box : Entity,
      font : Garnet::Text::FontFamily,
      graph : A::AnimationGraph,
      layer : A::GraphLayer,
      idx : Int32,
      transition : A::Transition,
      cb : Callbacks,
    ) : Nil
      transition.conditions.each_with_index do |cond, cidx|
        crow = row(gap: 4_f32)
        passed = cb.preview.displayed_parameters.try { |params| cond.satisfied?(params) }
        crow << text_label(font, "#{passed ? "Pass" : "Waiting"} · #{cond.parameter}", size: 11_f32, color: passed ? ACTIVE_GRN : MUTED)
        crow << spacer
        crow << icon_button(AnimationIcons::CLOSE_X, "Remove condition", size: 22_f32, icon_size: 9_f32, color: :destructive) do
          kept = transition.conditions.dup
          kept.delete_at(cidx)
          cb.apply_graph_ops.call([op("set_transition", {
            "layer"      => JSON::Any.new(layer.name),
            "index"      => JSON::Any.new(idx.to_i64),
            "conditions" => JSON::Any.new(kept.map(&.to_json_any)),
          })])
        end
        box << crow
        edit_condition(box, font, cond, idx, cidx, transition, layer, cb) unless cond.op.trigger?
      end

      unless graph.parameters.empty?
        add_cond = row(gap: 3_f32, wrap: true)
        graph.parameters.each do |param|
          add_cond << action_button(font, "+ #{param.name}", test_id: "anim-add-cond:#{idx}:#{param.name}") do
            new_cond = default_condition_for(param)
            updated = transition.conditions + [new_cond]
            cb.apply_graph_ops.call([op("set_transition", {
              "layer"      => JSON::Any.new(layer.name),
              "index"      => JSON::Any.new(idx.to_i64),
              "conditions" => JSON::Any.new(updated.map(&.to_json_any)),
            })])
          end
        end
        box << add_cond
      end
    end

    private def default_condition_for(param : A::ParameterDef) : A::Condition
      case param.kind
      when .float?   then A::Condition.new(param.name, A::ConditionOp::Gt, float_value: 0.5)
      when .bool?    then A::Condition.new(param.name, A::ConditionOp::Eq, bool_value: true)
      when .int?     then A::Condition.new(param.name, A::ConditionOp::Eq, int_value: 1)
      when .trigger? then A::Condition.new(param.name, A::ConditionOp::Trigger)
      else                A::Condition.new(param.name, A::ConditionOp::Trigger)
      end
    end

    # --- Event Log Card -------------------------------------------------------

    def build_event_log_card(font : Garnet::Text::FontFamily, preview : AnimationPreview, cb : Callbacks) : Entity
      events = preview.displayed_events
      title_text = preview.review_index ? "Frame events" : "Event Log"
      section_card(font, "#{title_text} (#{events.size})", cb) do |card|
        if events.empty?
          card << text_label(font, preview.review_index ? "No events in this frame" : "Play or scrub forward to log events", size: 11_f32, muted: true)
        else
          card << action_button(font, "Clear", test_id: "anim-clear-events") { cb.on_clear_events.call } unless preview.review_index
          events.reverse_each do |entry|
            title = row(gap: 6_f32)
            title << icon_glyph(AnimationIcons::MARKER_NEXT, size: 14_f32, color: ACCENT)
            title << flex_label(font, entry.name)
            title << text_label(font, "#{entry.time.round(3)} s", muted: true)
            card << title
            card << text_label(font, entry.source, muted: true)
            if payload = entry.payload
              card << text_label(font, payload)
            end
            card << section_rule
          end
        end
      end
    end

    private def op(name : String, fields : Hash(String, JSON::Any)) : JSON::Any
      JSON::Any.new({"op" => JSON::Any.new(name)}.merge(fields))
    end

    private def next_unique(base : String, existing : Set(String)) : String
      return base unless existing.includes?(base)
      counter = 2
      while existing.includes?("#{base}_#{counter}")
        counter += 1
      end
      "#{base}_#{counter}"
    end
  end
end

require "./animation_controls"
require "./animation_sprite"

require "./animation_rules"
require "./animation_motion"

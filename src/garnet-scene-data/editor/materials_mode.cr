require "./modes"
require "./workspace"
require "./document_target"

module Garnet::Editor
  # Contributes "Open with Materials" for material assets (`kind: "material"`).
  @[Plugin(id: "garnet.materials.contributions")]
  class MaterialsContributionsPlugin < WorkbenchPlugin
    def contribute(context : Context) : Nil
      context.contributions.open_with(SceneData::MaterialAssets::KIND, "Materials") do |asset_id|
        if mode = context.plugins.mode?("materials").try(&.mode.as?(MaterialsMode))
          mode.open_material(asset_id)
        end
        context.switch_mode("materials")
      end
      context.contributions.status("materials") do
        mode = context.plugins.mode?("materials").try(&.mode.as?(MaterialsMode))
        mode.try(&.status_summary)
      end
    end
  end

  # Dedicated Materials workspace mode: lists `.material` / `.material.json`
  # assets, renders a live lit 3D preview (sphere or quad), shows the `base`
  # inheritance chain and per-property override origins, and edits fields
  # through `DataDocument` / `AssetDocument` operations so GUI, CLI and MCP
  # share one validation, undo and live-preview path.
  #
  # The inspector's sliders and checkboxes are bound (`UI::Bind`) to the
  # material document through `DocumentTarget`: dragging the alpha cutoff
  # writes the document through `ProjectSession#transact` (one undo step
  # per drag), the workspace republishes the material into the
  # `Scene::MaterialLibrary3D` the scene view's and Preview's Worlds draw
  # with, and an undo, an MCP edit or a reset shows in the widgets on the
  # next frame. The inspector is rebuilt only when another material or
  # schema opens; values follow the document revision.
  #
  # The CPU preview follows the resolved material, not every revision:
  # while an inspector slider is held it renders at `DRAG_PREVIEW_SIZE`, at
  # most once per `PREVIEW_INTERVAL`, and the full-size render follows the
  # release.
  @[Mode(id: "materials", title: "Materials", order: 16)]
  class MaterialsMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics
    private alias D = Garnet::SceneData

    PREVIEW_SIZE = 160
    # The preview's size while a slider is held.
    DRAG_PREVIEW_SIZE = 64
    # The least time between two previews while a slider is held.
    PREVIEW_INTERVAL = 100.milliseconds

    # Where `#clock` counts from.
    private START = Time.instant

    getter open_reference : String? = nil
    getter preview_shape : Symbol = :sphere
    getter preview_image : G::Image? = nil
    getter last_chain : Array(String) = [] of String
    getter last_origins : Hash(String, String) = {} of String => String
    # How many preview images have been rendered.
    getter preview_renders = 0
    # The time since an arbitrary start, which paces previews during a drag.
    property clock : Proc(Time::Span) = -> { Time.instant - START }

    @root : Entity?
    @assets_panel : Entity?
    @center_panel : Entity?
    @inspector_panel : Entity?
    @seen : UInt64?
    # The material and schema the inspector's controls are bound to.
    @inspected : {String, String}?
    # Advances whenever the resolved values and origins change.
    @resolution = 0_u64
    @last_resolved = {} of String => JSON::Any
    # The center panel's material, shape and inheritance chain, and the
    # header it shows.
    @center : {String, Symbol, Array(String)}?
    @header = ""
    @picture : Entity?
    # The resolved material the preview shows, and its identity.
    @material : G::Material3D?
    @material_key = 0_u64
    # The identity and size of the shown preview, and when it rendered.
    @rendered : {UInt64, Int32}?
    @rendered_at : Time::Span?
    # Whether each inspector slider is held: an edit gesture is under way.
    @gestures = [] of -> Bool

    def setup : Nil
      context.commands.register("materials.save", "Save Material Assets", category: "Materials", mode: "materials") { save }
      context.commands.register("materials.undo", "Undo Material Edit", category: "Materials", mode: "materials") { history(true) }
      context.commands.register("materials.redo", "Redo Material Edit", category: "Materials", mode: "materials") { history(false) }
      context.commands.register("materials.preview_sphere", "Preview Material on Sphere", category: "Materials", mode: "materials") do
        self.preview_shape = :sphere
      end
      context.commands.register("materials.preview_quad", "Preview Material on Quad", category: "Materials", mode: "materials") do
        self.preview_shape = :quad
      end
    end

    def view : Entity
      @root ||= build_root
    end

    def activated : Nil
      ensure_default_open
      invalidate
      refresh
    end

    def preview_shape=(shape : Symbol) : Symbol
      return @preview_shape if shape != :sphere && shape != :quad
      @preview_shape = shape
      invalidate
      @preview_shape
    end

    def refresh : Nil
      view
      ensure_default_open if @open_reference.nil?
      file = current_file
      @open_reference = nil if file.nil?
      signature = compute_signature(file)
      unless signature == @seen
        @seen = signature
        rebuild_assets_panel
        rebuild_center_and_inspector(file)
      end
      update_preview
    end

    # Whether an inspector slider is held.
    def dragging? : Bool
      @gestures.any?(&.call)
    end

    def save : Bool
      file = current_file || return false
      return false unless file.dirty?
      file.save
      context.log("Saved material #{file.reference}")
      invalidate
      context.workspace.refresh_toolbar
      true
    end

    def history(undo : Bool) : Bool
      if file = current_file
        undo ? file.document.undo : file.document.redo
        invalidate
        context.workspace.refresh_toolbar
      end
      true
    end

    def history_state : {Bool, Bool}?
      doc = current_file.try(&.document)
      {doc.try(&.can_undo?) || false, doc.try(&.can_redo?) || false}
    end

    def history_document : String?
      current_file.try(&.reference)
    end

    def open_material(reference : String) : Nil
      session = context.session || return
      file = session.data(reference)
      @open_reference = file.reference
      invalidate
    end

    # Applies a single field override on the open material as one undoable
    # session transaction.
    def set_property(key : String, value : JSON::Any) : Nil
      edit(D::DataOperation.set(nil, key, value), "Set #{key}")
    end

    # Resets an overridden field on the open material back to its inherited or default value.
    def reset_override(key : String) : Nil
      edit(D::DataOperation.unset(nil, key), "Reset #{key}")
    end

    private def edit(operation : D::DataOperation, label : String) : Nil
      file = current_file || return
      session = context.session || return
      session.transact(label, [TransactionPart.new(file.reference, [JSON.parse(operation.to_json)])])
      invalidate
      context.workspace.refresh_toolbar
    end

    def status_summary : String?
      file = current_file || return
      overrides = @last_origins.values.count("override")
      "Material #{file.reference} (#{file.document.schema.id} · #{overrides} overrides)"
    end

    private def invalidate : Nil
      @seen = nil
    end

    private def material_entries : Array(Content::AssetDatabase::Entry)
      session = context.session || return [] of Content::AssetDatabase::Entry
      session.database.entries(D::MaterialAssets::KIND)
    end

    private def ensure_default_open : Nil
      first = material_entries.first? || return
      open_material(first.reference)
    end

    private def current_file : DataFile?
      ref = @open_reference || return
      session = context.session || return
      return unless session.database.entry?(ref)
      session.data(ref)
    rescue
      nil
    end

    private def all_material_sources(session : ProjectSession) : Hash(String, String)
      open_ids = session.data_ids
      session.database.entries(D::MaterialAssets::KIND).to_h do |entry|
        id = entry.reference
        source = if open_ids.includes?(id)
                   session.data(id).document.to_json
                 else
                   File.read(session.artifact(id).path)
                 end
        {id, source}
      end
    end

    private def compute_signature(file : DataFile?) : UInt64
      session = context.session
      entries = material_entries
      revisions = if session
                    open_ids = session.data_ids
                    entries.map do |entry|
                      id = entry.reference
                      open_ids.includes?(id) ? session.data(id).document.revision : entry.revision.hash
                    end
                  else
                    [] of UInt64
                  end
      {@open_reference, file.try(&.document.revision) || 0_u64, file.try(&.dirty?) || false,
       @preview_shape, entries.map(&.reference), revisions}.hash
    end

    private def build_root : Entity
      U.build(context.font) do |gui|
        gui.row(grow: 1, min_width: 0, min_height: 0, basis: 0) do
          gui.panel(width: 220, min_height: 0, shrink: 0, box: U::BoxStyle.new(fill: :surface, right: U::Border.new(1_f32, :border))) do
            @assets_panel = gui.add(make_scroll)
          end
          gui.panel(grow: 1, min_width: 0, min_height: 0) { @center_panel = gui.add(make_scroll) }
          gui.panel(width: 320, min_height: 0, shrink: 0, box: U::BoxStyle.new(fill: :surface, left: U::Border.new(1_f32, :border))) do
            @inspector_panel = gui.add(make_scroll)
          end
        end
      end
    end

    private def rebuild_assets_panel : Nil
      panel = @assets_panel || return
      clear_children(panel)
      panel << make_label("Materials", size: 14_f32)
      entries = material_entries
      if entries.empty?
        panel << make_label("No material assets in project", size: 12_f32, muted: true)
        return
      end
      entries.each do |entry|
        panel << make_button(entry.reference, marked: entry.reference == @open_reference,
          test_id: "materials-asset:#{entry.reference}") { open_material(entry.reference) }
      end
    end

    private def rebuild_center_and_inspector(file : DataFile?) : Nil
      center = @center_panel || return
      inspector = @inspector_panel || return
      @last_chain = [] of String
      @last_origins = {} of String => String
      @last_resolved = {} of String => JSON::Any
      @resolution &+= 1

      unless file && (session = context.session)
        @inspected = nil
        @gestures.clear
        clear_children(inspector)
        clear_preview
        clear_children(center)
        center << make_label("Select a material asset to inspect and preview", size: 13_f32, muted: true)
        inspector << make_label("Inspector", size: 14_f32)
        return
      end

      sources = all_material_sources(session)
      resolver = D::MaterialAssets::Resolver.new(session.registry, sources)
      @last_chain = resolver.inheritance_chain(file.reference)
      schema_id, resolved, origins = resolver.resolve_with_origins(file.reference)
      @last_origins = origins
      @last_resolved = resolved
      @material = D::MaterialAssets.build(session.registry, schema_id, resolved)
      @material_key = {schema_id, resolved.to_json, @preview_shape}.hash

      status = file.dirty? ? "unsaved" : "saved"
      @header = "#{file.reference} (#{file.document.schema.id} · rev #{file.document.revision} · #{status})"
      layout = {file.reference, @preview_shape, @last_chain}
      unless layout == @center
        clear_children(center)
        build_center(center)
        @center = layout
      end
      inspected = {file.reference, schema_id}
      unless inspected == @inspected
        @inspected = inspected
        @gestures.clear
        clear_children(inspector)
        build_inspector(inspector, session, file.reference, session.registry.data_schema(schema_id))
      end
    rescue error : D::Error
      clear_preview
      @center_panel.try do |panel|
        clear_children(panel)
        panel << make_label("Material error: #{error.message}", size: 12_f32)
      end
    end

    # Renders the preview when the resolved material changed: at full size
    # right away, or while a slider is held, smaller and at most once per
    # `PREVIEW_INTERVAL`. The full-size render follows the release.
    private def update_preview : Nil
      material = @material || return
      dragging = dragging?
      shown = @rendered
      return if shown == {@material_key, PREVIEW_SIZE} || (dragging && shown.try(&.[0]) == @material_key)
      now = @clock.call
      return if dragging && (at = @rendered_at) && now - at < PREVIEW_INTERVAL
      size = dragging ? DRAG_PREVIEW_SIZE : PREVIEW_SIZE
      image = D::MaterialAssets.preview(material, shape: @preview_shape, size: size)
      @preview_image = image
      @rendered = {@material_key, size}
      @rendered_at = now
      @preview_renders += 1
      show_preview(image)
    end

    # Draws *image* scaled to the preview's full size.
    private def show_preview(image : G::Image) : Nil
      picture = @picture || return
      texture = G::Texture.new(image)
      size_f = PREVIEW_SIZE.to_f32
      drawing = G::Drawing.record { |canvas| canvas.draw_image(G::TextureRegion.new(texture), size_f, size_f) }
      picture << U::Picture.new(drawing)
    end

    private def clear_preview : Nil
      @material = nil
      @preview_image = nil
      @rendered = nil
      @center = nil
      @picture = nil
    end

    # The center panel for the open material: its header, the shape
    # buttons, the preview and the inheritance chain. The header follows the
    # document; `#update_preview` draws into the preview.
    private def build_center(center : Entity) : Nil
      @rendered = nil
      U.build(center, context.font, text_size: 15, text_color: FOREGROUND) do |gui|
        gui.label(padding: 2, shrink: 0, revision: -> { @resolution }) { @header }
      end

      controls = make_row
      controls << make_button("Sphere", marked: @preview_shape == :sphere, test_id: "materials-shape:sphere") do
        self.preview_shape = :sphere
      end
      controls << make_button("Quad", marked: @preview_shape == :quad, test_id: "materials-shape:quad") do
        self.preview_shape = :quad
      end
      center << controls

      size_f = PREVIEW_SIZE.to_f32
      preview_style = U::Style.new(layout: L::Style.new(width: L::Length.points(size_f), height: L::Length.points(size_f), shrink: 0_f32))
      picture = U::Widgets.picture(nil, preview_style)
      picture << U::Semantics.new(:image, "Material preview (#{@preview_shape})", test_id: "materials-preview")
      center << picture
      @picture = picture

      center << make_label("Inheritance chain", size: 13_f32)
      chain_row = make_row(wrap: true)
      @last_chain.each_with_index do |id, index|
        label = index == 0 ? "#{id} (current)" : "-> #{id}"
        chain_row << make_button(label, marked: index == 0, test_id: "materials-base:#{id}") { open_material(id) }
      end
      center << chain_row
    end

    # The inspector for *reference*: each field's origin and value, and a
    # control bound to the document for numbers and switches. Built once
    # per material; the bindings keep it current.
    private def build_inspector(inspector : Entity, session : ProjectSession, reference : String, schema : D::Schema) : Nil
      resolution = -> { @resolution }
      U.build(inspector, context.font, text_size: 12, text_color: FOREGROUND) do |gui|
        gui.label("Properties", size: 14)
        schema.fields.each do |field|
          key = field.key
          gui.row(wrap: true, gap: 4, shrink: 0, test_id: "materials-row:#{key}") do
            gui.label(U::Semantics.new(:text, field.label, test_id: "materials-field:#{key}"), padding: 2, shrink: 0,
              revision: resolution) do
              "#{field.label} [#{format_origin(origin(key))}]: #{resolved_value(field).to_json}"
            end
            field_control(gui, session, reference, field)
            gui.show(-> { origin(key) == "override" }, revision: resolution) do |inner|
              make_button(inner, "Reset", test_id: "materials-reset:#{key}") { reset_override(key) }
            end
          end
        end
      end
    end

    # A slider for a bounded number, a checkbox for a boolean: bound both
    # ways to field *field* of document *reference*. An inherited or
    # default value shows until the first edit overrides it.
    private def field_control(gui : U::Builder, session : ProjectSession, reference : String, field : D::Field) : Nil
      key = field.key
      if field.kind.boolean?
        fallback = -> { resolved_value(field).as_bool? || false }
        target = DocumentTarget.data_flag(session, reference, key, fallback: fallback, label: "Set #{field.label}")
        gui.checkbox(nil, U::Semantics.new(:checkbox, field.label, test_id: "materials-toggle:#{key}"), bind: target,
          width: 24, height: 24, padding: 3, shrink: 0)
      elsif field.kind.number? && (low = field.minimum) && (high = field.maximum) && high > low
        slider = gui.slider(low, U::Semantics.new(:slider, field.label, test_id: "materials-slider:#{key}"),
          minimum: low, maximum: high, step: field.step || 0, grow: 1, min_width: 64, height: 20, padding: 2)
        state = slider[U::Interactive].state
        fallback = -> { (resolved_value(field).as_f? || resolved_value(field).as_i64?.try(&.to_f64) || low).to_f32 }
        held = -> { state.pressed? }
        @gestures << held
        target = DocumentTarget.data_number(session, reference, key, fallback: fallback,
          label: "Set #{field.label}", gesture: held)
        U.bind(slider, U::Bind.value(U::Amount, target))
      end
    end

    private def origin(key : String) : String
      @last_origins[key]? || "default"
    end

    private def resolved_value(field : D::Field) : JSON::Any
      @last_resolved[field.key]? || field.default || JSON::Any.new(nil)
    end

    private def format_origin(origin : String) : String
      return "override" if origin == "override"
      return "inherited from #{origin.lchop("inherited:")}" if origin.starts_with?("inherited:")
      "default"
    end

    private def clear_children(entity : Entity) : Nil
      entity.children.to_a.each &.kill!
    end

    private def make_scroll : Entity
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 8_f32, gap: 6_f32))
    end

    private def make_row(*, wrap : Bool = false) : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: wrap, gap: 4_f32, shrink: 0_f32)))
    end

    FOREGROUND = Garnet::Color.srgb(0.92_f32, 0.94_f32, 0.96_f32)
    MUTED      = Garnet::Color.srgb(0.62_f32, 0.67_f32, 0.74_f32)

    private def make_label(text : String, *, size : Float32 = 13_f32, muted : Bool = false, test_id : String? = nil) : Entity
      color = muted ? MUTED : FOREGROUND
      entity = U::Widgets.label(U::Label.new(text, context.font, size, color),
        U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32), clip: true))
      entity << U::Semantics.new(:text, text, test_id: test_id)
      entity
    end

    private def make_button(gui : U::Builder, text : String, *, test_id : String? = nil, &block : ->) : Entity
      gui.add(make_button(text, test_id: test_id) { block.call })
    end

    private def make_button(text : String, *, marked : Bool = false, test_id : String? = nil, &block : ->) : Entity
      entity = U::Widgets.button(U::Label.new(text, context.font, 12_f32, FOREGROUND),
        U::Style.new(layout: L::Style.new(height: L::Length.points(26_f32), padding: 4_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
      entity << U::Semantics.new(:button, text, test_id: test_id)
      entity << U::Current.new if marked
      state = entity[U::Interactive].state
      state.on(:click) { |event| event.defer { block.call } }
      entity
    end
  end
end

require "./ui_canvas"
require "./animation_inspector"

module Garnet::Editor
  @[Mode(id: "ui", title: "UI Builder", order: 19)]
  class UIBuilder < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias H = AnimationInspector
    private PANELS     = [:library, :canvas, :inspector]
    private DEVICES    = {"Desktop" => {960, 540}, "Phone" => {390, 844}, "Tablet" => {1024, 768}, "HD" => {1920, 1080}}
    private CONTAINERS = %w[panel row column scroll_view]
    getter active_reference : String?
    getter selected : String?
    @pending : String?
    @docks : U::DockLayout?
    @pending_layout : JSON::Any?
    @seen : UInt64?
    @mounted : UInt64?
    @theme = U::Theme.dark
    @device = "Desktop"
    @samples = {} of String => String
    @clipboard : JSON::Any?
    @notice = ""
    @collapsed = Set(String).new
    @error = false
    @pending_field : Proc(Nil)?
    @invalid_field = false
    @library : Entity
    @properties : Entity
    @tools : Entity = H.row(wrap: true)
    @footer : Entity = H.row
    getter canvas : UICanvas

    def initialize
      @library = scroll
      @properties = scroll
      @canvas = UICanvas.new(->(id : String) { select_node(id) }, ->(id : String, values : Hash(String, JSON::Any)) {
        edit({op: "set_style", id: id, values: values})
      })
    end

    def setup : Nil
      %w[ui theme].each do |kind|
        context.contributions.open_with(kind, "Open in UI Builder") do |ref|
          context.switch_mode("ui") if open_asset(ref)
        end
      end
      context.commands.register("ui.new", "New UI screen", category: "UI Builder", mode: "ui") { create("ui") }
      context.commands.register("ui.theme", "New UI theme", category: "UI Builder", mode: "ui") { create("theme") }
    end

    private def scroll
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, basis: 0_f32, min_width: 0_f32, min_height: 0_f32,
        direction: :column, padding: 9_f32, gap: 6_f32))
    end

    def view : Entity
      @docks.try { |existing| return existing.entity }
      center = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, gap: 6_f32, padding: 6_f32)))
      center << @tools
      center << @canvas.entity
      center << @footer
      panels = [
        U::DockPanel.new(:library, U::Label.new("Hierarchy", context.font, 14_f32), @library),
        U::DockPanel.new(:canvas, U::Label.new("Canvas", context.font, 14_f32), center),
        U::DockPanel.new(:inspector, U::Label.new("Inspector", context.font, 14_f32), @properties),
      ]
      docks = U::DockLayout.new(panels, underlined_tabs: true)
      left, stage, right = PANELS.map { |id| U::DockStackState.new([id], id) }
      docks.restore(U::DockSplitState.new(left, U::DockSplitState.new(stage, right, 0.70_f32), 0.21_f32))
      @docks = docks
      @pending_layout.try { |state| restore_layout_state(state) }
      docks.entity << U::Semantics.new(:navigation, "UI Builder", test_id: "ui-builder")
      docks.entity
    end

    def layout_state : JSON::Any?
      @docks.try { |docks| context.workspace.dock_json(docks.snapshot) } || @pending_layout
    end

    def layout_signature : UInt64
      @docks.try(&.layout_signature) || 0_u64
    end

    def restore_layout_state(state : JSON::Any) : Nil
      if docks = @docks
        docks.restore(context.workspace.read_dock(state, ids: PANELS))
        @pending_layout = nil
      else
        @pending_layout = state
      end
    rescue error
      context.report(error)
    end

    def deactivated : Nil
      flush_field
      @canvas.close
      @mounted = nil
    end

    def activated : Nil
      @seen = nil
      refresh
    end

    def open_asset(reference : String) : Bool
      flush_field
      session = context.session || return false
      entry = session.database.entry?(reference) || return false
      return false unless entry.kind.in?("ui", "theme")
      file = session.document(entry.reference)
      @active_reference = file.reference
      @selected = file.document.tree["root"]?.try(&.["id"].as_s)
      @canvas.fit
      @samples.clear
      @collapsed.clear
      @canvas.toggle_test if @canvas.testing?
      @mounted = @seen = nil
      note("")
      true
    rescue error
      problem(error)
      false
    end

    def create(kind : String, name : String = "") : String?
      session = context.session || return
      raise ArgumentError.new("Wait for asset import") if session.refreshing? || @pending
      base = name.strip.presence || (kind == "ui" ? "screen" : "theme")
      raise ArgumentError.new("Use letters, numbers, _ or -") unless base.matches?(/\A[a-zA-Z0-9_-]+\z/)
      raise ArgumentError.new("Unknown asset type") unless kind.in?("ui", "theme")
      index = 1
      loop do
        stem = index == 1 ? base : "#{base}_#{index}"
        path = "ui/#{stem}.#{kind}.json"
        id = "#{kind}.#{stem}"
        unless File.exists?(File.join(session.database.root, path)) || session.database.entry?(id)
          session.create_document(id, kind, path)
          @pending = id
          note("Importing #{stem}…")
          return id
        end
        index += 1
      end
    rescue error
      problem(error)
      nil
    end

    private def current : EditableFile?
      ref = @active_reference || return
      context.session.try(&.open_document?(ref))
    end

    private def flush_field
      apply = @pending_field
      @pending_field = nil
      apply.try(&.call)
    end

    def save : Bool
      flush_field
      return true if @invalid_field
      if file = current
        file.save
        note("Saved #{File.basename(file.path)}")
      end
      true
    rescue error
      problem(error)
      true
    end

    def history(undo : Bool) : Bool
      if file = current
        undo ? file.document.undo : file.document.redo
        note("")
      end
      true
    end

    def history_document : String?
      current.try(&.reference)
    end

    def history_state : {Bool, Bool}?
      doc = current.try(&.document)
      {doc.try(&.can_undo?) || false, doc.try(&.can_redo?) || false}
    end

    def attachment_sources : Array(AttachmentSource)
      [AttachmentSource.new(:file) { attachment(false) }, AttachmentSource.new(:selection) { attachment(true) }]
    end

    private def attachment(selection)
      file = current || raise ArgumentError.new("Open a UI asset first")
      parts = [file.reference]
      value = file.document.tree
      if selection
        node = value["root"]?.try { |root| UIDocument.find(root, @selected) } || raise ArgumentError.new("Select a widget first")
        value = node
        parts << node["id"].as_s
      end
      ModeAttachment.new(parts.last, value.to_json, source_path: file.path, target: ModeAttachment.link("ui", parts))
    end

    def reveal_reference(parts : Array(String)) : Bool
      return false unless parts.size.in?(1..2)
      if id = parts[1]?
        session = context.session || return false
        return false unless session.database.entry?(parts.first).try(&.kind) == "ui"
        return false unless UIDocument.find(session.document(parts.first).document.tree["root"], id)
      end
      return false unless open_asset(parts.first)
      select_node(id) if id
      true
    rescue SceneData::Error | IO::Error
      false
    end

    private def select_node(id : String) : Nil
      @selected = id
      note("")
    end

    private def edit(operation) : Nil
      file = current || return
      file.document.apply_json([JSON.parse(operation.to_json)])
      note("")
    rescue error
      problem(error)
    end

    private def problem(error)
      context.report(error)
      note(error.message || "Edit failed", true)
    end

    private def note(message, error = false) : Nil
      @notice = message
      @invalid_field = false unless error
      @error = error
      @seen = nil
    end

    @auto_database : UInt64?

    private def choose_asset(session)
      if session && !session.refreshing?
        if ref = @pending
          @pending = nil
          note("Could not import #{ref}", true) unless open_asset(ref)
        elsif @auto_database != session.database.object_id && !current && (first = session.database.entries("ui").first? || session.database.entries("theme").first?)
          @auto_database = session.database.object_id
          open_asset(first.reference)
        end
      end
    end

    def refresh : Nil
      session = context.session
      database = session.try(&.database)
      choose_asset(session)
      file = current
      doc = file.try(&.document)
      stamp = {doc.try(&.object_id), doc.try(&.revision), database.try(&.object_id), @samples}.hash
      key = {stamp, @selected, @device, @canvas.testing?, @canvas.guides?, file.try(&.dirty?), @canvas.action}.hash
      return if key == @seen
      @seen = key
      data = doc.try(&.tree)
      screen = data.try(&.["root"]?)
      if screen && !UIDocument.find(screen, @selected)
        @selected = screen["id"].as_s
      end
      @canvas.selected = @selected
      [@library, @properties, @tools, @footer].each { |slot| slot.children.to_a.each &.kill! }
      if stamp != @mounted
        @mounted = stamp
        preview(data)
      end
      library(database, screen)
      toolbar(file)
      if screen && data
        inspector(screen, data)
      elsif data
        theme_inspector(data)
      else
        @properties << H.flex_label(context.font, "Select a widget", color: H::MUTED)
      end
      status(file)
      context.workspace.refresh_toolbar
    rescue error
      @notice = error.message || "Preview unavailable"
      @error = true
      @footer.children.to_a.each &.kill!
      status(current)
      context.report(error)
    end

    private def preview(data)
      theme = U::Theme.dark
      if data && data["root"]?
        if ref = data["theme"]?.try(&.as_s?)
          session = context.session || raise ArgumentError.new("Open a project")
          raise ArgumentError.new("Missing theme #{ref}") unless session.database.entry?(ref).try(&.kind) == "theme"
          theme = U::ThemeAsset.from_any(session.document(ref).document.tree).to_theme
        end
      elsif data
        theme = U::ThemeAsset.from_any(data).to_theme
        data = JSON.parse({schema: U::Declarative::SCHEMA, root: {type: "column", id: "sample",
                                                                  style: {width: "100%", height: "100%", padding: 40, gap: "md", background: "background"}, children: [
                                                                    {id: "title", type: "label", text: "Theme preview", style: {font_size: 24}},
                                                                    {id: "hint", type: "label", text: "Secondary text", style: {foreground: "muted"}},
                                                                    {id: "button", type: "button", text: "Continue", style: {background: "primary", foreground: "primary_foreground", radius: "md", padding: 12}},
                                                                  ]}}.to_json)
      end
      @theme = theme
      @canvas.mount(data, theme, context.font, @samples)
    rescue error
      @canvas.mount(nil, U::Theme.dark, context.font, @samples)
      @notice = error.message || "Preview unavailable"
      @error = true
      context.report(error)
    end
  end
end

require "./ui_panels"

require "./modes"
require "./workspace"
require "./hierarchy_tree"
require "./asset_drag"
require "./asset_previewers"

module Garnet::Editor
  # Project asset library mode: folder tree, visual grid/list browser with
  # live search and drag-and-drop, and a focused preview & import-settings
  # inspector. Reuses the editor's `DockLayout`, `HierarchyTree`,
  # `ThumbnailCache`, `AssetPreviewer`s, and `AssetOperations`.
  @[Mode(id: "assets", title: "Assets", order: 15)]
  class AssetsMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics
    private alias Entity = Garnet::Entity

    private THEME = U::Theme.palette(0x1e2228, 0x262a30, 0xfbf8f2, 0xb8c0ce, 0xf6b47c, 0x795c4d, 0x3b424d, 0xf5a18e)

    private DISCLOSURE_RIGHT = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(8, 4); path.line_to(0, 8); path.close
    end
    private DISCLOSURE_DOWN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(8, 0); path.line_to(4, 8); path.close
    end
    private DISCLOSURE_UP = Garnet::Vector::Path.build do |path|
      path.move_to(0, 8); path.line_to(8, 8); path.line_to(4, 0); path.close
    end

    private WATCH_INTERVAL = 500.milliseconds
    private ALL_KEY        = "folder:"
    private TRASH_KEY      = "trash:"
    private CARD_W         = 124_f32
    private CARD_H         = 124_f32
    private GRID_GAP       =  10_f32
    private GRID_ROW_H     = CARD_H + GRID_GAP
    private LIST_ROW_H     = 32_f32
    private THUMB_SZ       = 88_f32
    private TEXT_EXTS      = {".cr", ".json", ".yml", ".yaml", ".toml", ".md", ".txt", ".slang", ".glsl", ".wgsl", ".material"}

    enum SortBy
      Name
      Kind
      Size
    end

    # Folder tree data source backed by the project's `AssetDatabase`.
    private class FolderTree < TreeSource
      def initialize(@mode : AssetsMode)
      end

      def revision : UInt64
        @mode.folder_tree_revision
      end

      def rows : Array(TreeRow)
        @mode.folder_tree_rows
      end

      def selection_revision : UInt64
        @mode.folder_selection_revision
      end

      def selected?(row : TreeRow) : Bool
        @mode.folder_selected?(row.key)
      end

      def activate(row : TreeRow, range : Bool, toggle : Bool) : Nil
        @mode.select_folder_key(row.key)
      end

      def open(row : TreeRow, tree : HierarchyTree) : Nil
        if row.renamable
          tree.begin_rename(row.key)
        else
          @mode.select_folder_key(row.key)
        end
      end

      def toggle_expanded(row : TreeRow) : Nil
        @mode.toggle_folder_expanded(row.key)
      end

      def rename(row : TreeRow, name : String) : Nil
        @mode.rename_folder_key(row.key, name)
      end

      def drop_kinds : Array(String)
        [AssetDrag::ASSETS, AssetDrag::FOLDER]
      end

      def accepts_drop?(row : TreeRow, payload : U::DragPayload) : Bool
        @mode.folder_accepts_drop?(row.key, payload)
      end

      def drop_payload(row : TreeRow, payload : U::DragPayload) : Nil
        @mode.drop_on_folder(row.key, payload)
      end

      def report(error : Exception) : Nil
        @mode.report_error(error)
      end
    end

    getter folder : String = ""
    getter? trash_view : Bool = false
    getter? grid_view : Bool = true
    getter kind_filter : String? = nil
    getter sort_by : SortBy = SortBy::Name
    getter? sort_ascending : Bool = true
    getter selected : Array(String) = [] of String

    @root : Entity?
    @docks : U::DockLayout?
    @pending_layout : JSON::Any?
    @folder_tree : HierarchyTree?
    @pick_banner : Entity?
    @toolbar : Entity?
    @subbar : Entity?
    @content : Entity?
    @inspector : Entity?
    @search : U::TextField?
    @search_text = ""
    @expanded_folders = Set(String).new
    @anchor_guid : String? = nil
    @visible_entries = [] of Content::AssetDatabase::Entry
    @visible_guids = [] of String
    @grid_columns = 6
    @mounted_mode : Symbol = :none
    @mounted_cols = 0
    @virtual_list : Entity? = nil
    @renaming_guid : String? = nil
    @rename_field : U::TextField? = nil
    @refs_open = true
    @details_open = false

    @preview_guid : String? = nil
    @preview_revision : String? = nil
    @preview : AssetPreview? = nil
    @preview_side : Float32 = 260_f32
    @last_dir_check : Time::Instant? = nil
    @watched_dirs = {} of String => Tuple(Time, Int32)

    @toolbar_menus = [] of Entity
    @active_context_menu : Entity? = nil
    @inspector_menus = [] of Entity
    @active = false

    @last_click_guid : String? = nil
    @last_click_at : Time::Instant? = nil

    @folder_rev = 0_u64
    @folder_sel_rev = 0_u64
    @browser_key : UInt64? = nil
    @browser_data_rev = 0_u64
    @inspector_key : UInt64? = nil
    @state_rev = 0_u64
    @selection_rev = 0_u64

    def setup : Nil
      context.asset_picker.provider = "assets"
      context.commands.register("assets.refresh", "Refresh Assets", category: "Assets", mode: "assets") { refresh_project }
      context.commands.register("assets.undo", "Undo Asset Operation", category: "Assets", mode: "assets") { history(true) }
      context.commands.register("assets.redo", "Redo Asset Operation", category: "Assets", mode: "assets") { history(false) }
      context.commands.register("assets.toggle_view", "Toggle Grid / List View", category: "Assets", mode: "assets") { toggle_view_mode }
      context.commands.register("assets.reimport", "Reimport Selected Assets", category: "Assets", mode: "assets") { reimport_selected }
      context.commands.register("assets.rename", "Rename Selected Asset", category: "Assets", mode: "assets") { begin_rename }
      context.commands.register("assets.trash", "Move Selected Assets to Trash", category: "Assets", mode: "assets") { trash_selected }
    end

    def view : Entity
      @root ||= build_layout
    end

    def activated : Nil
      @active = true
      invalidate_all
      refresh
    end

    def deactivated : Nil
      @active = false
      close_preview
      close_context_menu
      clear_menus(@toolbar_menus)
      clear_menus(@inspector_menus)
    end

    def refresh : Nil
      return unless @root
      poll_open_directories
      if search = @search
        current = search.buffer.text
        if current != @search_text
          @search_text = current
          @state_rev &+= 1
        end
      end
      update_grid_columns
      @preview.try(&.refresh)
      rebuild_browser_if_needed
      rebuild_inspector_if_needed
    end

    # Watches the currently open folder and expanded sidebar folders so newly
    # added, removed, or renamed files appear without a manual Refresh click.
    private def poll_open_directories(now : Time::Instant = Time.instant) : Nil
      session = context.session
      database = context.assets
      return unless session && database
      return if session.refreshing?
      if (last = @last_dir_check) && (now - last) < WATCH_INTERVAL
        return
      end
      @last_dir_check = now
      current = capture_open_asset_dirs(database.root)
      if @watched_dirs.empty?
        @watched_dirs = current
        return
      end
      return if current == @watched_dirs
      @watched_dirs = current
      refresh_project
    end

    private def capture_open_asset_dirs(root : String) : Hash(String, Tuple(Time, Int32))
      state = {} of String => Tuple(Time, Int32)
      targets = Set(String).new
      targets << root
      targets << File.join(root, @folder) unless @folder.empty?
      @expanded_folders.each { |rel| targets << File.join(root, rel) }
      targets.each do |dir|
        next unless Dir.exists?(dir)
        if sig = directory_signature(dir)
          state[dir] = sig
        end
      end
      state
    end

    private def directory_signature(dir : String) : Tuple(Time, Int32)?
      info = File.info(dir)
      count = 0
      Dir.each_child(dir) do |entry|
        next if entry.starts_with?('.')
        count += 1
      end
      {info.modification_time, count}
    rescue
      nil
    end

    private def update_grid_columns : Nil
      return unless @grid_view
      width = @content.try(&.[U::Box]?.try(&.rect.width)) || 0_f32
      return unless width > 40_f32
      usable = width - 20_f32
      cols = ((usable + GRID_GAP) / (CARD_W + GRID_GAP)).floor.to_i32.clamp(1, 16)
      return if cols == @grid_columns
      @grid_columns = cols
      @browser_key = nil
    end

    def history(undo : Bool) : Bool
      return false unless context.session
      ops = context.asset_operations
      changed = undo ? ops.undo : ops.redo
      if changed
        @state_rev &+= 1
        @folder_rev &+= 1
        invalidate_all
      end
      changed
    rescue ex : Exception
      report_error(ex)
      false
    end

    def history_state : {Bool, Bool}?
      return unless context.session
      ops = context.asset_operations
      {ops.can_undo?, ops.can_redo?}
    end

    def status_summary : String?
      return unless database = context.assets
      total = database.entries.size
      sel = @selected.size
      sel > 0 ? "#{sel} selected · #{total} assets" : "#{total} assets"
    end

    # Public helpers for programmatic / spec driving.
    def search=(query : String) : Nil
      @search.try(&.buffer.replace_all(query))
      @search_text = query
      @state_rev &+= 1
      invalidate_browser
    end

    def select_folder(path : String) : Nil
      @trash_view = false
      @folder = path
      @watched_dirs.clear
      @last_dir_check = nil
      @folder_sel_rev &+= 1
      @state_rev &+= 1
      invalidate_browser
    end

    def open_trash : Nil
      @trash_view = true
      @folder_sel_rev &+= 1
      @state_rev &+= 1
      invalidate_all
    end

    def kind_filter=(kind : String?) : Nil
      @kind_filter = kind
      @state_rev &+= 1
      invalidate_browser
    end

    def grid_view=(grid : Bool) : Nil
      return if @grid_view == grid
      @grid_view = grid
      @state_rev &+= 1
      invalidate_browser
    end

    def mode_state : JSON::Any
      JSON.parse({ids: @trash_view ? [] of String : @selected}.to_json)
    end

    def attachment_sources : Array(AttachmentSource)
      [AttachmentSource.new(:selection) { asset_selection }]
    end

    private def asset_selection : ModeAttachment
      database = context.assets
      raise ArgumentError.new("Select an asset file first.") if !database || @trash_view || @selected.empty?
      entries = @selected.map { |guid| database.entry?(guid) || raise ArgumentError.new("The selected asset no longer exists.") }
      paths = entries.map { |entry| database.source(entry.guid).path }
      assets = entries.map { |entry| Headless.asset_json(database, entry) }
      title = paths.size == 1 ? File.basename(paths.first) : "#{paths.size} asset files"
      ModeAttachment.new(title, {assets: assets}.to_json, paths, target: ModeAttachment.link("assets", @selected))
    end

    def reveal_reference(parts : Array(String)) : Bool
      database = context.assets || return false
      return false if context.asset_picker.pending
      entries = parts.map { |part| database.entry?(part) || return false }
      return false unless entries.all? { |entry| File.file?(database.source(entry.guid).path) }
      self.search = ""
      self.kind_filter = nil
      folders = entries.map { |entry| folder_of(entry.path) }.uniq!
      select_folder(folders.one? ? folders.first : "")
      entries.uniq.each_with_index { |entry, index| select_asset(entry.guid, toggle: index > 0) }
      @reveal_guid = @selected.last
      true
    end

    @reveal_guid : String?

    def select_asset(guid : String, *, range : Bool = false, toggle : Bool = false) : Nil
      if range && (anchor = @anchor_guid) && (a = @visible_guids.index(anchor)) && (b = @visible_guids.index(guid))
        lo, hi = {a, b}.minmax
        @selected = @visible_guids[lo..hi]
      elsif toggle
        if @selected.includes?(guid)
          @selected.delete(guid)
        else
          @selected << guid
          @anchor_guid = guid
        end
      else
        @selected = [guid]
        @anchor_guid = guid
      end
      @renaming_guid = nil unless @selected.size == 1 && @selected.first == @renaming_guid
      @selection_rev &+= 1
      invalidate_all
    end

    def clear_selection : Nil
      return if @selected.empty?
      @selected.clear
      @anchor_guid = nil
      @renaming_guid = nil
      @selection_rev &+= 1
      invalidate_all
    end

    def begin_rename : Nil
      return unless @selected.size == 1
      return unless database = context.assets
      entry = database.entry?(@selected.first) || return
      @renaming_guid = entry.guid
      @rename_field = U::TextField.new(File.basename(entry.path), context.font, 12.5_f32)
      @state_rev &+= 1
      invalidate_inspector
    end

    def commit_rename(new_name : String) : Bool
      guid = @renaming_guid || return false
      cleaned = new_name.strip
      if cleaned.empty?
        cancel_rename
        return false
      end
      op = JSON::Any.new({"op" => JSON::Any.new("rename"), "asset" => JSON::Any.new(guid), "name" => JSON::Any.new(cleaned)})
      context.asset_operations.apply([op], label: "Rename to #{cleaned}")
      @renaming_guid = nil
      @rename_field = nil
      @folder_rev &+= 1
      @state_rev &+= 1
      invalidate_all
      true
    rescue ex : Exception
      report_error(ex)
      false
    end

    def cancel_rename : Nil
      @renaming_guid = nil
      @rename_field = nil
      invalidate_inspector
    end

    def reimport_selected : Nil
      return if @selected.empty? || !context.session
      targets = @selected.map { |guid| JSON::Any.new(guid) }
      op = JSON::Any.new({"op" => JSON::Any.new("reimport"), "assets" => JSON::Any.new(targets)})
      context.asset_operations.apply([op], label: "Reimport #{@selected.size} asset#{@selected.size == 1 ? "" : "s"}")
      context.log("Reimported #{@selected.size} asset#{@selected.size == 1 ? "" : "s"}")
      @state_rev &+= 1
      invalidate_all
    rescue ex : Exception
      report_error(ex)
    end

    def trash_selected(*, force : Bool = false) : Nil
      return if @selected.empty? || !context.session
      ops = @selected.map do |guid|
        JSON::Any.new({"op" => JSON::Any.new("trash"), "asset" => JSON::Any.new(guid), "force" => JSON::Any.new(force)})
      end
      context.asset_operations.apply(ops, label: "Trash #{@selected.size} asset#{@selected.size == 1 ? "" : "s"}")
      @selected.clear
      @anchor_guid = nil
      @renaming_guid = nil
      @folder_rev &+= 1
      @state_rev &+= 1
      invalidate_all
    rescue ex : Exception
      report_error(ex)
    end

    def restore_trashed(guid : String) : Nil
      return unless context.session
      op = JSON::Any.new({"op" => JSON::Any.new("restore"), "guid" => JSON::Any.new(guid)})
      context.asset_operations.apply([op], label: "Restore asset")
      @folder_rev &+= 1
      @state_rev &+= 1
      invalidate_all
    rescue ex : Exception
      report_error(ex)
    end

    def open_asset(entry : Content::AssetDatabase::Entry) : Bool
      if request = context.asset_picker.pending
        if request.accepts?(entry.kind)
          context.choose_asset(entry.reference)
          return true
        end
      end
      workspace = context.workspace
      if entry.kind == "scene"
        workspace.open_scene(entry.reference)
        context.switch_mode("scenes")
        return true
      end
      if opener = context.contributions.openers(entry.kind).first?
        opener.open.call(entry.reference)
        return true
      end
      if (database = context.assets) && TEXT_EXTS.includes?(File.extname(entry.path).downcase)
        full = File.join(database.root, entry.path)
        return workspace.open_code_file(full) if File.file?(full)
      end
      false
    end

    def reveal_in_os(entry : Content::AssetDatabase::Entry) : Nil
      database = context.assets || return
      full = File.join(database.root, entry.path)
      return unless File.exists?(full)
      {% if flag?(:darwin) %}
        Process.new("open", ["-R", full])
      {% elsif flag?(:linux) %}
        Process.new("xdg-open", [File.dirname(full)])
      {% end %}
    rescue ex : Exception
      report_error(ex)
    end

    # --- FolderTree callbacks ---

    def folder_tree_revision : UInt64
      db_rev = context.assets.try { |database| {database.object_id, database.revision}.hash } || 0_u64
      ops_rev = context.session ? context.asset_operations.revision : 0_u64
      {@folder_rev, @state_rev, db_rev, ops_rev, @expanded_folders.hash}.hash
    end

    def folder_selection_revision : UInt64
      {@folder_sel_rev, @folder, @trash_view}.hash
    end

    def folder_selected?(key : String) : Bool
      return @trash_view if key == TRASH_KEY
      !@trash_view && key == "#{ALL_KEY}#{@folder}"
    end

    def folder_tree_rows : Array(TreeRow)
      rows = [TreeRow.new(ALL_KEY, "All Assets", "assets-folder:", depth: 0)]
      if database = context.assets
        folders = all_folder_paths(database)
        children_of = Hash(String, Array(String)).new { |hash, parent| hash[parent] = [] of String }
        folders.each do |path|
          parent = folder_parent(path)
          children_of[parent] << path
        end
        children_of.each_value(&.sort!)
        append_folder_rows(rows, children_of, "", 1)
      end
      trash_count = trashed_entries.size
      trash_label = trash_count > 0 ? "Trash (#{trash_count})" : "Trash"
      rows << TreeRow.new(TRASH_KEY, trash_label, "assets-folder:trash", depth: 0, muted: trash_count == 0)
      rows
    end

    def select_folder_key(key : String) : Nil
      if key == TRASH_KEY
        open_trash
      elsif key.starts_with?(ALL_KEY)
        select_folder(key.lchop(ALL_KEY))
      end
    end

    def toggle_folder_expanded(key : String) : Nil
      return unless key.starts_with?(ALL_KEY)
      path = key.lchop(ALL_KEY)
      @expanded_folders.delete(path) unless @expanded_folders.add?(path)
      @watched_dirs.clear
      @last_dir_check = nil
      @folder_rev &+= 1
    end

    def rename_folder_key(key : String, new_name : String) : Nil
      return unless key.starts_with?(ALL_KEY) && context.session
      path = key.lchop(ALL_KEY)
      return if path.empty?
      cleaned = new_name.strip
      return if cleaned.empty? || cleaned == File.basename(path)
      op = JSON::Any.new({"op" => JSON::Any.new("rename_folder"), "folder" => JSON::Any.new(path), "name" => JSON::Any.new(cleaned)})
      context.asset_operations.apply([op], label: "Rename folder #{File.basename(path)}")
      if @folder == path
        parent = folder_parent(path)
        @folder = parent.empty? ? cleaned : "#{parent}/#{cleaned}"
      end
      @folder_rev &+= 1
      @state_rev &+= 1
      invalidate_all
    end

    def folder_accepts_drop?(key : String, payload : U::DragPayload) : Bool
      return false unless context.assets
      if key == TRASH_KEY
        return payload.kind == AssetDrag::ASSETS && !payload.items.empty?
      end
      return false unless key.starts_with?(ALL_KEY)
      target = key.lchop(ALL_KEY)
      case payload.kind
      when AssetDrag::ASSETS
        !payload.items.empty?
      when AssetDrag::FOLDER
        source = payload.items.first? || return false
        !source.empty? && source != target && !target.starts_with?("#{source}/")
      else
        false
      end
    end

    def drop_on_folder(key : String, payload : U::DragPayload) : Nil
      return unless database = context.assets
      if key == TRASH_KEY && payload.kind == AssetDrag::ASSETS
        @selected = payload.items.dup
        trash_selected
        return
      end
      return unless key.starts_with?(ALL_KEY)
      target = key.lchop(ALL_KEY)
      if payload.kind == AssetDrag::ASSETS
        move_assets_to_folder(database, payload.items, target)
      elsif payload.kind == AssetDrag::FOLDER
        move_folder_into(payload.items.first?, target)
      end
    rescue ex : Exception
      report_error(ex)
    end

    private def move_assets_to_folder(database : Content::AssetDatabase, guids : Array(String), target : String) : Nil
      ops = guids.compact_map do |guid|
        entry = database.entry?(guid) || next
        next if folder_of(entry.path) == target
        dest = target.empty? ? File.basename(entry.path) : "#{target}/#{File.basename(entry.path)}"
        JSON::Any.new({"op" => JSON::Any.new("move"), "asset" => JSON::Any.new(guid), "to" => JSON::Any.new(dest)})
      end
      return if ops.empty?
      context.asset_operations.apply(ops, label: "Move #{ops.size} asset#{ops.size == 1 ? "" : "s"}")
      @folder_rev &+= 1
      @state_rev &+= 1
      invalidate_all
    end

    private def move_folder_into(source : String?, target : String) : Nil
      return unless source
      dest = target.empty? ? File.basename(source) : "#{target}/#{File.basename(source)}"
      return if dest == source
      op = JSON::Any.new({"op" => JSON::Any.new("move_folder"), "from" => JSON::Any.new(source), "to" => JSON::Any.new(dest)})
      context.asset_operations.apply([op], label: "Move folder #{File.basename(source)}")
      @folder_rev &+= 1
      @state_rev &+= 1
      invalidate_all
    end

    def report_error(error : Exception) : Nil
      context.report(error)
    end

    # --- Layout construction ---

    private def build_layout : Entity
      folders_panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 6_f32, gap: 4_f32), clip: true))
      tree = HierarchyTree.new(FolderTree.new(self), context.font, THEME)
      @folder_tree = tree
      folders_panel << tree.entity

      browser_panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32), clip: true))
      pick_banner = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        direction: :row, align: :center, padding: 6_f32, gap: 8_f32, shrink: 0_f32, display: false)))
      pick_banner << U::BoxStyle.new(fill: :accent, bottom: U::Border.new(1_f32, :primary))
      @pick_banner = pick_banner
      browser_panel << pick_banner

      toolbar = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        direction: :row, align: :center, padding: 6_f32, gap: 6_f32, shrink: 0_f32)))
      toolbar << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
      toolbar << U::Semantics.new(:toolbar, "Asset browser controls")
      @toolbar = toolbar
      browser_panel << toolbar

      subbar = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        direction: :row, align: :center, padding: 3_f32, gap: 4_f32, shrink: 0_f32)))
      subbar << U::BoxStyle.new(fill: :background, bottom: U::Border.new(1_f32, :border))
      @subbar = subbar
      browser_panel << subbar

      @search = U::TextField.new("", context.font, 13_f32)

      content = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
      wire_os_file_drop(content)
      @content = content
      browser_panel << content

      inspector = U::Widgets.scroll_view(L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 10_f32, gap: 10_f32))
      @inspector = inspector

      panels = [
        U::DockPanel.new(:folders, U::Label.new("Folders", context.font, 14_f32), folders_panel),
        U::DockPanel.new(:browser, U::Label.new("Assets", context.font, 14_f32), browser_panel),
        U::DockPanel.new(:inspector, U::Label.new("Inspector", context.font, 14_f32), inspector),
      ]
      docks = U::DockLayout.new(panels, underlined_tabs: true,
        collapsible_panels: [:folders, :inspector], hide_collapsed_sidebars: true)
      folders_stack = U::DockStackState.new([:folders], :folders)
      browser_stack = U::DockStackState.new([:browser], :browser)
      inspector_stack = U::DockStackState.new([:inspector], :inspector)
      docks.restore(U::DockSplitState.new(folders_stack, U::DockSplitState.new(browser_stack, inspector_stack, priority: :first), priority: :second))
      @docks = docks
      if pending = @pending_layout
        apply_dock_layout(docks, pending)
        @pending_layout = nil
      end

      rebuild_browser_if_needed
      rebuild_inspector_if_needed
      docks.entity
    end

    def layout_state : JSON::Any?
      if docks = @docks
        return encode_dock_state(docks.snapshot)
      end
      @pending_layout
    end

    def restore_layout_state(state : JSON::Any) : Nil
      if docks = @docks
        apply_dock_layout(docks, state)
      else
        @pending_layout = state
      end
    end

    def layout_signature : UInt64
      @docks.try(&.layout_signature) || 0_u64
    end

    private def encode_dock_state(state : U::DockState) : JSON::Any
      case state
      when U::DockStackState
        JSON::Any.new({
          "panels"    => JSON::Any.new(state.panels.to_a.map { |id| JSON::Any.new(id.to_s) }),
          "active"    => JSON::Any.new(state.active.to_s),
          "collapsed" => JSON::Any.new(state.collapsed?),
        })
      when U::DockSplitState
        fields = {
          "first"    => encode_dock_state(state.first),
          "second"   => encode_dock_state(state.second),
          "vertical" => JSON::Any.new(state.vertical?),
        }
        if ratio = state.ratio
          fields["ratio"] = JSON::Any.new(ratio.to_f64)
        end
        if extent = state.extent
          fields["extent"] = JSON::Any.new(extent.to_f64)
        end
        unless state.priority.none?
          fields["priority"] = JSON::Any.new(state.priority.to_s.downcase)
        end
        JSON::Any.new(fields)
      else
        JSON::Any.new(nil)
      end
    end

    private def apply_dock_layout(docks : U::DockLayout, json : JSON::Any) : Nil
      docks.restore(decode_dock_state(json))
    rescue ArgumentError | JSON::ParseException | KeyError | TypeCastError
      nil
    end

    private def decode_dock_state(state : JSON::Any, depth : Int32 = 0) : U::DockState
      raise ArgumentError.new("Dock layout too deep") if depth > 8
      if panels = state["panels"]?
        valid = {:folders, :browser, :inspector}
        ids = panels.as_a.map do |value|
          name = value.as_s
          valid.find { |id| id.to_s == name } || raise ArgumentError.new("Unknown panel #{name}")
        end
        active_name = state["active"].as_s
        active = valid.find { |id| id.to_s == active_name } || ids.first
        U::DockStackState.new(ids, active, collapsed: state["collapsed"]?.try(&.as_bool?) || false)
      else
        ratio = state["ratio"]?.try(&.as_f?).try(&.to_f32)
        extent = state["extent"]?.try(&.as_f?).try(&.to_f32)
        priority = case state["priority"]?.try(&.as_s?)
                   when "first"  then U::SplitPriority::First
                   when "second" then U::SplitPriority::Second
                   else               U::SplitPriority::None
                   end
        U::DockSplitState.new(
          decode_dock_state(state["first"], depth + 1),
          decode_dock_state(state["second"], depth + 1),
          ratio,
          vertical: state["vertical"].as_bool,
          priority: priority,
          extent: extent,
        )
      end
    end

    # --- Browser rendering ---

    private def browser_signature : UInt64
      db_sig = context.assets.try { |database| {database.object_id, database.revision}.hash } || 0_u64
      ops_rev = context.session ? context.asset_operations.revision : 0_u64
      {db_sig, ops_rev, @state_rev, @selection_rev, @folder, @trash_view, @search_text,
       @kind_filter, @sort_by, @sort_ascending, @grid_view,
       context.asset_picker.revision}.hash
    end

    private def rebuild_browser_if_needed : Nil
      sig = browser_signature
      return if sig == @browser_key
      @browser_key = sig
      rebuild_pick_banner
      rebuild_toolbar
      rebuild_subbar_and_content
    end

    private def rebuild_pick_banner : Nil
      banner = @pick_banner || return
      banner.children.to_a.each &.kill!
      if request = context.asset_picker.pending
        banner << banner[U::Style].with_display(true)
        banner << make_label("Select #{request.label}", size: 12.5_f32)
        if kinds = request.kinds
          banner << make_label("(#{kinds.join(", ")})", muted: true, size: 11.5_f32)
        end
        banner << make_spacer
        banner << make_button("Cancel", variant: :quiet, test_id: "assets-pick-cancel") { context.cancel_asset_pick }
      else
        banner << banner[U::Style].with_display(false)
      end
    end

    private def rebuild_toolbar : Nil
      bar = @toolbar || return
      bar.children.to_a.each &.kill!
      clear_menus(@toolbar_menus)

      bar << make_label("Search", muted: true, size: 12_f32)
      if search = @search
        bar << make_search_field(search, "Search assets", test_id: "assets-search")
      end

      database = context.assets
      kinds = database ? database.entries.map(&.kind).uniq!.sort! : [] of String
      kind_actions = [make_menu_action("All kinds") { self.kind_filter = nil }]
      kinds.each do |kind|
        chosen = kind
        kind_actions << make_menu_action(kind_label(kind)) { self.kind_filter = chosen }
      end
      bar << make_dropdown(@kind_filter.try { |kind| kind_label(kind) } || "All kinds", "Filter by kind", "assets-kind-filter",
        kind_actions, @toolbar_menus)

      sort_actions = [
        make_menu_action("Name") { set_sort(SortBy::Name) },
        make_menu_action("Kind") { set_sort(SortBy::Kind) },
        make_menu_action("Size") { set_sort(SortBy::Size) },
      ]
      bar << make_dropdown(@sort_by.to_s, "Sort assets", "assets-sort", sort_actions, @toolbar_menus,
        icon: @sort_ascending ? DISCLOSURE_DOWN : DISCLOSURE_UP)

      group = make_tool_group
      group << make_button("Grid", variant: :quiet, marked: @grid_view, test_id: "assets-view-grid") { self.grid_view = true }
      group << make_button("List", variant: :quiet, marked: !@grid_view, test_id: "assets-view-list") { self.grid_view = false }
      bar << group
    end

    private def rebuild_subbar_and_content : Nil
      subbar = @subbar || return
      content = @content || return
      subbar.children.to_a.each &.kill!
      close_context_menu

      unless database = context.assets
        subbar << make_label("No open project", muted: true, size: 11.5_f32)
        mount_static(content, :no_project) { content << empty_state("No project open", "Open a Garnet project to browse assets.") }
        return
      end

      if @trash_view
        rebuild_trash_view(subbar, content)
        return
      end

      append_breadcrumbs(subbar)
      entries, query_error = filtered_entries(database)
      prev_guids = @visible_guids
      @visible_entries = entries
      @visible_guids = entries.map(&.guid)
      @selected.select! { |guid| !database.entry?(guid).nil? }
      @browser_data_rev &+= 1
      append_subbar_status(subbar, entries.size)
      render_browser_body(content, database, entries, query_error, reset_scroll: prev_guids != @visible_guids)
      if (guid = @reveal_guid) && (index = @visible_guids.index(guid)) && (list = @virtual_list)
        row = @grid_view ? (index // @grid_columns) * GRID_ROW_H : index * LIST_ROW_H
        list[U::Scroll].position.offset = row
        @reveal_guid = nil
      end
    end

    private def append_breadcrumbs(subbar : Entity) : Nil
      subbar << make_button("Assets", variant: :quiet, test_id: "assets-crumb:") { select_folder("") }
      acc = ""
      @folder.split('/', remove_empty: true).each do |segment|
        acc = acc.empty? ? segment : "#{acc}/#{segment}"
        target = acc
        subbar << make_label("/", muted: true, size: 11.5_f32)
        subbar << make_button(segment, variant: :quiet, test_id: "assets-crumb:#{target}") { select_folder(target) }
      end
    end

    private def append_subbar_status(subbar : Entity, visible_count : Int32) : Nil
      subbar << make_spacer
      if !@search_text.strip.empty? || @kind_filter
        subbar << make_button("Clear filter", variant: :quiet, test_id: "assets-clear-filter") do
          self.search = ""
          self.kind_filter = nil
        end
      end
      count_text = if @selected.empty?
                     "#{visible_count} item#{visible_count == 1 ? "" : "s"}"
                   else
                     "#{@selected.size} selected · #{visible_count} item#{visible_count == 1 ? "" : "s"}"
                   end
      subbar << make_label(count_text, muted: true, size: 11.5_f32)
    end

    private def render_browser_body(content : Entity, database : Content::AssetDatabase,
                                    entries : Array(Content::AssetDatabase::Entry), query_error : String?,
                                    *, reset_scroll : Bool) : Nil
      if query_error
        mount_static(content, :error) { content << empty_state("Invalid search query", query_error) }
      elsif entries.empty?
        filtered = !@search_text.strip.empty? || !@kind_filter.nil?
        mount_static(content, :empty) do
          content << empty_state(filtered ? "No matching assets" : "Folder is empty",
            filtered ? "Try clearing your search or kind filter." : "Drop files here to import them.")
        end
      elsif @grid_view
        mount_virtual_grid(content, reset_scroll: reset_scroll)
      else
        mount_virtual_list(content, reset_scroll: reset_scroll)
      end
    end

    private def mount_static(content : Entity, mode : Symbol, &) : Nil
      @mounted_mode = mode
      @mounted_cols = 0
      @virtual_list = nil
      content.children.to_a.each &.kill!
      yield
    end

    private def rebuild_trash_view(subbar : Entity, content : Entity) : Nil
      trashed = trashed_entries
      subbar << make_label("Trash", size: 12_f32)
      subbar << make_spacer
      subbar << make_label("#{trashed.size} item#{trashed.size == 1 ? "" : "s"}", muted: true, size: 11.5_f32)
      mount_static(content, :trash) do
        if trashed.empty?
          content << empty_state("Trash is empty", "Trashed assets appear here so you can restore them.")
        else
          scroll = U::Widgets.scroll_view(L::Style.new(
            grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 10_f32, gap: 6_f32))
          trashed.each do |item|
            row = U::Widgets.panel(U::Style.new(layout: L::Style.new(
              direction: :row, align: :center, padding: 6_f32, gap: 8_f32, shrink: 0_f32)))
            row << U::BoxStyle.new(fill: :background, radius: 4_f32, border: U::Border.new(1_f32, :border))
            name = make_label(File.basename(item.path), size: 12.5_f32)
            name << name[U::Style].with_layout(L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32, padding: 2_f32))
            row << name
            row << make_label(item.path, muted: true, size: 11.5_f32)
            guid = item.guid
            row << make_button("Restore", variant: :primary, test_id: "assets-restore:#{guid}") { restore_trashed(guid) }
            scroll << row
          end
          content << scroll
        end
      end
    end

    # Virtualized Grid: only visible rows exist as live UI entities.
    private def mount_virtual_grid(content : Entity, *, reset_scroll : Bool) : Nil
      cols = @grid_columns
      if @mounted_mode == :grid && @mounted_cols == cols && (existing = @virtual_list)
        existing[U::Scroll].position.offset = 0_f32 if reset_scroll
        return
      end
      @mounted_mode = :grid
      @mounted_cols = cols
      content.children.to_a.each &.kill!

      row_count = -> { (@visible_entries.size + cols - 1) // cols }
      list = U::Widgets.virtual_list(row_count, GRID_ROW_H, initial: 8,
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 10_f32)) do |slot|
        build_virtual_grid_row(slot, cols)
      end
      @virtual_list = list
      content << list
    end

    private def build_virtual_grid_row(slot : Entity, cols : Int32) : Entity
      grid_w = cols * CARD_W + (cols - 1) * GRID_GAP
      row = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        direction: :row, gap: GRID_GAP, width: L::Length.points(grid_w),
        height: L::Length.points(CARD_H), margin_x: :auto, shrink: 0_f32)))
      cols.times do |col|
        row << build_virtual_card(slot, cols, col)
      end
      row
    end

    private def build_virtual_card(slot : Entity, cols : Int32, col : Int32) : Entity
      index_of = -> { slot[U::RowIndex].value * cols + col }
      card = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :column, width: L::Length.points(CARD_W), height: L::Length.points(CARD_H),
          padding: 6_f32, gap: 5_f32, align: :center, shrink: 0_f32, display: false),
        clip: true, rounded_clip: false))
      card << U::CursorHint.new(:hand)

      well, badge = build_virtual_thumbnail(index_of, THUMB_SZ)
      card << well

      name = make_label("", size: 11.5_f32)
      name << name[U::Style].with_layout(L::Style.new(width: L::Length.points(CARD_W - 12_f32),
        height: L::Length.points(18_f32), padding: 1_f32, shrink: 0_f32))
      card << name

      card << U::Bind.apply(-> { {index_of.call, @browser_data_rev, @selection_rev} }) do |node, _|
        entry = @visible_entries[index_of.call]?
        if entry
          is_selected = @selected.includes?(entry.guid)
          node << node[U::Style].with_display(true)
          node << U::Semantics.new(:button, File.basename(entry.path), test_id: "assets-item:#{entry.reference}")
          node << U::BoxStyle.new(
            fill: is_selected ? :accent : :background,
            radius: 6_f32,
            border: U::Border.new(1_f32, is_selected ? :primary : :border))
          name << U::Caption.new(U::Label.new(truncate_filename(File.basename(entry.path), 19),
            context.font, 11.5_f32, THEME.color(:foreground)))
          icon_spec = Garnet::CodeEditor::FileIcons.for_asset_kind(entry.kind, entry.path)
          badge << U::Icon.new(icon_spec.path, icon_spec.color)
        else
          node << node[U::Style].with_display(false)
          node.delete(U::Semantics)
        end
      end

      wire_virtual_item_interactions(card, index_of)
      card
    end

    # Virtualized List: static header + virtual_list rows.
    private def mount_virtual_list(content : Entity, *, reset_scroll : Bool) : Nil
      if @mounted_mode == :list && (existing = @virtual_list)
        rebuild_list_header(content)
        existing[U::Scroll].position.offset = 0_f32 if reset_scroll
        return
      end
      @mounted_mode = :list
      @mounted_cols = 0
      content.children.to_a.each &.kill!

      wrapper = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 0_f32, gap: 0_f32),
        clip: true, rounded_clip: false))
      wrapper << build_list_header

      list = U::Widgets.virtual_list(-> { @visible_entries.size }, LIST_ROW_H, initial: 20,
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 8_f32)) do |slot|
        build_virtual_list_row(slot)
      end
      @virtual_list = list
      wrapper << list
      content << wrapper
    end

    private def rebuild_list_header(content : Entity) : Nil
      wrapper = content.children.first? || return
      old_header = wrapper.children.first? || return
      old_header.kill!
      wrapper.insert(0, build_list_header) if wrapper.responds_to?(:insert)
    end

    private def build_list_header : Entity
      header = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        direction: :row, align: :center, height: L::Length.points(28_f32), padding: 6_f32, gap: 8_f32, shrink: 0_f32)))
      header << U::BoxStyle.new(fill: :background, bottom: U::Border.new(1_f32, :border))

      name_h = make_button("Name#{sort_indicator(SortBy::Name)}", variant: :quiet, test_id: "assets-col:name") { set_sort(SortBy::Name) }
      name_h << name_h[U::Style].with_layout(L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32, height: L::Length.points(22_f32), padding: 2_f32))
      kind_h = make_button("Kind#{sort_indicator(SortBy::Kind)}", variant: :quiet, test_id: "assets-col:kind") { set_sort(SortBy::Kind) }
      kind_h << kind_h[U::Style].with_layout(L::Style.new(width: L::Length.points(86_f32), height: L::Length.points(22_f32), padding: 2_f32, shrink: 0_f32))
      folder_h = make_label("Folder", muted: true, size: 11.5_f32)
      folder_h << folder_h[U::Style].with_layout(L::Style.new(width: L::Length.points(140_f32), padding: 2_f32, shrink: 0_f32))
      size_h = make_button("Size#{sort_indicator(SortBy::Size)}", variant: :quiet, test_id: "assets-col:size") { set_sort(SortBy::Size) }
      size_h << size_h[U::Style].with_layout(L::Style.new(width: L::Length.points(72_f32), height: L::Length.points(22_f32), padding: 2_f32, shrink: 0_f32))
      header << name_h
      header << kind_h
      header << folder_h
      header << size_h
      header
    end

    private def build_virtual_list_row(slot : Entity) : Entity
      index_of = -> { slot[U::RowIndex].value }
      row = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, height: L::Length.points(28_f32),
          padding: 4_f32, gap: 8_f32, shrink: 0_f32, display: false),
        clip: true, rounded_clip: false))
      row << U::CursorHint.new(:hand)

      well, badge = build_virtual_thumbnail(index_of, 20_f32, compact: true)
      row << well

      name = make_label("", size: 12.5_f32)
      name << name[U::Style].with_layout(L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32, padding: 2_f32))
      row << name

      kind = make_label("", muted: true, size: 11.5_f32)
      kind << kind[U::Style].with_layout(L::Style.new(width: L::Length.points(86_f32), padding: 2_f32, shrink: 0_f32))
      row << kind

      folder_lbl = make_label("", muted: true, size: 11.5_f32)
      folder_lbl << folder_lbl[U::Style].with_layout(L::Style.new(width: L::Length.points(140_f32), padding: 2_f32, shrink: 0_f32))
      row << folder_lbl

      size_lbl = make_label("", muted: true, size: 11.5_f32)
      size_lbl << size_lbl[U::Style].with_layout(L::Style.new(width: L::Length.points(72_f32), padding: 2_f32, shrink: 0_f32))
      row << size_lbl

      row << U::Bind.apply(-> { {index_of.call, @browser_data_rev, @selection_rev} }) do |node, _|
        entry = @visible_entries[index_of.call]?
        database = context.assets
        if entry && database
          is_selected = @selected.includes?(entry.guid)
          node << node[U::Style].with_display(true)
          node << U::Semantics.new(:button, File.basename(entry.path), test_id: "assets-item:#{entry.reference}")
          node << U::BoxStyle.new(
            fill: is_selected ? :accent : :background,
            radius: 4_f32,
            border: is_selected ? U::Border.new(1_f32, :primary) : nil)
          name << U::Caption.new(U::Label.new(File.basename(entry.path), context.font, 12.5_f32, THEME.color(:foreground)))
          kind << U::Caption.new(U::Label.new(kind_label(entry.kind), context.font, 11.5_f32, THEME.color(:muted)))
          dir = folder_of(entry.path)
          folder_lbl << U::Caption.new(U::Label.new(dir.empty? ? "/" : dir, context.font, 11.5_f32, THEME.color(:muted)))
          size_lbl << U::Caption.new(U::Label.new(format_bytes(file_size(database, entry)), context.font, 11.5_f32, THEME.color(:muted)))
          icon_spec = Garnet::CodeEditor::FileIcons.for_asset_kind(entry.kind, entry.path)
          badge << U::Icon.new(icon_spec.path, icon_spec.color)
        else
          node << node[U::Style].with_display(false)
          node.delete(U::Semantics)
        end
      end

      wire_virtual_item_interactions(row, index_of)
      row
    end

    private def virtual_thumbnail_texture(index : Int32) : G::Texture?
      entry = @visible_entries[index]?
      database = context.assets
      return unless entry && database
      context.thumbnails.texture(database, entry.reference)
    end

    private def build_virtual_thumbnail(index_of : Proc(Int32), size : Float32, *, compact : Bool = false) : {Entity, Entity}
      thumbnails = context.thumbnails
      radius = compact ? 3_f32 : 5_f32
      missing_border = compact ? nil : U::Border.new(1_f32, :border)
      well = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        width: L::Length.points(size), height: L::Length.points(size),
        shrink: 0_f32, align: :center, justify: :center), clip: true, rounded_clip: false))

      icon_sz = compact ? 13_f32 : 28_f32
      badge = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        width: L::Length.points(icon_sz), height: L::Length.points(icon_sz), shrink: 0_f32),
        clip: false, rounded_clip: false))
      well << badge

      well << U::Bind.apply(-> {
        idx = index_of.call
        missing = @active ? virtual_thumbnail_texture(idx).nil? : true
        {idx, @browser_data_rev, missing}
      }, -> { {index_of.call, @browser_data_rev, @active ? thumbnails.revision : 0_u64, @active}.hash }) do |node, (_, _, missing)|
        badge << badge[U::Style].with_display(missing)
        node << U::BoxStyle.new(fill: missing ? :surface : nil, radius: radius,
          border: missing ? missing_border : nil)
      end

      well << U::ContentPaint.new do |canvas, width, height|
        idx = index_of.call
        if texture = virtual_thumbnail_texture(idx)
          scale = {width / texture.width, height / texture.height}.min
          drawn_w, drawn_h = texture.width * scale, texture.height * scale
          canvas.save do
            canvas.translate((width - drawn_w) / 2, (height - drawn_h) / 2)
            canvas.draw_image(G::TextureRegion.new(texture), drawn_w, drawn_h)
          end
          if !compact && (entry = @visible_entries[idx]?)
            AudioThumbnail.paint_badge(canvas, width, height, entry.kind, entry.path)
          end
        end
      end
      {well, badge}
    end

    private def wire_virtual_item_interactions(node : Entity, index_of : Proc(Int32)) : Nil
      state = node[U::Interactive].state
      state.on(:click) do |event|
        mods = event.modifiers
        range = mods.includes?(Garnet::Input::Modifiers::Shift)
        toggle = mods.includes?(Garnet::Input::Modifiers::Super) || mods.includes?(Garnet::Input::Modifiers::Control)
        event.defer do
          entry = @visible_entries[index_of.call]? || next
          handle_item_click(entry, range: range, toggle: toggle)
          nil
        end
      end

      state.on(:context_menu) do |event|
        event.prevent_default
        event.defer do
          entry = @visible_entries[index_of.call]? || next
          open_context_menu(node, entry)
          nil
        end
      end

      node << U::Draggable.new(-> {
        entry = @visible_entries[index_of.call]? || return nil.as(U::DragPayload?)
        database = context.assets || return nil.as(U::DragPayload?)
        guids = @selected.includes?(entry.guid) ? @selected.dup : [entry.guid]
        AssetDrag.payload(database, guids).as(U::DragPayload?)
      })
    end

    private def handle_item_click(entry : Content::AssetDatabase::Entry, *, range : Bool, toggle : Bool) : Nil
      guid = entry.guid
      now = Time.instant
      double_click = !range && !toggle && @last_click_guid == guid &&
                     (prev = @last_click_at) && (now - prev) <= 350.milliseconds
      @last_click_guid = guid
      @last_click_at = now
      if request = context.asset_picker.pending
        if request.accepts?(entry.kind)
          context.choose_asset(entry.reference)
          return
        end
      end
      if double_click
        open_asset(entry)
      else
        select_asset(guid, range: range, toggle: toggle)
      end
    end

    private def open_context_menu(anchor : Entity, entry : Content::AssetDatabase::Entry) : Nil
      close_context_menu
      menu = U::Widgets.menu(context.workspace.view.entity, anchor, item_actions(entry), width: 170_f32)
      menu << U::Shown.new(true)
      @active_context_menu = menu
    end

    private def close_context_menu : Nil
      if menu = @active_context_menu
        menu.kill! unless menu.dead?
      end
      @active_context_menu = nil
    end

    # --- Inspector rendering ---

    private def inspector_signature : UInt64
      entry_rev = if @selected.size == 1 && (db = context.assets) && (entry = db.entry?(@selected.first))
                    {entry.guid, entry.path, entry.revision, entry.settings.hash, entry.labels.hash,
                     entry.dependencies.hash, db.dependents(entry.reference).hash}.hash
                  else
                    0_u64
                  end
      {@selected.hash, entry_rev, @renaming_guid, @refs_open, @details_open, @trash_view,
       context.thumbnails.revision, @state_rev}.hash
    end

    private def rebuild_inspector_if_needed : Nil
      sig = inspector_signature
      return if sig == @inspector_key
      @inspector_key = sig

      inspector = @inspector || return
      @preview.try do |preview|
        preview.view.parent.try &.delete(preview.view) unless preview.view.dead?
        preview.controls.try { |ctrl| ctrl.parent.try &.delete(ctrl) unless ctrl.dead? }
      end
      inspector.children.to_a.each &.kill!
      clear_menus(@inspector_menus)

      database = context.assets
      if !database || @trash_view || @selected.empty?
        close_preview
        inspector << empty_state("No asset selected", "Select an asset to inspect.")
        return
      end

      if @selected.size > 1
        close_preview
        render_multi_inspector(inspector, database)
        return
      end

      entry = database.entry?(@selected.first)
      unless entry
        close_preview
        inspector << empty_state("No asset selected", "Select an asset to inspect.")
        return
      end

      render_single_inspector(inspector, database, entry)
    end

    private def build_inspector_preview(inspector : Entity, database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Nil
      preview = ensure_preview(database, entry)
      preview_box = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        height: L::Length.points(@preview_side), padding: preview ? 0_f32 : 8_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      preview_box << U::BoxStyle.new(fill: :background, radius: 6_f32, border: U::Border.new(1_f32, :border))
      preview_box << U::Bounds.new
      preview_box << U::BeforeLayout.new do
        if rect = preview_box[U::Bounds]?.try(&.rect)
          side = rect.width.round.clamp(140_f32, 640_f32)
          if (side - @preview_side).abs >= 1_f32
            @preview_side = side
            style = preview_box[U::Style]
            preview_box << style.with_layout(L::Style.new(
              height: L::Length.points(side), padding: style.layout.padding, shrink: 0_f32))
          end
        end
      end
      inspector << preview_box
      if preview
        preview.view.parent.try &.delete(preview.view)
        preview_box << preview.view
        if controls = preview.controls
          controls.parent.try &.delete(controls)
          inspector << controls
        end
      else
        center_wrap = U::Widgets.panel(U::Style.new(layout: L::Style.new(
          grow: 1_f32, min_width: 0_f32, min_height: 0_f32, align: :center, justify: :center)))
        center_wrap << thumbnail_box(database, entry, 112_f32)
        preview_box << center_wrap
      end
    end

    private def render_single_inspector(inspector : Entity, database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Nil
      # 1. Square Live Preview well that grows to match the inspector pane width
      #    (ImagePreviewer, interactive 3D orbit StagePreviewer, or centered fallback thumbnail)
      build_inspector_preview(inspector, database, entry)

      # 2. Title + Actions dropdown
      title_row = make_inline
      title = make_label(File.basename(entry.path), size: 15_f32)
      title << title[U::Style].with_layout(L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32, padding: 2_f32))
      title_row << title
      title_row << make_dropdown("Actions", "Asset actions", "assets-inspector-actions", item_actions(entry), @inspector_menus)
      inspector << title_row

      # 3. Single quiet metadata line
      meta = "#{kind_label(entry.kind)} · #{format_bytes(file_size(database, entry))}"
      inspector << make_label(meta, muted: true, size: 12_f32)

      # 4. Inline rename bar (only active when renaming)
      if @renaming_guid == entry.guid && (rename_input = @rename_field)
        rename_row = make_inline
        rename_ctrl = make_field(rename_input, "New asset name", test_id: "assets-rename-input")
        rename_ctrl[U::Interactive].state.on(:click) do |event|
          next if event.local_position
          event.defer { commit_rename(rename_input.buffer.text); nil }
        end
        rename_row << rename_ctrl
        rename_row << make_button("Save", variant: :primary, test_id: "assets-rename-confirm") { commit_rename(rename_input.buffer.text) }
        rename_row << make_button("Cancel", variant: :quiet, test_id: "assets-rename-cancel") { cancel_rename }
        inspector << rename_row
      end

      # 5. Primary Open CTA (only when openable)
      if cta = primary_open_label(entry)
        inspector << make_button(cta, variant: :primary, test_id: "assets-open-primary") { open_asset(entry) }
      end

      # 6. Import Settings (only when importer declares setting fields)
      if (session = context.session) && (fields = database.importer?(entry.kind).try(&.settings_fields)) && !fields.empty?
        render_import_settings(inspector, session, entry, fields)
      end

      # 7. References (only when non-empty)
      uses = entry.dependencies.compact_map { |guid| database.entry?(guid) }
      used_by = database.dependents(entry.reference).compact_map { |ref| database.entry?(ref) }
      unless uses.empty? && used_by.empty?
        render_references_section(inspector, uses, used_by)
      end

      # 8. Collapsible Details (collapsed by default)
      render_details_section(inspector, entry)
    end

    private def render_multi_inspector(inspector : Entity, database : Content::AssetDatabase) : Nil
      entries = @selected.compact_map { |guid| database.entry?(guid) }
      total_bytes = entries.sum { |entry| file_size(database, entry) }
      inspector << make_label("#{entries.size} assets selected", size: 15_f32)
      inspector << make_label(format_bytes(total_bytes), muted: true, size: 12_f32)

      actions = make_inline
      actions << make_button("Reimport", test_id: "assets-multi-reimport") { reimport_selected }
      actions << make_button("Move to Trash", variant: :danger, test_id: "assets-multi-trash") { trash_selected }
      inspector << actions
    end

    private def render_import_settings(inspector : Entity, session : ProjectSession,
                                       entry : Content::AssetDatabase::Entry, fields : Array(Content::SettingField)) : Nil
      section = make_section
      header = make_inline
      header << make_label("Import Settings", size: 13_f32)
      header << make_spacer
      header << make_button("Reimport", variant: :quiet, test_id: "assets-reimport-btn") { reimport_selected }
      section << header

      reference = entry.reference
      fields.each do |setting|
        section << build_import_setting_row(reference, entry, setting)
      end
      inspector << section
    end

    private def build_import_setting_row(reference : String, entry : Content::AssetDatabase::Entry,
                                         setting : Content::SettingField) : Entity
      field_title = setting.label || pretty_option(setting.key)
      row = make_inline
      row << make_label(field_title, muted: true, size: 12_f32)
      row << make_spacer
      current = entry.settings[setting.key]? || setting.default
      case setting.kind
      when :boolean          then append_boolean_setting(row, reference, setting, field_title, current)
      when :choice           then append_choice_setting(row, reference, setting, field_title, current)
      when :number, :integer then append_number_setting(row, reference, setting, field_title, current)
      else                        append_text_setting(row, reference, setting, field_title, current)
      end
      row
    end

    private def append_boolean_setting(row : Entity, reference : String, setting : Content::SettingField,
                                       field_title : String, current : JSON::Any?) : Nil
      flag = current.try(&.as_bool?) || false
      box = U::Widgets.checkbox(nil, U::Style.new(layout: L::Style.new(
        width: L::Length.points(24_f32), height: L::Length.points(24_f32), padding: 3_f32, shrink: 0_f32)), checked: flag)
      box << U::Semantics.new(:checkbox, field_title, test_id: "assets-setting:#{setting.key}")
      box[U::Interactive].state.on(:click) do |event|
        event.defer do
          val = box[U::Checked].checked?
          context.workspace.update_import_setting(reference, setting, JSON::Any.new(val))
          @state_rev &+= 1
          invalidate_inspector
        end
      end
      row << box
    end

    private def append_choice_setting(row : Entity, reference : String, setting : Content::SettingField,
                                      field_title : String, current : JSON::Any?) : Nil
      options = setting.options || [] of String
      chosen = current.try(&.as_s?) || options.first? || ""
      menu_actions = options.map do |opt|
        val = opt
        make_menu_action(pretty_option(val)) do
          context.workspace.update_import_setting(reference, setting, JSON::Any.new(val))
          @state_rev &+= 1
          invalidate_inspector
        end
      end
      row << make_dropdown(pretty_option(chosen), field_title, "assets-setting:#{setting.key}", menu_actions, @inspector_menus)
    end

    private def append_number_setting(row : Entity, reference : String, setting : Content::SettingField,
                                      field_title : String, current : JSON::Any?) : Nil
      num = current.try { |v| v.as_f? || v.as_i64?.try(&.to_f64) } || 0.0
      if (lo = setting.minimum) && (hi = setting.maximum) && hi > lo
        step = setting.kind == :integer ? 1_f32 : 0_f32
        slider = U::Widgets.slider(num.to_f32, minimum: lo.to_f32, maximum: hi.to_f32, step: step,
          style: U::Style.new(layout: L::Style.new(width: L::Length.points(110_f32), height: L::Length.points(22_f32), shrink: 0_f32)))
        slider << U::Semantics.new(:slider, field_title, test_id: "assets-setting:#{setting.key}")
        slider[U::Interactive].state.on(:pointer_up) do |event|
          event.defer do
            val = slider[U::Amount].value.to_f64
            context.workspace.update_import_setting(reference, setting, JSON::Any.new(val))
            @state_rev &+= 1
            invalidate_inspector
          end
        end
        row << slider
        row << make_label(setting.kind == :integer ? num.round.to_i64.to_s : num.round(2).to_s, size: 11.5_f32)
      else
        input = U::TextField.new(setting.kind == :integer ? num.round.to_i64.to_s : num.to_s, context.font, 12_f32)
        control = make_field(input, field_title, test_id: "assets-setting:#{setting.key}", grow: 0_f32, width: 90_f32)
        wire_setting_return(control, input, reference, setting, numeric: true)
        row << control
      end
    end

    private def append_text_setting(row : Entity, reference : String, setting : Content::SettingField,
                                    field_title : String, current : JSON::Any?) : Nil
      input = U::TextField.new(current.try(&.as_s?) || "", context.font, 12_f32)
      control = make_field(input, field_title, test_id: "assets-setting:#{setting.key}", grow: 0_f32, width: 120_f32)
      wire_setting_return(control, input, reference, setting, numeric: false)
      row << control
    end

    private def wire_setting_return(control : Entity, input : U::TextField, reference : String,
                                    setting : Content::SettingField, *, numeric : Bool) : Nil
      submit = -> do
        raw = input.buffer.text.strip
        val = if numeric
                parsed = raw.to_f64?
                return unless parsed
                JSON::Any.new(parsed)
              else
                JSON::Any.new(raw)
              end
        context.workspace.update_import_setting(reference, setting, val)
        @state_rev &+= 1
        invalidate_inspector
      end
      control[U::Interactive].state.on(:click) do |event|
        next if event.local_position
        event.defer { submit.call; nil }
      end
      control[U::Interactive].state.on(:blur) do |event|
        event.defer { submit.call; nil }
      end
    end

    private def render_references_section(inspector : Entity, uses : Array(Content::AssetDatabase::Entry),
                                          used_by : Array(Content::AssetDatabase::Entry)) : Nil
      section = make_section
      total = uses.size + used_by.size
      toggle = make_disclosure_header("References (#{total})", @refs_open, "assets-refs-toggle") do
        @refs_open = !@refs_open
        invalidate_inspector
      end
      section << toggle
      if @refs_open
        unless uses.empty?
          section << make_label("Uses", muted: true, size: 11_f32)
          uses.each do |dep|
            target_guid = dep.guid
            section << make_button(File.basename(dep.path), variant: :quiet, test_id: "assets-ref:#{dep.reference}") do
              select_asset(target_guid)
            end
          end
        end
        unless used_by.empty?
          section << make_label("Used by", muted: true, size: 11_f32)
          used_by.each do |user|
            target_guid = user.guid
            section << make_button(File.basename(user.path), variant: :quiet, test_id: "assets-usedby:#{user.reference}") do
              select_asset(target_guid)
            end
          end
        end
      end
      inspector << section
    end

    private def render_details_section(inspector : Entity, entry : Content::AssetDatabase::Entry) : Nil
      section = make_section
      toggle = make_disclosure_header("Details", @details_open, "assets-details-toggle") do
        @details_open = !@details_open
        invalidate_inspector
      end
      section << toggle
      if @details_open
        detail_row(section, "Path", entry.path)
        entry.id.try { |id| detail_row(section, "ID", id) }
        detail_row(section, "GUID", entry.guid[0, 12])
        detail_row(section, "Rev", entry.revision[0, 12]) unless entry.revision.empty?
        detail_row(section, "Labels", entry.labels.join(", ")) unless entry.labels.empty?
      end
      inspector << section
    end

    private def detail_row(section : Entity, key : String, value : String) : Nil
      row = make_inline
      row << make_label(key, muted: true, size: 11.5_f32)
      val = make_label(value, size: 11.5_f32)
      val << val[U::Style].with_layout(L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32), min_width: 0_f32, padding: 2_f32))
      row << val
      section << row
    end

    # --- Preview lifecycle ---

    private def ensure_preview(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : AssetPreview?
      if (existing = @preview) && !existing.view.dead? && @preview_guid == entry.guid && @preview_revision == entry.revision
        return existing
      end
      close_preview
      previewer = AssetPreviewer.for(context.plugins, database, entry) || return
      @preview = previewer.open(context, entry)
      @preview_guid = entry.guid
      @preview_revision = entry.revision
      @preview
    rescue ex : Exception
      context.log("Asset preview unavailable for #{entry.path}: #{ex.message}")
      close_preview
      nil
    end

    private def close_preview : Nil
      if preview = @preview
        preview.close
        preview.view.kill! unless preview.view.dead?
        preview.controls.try { |ctrl| ctrl.kill! unless ctrl.dead? }
      end
      @preview = nil
      @preview_guid = nil
      @preview_revision = nil
    end

    # --- Filtering, sorting & data helpers ---

    private def filtered_entries(database : Content::AssetDatabase) : {Array(Content::AssetDatabase::Entry), String?}
      entries, err = query_entries(database)
      return {entries, err} if err
      entries = scope_to_folder(entries)
      entries = filter_by_kind(entries)
      {sort_entries(database, entries), nil}
    end

    private def query_entries(database : Content::AssetDatabase) : {Array(Content::AssetDatabase::Entry), String?}
      query = @search_text.strip
      return {database.entries, nil} if query.empty?
      {database.find(query), nil}
    rescue ex : ArgumentError
      {[] of Content::AssetDatabase::Entry, ex.message || "Invalid query"}
    end

    private def scope_to_folder(entries : Array(Content::AssetDatabase::Entry)) : Array(Content::AssetDatabase::Entry)
      return entries if @folder.empty?
      prefix = "#{@folder}/"
      entries.select { |entry| folder_of(entry.path) == @folder || entry.path.starts_with?(prefix) }
    end

    private def filter_by_kind(entries : Array(Content::AssetDatabase::Entry)) : Array(Content::AssetDatabase::Entry)
      if picker = context.asset_picker.pending
        entries.select { |entry| picker.accepts?(entry.kind) }
      elsif kind = @kind_filter
        entries.select { |entry| entry.kind == kind }
      else
        entries
      end
    end

    private def sort_entries(database : Content::AssetDatabase,
                             entries : Array(Content::AssetDatabase::Entry)) : Array(Content::AssetDatabase::Entry)
      entries.sort do |left, right|
        cmp = case @sort_by
              in .name? then File.basename(left.path).downcase <=> File.basename(right.path).downcase
              in .kind? then {left.kind, File.basename(left.path).downcase} <=> {right.kind, File.basename(right.path).downcase}
              in .size? then file_size(database, left) <=> file_size(database, right)
              end
        @sort_ascending ? cmp : -cmp
      end
    end

    private def all_folder_paths(database : Content::AssetDatabase) : Array(String)
      set = Set(String).new
      database.folders.each do |folder|
        add_folder_ancestors(set, folder)
      end
      database.entries.each do |entry|
        dir = folder_of(entry.path)
        add_folder_ancestors(set, dir) unless dir.empty?
      end
      set.to_a.sort!
    end

    private def add_folder_ancestors(set : Set(String), path : String) : Nil
      acc = ""
      path.split('/', remove_empty: true).each do |part|
        acc = acc.empty? ? part : "#{acc}/#{part}"
        set.add(acc)
      end
    end

    private def append_folder_rows(rows : Array(TreeRow), children_of : Hash(String, Array(String)),
                                   parent : String, depth : Int32) : Nil
      children_of[parent].each do |path|
        has_children = !children_of[path].empty?
        expanded = @expanded_folders.includes?(path)
        rows << TreeRow.new("#{ALL_KEY}#{path}", File.basename(path), "assets-folder:#{path}",
          depth: depth, expandable: has_children, expanded: expanded, renamable: true, name: File.basename(path))
        append_folder_rows(rows, children_of, path, depth + 1) if has_children && expanded
      end
    end

    private def folder_of(path : String) : String
      dir = File.dirname(path)
      dir == "." ? "" : dir
    end

    private def folder_parent(path : String) : String
      idx = path.rindex('/')
      idx ? path[0...idx] : ""
    end

    private def trashed_entries : Array(Content::TrashedAsset)
      return [] of Content::TrashedAsset unless (database = context.assets) && context.session
      database.trashed(context.asset_operations.trash_directory)
    rescue
      [] of Content::TrashedAsset
    end

    private def file_size(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Int64
      full = File.join(database.root, entry.path)
      File.file?(full) ? File.size(full).to_i64 : 0_i64
    rescue
      0_i64
    end

    private def format_bytes(bytes : Int64) : String
      return "0 B" if bytes <= 0
      return "#{bytes} B" if bytes < 1024
      return "#{(bytes / 1024.0).round(1)} KB" if bytes < 1024 * 1024
      "#{(bytes / (1024.0 * 1024.0)).round(2)} MB"
    end

    private def primary_open_label(entry : Content::AssetDatabase::Entry) : String?
      return "Open Scene" if entry.kind == "scene"
      if opener = context.contributions.openers(entry.kind).first?
        return "Open with #{opener.title}"
      end
      return "Open in Code" if TEXT_EXTS.includes?(File.extname(entry.path).downcase)
      nil
    end

    private def item_actions(entry : Content::AssetDatabase::Entry) : Array(U::MenuAction)
      actions = [] of U::MenuAction
      if label = primary_open_label(entry)
        actions << make_menu_action(label) { open_asset(entry) }
      end
      guid = entry.guid
      actions << make_menu_action("Rename") do
        select_asset(guid)
        begin_rename
      end
      actions << make_menu_action("Reimport") do
        select_asset(guid) unless @selected.includes?(guid)
        reimport_selected
      end
      actions << make_menu_action("Reveal in Finder") { reveal_in_os(entry) }
      actions << make_menu_action("Move to Trash") do
        select_asset(guid) unless @selected.includes?(guid)
        trash_selected
      end
      actions
    end

    private def wire_os_file_drop(node : Entity) : Nil
      node << U::Droppable.new([U::DragPayload::FILES], ->(payload : U::DragPayload) { !payload.items.empty? })
      node << U::Interactive.new unless node[U::Interactive]?
      node[U::Interactive].state.on(:drop) do |event|
        payload = event.payload || next
        next unless payload.kind == U::DragPayload::FILES
        paths = payload.items.dup
        event.defer do
          next if paths.empty? || !context.session
          target_folder = @trash_view ? "" : @folder
          op = JSON::Any.new({
            "op"     => JSON::Any.new("add_files"),
            "folder" => JSON::Any.new(target_folder),
            "files"  => JSON::Any.new(paths.map { |path| JSON::Any.new(path) }),
          })
          begin
            context.asset_operations.apply([op], label: "Import #{paths.size} file#{paths.size == 1 ? "" : "s"}")
            @folder_rev &+= 1
            @state_rev &+= 1
            invalidate_all
          rescue ex : Exception
            report_error(ex)
          end
        end
      end
    end

    private def toggle_view_mode : Nil
      self.grid_view = !@grid_view
    end

    private def refresh_project : Nil
      context.session.try(&.refresh)
      @folder_rev &+= 1
      @state_rev &+= 1
      invalidate_all
    end

    private def set_sort(column : SortBy) : Nil
      if @sort_by == column
        @sort_ascending = !@sort_ascending
      else
        @sort_by = column
        @sort_ascending = true
      end
      @state_rev &+= 1
      invalidate_browser
    end

    private def sort_indicator(column : SortBy) : String
      return "" unless @sort_by == column
      @sort_ascending ? " (asc)" : " (desc)"
    end

    private def truncate_filename(name : String, max_chars : Int32) : String
      return name if name.size <= max_chars
      ext = File.extname(name)
      stem = File.basename(name, ext)
      if !ext.empty? && ext.size < max_chars - 5
        keep = max_chars - ext.size - 3
        "#{stem[0, keep]}...#{ext}"
      else
        "#{name[0, max_chars - 3]}..."
      end
    end

    private def pretty_option(value : String) : String
      value.gsub('_', ' ').split.map(&.capitalize).join(' ')
    end

    private def invalidate_browser : Nil
      @browser_key = nil
    end

    private def invalidate_inspector : Nil
      @inspector_key = nil
    end

    private def invalidate_all : Nil
      @browser_key = nil
      @inspector_key = nil
    end

    # --- Cohesive UI primitives matching Scenes & Code ---

    private def thumbnail_box(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry,
                              size : Float32, *, compact : Bool = false) : Entity
      reference = entry.reference
      thumbnails = context.thumbnails
      well = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        width: L::Length.points(size), height: L::Length.points(size),
        shrink: 0_f32, align: :center, justify: :center), clip: true, rounded_clip: false))
      well << U::Semantics.new(:image, "#{reference} thumbnail")
      well << U::Bind.apply(-> { thumbnails.texture(database, reference).nil? }, -> { thumbnails.revision }) do |node, missing|
        if missing
          node << U::BoxStyle.new(fill: :surface, radius: compact ? 3_f32 : 5_f32,
            border: compact ? nil : U::Border.new(1_f32, :border))
        else
          node << U::BoxStyle.new(radius: compact ? 3_f32 : 5_f32)
        end
      end

      icon_sz = compact ? 13_f32 : 28_f32
      icon_spec = Garnet::CodeEditor::FileIcons.for_asset_kind(entry.kind, entry.path)
      badge = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        width: L::Length.points(icon_sz), height: L::Length.points(icon_sz), shrink: 0_f32),
        clip: false, rounded_clip: false))
      badge << U::Icon.new(icon_spec.path, icon_spec.color)
      badge << U::Bind.apply(-> { thumbnails.texture(database, reference).nil? }, -> { thumbnails.revision }) do |node, missing|
        node << node[U::Style].with_display(missing)
      end
      well << badge

      well << U::ContentPaint.new do |canvas, width, height|
        if texture = thumbnails.texture(database, reference)
          scale = {width / texture.width, height / texture.height}.min
          drawn_w, drawn_h = texture.width * scale, texture.height * scale
          canvas.save do
            canvas.translate((width - drawn_w) / 2, (height - drawn_h) / 2)
            canvas.draw_image(G::TextureRegion.new(texture), drawn_w, drawn_h)
          end
          AudioThumbnail.paint_badge(canvas, width, height, entry.kind, entry.path) unless compact
        end
      end
      well
    end

    private def kind_label(kind : String) : String
      case kind
      when "soundpatch" then "Sound patch"
      when "sfxbank"    then "SFX Bank"
      when "voice"      then "Dialogue"
      else                   kind.capitalize
      end
    end

    private def empty_state(title : String, subtitle : String) : Entity
      box = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        grow: 1_f32, padding: 24_f32, gap: 4_f32, align: :center, justify: :center)))
      box << make_label(title, size: 14_f32)
      box << make_label(subtitle, muted: true, size: 12_f32)
      box
    end

    private def make_section : Entity
      panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 8_f32, gap: 6_f32, shrink: 0_f32)))
      panel << U::BoxStyle.new(fill: :background, radius: 5_f32, border: U::Border.new(1_f32, :border))
      panel
    end

    private def make_inline : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center, padding: 2_f32, gap: 6_f32, shrink: 0_f32)))
    end

    private def make_tool_group : Entity
      group = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center, padding: 2_f32, gap: 2_f32, shrink: 0_f32)))
      group << U::BoxStyle.new(fill: :background, radius: 5_f32, border: U::Border.new(1_f32, :border))
      group
    end

    private def make_spacer : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32))))
    end

    private def make_label(text : String, *, muted : Bool = false, size : Float32 = 13_f32) : Entity
      color = THEME.color(muted ? :muted : :foreground)
      U::Widgets.label(U::Label.new(text, context.font, size, color),
        U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32), clip: true, rounded_clip: false))
    end

    private def make_button(text : String, *, variant : Symbol = :command, marked : Bool = false,
                            test_id : String? = nil, &block : ->) : Entity
      entity = U::Widgets.button(U::Label.new(text, context.font, 12.5_f32, THEME.color(:foreground)),
        U::Style.new(layout: L::Style.new(height: L::Length.points(26_f32), padding: 5_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
      entity << U::Semantics.new(:button, text, test_id: test_id)
      entity << U::CursorHint.new(:hand)
      entity << Button.new
      case variant
      when :primary then entity << Primary.new
      when :quiet   then entity << Quiet.new
      when :danger  then entity << Danger.new
      end
      entity << U::Current.new if marked
      entity[U::Interactive].state.on(:click) { |event| event.defer { block.call; nil } }
      entity
    end

    private def make_disclosure_header(title : String, open : Bool, test_id : String, &block : ->) : Entity
      btn = make_button(title, variant: :quiet, test_id: test_id, &block)
      btn.delete(U::Caption)
      btn << btn[U::Style].with_layout(L::Style.new(direction: :row, align: :center,
        height: L::Length.points(24_f32), padding: 4_f32, gap: 6_f32, shrink: 0_f32))
      icon = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(6_f32), shrink: 0_f32)))
      icon << U::Icon.new(open ? DISCLOSURE_DOWN : DISCLOSURE_RIGHT, :muted)
      btn << icon
      btn << make_label(title, size: 12.5_f32)
      btn
    end

    private def make_search_field(input : U::TextField, name : String, *, test_id : String? = nil) : Entity
      box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, height: L::Length.points(26_f32),
          padding: 3_f32, gap: 2_f32, grow: 1_f32, min_width: L::Length.points(120_f32), shrink: 1_f32),
        clip: true, rounded_clip: false))
      field = U::Widgets.text_field(input, U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          height: L::Length.points(20_f32), padding: 2_f32),
        clip: true, rounded_clip: false))
      field << U::Semantics.new(:text_field, name, test_id: test_id)
      fstate = field[U::Interactive].state
      box << U::Bind.apply(-> { fstate.focused? }, -> { fstate.revision }) do |node, focused|
        node << U::BoxStyle.new(fill: :background, radius: 4_f32,
          border: U::Border.new(1_f32, focused ? :primary : :border))
      end
      box << field

      clear_btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(width: L::Length.points(18_f32), height: L::Length.points(18_f32),
          align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      clear_btn << U::CursorHint.new(:hand)
      clear_btn << U::Semantics.new(:button, "Clear search", test_id: "assets-search-clear")
      icon = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(8_f32), shrink: 0_f32)))
      icon << U::Icon.new(Garnet::CodeEditor::FileIcons::CLEAR_X, :muted)
      clear_btn << icon
      cstate = clear_btn[U::Interactive].state
      clear_btn << U::Bind.apply(-> { {!input.buffer.text.empty?, cstate.hovered?} }) do |node, (visible, hovered)|
        node << node[U::Style].with_display(visible)
        node << U::BoxStyle.new(fill: hovered ? :surface : nil, radius: 3_f32)
      end
      cstate.on(:click) do |event|
        event.defer do
          self.search = ""
          nil
        end
      end
      box << clear_btn
      box
    end

    private def make_field(input : U::TextField, name : String, *, test_id : String? = nil,
                           grow : Float32 = 1_f32, width : Float32? = nil) : Entity
      layout = if w = width
                 L::Style.new(width: L::Length.points(w), height: L::Length.points(26_f32), padding: 4_f32, shrink: 0_f32)
               else
                 L::Style.new(height: L::Length.points(26_f32), padding: 4_f32, grow: grow,
                   min_width: L::Length.points(120_f32), shrink: 1_f32)
               end
      entity = U::Widgets.text_field(input, U::Style.new(layout: layout, background: THEME.color(:background), rounded_clip: false))
      entity << U::Semantics.new(:text_field, name, test_id: test_id)
      interaction = entity[U::Interactive].state
      entity << U::Bind.apply(-> { interaction.focused? }, -> { interaction.revision }) do |node, focused|
        node << U::BoxStyle.new(fill: :background, radius: 4_f32,
          border: U::Border.new(1_f32, focused ? :primary : :border))
      end
      entity
    end

    private def make_menu_action(title : String, &block : ->) : U::MenuAction
      U::MenuAction.new(U::Label.new(title, context.font, 12.5_f32), -> { block.call; nil })
    end

    private def make_dropdown(caption : String, name : String, test_id : String,
                              actions : Array(U::MenuAction), menus : Array(Entity),
                              *, icon : Garnet::Vector::Path = DISCLOSURE_DOWN) : Entity
      anchor = make_button(caption, test_id: test_id) { }
      anchor.delete(U::Caption)
      anchor << anchor[U::Style].with_layout(L::Style.new(direction: :row, align: :center,
        height: L::Length.points(26_f32), padding: 5_f32, gap: 5_f32, shrink: 0_f32))
      anchor << make_label(caption, size: 12_f32)
      chevron = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(5_f32), shrink: 0_f32)))
      chevron << U::Icon.new(icon, :muted)
      anchor << chevron
      anchor << U::Semantics.new(:combo_box, name, test_id: test_id)
      menus << U::Widgets.dropdown_menu(context.workspace.view.entity, anchor, actions, width: 170_f32)
      anchor
    end

    private def clear_menus(menus : Array(Entity)) : Nil
      menus.each { |menu| menu.kill! unless menu.dead? }
      menus.clear
    end
  end
end

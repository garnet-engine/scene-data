module Garnet::Editor
  class MaterialsMode
    private MATERIAL_PANELS = [:library, :workbench, :preview, :inspector]
    @docks : U::DockLayout?
    @pending_layout : JSON::Any?
    @previous_layout : U::DockState?

    private def register_layout_commands(commands)
      commands.register("materials.reset_layout", "Reset Materials Layout", category: "Materials", mode: "materials") { arrange_panels(default_panels) }
      commands.register("materials.stack_panels", "Stack Material Panels as Tabs", category: "Materials", mode: "materials") do
        arrange_panels(U::DockStackState.new(MATERIAL_PANELS, :workbench))
      end
      commands.register("materials.previous_layout", "Restore Previous Materials Layout", category: "Materials", mode: "materials",
        enabled: -> { !!@previous_layout }) { @previous_layout.try { |state| arrange_panels(state) } }
      MATERIAL_PANELS.each do |id|
        commands.register("materials.show_#{id}", "Show Material #{id.to_s.capitalize}", category: "Materials", mode: "materials") { @docks.try(&.select(id)) }
      end
      commands.register("materials.compare_side_by_side", "Compare Material Side by Side with Base", category: "Materials", mode: "materials",
        enabled: -> { @open_kind == D::MaterialAssets::KIND && !@instance_base.nil? }) { toggle_comparison }
    end

    private def default_panels
      library, workbench, preview, inspector = MATERIAL_PANELS.map { |id| U::DockStackState.new([id], id) }
      right = U::DockSplitState.new(preview, inspector, 0.36_f32, vertical: true)
      U::DockSplitState.new(library, U::DockSplitState.new(workbench, right, 0.65_f32), 0.19_f32)
    end

    private def arrange_panels(state)
      docks = @docks || return
      previous = docks.snapshot
      return if context.workspace.dock_json(previous) == context.workspace.dock_json(state)
      docks.restore(state)
      @previous_layout = previous
    end

    def layout_state : JSON::Any?
      @docks.try { |docks| context.workspace.dock_json(docks.snapshot) } || @pending_layout
    end

    def layout_signature : UInt64
      @docks.try(&.layout_signature) || 0_u64
    end

    def restore_layout_state(state : JSON::Any) : Nil
      if docks = @docks
        docks.restore(context.workspace.read_dock(state, ids: MATERIAL_PANELS))
        @pending_layout = nil
        @previous_layout = nil
      else
        @pending_layout = state
      end
    rescue error
      @pending_layout = nil
      context.report(error)
    end

    private def build_root : Entity
      library = make_scroll(172_f32)
      @assets_panel = library
      center = U.build(context.font) do |gui|
        gui.column(grow: 1, min_width: 280, min_height: 0, basis: 0) do
          @center_panel = gui.column(grow: 1, min_width: 0, min_height: 0, basis: 0, padding: 6, gap: 4) { }
          @generated_panel = gui.column(shrink: 0, min_width: 0) { }
        end
      end
      preview = make_scroll(200_f32)
      preview << U::Semantics.new(:scroll_view, "Material preview", test_id: "materials-preview-panel")
      @preview_panel = preview
      inspector = make_scroll(248_f32)
      @inspector_panel = inspector
      panels = [
        U::DockPanel.new(:library, U::Label.new("Library", context.font, 14_f32), library),
        U::DockPanel.new(:workbench, U::Label.new("Workbench", context.font, 14_f32), center),
        U::DockPanel.new(:preview, U::Label.new("Preview", context.font, 14_f32), preview),
        U::DockPanel.new(:inspector, U::Label.new("Inspector", context.font, 14_f32), inspector),
      ]
      docks = U::DockLayout.new(panels, underlined_tabs: true,
        collapsible_panels: [:library, :preview, :inspector], hide_collapsed_sidebars: true)
      docks.restore(default_panels)
      @docks = docks
      @pending_layout.try { |state| restore_layout_state(state) }
      U.build(context.font) do |gui|
        gui.column(grow: 1, min_width: 0, min_height: 0, basis: 0) do
          gui.add(docks.entity)
          @bottom_panel = gui.column(shrink: 0, padding: 6, gap: 4,
            box: U::BoxStyle.new(fill: :surface, top: U::Border.new(1_f32, :border))) { }
        end
      end
    end
  end
end

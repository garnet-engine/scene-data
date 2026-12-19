module Garnet::Editor
  class Workspace
    @keymap_path : String?

    # Validate the whole prospective keymap before replacing either copy.
    def bind_shortcut(id : String, keys : Array(String)?) : Nil
      raise ArgumentError.new("Unknown command #{id}") unless @commands[id]?
      overrides = @keymap.overrides.dup
      if keys
        overrides[id] = keys
      else
        overrides.delete(id)
      end
      candidate = Keymap.new(@commands, overrides)
      candidate.keys(id).each do |chord|
        key = chord.split('+').last
        unless Input::Key.values.any? { |code| !code.unknown? && code.to_s.downcase == key }
          raise ArgumentError.new("Unknown key #{key}")
        end
      end
      candidate.conflicts.each do |chord, ids|
        next unless ids.includes?(id)
        raise ArgumentError.new("#{Chord.display(chord)} already runs #{@commands[(ids - [id]).first].title}")
      end
      if file = @keymap_path
        Dir.mkdir_p(File.dirname(file))
        Garnet::Editor.write_atomic(file) { |io| io.puts({bindings: candidate.overrides}.to_pretty_json) }
      end
      @keymap = candidate
    end
  end

  class AnimationMode
    private PANEL_IDS = [:animations, :parameters, :timeline, :inspector, :stage, :events]
    @pending_layout : JSON::Any?
    @initial_layout : U::DockState?
    @workflow = false
    @layout_name = "My layout"
    @animation_error : String?
    @animation_menu : Entity?
    @menu_anchor : Entity?

    private def shortcut_hint(id, text)
      key = context.workspace.keymap.keys("animation.#{id}").first?
      key ? "#{text}  ·  #{Chord.display(key)}" : text
    end

    def layout_state : JSON::Any?
      @docks.try { |docks| context.workspace.dock_json(docks.snapshot) } || @pending_layout
    end

    def layout_signature : UInt64
      @docks.try(&.layout_signature) || 0_u64
    end

    def restore_layout_state(state : JSON::Any) : Nil
      if docks = @docks
        docks.restore(context.workspace.read_dock(state, ids: PANEL_IDS))
        @pending_layout = nil
      else
        @pending_layout = state
      end
    rescue error : Exception
      @pending_layout = nil
      animation_error(error)
    end

    private def layouts
      context.setting("animation", "layouts").try(&.as_h?).try(&.dup) || {} of String => JSON::Any
    end

    def save_preset(name : String)
      state = layout_state || return
      raise ArgumentError.new("Enter a layout name") if name.strip.empty?
      saved = layouts
      saved[name.strip] = state
      context.settings["animation", "layouts"] = JSON::Any.new(saved)
      @ui_revision &+= 1
    rescue error : Exception
      animation_error(error)
    end

    def load_preset(name : String)
      restore_layout_state(layouts[name])
      @layout_name = name
      @workflow = false
      @ui_revision &+= 1
    rescue error : Exception
      animation_error(error)
    end

    private def animation_error(error : Exception)
      @animation_error = error.message || "Animation edit failed"
      @ui_revision &+= 1
      context.report(error)
    end

    private def toggle_workflow
      @workflow = !@workflow
      select_panel(:inspector)
      @ui_revision &+= 1
    end

    private def workflow_panel(scroll, font, cb)
      scroll << UIHelp.action_button(font, "‹ Inspector", variant: :quiet) { toggle_workflow }
      scroll << UIHelp.section_card(font, "Workspace layouts", cb) do |card|
        line = UIHelp.row
        line << UIHelp.input_field(font, @layout_name, width: 130_f32) { |name| @layout_name = name }
        line << UIHelp.action_button(font, "Save") { save_preset(@layout_name) }
        card << line
        layouts.each_key do |name|
          line = UIHelp.row
          line << UIHelp.action_button(font, name, variant: :quiet) { load_preset(name) }
          line << UIHelp.icon_button(Icons::CLOSE_X, "Remove #{name}", size: 20_f32) do
            saved = layouts
            saved.delete(name)
            context.settings["animation", "layouts"] = JSON::Any.new(saved)
            @ui_revision &+= 1
          end
          card << line
        end
        card << UIHelp.action_button(font, "Restore default layout") do
          @initial_layout.try { |state| @docks.try(&.restore(state)) }
          @ui_revision &+= 1
        end
      end
      scroll << UIHelp.section_card(font, "Keyboard shortcuts", cb) do |card|
        card << UIHelp.text_label(font, "Enter to apply · clear to unbind", muted: true)
        entries = context.commands.select(&.mode.==("animation"))
        entries.sort_by! { |entry| {entry.keys.empty? ? 1 : 0, entry.title} }
        UIHelp.inspector_page(card, font, "commands", entries, cb, &.title).each do |entry|
          card << UIHelp.text_label(font, entry.title.lchop("Animation: "))
          line = UIHelp.row
          value = context.workspace.keymap.keys(entry.id).join(", ")
          line << UIHelp.input_field(font, value, width: 150_f32, placeholder: "e.g. Shift+K", test_id: "binding-#{entry.id}") do |text|
            change_keys(entry.id, text.split(',').map(&.strip).reject(&.empty?))
          end
          line << UIHelp.action_button(font, "Reset", variant: :quiet) { change_keys(entry.id, nil) }
          card << line
        end
      end
    end

    private def change_keys(id, keys)
      context.workspace.bind_shortcut(id, keys)
      @animation_error = nil
      @ui_revision &+= 1
    rescue error : Exception
      animation_error(error)
    end

    private def menu_item(label, &run : ->)
      U::MenuAction.new(U::Label.new(label, context.font, 12.5_f32), run)
    end

    private def show_actions(anchor, actions)
      @animation_menu.try { |old| old.kill! unless old.dead? }
      menu = U::Widgets.menu(context.workspace.view.entity, anchor, actions, width: 205_f32)
      menu << U::Shown.new(true)
      @animation_menu = menu
    end

    private def asset_menu(item, ref, clip)
      item[U::Interactive].state.on(:context_menu) do |event|
        event.prevent_default
        event.defer do
          actions = [menu_item("Open") { open_asset(ref) }]
          if clip && active_clip_doc && ref != @active_reference
            actions << menu_item("Compare with active clip") { compare_asset(ref) }
          end
          actions << menu_item("Show dependencies") do
            if open_asset(ref) && (session = context.session)
              @workflow = false
              @audit = AnimationAudit.new(session)
              select_panel(:inspector)
              @ui_revision &+= 1
            end
          end
          show_actions(item, actions)
          nil
        end
      end
    end

    private def timeline_menu(widget)
      widget.on_context_menu = ->(_entity : Entity, x : Float32, y : Float32) do
        @menu_anchor.try { |old| old.kill! unless old.dead? }
        point = U::Widgets.panel(U::Style.new(layout: L::Style.new(absolute: true, x: x, y: y,
          width: L::Length.points(1_f32), height: L::Length.points(1_f32))))
        @menu_anchor = U::Widgets.portal(context.workspace.view.entity, point)
        actions = [menu_item(shortcut_hint("key_pose", "Key current pose")) { key_current_pose }]
        unless @timeline_selection.empty?
          actions << menu_item("Frame selected keys") do
            @curve_editor.try(&.frame_selection) if @clip_sub_view.curves?
            @timeline_view.try(&.focus_selection) if @clip_sub_view.dopesheet?
          end
          if @timeline_selection.ids.all? { |id| @timeline_doc.try(&.item?(id)).try(&.kind.key?) }
            [A::CurveInterpolation::Constant, A::CurveInterpolation::Linear, A::CurveInterpolation::Bezier].each do |mode|
              actions << menu_item("Selection · #{mode}") { @curve_editor.try(&.apply_interpolation(mode)) }
            end
          end
          actions << menu_item("Delete selection") do
            @timeline_doc.try { |doc| handle_timeline_edit(TL::Edits.remove(doc, @timeline_selection.ids)) }
          end
        end
        show_actions(point, actions)
        nil
      end
    end
  end
end

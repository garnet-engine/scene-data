require "spec"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./workspace"

# An editor plugin bundle compiled into this editor build: a mode with its
# own plugin kind, a Scenes plugin and a command plugin.
module ModesFixture
  alias E = Garnet::Editor
  alias U = Garnet::UI

  @[E::Mode(id: "sprites", title: "Sprites", order: 30)]
  class SpritesMode < E::EditorMode
    getter activations = 0
    getter imports = [] of String
    @view = U::Widgets.panel(U::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32, padding: 12_f32)))

    def setup : Nil
      context.commands.register("sprites.import", "Import Sprite", category: "Sprites", keys: ["i"], mode: "sprites") do
        context.plugins.plugins(SpriteImporter).each { |importer| @imports << importer.format }
      end
      heading = U::Widgets.label(U::Label.new("Sprite sheets", context.font, 16_f32))
      heading << U::Semantics.new(:text, "Sprite sheets", test_id: "sprites-view")
      @view << heading
    end

    def view : Garnet::Entity
      @view
    end

    def activated : Nil
      @activations += 1
    end
  end

  @[E::PluginKind(mode: "sprites")]
  abstract class SpriteImporter < E::EditorPlugin
    abstract def format : String
  end

  @[E::Plugin(id: "fixture.aseprite")]
  class AsepriteImporter < SpriteImporter
    def format : String
      "aseprite"
    end
  end

  @[E::Plugin(id: "fixture.scenes")]
  class FixtureScenesPlugin < E::ScenesPlugin
    class_getter pings = 0

    def configure(extensions : E::Extensions) : Nil
      extensions.dock_panel(:fixture, "Fixture") { |_document| U::Widgets.panel }
      extensions.command("fixture.ping") { |_document| @@pings += 1 }
    end
  end

  @[E::Plugin(id: "fixture.commands")]
  class FixtureCommands < E::CommandPlugin
    class_getter greetings = [] of String

    def register(commands : E::Commands, context : E::ModeContext) : Nil
      commands.register("fixture.greet", "Greet", category: "Fixture", keys: ["mod+shift+g"]) do
        @@greetings << context.font.class.name
      end
    end
  end

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end
end

private def mode_editor(keymap_path : String? = nil) : WorkshopEditor
  WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ModesFixture.font, "workshop-unused.json", keymap_path: keymap_path)
end

it "lists every mode of the build in the top bar and switches to a plugin mode's view" do
  editor = mode_editor
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  switcher = frame.accessibility.select { |node| node.test_id.try(&.starts_with?("mode:")) }
  switcher.map(&.test_id).should eq(["mode:scenes", "mode:assets", "mode:materials", "mode:animation", "mode:ui", "mode:code", "mode:profiler", "mode:sprites"])
  frame.find(test_id: "sprites-view").should be_empty
  frame.find(role: :tab, label: "Fixture").size.should eq(1)

  router.present(frame)
  router.activate(frame.find(test_id: "mode:sprites").first).should be_true
  editor.mode.should eq("sprites")
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(test_id: "sprites-view").size.should eq(1)
  frame.find(role: :tab, label: "Hierarchy").should be_empty
  frame.find(test_id: "code-editor-surface").should be_empty
  editor.plugins.mode("sprites").mode.as(ModesFixture::SpritesMode).activations.should eq(1)

  editor.set_mode("scenes")
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(test_id: "sprites-view").should be_empty
  frame.find(role: :tab, label: "Hierarchy").size.should eq(1)
  expect_raises(ArgumentError, /No editor mode nonexistent/) { editor.set_mode("nonexistent") }
ensure
  router.try &.close
  editor.try &.close
end

it "runs shortcuts only in their mode and gives modes their plugins" do
  editor = mode_editor
  grid = editor.viewport.show_grid?
  editor.dispatch_shortcut("g").should be_true
  editor.viewport.show_grid?.should eq(!grid)
  editor.dispatch_shortcut("i").should be_false

  editor.set_mode("sprites")
  editor.dispatch_shortcut("g").should be_false
  editor.viewport.show_grid?.should eq(!grid)
  editor.dispatch_shortcut("i").should be_true
  editor.plugins.mode("sprites").mode.as(ModesFixture::SpritesMode).imports.should eq(["aseprite"])

  # Global commands work in every mode: plugin commands, mode switching and Extensions commands.
  editor.dispatch_shortcut("mod+shift+g").should be_true
  ModesFixture::FixtureCommands.greetings.size.should eq(1)
  editor.run_command("workspace.mode.code").should be_true
  editor.mode.should eq("code")
  editor.run_command("project.fixture.ping").should be_true
  ModesFixture::FixtureScenesPlugin.pings.should eq(1)
  editor.run_command("scene.toggle_grid").should be_false
ensure
  editor.try &.close
end

it "opens a command palette of the commands available in the active mode" do
  editor = mode_editor
  router = Garnet::UI::Router.new
  editor.dispatch_shortcut("mod+shift+p").should be_true
  editor.command_palette_open?.should be_true
  frame = editor.frame(1260_f32, 820_f32)
  # The list scrolls, so search for the command as a user would.
  search = frame.accessibility.find! { |node| node.role.text_field? && node.label == "Search commands" }
  search.entity[Garnet::UI::Editable].field.buffer.replace_all("grid")
  frame = editor.frame(1260_f32, 820_f32)
  items = frame.accessibility.select(&.role.menu_item?).compact_map(&.label)
  items.any?(&.starts_with?("View: Toggle Grid")).should be_true
  items.any?(&.starts_with?("Sprites: Import Sprite")).should be_false
  grid = editor.viewport.show_grid?
  router.present(frame)
  toggle = frame.accessibility.find! { |node| node.role.menu_item? && node.label.try(&.starts_with?("View: Toggle Grid")) }
  toggle_label = toggle.label || fail "The palette item has no label"
  router.activate(frame.find(label: toggle_label).first).should be_true
  editor.viewport.show_grid?.should eq(!grid)
  editor.command_palette_open?.should be_false

  editor.set_mode("sprites")
  editor.open_command_palette
  frame = editor.frame(1260_f32, 820_f32)
  search = frame.accessibility.find! { |node| node.role.text_field? && node.label == "Search commands" }
  search.entity[Garnet::UI::Editable].field.buffer.replace_all("sprite")
  frame = editor.frame(1260_f32, 820_f32)
  items = frame.accessibility.select(&.role.menu_item?).compact_map(&.label)
  items.any?(&.starts_with?("Sprites: Import Sprite")).should be_true
  search.entity[Garnet::UI::Editable].field.buffer.replace_all("grid")
  frame = editor.frame(1260_f32, 820_f32)
  items = frame.accessibility.select(&.role.menu_item?).compact_map(&.label)
  items.any?(&.starts_with?("View: Toggle Grid")).should be_false
ensure
  router.try &.close
  editor.try &.close
end

it "applies a user keymap over the default shortcuts" do
  dir = File.tempname("garnet-modes-keymap")
  Dir.mkdir_p(dir)
  path = File.join(dir, "keymap.json")
  File.write(path, %({"bindings": {"scene.toggle_grid": ["h"], "plugin.missing": ["mod+j"]}}))
  editor = mode_editor(path)
  grid = editor.viewport.show_grid?
  editor.dispatch_shortcut("g").should be_false
  editor.dispatch_shortcut("h").should be_true
  editor.viewport.show_grid?.should eq(!grid)
  editor.keymap.unknown.should eq(["plugin.missing"])
ensure
  editor.try &.close
  FileUtils.rm_rf(dir) if dir
end

it "shows plugin log entries and structured errors in the console" do
  editor = mode_editor
  ::Log.new("game.waypoints", editor.log_buffer, :info).info { "Baked 12 waypoints" }
  editor.report(Garnet::SceneData::Error.new("Rotor too wide", code: "out_of_range", path: "rotor.width"), "rotor")
  editor.docks.select(:console)
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(label: "game.waypoints: Baked 12 waypoints").size.should eq(1)
  frame.find(test_id: "diagnostic").size.should eq(1)
  # Other plugin fixtures may log errors too, so find this one by message.
  reported = editor.log_buffer.entries(minimum: :error).find { |entry| entry.message == "Rotor too wide" } || fail "The reported error wasn't logged"
  {reported.entity, reported.error.try(&.code)}.should eq({"rotor", "out_of_range"})
  editor.console_messages.should contain("Rotor too wide")
ensure
  editor.try &.close
end

it "pins the workbench sidebar toggle after More even when other toolbar actions wrap" do
  editor = mode_editor
  router = Garnet::UI::Router.new
  editor.install_sidebar(Garnet::UI::Widgets.panel, poll: -> { nil }, close: -> { nil })
  contributions = editor.mode_context.contributions
  editor.mode_context.commands.register("fixture.toggle_sidebar", "Toggle sidebar", keys: ["mod+shift+a"]) { editor.show_sidebar(!editor.sidebar_open?) }
  expect_raises(ArgumentError, /must be global/) { contributions.toolbar_item("fixture.toggle_sidebar", "Activity", mode: "code", sidebar: true) }
  contributions.toolbar_item("fixture.toggle_sidebar", "Activity", sidebar: true)
  expect_raises(ArgumentError, /already installed/) { contributions.toolbar_item("fixture.greet", "Another", sidebar: true) }
  contributions.menu_item(:workspace, "fixture.toggle_sidebar")
  contributions.toolbar_item("fixture.greet", "Greet")
  editor.refresh_toolbar
  [1440_f32, 780_f32].each do |width|
    frame = editor.frame(width, 820_f32)
    toggle = frame.find(test_id: "toolbar:fixture.toggle_sidebar").first
    toggle[Garnet::UI::Semantics].label.should eq("Expand Activity")
    standard = Garnet::UI::Widgets.sidebar_toggle(:right, "Inspector", collapsed: true)
    toggle[Garnet::UI::Icon].should eq(standard[Garnet::UI::Icon])
    box = frame.accessibility.find! { |item| item.entity == toggle }.bounds
    (box.x + box.width).should be_close(width - 6_f32, 1_f32)
    box.y.should be_close(frame.accessibility.find!(&.test_id.==("save")).bounds.y, 2_f32)
    more = frame.accessibility.find!(&.test_id.==("workspace-actions")).bounds
    (more.x + more.width).should be <= box.x
    router.present(frame)
    router.move(box.x + box.width / 2, box.y + box.height / 2)
    hint = editor.frame(width, 820_f32, delta: 400.milliseconds)
    tooltip = hint.accessibility.find!(&.role.tooltip?)
    tooltip.label.should eq("Activity   #{Garnet::Editor::Chord.display("mod+shift+a", symbols: false)}")
    (tooltip.bounds.x + tooltip.bounds.width).should be <= width + 1_f32
    router.present(hint)
    router.down
    router.up
    editor.sidebar_open?.should be_true
    frame = editor.frame(width, 820_f32)
    toggle = frame.find(test_id: "toolbar:fixture.toggle_sidebar").first
    toggle[Garnet::UI::Semantics].label.should eq("Collapse Activity")
    Garnet::UI::Widgets.update_sidebar_toggle(standard, :right, "Inspector", collapsed: false)
    toggle[Garnet::UI::Icon].should eq(standard[Garnet::UI::Icon])
    router.move(1_f32, 1_f32)
    editor.show_sidebar(false)
  end
ensure
  router.try &.close
  editor.try &.close
end

it "keeps a plugin's sidebar icons in sync with the accessible action across toolbar rebuilds" do
  editor = mode_editor
  icons = {
    open:   Garnet::UI::Icon.new(Garnet::Vector::Path.circle(5, 5, 5), :primary),
    closed: Garnet::UI::Icon.new(Garnet::Vector::Path.rect(0, 0, 10, 10), :muted),
  }
  editor.install_sidebar(Garnet::UI::Widgets.panel, poll: -> { nil }, close: -> { nil }, toggle_icons: icons)
  editor.mode_context.commands.register("fixture.toggle_notes", "Notes") { editor.show_sidebar(!editor.sidebar_open?) }
  editor.mode_context.contributions.toolbar_item("fixture.toggle_notes", "Notes", sidebar: true)
  editor.refresh_toolbar
  [false, true, false].each do |open|
    editor.show_sidebar(open)
    editor.refresh_toolbar if open
    toggle = editor.frame(950_f32, 560_f32).find(test_id: "toolbar:fixture.toggle_notes").first
    toggle[Garnet::UI::Icon].should eq(open ? icons[:open] : icons[:closed])
    toggle[Garnet::UI::Semantics].label.should eq(open ? "Collapse Notes" : "Expand Notes")
  end
ensure
  editor.try &.close
end

it "keeps toolbar shortcuts and focused composer input out of running Preview" do
  editor = mode_editor
  router = Garnet::UI::Router.new
  field = Garnet::UI::TextField.new("", ModesFixture.font, multiline: true)
  node = Garnet::UI::Widgets.text_field(field)
  editor.install_sidebar(node, poll: -> { nil }, close: -> { nil })
  editor.mode_context.commands.register("fixture.toggle_agent", "Agent", keys: ["mod+shift+a"]) do
    editor.show_sidebar(!editor.sidebar_open?)
    node << Garnet::UI::RequestFocus.new if editor.sidebar_open?
  end
  editor.mode_context.contributions.toolbar_item("fixture.toggle_agent", "Agent", sidebar: true)
  editor.play
  router.present(editor.frame(1440_f32, 900_f32))
  editor.sync_preview_input(router, focused: true).should be_true
  devices = editor.viewport.game_input_devices.should_not be_nil
  editor.viewport.forward_key(:w, :press)
  editor.viewport.advance(16.milliseconds)
  devices.keyboard.held?(:w).should be_true
  editor.dispatch_toolbar_shortcut("mod+shift+a", router).should be_true
  editor.dispatch_toolbar_shortcut("mod+shift+a", router, repeat: true).should be_true
  editor.sidebar_open?.should be_true
  router.present(editor.frame(1440_f32, 900_f32))
  editor.sync_preview_input(router, focused: true).should be_false
  editor.viewport.advance(16.milliseconds)
  devices.keyboard.held?(:w).should be_false
  router.text_input("Where is Koa?").should be_true
  field.buffer.text.should eq("Where is Koa?")
  editor.dispatch_toolbar_shortcut("mod+a", router).should be_false
  editor.dispatch_toolbar_shortcut("mod+shift+g", router).should be_false
  editor.dispatch_toolbar_shortcut("mod+shift+a", router).should be_true
  router.present(editor.frame(1440_f32, 900_f32))
  editor.sync_preview_input(router, focused: true).should be_true
  editor.viewport.forward_key(:w, :press)
  editor.viewport.forward_text('b')
  editor.viewport.advance(16.milliseconds)
  devices.keyboard.held?(:w).should be_true
  devices.text.should eq("b")
  editor.sync_preview_input(router, focused: false).should be_false
  editor.sync_preview_input(router, focused: true).should be_true
  editor.viewport.forward_key(:s, :press)
  editor.viewport.advance(16.milliseconds)
  devices.keyboard.held?(:w).should be_false
  devices.keyboard.held?(:s).should be_true
  editor.set_mode("code")
  editor.sync_preview_input(router, focused: true).should be_false
  editor.dispatch_toolbar_shortcut("mod+shift+a", router).should be_true
  editor.sidebar_open?.should be_true
  editor.open_command_palette
  router.present(editor.frame(1440_f32, 900_f32))
  router.modal?.should be_true
  editor.dispatch_toolbar_shortcut("mod+shift+a", router).should be_false
ensure
  router.try &.close
  editor.try &.close
end

it "idles with the sidebar composer focused and wakes for typing or a draft change" do
  editor = mode_editor
  router = Garnet::UI::Router.new
  field = Garnet::UI::TextField.new("", ModesFixture.font, multiline: true)
  node = Garnet::UI::Widgets.text_field(field)
  node << Garnet::UI::RequestFocus.new
  editor.install_sidebar(node, poll: -> { nil }, close: -> { nil })
  editor.show_sidebar(true)
  frame = editor.frame(1440_f32, 900_f32)
  initial = editor.idle_state_key(router)
  router.present(frame)
  router.editing_text?.should be_true
  editor.idle_state_key(router).should_not eq(initial)
  3.times { router.present(editor.frame(1440_f32, 900_f32)) }
  idle = editor.idle_state_key(router)
  idle.should_not be_nil
  3.times do
    editor.poll_idle
    editor.idle_state_key(router).should eq(idle)
  end
  router.text_input("Find the boat").should be_true
  typed = editor.idle_state_key(router)
  typed.should_not eq(idle)
  field.buffer.replace_all("Review the boat")
  editor.idle_state_key(router).should_not eq(typed)
ensure
  router.try &.close
  editor.try &.close
end

it "keeps a workbench sidebar alongside every mode with its own idle and shutdown lifecycle" do
  polls = 0
  closes = 0
  editor = mode_editor
  begin
    panel = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32)))
    panel << Garnet::Name.new("fixture-sidebar")
    editor.install_sidebar(panel, poll: -> { polls += 1; nil }, close: -> { closes += 1; nil })
    editor.sidebar_open?.should be_false
    frame = editor.frame(1440_f32, 900_f32)
    full = frame.box(editor.docks.entity).width
    editor.show_sidebar(true)
    frame = editor.frame(1440_f32, 900_f32)
    frame.box(editor.docks.entity).width.should be < full
    first = frame.elements.find! { |entry| entry[1] == "fixture-sidebar" }.last
    first.width.should be > 260_f32
    editor.plugins.modes.each do |info|
      editor.set_mode(info.id)
      frame = editor.frame(1440_f32, 900_f32)
      editor.sidebar_open?.should be_true
      frame.elements.find! { |entry| entry[1] == "fixture-sidebar" }.last.should eq(first)
      mode_box = frame.elements.find! { |entry| entry[1] == "mode:#{info.id}" }.last
      (mode_box.x + mode_box.width).should be <= first.x
    end
    editor.set_mode("scenes")
    editor.show_sidebar(false)
    frame = editor.frame(1440_f32, 900_f32)
    frame.box(editor.docks.entity).width.should eq(full)
    before = polls
    editor.poll_idle
    polls.should eq(before + 1)
    editor.close
    closes.should eq(1)
  ensure
    editor.close if closes == 0
  end
end

require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/modes"

# A plugin mode with its own plugin kind, as a plugin bundle would ship it.
module PluginFixture
  alias E = Garnet::Editor

  @[E::Mode(id: "sprites", title: "Sprites", order: 30)]
  class SpritesMode < E::EditorMode
    getter setups = 0

    def setup : Nil
      @setups += 1
      context.commands.register("sprites.import", "Import Sprite", category: "Sprites", mode: "sprites") { }
    end

    def view : Garnet::Entity
      Garnet::UI::Widgets.panel
    end

    def importers : Array(SpriteImporter)
      context.plugins.plugins(SpriteImporter)
    end
  end

  @[E::Mode(id: "audio", title: "Audio")]
  class AudioMode < E::EditorMode
    def view : Garnet::Entity
      Garnet::UI::Widgets.panel
    end
  end

  @[E::PluginKind(mode: "sprites")]
  abstract class SpriteImporter < E::EditorPlugin
    abstract def extensions : Array(String)
  end

  @[E::Plugin(id: "aseprite")]
  class AsepriteImporter < SpriteImporter
    def extensions : Array(String)
      ["aseprite", "ase"]
    end
  end

  # A subclass of a plugin is a plugin of the same kind.
  @[E::Plugin(id: "aseprite-legacy")]
  class LegacyAsepriteImporter < AsepriteImporter
    def extensions : Array(String)
      ["ase1"]
    end
  end

  # A plugin for a mode this editor build doesn't include.
  @[E::PluginKind(mode: "fixture.missing")]
  abstract class TrackEditor < E::EditorPlugin
  end

  @[E::Plugin(id: "curves")]
  class CurveTrack < TrackEditor
  end

  @[E::Plugin(id: "fixture.waypoints")]
  class WaypointTools < E::ScenesPlugin
    def configure(extensions : E::Extensions) : Nil
      extensions.command("fixture.waypoints.add") { |_document| }
    end
  end

  @[E::Plugin(id: "fixture.commands")]
  class FixtureCommands < E::CommandPlugin
    def register(commands : E::Commands, context : E::ModeContext) : Nil
      commands.register("fixture.hello", "Say Hello") { context.log("hello") }
    end
  end

  def self.font : Garnet::Text::FontFamily
    Garnet::Text::FontFamily.new([Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS)).as(Garnet::Text::Font)])
  end
end

describe Garnet::Editor::PluginSet do
  it "discovers annotated modes and plugins at compile time" do
    set = Garnet::Editor::PluginSet.discover
    # A program that also links the workspace discovers its built-in modes too.
    fixture_modes = set.modes.reject(&.id.in?("scenes", "assets", "animation", "ui", "data", "materials", "code", "profiler"))
    fixture_modes.map { |info| {info.id, info.title, info.order} }.should eq([{"sprites", "Sprites", 30}, {"audio", "Audio", 100}])
    set.plugins(PluginFixture::SpriteImporter).map(&.extensions).should eq([["aseprite", "ase"], ["ase1"]])
    set.plugin_infos.map { |info| {info.id, info.kind, info.mode} }.should contain({"aseprite", "PluginFixture::SpriteImporter", "sprites"})
    set.plugin_infos.map { |info| {info.id, info.kind, info.mode} }.should contain({"fixture.commands", "Garnet::Editor::CommandPlugin", nil})
    # Without the Scenes mode its plugins are skipped like the plugin for fixture.missing.
    expected_skipped = set.modes.any?(&.id.==("scenes")) ? ["curves"] : ["curves", "fixture.waypoints"]
    # The built-in asset previewers belong to the Assets mode, which this program lacks.
    expected_skipped.concat(["assets.preview.image", "assets.preview.stage"]) unless set.mode?("assets")
    set.skipped.map(&.id).sort!.should eq(expected_skipped.sort!)
    # Validators belong to the editor itself, so the built-in ones are always in use.
    set.plugin_infos.select(&.kind.==("Garnet::Editor::Validator")).map(&.id).should contain("assets.references")
    set.plugins(PluginFixture::TrackEditor).should be_empty
  end

  it "keeps only the modes and plugins of an editor profile" do
    set = Garnet::Editor::PluginSet.discover
    profile = Garnet::CLI::EditorProfile.new("level", "Level design", ["sprites"], ["aseprite", "fixture.commands"])
    set.restrict(profile).should be(set)
    set.modes.map(&.id).should_not contain("audio")
    set.modes.map(&.id).should contain("sprites")
    set.plugins(PluginFixture::SpriteImporter).map(&.extensions).should eq([["aseprite", "ase"]])
    set.plugin_infos.map(&.id).should_not contain("fixture.waypoints")
    set.excluded.should contain("audio")
    set.excluded.should contain("aseprite-legacy")

    everything = Garnet::Editor::PluginSet.discover
    count = everything.modes.size
    everything.restrict(Garnet::CLI::EditorProfile.new("all", nil, [] of String, [] of String))
    everything.modes.size.should eq(count)
    everything.excluded.should be_empty
  end

  it "gives modes the editor context and their plugins" do
    set = Garnet::Editor::PluginSet.discover
    commands = Garnet::Editor::Commands.new
    logged = [] of String
    context = Garnet::Editor::ModeContext.new(commands, set, Garnet::Editor::Extensions.new, PluginFixture.font,
      log: ->(message : String) { logged << message; nil })
    mode = set.mode("sprites").mode.as(PluginFixture::SpritesMode)
    expect_raises(Exception, /not attached/) { mode.context }
    mode.attach(context)
    mode.setups.should eq(1)
    expect_raises(Exception, /already attached/) { mode.attach(context) }
    commands["sprites.import"].mode.should eq("sprites")
    mode.importers.size.should eq(2)

    set.plugins(Garnet::Editor::CommandPlugin).each(&.register(commands, context))
    commands.run("fixture.hello", nil).should be_true
    logged.should eq(["hello"])
  end

  it "fails the build for plugins and modes missing their annotations" do
    {
      "class Orphan < Garnet::Editor::EditorPlugin; end"                                                             => /Orphan must be annotated with @\[Garnet::Editor::Plugin/,
      "@[Garnet::Editor::Plugin(id: \"x\")]\nclass Kindless < Garnet::Editor::EditorPlugin; end"                     => /Kindless has no plugin kind/,
      "class Untitled < Garnet::Editor::EditorMode\n  def view : Garnet::Entity\n    Garnet::Entity.new\n  end\nend" => /Untitled must be annotated with @\[Garnet::Editor::Mode/,
    }.each do |source, message|
      file = File.tempname("editor-plugin", ".cr")
      File.write(file, "require \"garnet-scene-data/editor/modes\"\n#{source}\nGarnet::Editor::PluginSet.discover\n")
      output = IO::Memory.new
      status = Process.run("crystal", ["build", "--no-codegen", "--no-color", file], output: output, error: output)
      status.success?.should be_false
      output.to_s.should match(message)
    ensure
      File.delete?(file) if file
    end
  end

  it "rejects duplicate modes and plugins" do
    set = Garnet::Editor::PluginSet.new
    set.add_mode("sprites", "Sprites", 1, PluginFixture::AudioMode.new)
    expect_raises(ArgumentError, /Duplicate editor mode sprites/) { set.add_mode("sprites", "Again", 2, PluginFixture::AudioMode.new) }
    set.add_plugin("curves", "PluginFixture::TrackEditor", "animation", PluginFixture::CurveTrack.new)
    expect_raises(ArgumentError, /Duplicate editor plugin curves/) do
      set.add_plugin("curves", "PluginFixture::TrackEditor", "animation", PluginFixture::CurveTrack.new)
    end
    expect_raises(KeyError, /No editor mode code/) { set.mode("code") }
  end
end

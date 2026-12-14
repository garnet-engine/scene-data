require "spec"
require "file_utils"
require "../src/garnet-scene-data/editor/commands"

private alias E = Garnet::Editor

describe Garnet::Editor::Chord do
  it "normalizes modifiers, aliases and case" do
    E::Chord.normalize("Shift+Cmd+P").should eq("mod+shift+p")
    E::Chord.normalize("ctrl+option+s").should eq("mod+alt+s")
    E::Chord.normalize("F2").should eq("f2")
    E::Chord.from("delete", mod: true, shift: true).should eq("mod+shift+delete")
  end

  it "rejects chords without exactly one key" do
    expect_raises(ArgumentError, /needs exactly one key/) { E::Chord.normalize("mod+shift") }
    expect_raises(ArgumentError, /needs exactly one key/) { E::Chord.normalize("a+b") }
    expect_raises(ArgumentError, /Invalid shortcut/) { E::Chord.normalize("mod++") }
  end

  it "displays chords for the platform" do
    {% if flag?(:darwin) %}
      E::Chord.display("mod+shift+p").should eq("⌘⇧P")
      E::Chord.display("mod+shift+a", symbols: false).should eq("Cmd+Shift+A")
      E::Chord.display("f2").should eq("F2")
    {% else %}
      E::Chord.display("mod+shift+p").should eq("Ctrl+Shift+P")
      E::Chord.display("mod+shift+a", symbols: false).should eq("Ctrl+Shift+A")
    {% end %}
  end
end

describe Garnet::Editor::Commands do
  it "registers, lists and runs commands within their mode" do
    commands = E::Commands.new
    runs = [] of String
    grid = true
    commands.register("scene.toggle_grid", "Toggle Grid", category: "View", keys: ["G"], mode: "scenes") { runs << "grid" }
    commands.register("workspace.save", "Save", category: "File", keys: ["mod+s"]) { runs << "save" }
    commands.register("scene.paste", "Paste", category: "Edit", mode: "scenes", enabled: -> { grid }) { runs << "paste" }

    commands["scene.toggle_grid"].keys.should eq(["g"])
    commands["workspace.save"].label.should eq("File: Save")
    commands.available("scenes").map(&.id).should eq(%w[scene.paste workspace.save scene.toggle_grid])
    commands.available("code").map(&.id).should eq(%w[workspace.save])

    commands.run("scene.toggle_grid", "code").should be_false
    commands.run("scene.toggle_grid", "scenes").should be_true
    grid = false
    commands.run("scene.paste", "scenes").should be_false
    runs.should eq(["grid"])
    expect_raises(KeyError, /No editor command missing/) { commands.run("missing", nil) }
  end

  it "refuses duplicate and malformed ids" do
    commands = E::Commands.new
    commands.register("workspace.save", "Save") { }
    expect_raises(ArgumentError, /Duplicate editor command workspace.save/) { commands.register("workspace.save", "Save") { } }
    expect_raises(ArgumentError, /Invalid editor command id/) { commands.register("Bad Id", "Bad") { } }
    expect_raises(ArgumentError, /needs a title/) { commands.register("x.y", "") { } }
  end
end

describe Garnet::Editor::Keymap do
  it "resolves chords, preferring the active mode's command over a global one" do
    commands = E::Commands.new
    runs = [] of String
    commands.register("workspace.find", "Find", keys: ["mod+f"]) { runs << "global" }
    commands.register("code.find", "Find in File", keys: ["mod+f"], mode: "code") { runs << "code" }
    keymap = E::Keymap.new(commands)

    keymap.resolve("Cmd+F", "scenes").try(&.id).should eq("workspace.find")
    keymap.resolve("mod+f", "code").try(&.id).should eq("code.find")
    keymap.dispatch("mod+f", "code").should be_true
    keymap.dispatch("mod+g", "code").should be_false
    runs.should eq(["code"])
    keymap.conflicts.should eq({"mod+f" => ["workspace.find", "code.find"]})
  end

  it "replaces and removes default bindings from a user keymap file" do
    commands = E::Commands.new
    commands.register("workspace.save", "Save", keys: ["mod+s"]) { }
    commands.register("scene.toggle_grid", "Toggle Grid", keys: ["g"], mode: "scenes") { }
    dir = File.tempname("garnet-keymap")
    Dir.mkdir_p(dir)
    path = File.join(dir, "keymap.json")
    File.write(path, %({"bindings": {"workspace.save": ["F12", "mod+s"], "scene.toggle_grid": [], "plugin.only": ["mod+j"]}}))

    keymap = E::Keymap.load(commands, path)
    keymap.keys("workspace.save").should eq(["f12", "mod+s"])
    keymap.resolve("g", "scenes").should be_nil
    keymap.resolve("f12", nil).try(&.id).should eq("workspace.save")
    keymap.unknown.should eq(["plugin.only"])
    E::Keymap.load(commands, File.join(dir, "missing.json")).keys("scene.toggle_grid").should eq(["g"])

    File.write(path, %({"bindings": {"workspace.save": ["mod+"]}}))
    expect_raises(ArgumentError, /Invalid keymap .*keymap.json: Invalid shortcut/) { E::Keymap.load(commands, path) }
    File.write(path, %({"binds": {}}))
    expect_raises(ArgumentError, /unknown keys binds/) { E::Keymap.load(commands, path) }
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "finds the user keymap from the environment" do
    old = {ENV["GARNET_KEYMAP"]?, ENV["XDG_CONFIG_HOME"]?, ENV["APPDATA"]?}
    custom = File.join(Dir.tempdir, "custom.json")
    ENV["GARNET_KEYMAP"] = custom
    E::Keymap.user_path.should eq(custom)
    ENV.delete("GARNET_KEYMAP")
    config = File.join(Dir.tempdir, "config")
    ENV["XDG_CONFIG_HOME"] = config
    E::Keymap.user_path.should eq(File.join(config, "garnet", "keymap.json"))
    ENV.delete("XDG_CONFIG_HOME")
    {% if flag?(:win32) %}
      roaming = File.join(Dir.tempdir, "Roaming")
      ENV["APPDATA"] = roaming
      E::Keymap.user_path.should eq(File.join(roaming, "garnet", "keymap.json"))
    {% else %}
      E::Keymap.user_path.should eq(ENV["HOME"]?.presence.try { |home| File.join(home, ".config", "garnet", "keymap.json") })
    {% end %}
  ensure
    if old
      old[0] ? (ENV["GARNET_KEYMAP"] = old[0]) : ENV.delete("GARNET_KEYMAP")
      old[1] ? (ENV["XDG_CONFIG_HOME"] = old[1]) : ENV.delete("XDG_CONFIG_HOME")
      old[2] ? (ENV["APPDATA"] = old[2]) : ENV.delete("APPDATA")
    end
  end
end

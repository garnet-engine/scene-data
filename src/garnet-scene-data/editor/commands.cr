require "json"

module Garnet::Editor
  # A named editor action: what the toolbar, menus, keyboard shortcuts, the
  # command palette and (through the same ids) scripts and agents invoke.
  #
  # *mode* scopes a command to one editor mode (`"scenes"`, `"code"` or a
  # plugin mode's id): it is only available, and its shortcuts only fire,
  # while that mode is active. *keys* are its default shortcuts (see
  # `Chord`), which a user keymap can replace.
  #
  # ```
  # commands.register("scene.toggle_grid", "Toggle Grid", category: "View", keys: ["g"], mode: "scenes") do
  #   viewport.show_grid = !viewport.show_grid?
  # end
  # ```
  class Command
    getter id : String
    getter title : String
    getter category : String
    getter keys : Array(String)
    getter mode : String?

    def initialize(@id : String, @title : String, *, @category : String = "General", keys : Enumerable(String) = [] of String,
                   @mode : String? = nil, @enabled : Proc(Bool)? = nil, &@run : ->)
      raise ArgumentError.new("Invalid editor command id #{@id.inspect}") unless Command.valid_id?(@id)
      raise ArgumentError.new("Editor command #{@id} needs a title") if @title.empty?
      @keys = keys.map { |key| Chord.normalize(key) }.uniq!
    end

    # Command ids are dotted lowercase words, such as `scene.delete_node`.
    def self.valid_id?(id : String) : Bool
      return false if id.empty? || id.starts_with?('.') || id.ends_with?('.') || id.includes?("..")
      id.each_char.all? { |char| char.ascii_lowercase? || char.ascii_number? || char == '_' || char == '.' || char == '-' }
    end

    # Whether the command can run now (ignoring its mode).
    def enabled? : Bool
      @enabled.try(&.call) != false
    end

    # Whether the command can run while *mode* is the active editor mode.
    def available?(mode : String?) : Bool
      (@mode.nil? || @mode == mode) && enabled?
    end

    # Runs the command, ignoring availability (see `Commands#run`).
    def call : Nil
      @run.call
    end

    # "Category: Title", as the command palette lists it.
    def label : String
      "#{category}: #{title}"
    end
  end

  # Keyboard chords in a canonical text form: modifiers then key, joined by
  # `+`, all lowercase, such as `mod+shift+p`, `f2` or `delete`.
  #
  # `mod` is the platform's command modifier (⌘ on macOS, Ctrl elsewhere);
  # `cmd`, `command`, `super`, `ctrl` and `control` are accepted as `mod`, and
  # `option` as `alt`.
  module Chord
    {% if flag?(:darwin) %}
      private MODIFIER_NAMES = {"mod" => "Cmd", "alt" => "Option", "shift" => "Shift"}
    {% else %}
      private MODIFIER_NAMES = {"mod" => "Ctrl", "alt" => "Alt", "shift" => "Shift"}
    {% end %}

    MODIFIERS = {"mod", "alt", "shift"}
    ALIASES   = {"cmd" => "mod", "command" => "mod", "super" => "mod", "ctrl" => "mod", "control" => "mod", "option" => "alt"}

    # The canonical form of *text*. Raises `ArgumentError` for an empty
    # chord, a chord without a key, or one with two keys.
    def self.normalize(text : String) : String
      parts = text.downcase.split('+').map(&.strip)
      raise ArgumentError.new("Invalid shortcut #{text.inspect}") if parts.any?(&.empty?)
      parts = parts.map { |part| ALIASES[part]? || part }
      modifiers, keys = parts.partition { |part| MODIFIERS.includes?(part) }
      raise ArgumentError.new("Shortcut #{text.inspect} needs exactly one key") unless keys.size == 1
      ordered = MODIFIERS.select { |modifier| modifiers.includes?(modifier) }
      (ordered + keys).join('+')
    end

    # The chord for *key* (a key name such as `s`, `f2` or `delete`) with
    # the given modifiers held.
    def self.from(key : String, *, mod : Bool = false, alt : Bool = false, shift : Bool = false) : String
      parts = [] of String
      parts << "mod" if mod
      parts << "alt" if alt
      parts << "shift" if shift
      parts << key.downcase
      parts.join('+')
    end

    # How *chord* reads in menus and the palette: `⌘⇧P` style on macOS,
    # `Ctrl+Shift+P` elsewhere. Use `symbols: false` for fonts without
    # the macOS modifier glyphs.
    def self.display(chord : String, *, symbols = true) : String
      parts = chord.split('+')
      key = parts.pop
      key = key.size == 1 ? key.upcase : key.capitalize
      {% if flag?(:darwin) %}
        if symbols
          glyphs = {"mod" => "⌘", "alt" => "⌥", "shift" => "⇧"}
          return parts.join { |part| glyphs[part] } + key
        end
      {% end %}
      (parts.map { |part| MODIFIER_NAMES[part] } + [key]).join('+')
    end
  end

  # The editor's command bus: every registered `Command`, by id.
  class Commands
    include Enumerable(Command)

    @commands = {} of String => Command

    # Registers *command*. Raises `ArgumentError` for a duplicate id.
    def register(command : Command) : Command
      raise ArgumentError.new("Duplicate editor command #{command.id}") if @commands.has_key?(command.id)
      @commands[command.id] = command
    end

    # :ditto:
    def register(id : String, title : String, *, category : String = "General", keys : Enumerable(String) = [] of String,
                 mode : String? = nil, enabled : Proc(Bool)? = nil, &run : ->) : Command
      register(Command.new(id, title, category: category, keys: keys, mode: mode, enabled: enabled, &run))
    end

    def []?(id : String) : Command?
      @commands[id]?
    end

    def [](id : String) : Command
      @commands[id]? || raise KeyError.new("No editor command #{id}")
    end

    def each(& : Command ->) : Nil
      @commands.each_value { |command| yield command }
    end

    def size : Int32
      @commands.size
    end

    # The commands available while *mode* is active, sorted for the palette.
    def available(mode : String?) : Array(Command)
      @commands.values.select(&.available?(mode)).sort_by! { |command| {command.category, command.title} }
    end

    # Runs command *id* if it is available in *mode*, and reports whether it ran.
    # Raises `KeyError` for an unknown id.
    def run(id : String, mode : String?) : Bool
      command = self[id]
      return false unless command.available?(mode)
      command.call
      true
    end
  end

  # Maps keyboard chords to commands: each command's default `Command#keys`,
  # replaced per command by a user keymap file:
  #
  # ```json
  # {"bindings": {"workspace.save": ["mod+s", "f12"], "scene.toggle_grid": []}}
  # ```
  #
  # An empty list unbinds a command. Bindings for commands this editor build
  # doesn't have are kept (a plugin may provide them in another build) and
  # listed by `#unknown`.
  class Keymap
    getter overrides : Hash(String, Array(String))

    def initialize(@commands : Commands, overrides : Hash(String, Array(String)) = {} of String => Array(String))
      @overrides = overrides.transform_values(&.map { |key| Chord.normalize(key) }.uniq!)
    end

    # Reads overrides from *path* when it exists. Raises `ArgumentError`
    # naming the file for malformed JSON or shortcuts.
    def self.load(commands : Commands, path : String?) : Keymap
      return new(commands) unless path && File.file?(path)
      new(commands, parse(File.read(path)))
    rescue error : JSON::ParseException | ArgumentError | TypeCastError
      raise ArgumentError.new("Invalid keymap #{path}: #{error.message}")
    end

    # Parses the `{"bindings": {id: [chords]}}` keymap format.
    def self.parse(json : String) : Hash(String, Array(String))
      root = JSON.parse(json).as_h
      unknown = root.keys - ["bindings"]
      raise ArgumentError.new("unknown keys #{unknown.join(", ")}") unless unknown.empty?
      bindings = root["bindings"]?.try(&.as_h) || {} of String => JSON::Any
      bindings.to_h do |id, keys|
        raise ArgumentError.new("#{id.inspect} is not a command id") unless Command.valid_id?(id)
        {id, keys.as_a.map(&.as_s)}
      end
    end

    # The user keymap: `$GARNET_KEYMAP`, else `garnet/keymap.json` under
    # `$XDG_CONFIG_HOME` (default `~/.config`, or `%APPDATA%` on Windows).
    def self.user_path : String?
      if path = ENV["GARNET_KEYMAP"]?.presence
        return path
      end
      config_dir.try { |dir| File.join(dir, "garnet", "keymap.json") }
    end

    # The per-user configuration directory: `$XDG_CONFIG_HOME`, else the
    # platform default.
    def self.config_dir : String?
      if dir = ENV["XDG_CONFIG_HOME"]?.presence
        return dir
      end
      {% if flag?(:win32) %}
        ENV["APPDATA"]?.presence
      {% else %}
        ENV["HOME"]?.presence.try { |home| File.join(home, ".config") }
      {% end %}
    end

    # The chords bound to command *id*.
    def keys(id : String) : Array(String)
      @overrides[id]? || @commands[id]?.try(&.keys) || [] of String
    end

    # The command *chord* runs while *mode* is active: commands scoped to
    # *mode* win over global ones, then registration order decides.
    def resolve(chord : String, mode : String?) : Command?
      chord = Chord.normalize(chord)
      candidates = @commands.select { |command| keys(command.id).includes?(chord) && command.available?(mode) }
      candidates.find { |command| !command.mode.nil? } || candidates.first?
    end

    # Runs the command bound to *chord* in *mode*; returns whether one ran.
    def dispatch(chord : String, mode : String?) : Bool
      return false unless command = resolve(chord, mode)
      command.call
      true
    end

    # Chords bound to more than one command that can be active together
    # (both global, or one global and one scoped, or both in one mode).
    def conflicts : Hash(String, Array(String))
      by_chord = Hash(String, Array(Command)).new { |hash, key| hash[key] = [] of Command }
      @commands.each { |command| keys(command.id).each { |chord| by_chord[chord] << command } }
      result = {} of String => Array(String)
      by_chord.each do |chord, bound|
        clashing = bound.combinations(2).select { |(a, b)| a.mode.nil? || b.mode.nil? || a.mode == b.mode }
        next if clashing.empty?
        result[chord] = clashing.flatten.map(&.id).uniq!
      end
      result
    end

    # Overridden command ids this editor build doesn't define.
    def unknown : Array(String)
      @overrides.keys.reject { |id| @commands[id]? }
    end
  end
end

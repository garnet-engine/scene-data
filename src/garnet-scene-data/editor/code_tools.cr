require "./workspace"

# Language and debugging tools in the Code mode: a language server
# (crystalline by default) started with the project's `garnet env`, and a
# debugger (lldb-dap) attached to the player that Play starts.
class Garnet::Editor::Workspace
  # Starts a language server for the project at *root* with environment *env*.
  alias LanguageServerFactory = Proc(String, Hash(String, String), Garnet::CodeEditor::LSP::Client)
  # Starts a debug session attached to process *pid*, following the code pane's breakpoints.
  alias DebuggerFactory = Proc(Int64, Garnet::CodeEditor::BreakpointStore, Garnet::CodeEditor::DAP::Session)

  # Starts the language server, or `nil` for none. The editor host uses
  # `.default_language_server`: crystalline (or `GARNET_CRYSTALLINE`) when
  # it is installed.
  property language_server_factory : LanguageServerFactory? = nil
  # Starts debug sessions. The default runs `lldb-dap`.
  property debugger_factory : DebuggerFactory = ->(pid : Int64, breakpoints : Garnet::CodeEditor::BreakpointStore) do
    session = Garnet::CodeEditor::DAP::Session.spawn(breakpoints: breakpoints)
    session.attach(pid)
    session
  end

  # Non-blocking one-shot result box for reading `garnet env` on a background
  # fiber without blocking `poll_code_tools` via `Channel#receive?`.
  private class EnvLookup
    @lock = Thread::Mutex.new
    @done = Atomic(Bool).new(false)
    @result : (Hash(String, String) | Exception)? = nil

    def complete(value : Hash(String, String) | Exception) : Nil
      @lock.synchronize { @result = value }
      @done.set(true)
    end

    def take? : (Hash(String, String) | Exception)?
      return unless @done.get
      @lock.synchronize { @result }
    end
  end

  getter debug_panel : Garnet::CodeEditor::DebugPanel { Garnet::CodeEditor::DebugPanel.new(@font) }
  @language_client : Garnet::CodeEditor::LSP::Client?
  @language_env : EnvLookup?
  @language_env_for_lsp = false
  @language_started = false
  @code_env_loaded = false
  @code_root : String?

  # The running language server, once started.
  def language_client : Garnet::CodeEditor::LSP::Client?
    @language_client
  end

  # The crystalline command, or `nil` when it isn't installed.
  def self.default_language_server : LanguageServerFactory?
    command = ENV["GARNET_CRYSTALLINE"]?.presence || Process.find_executable("crystalline")
    return unless command
    ->(root : String, env : Hash(String, String)) do
      Garnet::CodeEditor::LSP::Client.spawn(command, root_path: root, env: env)
    end
  end

  # Starts the language server for the project's Crystal files, with the
  # `CRYSTAL_PATH` that `garnet env` reports so it resolves the project's
  # shards. The environment is read on a worker; the server starts on a
  # later frame (see `#poll_code_tools`).
  def start_language_server : Nil
    return if @language_client || (@language_env && @language_env_for_lsp)
    @language_started = true
    raise ArgumentError.new("No language server found: install crystalline or set GARNET_CRYSTALLINE") unless language_server_factory
    start_code_env_lookup(launch_lsp: true)
    log("Starting the language server")
    unless File.file?(File.join(code_root, "shard.yml"))
      log("crystalline type-checks only projects with a shard.yml naming the file to check; " \
          "add one with `crystalline:` `main: <your entry or handlers file>` (garnet new writes it)")
    end
  end

  # Stops the language server, if it runs.
  def stop_language_server : Nil
    if client = @language_client
      @code_pane.detach_language_client(client)
      client.shutdown
      log("Stopped the language server")
    end
    @code_pane.linter.cancel_crystal_process
    @language_client = nil
    @language_env = nil
    @language_env_for_lsp = false
  end

  private def configure_code_linter : Nil
    root = code_root
    @code_pane.linter.workspace_root = root
    if session = @project_session
      defn = session.project.definition
      target = defn.target
      entry = target.entry || defn.entry
      @code_pane.linter.crystal_entry = entry ? File.expand_path(entry, root) : nil
      flags = [target.backend_flag]
      flags.concat(target.flags)
      @code_pane.linter.crystal_flags = flags
    end
  end

  private def start_code_env_lookup(*, launch_lsp : Bool) : Nil
    @language_env_for_lsp = true if launch_lsp
    return if @language_env
    lookup = EnvLookup.new
    @language_env = lookup
    root = code_root
    tool = @project_session.try { |session| E::BuildJob.tool(session.project) }
    Garnet::OwnerThread.new("garnet-editor-env") do
      lookup.complete(tool ? Workspace.garnet_env(tool, root) : {} of String => String)
    rescue error
      lookup.complete(error)
    end
  end

  # The environment `garnet env` prints for the project at *root*: its
  # `export NAME=value` lines.
  def self.garnet_env(tool : String, root : String) : Hash(String, String)
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(tool, ["env"], chdir: root, output: output, error: error)
    raise IO::Error.new("garnet env failed: #{error.to_s.strip}") unless status.success?
    parse_env(output.to_s)
  end

  # Parses `export NAME=value` lines, with or without quotes.
  def self.parse_env(text : String) : Hash(String, String)
    text.each_line.compact_map do |line|
      next unless match = line.strip.match(/\Aexport\s+([A-Za-z_][A-Za-z0-9_]*)=(.*)\z/)
      value = match[2]
      value = value[1...-1] if value.size >= 2 && (value.starts_with?('"') || value.starts_with?('\'')) && value[-1] == value[0]
      {match[1], value}
    end.to_h
  end

  # Attaches the debugger to process *pid* (the running player by default),
  # sending the code pane's breakpoints, and shows the debug panel.
  def attach_debugger(pid : Int64? = @build.try(&.player_pid)) : Nil
    pid = pid || raise ArgumentError.new("Play the game to attach the debugger")
    @code_pane.debug_session.try(&.disconnect)
    session = debugger_factory.call(pid, @code_pane.breakpoints)
    @code_pane.debug_session = session
    debug_panel.session = session
    show_debug_panel(true)
    log("Attached the debugger to the player (pid #{pid})")
  end

  # Detaches the debugger; the player keeps running.
  def detach_debugger : Nil
    return unless @code_pane.debug_session
    @code_pane.detach_debugger
    debug_panel.session = nil
    show_debug_panel(false)
    log("Detached the debugger")
  end

  private def debug(& : Garnet::CodeEditor::DAP::Session ->) : Nil
    session = @code_pane.debug_session || raise ArgumentError.new("Attach the debugger first")
    yield session
  end

  # Language and debugger work for this frame: start the server once its
  # environment is known, then let the code pane sync documents, apply
  # diagnostics and follow the debugger.
  protected def poll_code_tools : Nil
    if (lookup = @language_env) && (result = lookup.take?)
      @language_env = nil
      launch_lsp = @language_env_for_lsp
      @language_env_for_lsp = false
      raise result if result.is_a?(Exception)
      @code_env_loaded = true
      configure_code_linter
      @code_pane.linter.crystal_env = result
      if launch_lsp && @language_client.nil? && (factory = language_server_factory)
        client = factory.call(code_root, result)
        @code_pane.attach_language_client(client, [".cr"], "crystal")
        @language_client = client
        log("Language server ready")
      end
    end
    @code_pane.poll
    @code_diagnostics_panel.refresh
    debug_panel.refresh if @code_pane.debug_session
    if (session = @code_pane.debug_session) && session.ended?
      detach_debugger
    end
  rescue error : IO::Error | ArgumentError | Garnet::CodeEditor::RPC::ProtocolError
    @language_env = nil
    @language_env_for_lsp = false
    report(error)
  end

  # Whether background language env lookup, linting/type-checking, or
  # debugging needs fast frame polling. An idle language server does not
  # force 125 Hz rendering; the standard 20 Hz wait loop polls LSP replies.
  protected def code_tools_active? : Bool
    !@language_env.nil? || !@code_pane.debug_session.nil? || @code_pane.linter.running?
  end

  # Starts the language server and initial prioritized lint pass the first time Code mode opens.
  protected def code_mode_opened : Nil
    configure_code_linter
    if @code_pane.linter.enabled?
      start_code_env_lookup(launch_lsp: false) if !@code_env_loaded && @language_env.nil?
      @code_pane.run_linter
    end
    return if @language_started || language_server_factory.nil?
    start_language_server
  rescue error : ArgumentError
    report(error)
  end

  # Attaches the debugger as Play starts the player when breakpoints are set.
  protected def player_started : Nil
    return if @code_pane.breakpoints.paths.empty?
    attach_debugger
  rescue error : ArgumentError | IO::Error
    report(error)
  end

  private def show_debug_panel(visible : Bool) : Nil
    panel = debug_panel.entity
    panel << panel[U::Style].with_display(visible)
  end

  # The directory the Code mode browses: the project root by default.
  private def code_root : String
    @code_root || @project_session.try(&.project.root) || Dir.current
  end

  private def register_code_commands : Nil
    c = @commands
    code = "code"
    c.register("code.go_to_definition", "Go to Definition", category: "Code", keys: ["f12"], mode: code) do
      @code_pane.editor.go_to_definition
    end
    c.register("code.toggle_word_wrap", "Toggle Word Wrap", category: "Code", keys: ["alt+z"], mode: code) do
      @code_pane.editor.toggle_word_wrap
    end
    c.register("code.toggle_diagnostics_panel", "Toggle Diagnostics Panel", category: "Code", mode: code) do
      @code_pane.toggle_side_panel
    end
    c.register("code.run_lint", "Run Code Linter", category: "Code", mode: code) do
      configure_code_linter
      @code_pane.run_linter
    end
    c.register("code.start_language_server", "Start Language Server", category: "Code") { start_language_server }
    c.register("code.stop_language_server", "Stop Language Server", category: "Code",
      enabled: -> { !@language_client.nil? }) { stop_language_server }
    playing = -> { !@build.try(&.player_pid).nil? }
    debugging = -> { !@code_pane.debug_session.nil? }
    c.register("debug.attach", "Attach Debugger to Player", category: "Debug", enabled: playing) { attach_debugger }
    c.register("debug.detach", "Detach Debugger", category: "Debug", enabled: debugging) { detach_debugger }
    c.register("debug.continue", "Continue", category: "Debug", keys: ["f5"], enabled: debugging) { debug(&.resume) }
    c.register("debug.pause", "Pause", category: "Debug", keys: ["f6"], enabled: debugging) { debug(&.pause) }
    c.register("debug.step_over", "Step Over", category: "Debug", keys: ["f10"], enabled: debugging) { debug(&.step_over) }
    c.register("debug.step_in", "Step In", category: "Debug", keys: ["f11"], enabled: debugging) { debug(&.step_in) }
    c.register("debug.step_out", "Step Out", category: "Debug", keys: ["shift+f11"], enabled: debugging) { debug(&.step_out) }
  end
end

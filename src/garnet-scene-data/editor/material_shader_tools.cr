module Garnet::Editor
  class MaterialsMode
    private alias ShaderLSP = CodeEditor::LSP
    getter shader_client : ShaderLSP::Client?
    @shader_attempted = false

    private def shader_tools_status
      if client = @shader_client
        client.ready? ? "slangd ready" : "Starting slangd"
      else
        "Local completions"
      end
    end

    # Use the engine's pinned SDK, never a tool discovered in an asset.
    private def shader_server_path : String?
      if override = ENV["GARNET_SLANGD"]?.presence
        return if override == "0"
        return File.expand_path(override)
      end
      sdk = File.join(MaterialBuild.engine_root, "slang.cr", "native")
      pin = File.join(sdk, "SLANG_VERSION")
      if File.file?(pin)
        path = File.join(sdk, "vendor", "slang-#{File.read(pin).strip}", "bin", "slangd")
        {% if flag?(:win32) %}path += ".exe"{% end %}
        return path if File::Info.executable?(path)
      end
      Process.find_executable("slangd")
    end

    private def shader_import_root
      File.join(MaterialBuild.engine_root, "graphics", "shaders")
    end

    private def start_shader_tools(pane)
      @shader_attempted = true
      root = context.session.try(&.project.root) || return
      path = shader_server_path || return
      client = ShaderLSP::Client.spawn(path, root_path: root)
      @shader_client = client
      client.configuration["slang.additionalSearchPaths"] = JSON.parse([shader_import_root].to_json)
      client.configuration["slang.searchInAllWorkspaceDirectories"] = JSON::Any.new(false)
      pane.attach_language_client(client, [".slang"], "slang")
      pane.on_definition = ->(location : ShaderLSP::Location, encoding : ShaderLSP::PositionEncoding) do
        reveal_shader_definition(pane, location, encoding)
      end
    end

    # Called by the normal workspace poll, including while waiting for input.
    def poll_shader_tools : Nil
      pane = @shader_code_pane || return
      return unless @open_kind == D::ShaderDocument::KIND
      start_shader_tools(pane) unless @shader_attempted
      pane.poll_language_tools
      if client = @shader_client
        shader_failure(client.failure || "server exited") if client.exited?
      end
    rescue error : IO::Error | ArgumentError | CodeEditor::RPC::ProtocolError
      shader_failure(error.message || "connection failed")
    end

    private def shader_failure(reason)
      stop_shader_tools
      @shader_attempted = true
      context.log("Slang language server unavailable (#{reason}). Local shader completions remain available.")
    end

    def stop_shader_tools : Nil
      @shader_attempted = false
      client = @shader_client || return
      @shader_client = nil
      if pane = @shader_code_pane
        pane.on_definition = nil
        pane.detach_language_client(client)
      end
      client.shutdown
      # This mode will no longer poll the client. Flush queued messages,
      # close stdin and let the connection's nonblocking reaper finish.
      client.rpc.connection.close
    end

    private def reveal_shader_definition(pane, location, encoding) : Nil
      return unless pane.same?(@shader_code_pane) && context.workspace.mode == "materials"
      path = location.path || return
      buffer = pane.active_buffer || return
      origin = buffer.path || return
      if File.expand_path(origin) != File.expand_path(path) && !File.same?(origin, path)
        return unless allowed_shader_source?(path)
        return unless context.workspace.open_code_file(path)
        pane = context.workspace.code_pane
        buffer = pane.active_buffer || return
      end
      first = ShaderLSP::Positions.to_byte(buffer, location.range.start, encoding)
      last = ShaderLSP::Positions.to_byte(buffer, location.range.finish, encoding)
      buffer.select(last, first)
      pane.editor.ensure_cursor_visible
      pane.editor.sync_status
    rescue error : File::Error
      context.log("Cannot open shader definition (#{error.message})")
    end

    private def allowed_shader_source?(path)
      return false unless File.file?(path) && File.extname(path).downcase.in?(".slang", ".hlsl", ".slangh")
      root = context.session.try(&.project.root) || return false
      real = Path[File.realpath(path)]
      [root, shader_import_root].any? do |dir|
        Dir.exists?(dir) && !CodeEditor::CodeLinter.relative_subpath(real, Path[File.realpath(dir)]).nil?
      end
    end
  end
end

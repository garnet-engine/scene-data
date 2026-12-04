require "compress/zlib"
require "digest/crc32"
require "garnet-ui-glfw"
require "garnet-platform-glfw"
{% if flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
  require "garnet-renderer-metal"
{% else %}
  require "garnet-renderer-gl"
{% end %}
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-jobs/rw_lock"
require "./workspace"
require "./headless"
require "./frame_capture"
require "../standard_3d"
require "../standard_2d"
require "../world_3d"
require "../ui_actions"
require "../runtime"

module Garnet::Editor
  # Reusable desktop host for the Garnet Editor (`Workspace`), lifting
  # windowing, renderer/thread management, viewport caching, PNG capture,
  # image preview decoding, system fonts, keyboard shortcuts, unsaved-tab
  # quit confirmation, and live Game Preview out of individual game projects.
  #
  # Zero-code projects invoke `Garnet::Editor::Host.run(project_dir: ".")`
  # (synthesized automatically by `garnet edit`). Projects with custom schemas
  # or `SceneData::Action` handlers pass a block to register them:
  #
  # ```
  # Garnet::Editor::Host.run(project_dir: ".") do |registry|
  #   registry.register_all(MyGame)
  # end
  # ```
  class Host
    alias G = Garnet::Graphics
    alias U = Garnet::UI
    alias V = Garnet::Math::Vec3

    {% if flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
      alias Renderer = Garnet::Metal::Renderer
    {% else %}
      alias Renderer = Garnet::OpenGL::Renderer
    {% end %}

    # Cache key guarding 3D viewport re-renders when neither the scene document,
    # selection, camera pose, viewport size, nor animation tick changed.
    record SceneCacheKey, revision : UInt64, root_id : String, selected_id : String?,
      camera_id : UInt64, eye_x : Int32, eye_y : Int32, eye_z : Int32,
      fwd_x : Int32, fwd_y : Int32, fwd_z : Int32, ortho : Bool,
      width : Int32, height : Int32, editor_mode : Bool, live_tick : Int32,
      debug_view : G::DebugView3D

    # Encapsulates a single 3D viewport render job (drawing + target size) so
    # an OpenGL render thread can execute it off the UI thread.
    record ViewportJob, drawing : G::Drawing, width : Int32, height : Int32,
      samples : Int32 = 1

    {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
      {% if flag?(:darwin) %}
        @[Link(framework: "OpenGL")]
        lib LibCGL
          fun get_current_context = CGLGetCurrentContext : Void*
          fun lock_context = CGLLockContext(ctx : Void*) : Int32
          fun unlock_context = CGLUnlockContext(ctx : Void*) : Int32
        end
      {% end %}

      # Dedicated OS render thread owning the GLFW OpenGL context and
      # `OpenGL::Renderer`, keeping GPU work and buffer swaps off the main UI
      # thread.
      class RenderThread
        record FramePacket, drawing : G::Drawing, width : Int32, height : Int32,
          scene_job : ViewportJob?, game_job : ViewportJob?

        @queue_mutex = Thread::Mutex.new
        @state_lock = Garnet::RWLock.new
        @cond = Thread::ConditionVariable.new
        @ready_cond = Thread::ConditionVariable.new
        @pending : FramePacket?
        @latest_scene_tex : G::Texture?
        @scene_tex_version : UInt64 = 0_u64
        @latest_game_tex : G::Texture?
        @game_tex_version : UInt64 = 0_u64
        @stop = false
        @ready = false
        @init_error : Exception?
        @thread : Thread?
        @capture_wanted = false
        @captured : G::Image?

        getter frames_rendered : UInt64 = 0_u64
        getter scene_jobs_rendered : UInt64 = 0_u64
        # The render thread's renderer timings (set before `#initialize` returns).
        getter gpu_timings : G::GPUTimings?
        # The render thread's frame profiler (set before `#initialize` returns).
        getter frame_profiler : G::FrameProfiler?

        def initialize(@window : ::GLFW::Window)
          @thread = Thread.new("garnet-editor-render") { run_loop }
          @queue_mutex.synchronize do
            until @ready || @init_error
              @ready_cond.wait(@queue_mutex)
            end
            if err = @init_error
              raise err
            end
          end
        end

        def latest_scene_tex(editor_mode : Bool = true) : Tuple(G::Texture?, UInt64)
          @state_lock.read do
            editor_mode ? {@latest_scene_tex, @scene_tex_version} : {@latest_game_tex, @game_tex_version}
          end
        end

        def submit(drawing : G::Drawing, width : Int32, height : Int32,
                   scene_job : ViewportJob? = nil, game_job : ViewportJob? = nil) : Nil
          @queue_mutex.synchronize do
            merged_scene = scene_job || @pending.try(&.scene_job)
            merged_game = game_job || @pending.try(&.game_job)
            @pending = FramePacket.new(drawing, width, height, merged_scene, merged_game)
            @cond.signal
          end
        end

        # Asks for a readback of the next frame drawn; `#take_capture` returns it.
        def request_capture : Nil
          @queue_mutex.synchronize { @capture_wanted = true }
        end

        # The frame captured since `#request_capture`, once there is one.
        def take_capture : G::Image?
          @queue_mutex.synchronize do
            image = @captured
            @captured = nil
            image
          end
        end

        def stop : Nil
          @queue_mutex.synchronize do
            @stop = true
            @cond.signal
          end
          @thread.try &.join
          @thread = nil
        end

        private def with_cgl_lock(&)
          {% if flag?(:darwin) %}
            ctx = LibCGL.get_current_context
            LibCGL.lock_context(ctx) unless ctx.null?
            begin
              yield
            ensure
              LibCGL.unlock_context(ctx) unless ctx.null?
            end
          {% else %}
            yield
          {% end %}
        end

        private def run_loop : Nil
          renderer : Garnet::OpenGL::Renderer? = nil
          prev_tex : G::Texture? = nil
          cur_tex : G::Texture? = nil
          prev_game_tex : G::Texture? = nil
          cur_game_tex : G::Texture? = nil
          begin
            @window.make_context_current
            r = with_cgl_lock do
              ::GLFW.swap_interval(1)
              created = Garnet::OpenGL::Renderer.new
              created.auto_collect_interval = 3.seconds
              created
            end
            renderer = r
            @gpu_timings = r.gpu_timings
            @frame_profiler = r.frame_profiler
            @queue_mutex.synchronize do
              @ready = true
              @ready_cond.signal
            end

            loop do
              packet : FramePacket? = nil
              should_stop = false
              @queue_mutex.synchronize do
                while @pending.nil? && !@stop
                  @cond.wait(@queue_mutex)
                end
                should_stop = @stop
                unless should_stop
                  packet = @pending
                  @pending = nil
                end
              end
              break if should_stop
              next unless pkt = packet

              updated = false
              if job = pkt.scene_job
                new_tex = with_cgl_lock do
                  r.render(job.drawing, G::RenderTarget.new(job.width, job.height), samples: job.samples)
                end
                prev_tex = cur_tex
                cur_tex = new_tex
                @state_lock.write do
                  @latest_scene_tex = new_tex
                  @scene_tex_version += 1_u64
                  @scene_jobs_rendered += 1_u64
                end
                updated = true
              end
              if gjob = pkt.game_job
                new_tex = with_cgl_lock do
                  r.render(gjob.drawing, G::RenderTarget.new(gjob.width, gjob.height), samples: gjob.samples)
                end
                prev_game_tex = cur_game_tex
                cur_game_tex = new_tex
                @state_lock.write do
                  @latest_game_tex = new_tex
                  @game_tex_version += 1_u64
                  @scene_jobs_rendered += 1_u64
                end
                updated = true
              end
              ::GLFW.post_empty_event if updated

              next if pkt.width <= 0 || pkt.height <= 0
              with_cgl_lock do
                r.with_frame_targets do
                  img = r.render(pkt.drawing, G::RenderTarget.new(pkt.width, pkt.height), samples: 1)
                  if @queue_mutex.synchronize { @capture_wanted }
                    readback = r.readback(img)
                    @queue_mutex.synchronize do
                      @captured = readback
                      @capture_wanted = false
                    end
                    ::GLFW.post_empty_event
                  end
                  r.present(img, pkt.width, pkt.height)
                end
                @window.swap_buffers
              end
              @state_lock.write { @frames_rendered += 1_u64 }
            end
          rescue ex
            @queue_mutex.synchronize do
              @init_error = ex unless @ready
              @ready_cond.signal
            end
            STDERR.puts "Garnet::Editor::Host render thread error: #{ex.inspect_with_backtrace}" if @ready
          ensure
            if r = renderer
              @state_lock.write do
                @latest_scene_tex = nil
                @latest_game_tex = nil
              end
              with_cgl_lock do
                r.release(cur_tex) if cur_tex
                r.release(prev_tex) if prev_tex
                r.release(cur_game_tex) if cur_game_tex
                r.release(prev_game_tex) if prev_game_tex
                r.collect
                r.close
              end
            end
            ::GLFW.detach_context
          end
        end
      end
    {% end %}

    # Pure-Crystal PNG writer replacing external `sips` calls for headless
    # editor screenshot captures.
    def self.save_png(renderer, texture : G::Texture, path : String) : Nil
      Dir.mkdir_p(File.dirname(path))
      File.write(path, png_bytes(renderer.readback(texture)))
    end

    # *image* encoded as an 8-bit RGB PNG (linear images are converted to sRGB).
    def self.png_bytes(image : G::Image) : Bytes
      srgb = Array(UInt8).new(256) do |b|
        v = b / 255.0
        ((v <= 0.0031308 ? v * 12.92 : 1.055 * (v ** (1.0 / 2.4)) - 0.055) * 255.0).round.clamp(0, 255).to_u8
      end
      bytes = image.bytes
      linear = image.color_space.linear?
      rgb = Bytes.new(image.width * image.height * 3)
      dst = 0
      image.height.times do |y|
        row = y * image.row_stride
        image.width.times do |x|
          i = row + x * 4
          3.times do |c|
            rgb[dst] = linear ? srgb[bytes[i + c]] : bytes[i + c]
            dst += 1
          end
        end
      end
      io = IO::Memory.new
      begin
        io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        ihdr = IO::Memory.new
        ihdr.write_bytes(image.width.to_u32, IO::ByteFormat::BigEndian)
        ihdr.write_bytes(image.height.to_u32, IO::ByteFormat::BigEndian)
        ihdr.write(Bytes[8, 2, 0, 0, 0])
        write_png_chunk(io, "IHDR", ihdr.to_slice)
        idat = IO::Memory.new(rgb.size // 2)
        Compress::Zlib::Writer.open(idat, level: Compress::Deflate::BEST_SPEED) do |z|
          stride = image.width * 3
          image.height.times do |y|
            z.write_byte(0_u8)
            z.write(rgb[y * stride, stride])
          end
        end
        write_png_chunk(io, "IDAT", idat.to_slice)
        write_png_chunk(io, "IEND", Bytes.empty)
      end
      io.to_slice
    end

    private def self.write_png_chunk(io : IO, kind : String, data : Bytes) : Nil
      io.write_bytes(data.size.to_u32, IO::ByteFormat::BigEndian)
      io << kind
      io.write(data)
      crc = Digest::CRC32.update(kind.to_slice, Digest::CRC32.initial)
      crc = Digest::CRC32.update(data, crc) unless data.empty?
      io.write_bytes(crc, IO::ByteFormat::BigEndian)
    end

    # Loads UI sans and monospace `FontFamily` pairs from standard OS font
    # paths, falling back cleanly to HarfBuzz's bundled test font.
    def self.load_fonts : Tuple(Garnet::Text::FontFamily, Garnet::Text::FontFamily)
      ui_font = if File.file?("/System/Library/Fonts/Avenir Next.ttc")
                  Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new("/System/Library/Fonts/Avenir Next.ttc"), face_index: 7_u32)
                elsif File.file?("/System/Library/Fonts/SFNS.ttf")
                  Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new("/System/Library/Fonts/SFNS.ttf"))
                elsif File.file?("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
                  Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"))
                else
                  Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
                end
      mono_font = if File.file?("/System/Library/Fonts/SFNSMono.ttf")
                    Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new("/System/Library/Fonts/SFNSMono.ttf"))
                  elsif File.file?("/System/Library/Fonts/Menlo.ttc")
                    Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new("/System/Library/Fonts/Menlo.ttc"), face_index: 0_u32)
                  elsif File.file?("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf")
                    Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"))
                  else
                    ui_font
                  end
      {
        Garnet::Text::FontFamily.new([ui_font.as(Garnet::Text::Font)]),
        Garnet::Text::FontFamily.new([mono_font.as(Garnet::Text::Font)]),
      }
    end

    # Draws *texture* into *rect* preserving aspect ratio (cover-centered) so
    # viewport resizes never stretch or distort the 3D scene during transitions.
    def self.blit_aspect_preserving(canvas : G::Recorder, texture : G::Texture, rect : Garnet::Math::Rect) : Nil
      tex_aspect = texture.width.to_f32 / {texture.height, 1}.max.to_f32
      rect_aspect = rect.width / {rect.height, 1_f32}.max
      dw, dh = if (tex_aspect - rect_aspect).abs < 0.015_f32
                 {rect.width, rect.height}
               elsif tex_aspect > rect_aspect
                 {rect.height * tex_aspect, rect.height}
               else
                 {rect.width, rect.width / tex_aspect}
               end
      dx = rect.x + (rect.width - dw) * 0.5_f32
      dy = rect.y + (rect.height - dh) * 0.5_f32
      canvas.save do
        canvas.translate(dx, dy)
        canvas.draw_image(G::TextureRegion.new(texture), dw, dh)
      end
    end

    # The port the editor's MCP server prefers, so agent configurations
    # stay valid across launches; `GARNET_EDITOR_MCP_PORT` overrides it.
    MCP_PORT = 7341

    # Starts the editor's MCP server unless `GARNET_EDITOR_MCP=0`, and writes
    # `.garnet/mcp.json` (`url`, `token`, `pid`) for agents to find it. The
    # token persists in `.garnet/mcp-token`; both files are readable only by
    # the user. Returns the discovery file's path.
    def self.start_mcp(editor : Workspace, project : Project) : String?
      return if ENV["GARNET_EDITOR_MCP"]? == "0"
      token_path = project.local_path(".garnet/mcp-token")
      Dir.mkdir_p(File.dirname(token_path))
      token = File.read(token_path).strip if File.file?(token_path)
      unless token && token.size >= 32
        token = Random::Secure.hex(24)
        File.write(token_path, token, perm: 0o600)
      end
      port = ENV["GARNET_EDITOR_MCP_PORT"]?.try(&.to_i?) || MCP_PORT
      url = begin
        editor.start_mcp(port, token)
      rescue Socket::BindError
        editor.start_mcp(0, token)
      end
      discovery = project.local_path(".garnet/mcp.json")
      File.write(discovery, {url: url, token: token, pid: Process.pid}.to_json, perm: 0o600)
      discovery
    rescue error : Socket::Error | IO::Error
      editor.report(error)
      nil
    end

    # The first argument that makes an editor build run `Headless` commands.
    HEADLESS_FLAG = "--headless"

    # The keymap chord (see `Chord`) for a GLFW key press. ⌘ and Ctrl are
    # both the command modifier.
    def self.chord(key : GLFW::Key, mods : GLFW::Modifiers) : String
      Chord.from(key.to_s.downcase,
        mod: mods.includes?(GLFW::Modifiers::Super) || mods.includes?(GLFW::Modifiers::Control),
        alt: mods.includes?(GLFW::Modifiers::Alt),
        shift: mods.includes?(GLFW::Modifiers::Shift))
    end

    # Runs the command a key press is bound to in the active mode.
    def self.handle_shortcut(editor : Workspace, key : GLFW::Key, mods : GLFW::Modifiers) : Bool
      editor.dispatch_shortcut(chord(key, mods))
    end

    # Convenience entry point: opens the Garnet Editor for *project_dir*
    # (defaults to the nearest `garnet.project.json` above `Dir.current`).
    def self.run(*,
                 project_dir : String? = nil,
                 scene : String? = nil,
                 title : String? = nil,
                 width : Int32 = 1400,
                 height : Int32 = 880,
                 capture_dir : String? = ENV["GARNET_EDITOR_CAPTURE"]?,
                 placeables : Array(Placeable) = [] of Placeable,
                 texture_resolver : Proc(String, G::Texture?)? = nil,
                 extensions : Extensions = Extensions.new,
                 &configure_registry : SceneData::Registry ->) : Nil
      run_host(
        project_dir: project_dir,
        scene: scene,
        title: title,
        width: width,
        height: height,
        capture_dir: capture_dir,
        placeables: placeables,
        texture_resolver: texture_resolver,
        extensions: extensions,
        configure_registry: ->(r : SceneData::Registry) { configure_registry.call(r); nil },
      )
    end

    # :ditto:
    def self.run(*,
                 project_dir : String? = nil,
                 scene : String? = nil,
                 title : String? = nil,
                 width : Int32 = 1400,
                 height : Int32 = 880,
                 capture_dir : String? = ENV["GARNET_EDITOR_CAPTURE"]?,
                 placeables : Array(Placeable) = [] of Placeable,
                 texture_resolver : Proc(String, G::Texture?)? = nil,
                 extensions : Extensions = Extensions.new) : Nil
      run_host(
        project_dir: project_dir,
        scene: scene,
        title: title,
        width: width,
        height: height,
        capture_dir: capture_dir,
        placeables: placeables,
        texture_resolver: texture_resolver,
        extensions: extensions,
        configure_registry: nil,
      )
    end

    private def self.run_host(*,
                              project_dir : String?,
                              scene : String?,
                              title : String?,
                              width : Int32,
                              height : Int32,
                              capture_dir : String?,
                              placeables : Array(Placeable),
                              texture_resolver : Proc(String, G::Texture?)?,
                              extensions : Extensions,
                              configure_registry : Proc(SceneData::Registry, Nil)?) : Nil
      resolved_dir = project_dir || ENV["GARNET_PROJECT"]? || CLI::Project.find(Dir.current) ||
                     raise Error.new("No #{CLI::Project::FILENAME} found")
      project = Project.open(resolved_dir)
      resolved_tex = texture_resolver || default_texture_resolver(project)
      resolved_model = default_model_loader(project)

      registry_factory = ->(_proj : Project) do
        reg = SceneData::Registry.new
        SceneData::Standard3D.register(reg, texture_resolver: resolved_tex)
        SceneData::Standard2D.register(reg, texture_resolver: resolved_tex)
        SceneData::World3D.register(reg, texture_resolver: resolved_tex)
        SceneData.register_physics(reg)
        SceneData::UIActions.register(reg)
        SceneData::RuntimeActions.register(reg)
        configure_registry.try &.call(reg)
        reg
      end

      # `garnet scene ...` runs the scene commands in this build, which has
      # the project's component types, without opening a window.
      if ARGV.first? == HEADLESS_FLAG
        exit Headless.run(ARGV[1..], resolved_dir, registry_factory)
      end

      ui_family, code_family = load_fonts
      profile = editor_profile(project)
      plugins = PluginSet.discover
      plugins.restrict(profile) if profile

      session = ProjectSession.new(project, registry_factory, scene, documents: plugins.document_registry)
      layout_path = capture_dir ? nil : project.local_path(".garnet/workspace.json")
      template = ->(draft : SceneData::Draft, id : String) do
        draft.add_component(id, Transform::BINDING, Transform.new)
      end

      discovered = discover_model_placeables(project)
      merged_placeables = placeables.empty? ? discovered : (placeables + discovered.reject { |d| placeables.any?(&.id.==(d.id)) })

      editor = Workspace.new(
        session.active.document.to_json,
        ui_family,
        session.active.path,
        layout_path,
        project_session: session,
        node_template: template,
        placeables: merged_placeables,
        code_font: code_family,
        extensions: extensions,
        plugins: plugins,
        # Captures use the default bindings, so they look the same on every machine.
        keymap_path: capture_dir ? nil : Keymap.user_path,
      )
      editor.editor_profile = profile
      editor.language_server_factory = Workspace.default_language_server unless capture_dir
      # Reopen the last session; a scene named on the command line stays active.
      editor.restore_session(activate: scene.nil?) unless capture_dir
      # A Preview running when Rebuild Editor restarted the editor resumes.
      editor.resume_preview unless capture_dir
      ENV[CLI::EDITOR_BUILD_ERRORS_ENV]?.try { |log| editor.show_build_errors(log) unless log.empty? }
      # Engine and plugin code log with the standard `::Log`; their entries go
      # to the editor console (and its MCP server) as well as standard error.
      ::Log.setup do |config|
        config.bind("*", :info, editor.log_buffer)
        config.bind("*", :warn, ::Log::IOBackend.new(STDERR))
      end

      # Agents work through the editor's MCP server (see `MCP`).
      mcp_file = capture_dir ? nil : start_mcp(editor, project)
      screenshots = [] of Proc(Bytes, Nil)
      editor.screenshot_provider = ->(deliver : Proc(Bytes, Nil)) { screenshots << deliver; nil }
      # `GARNET_CAPTURE_FRAMES` saves one frame of the interactive editor, then quits.
      frame_capture = capture_dir ? nil : FrameCapture.from_env

      {% if Garnet::Graphics.has_constant?(:STBDecoder) %}
        image_decoder = G::STBDecoder.new
        editor.code_pane.image_loader = ->(path : String) : G::Texture? do
          G::Texture.load(Garnet::Content::FileSource.new(path), image_decoder)
rescue
  nil
        end
      {% end %}

      router = U::Router.new(on_error: ->(error : Exception) { editor.report(error) })
      win_title = title || "Garnet Editor — #{project.name}"
      win_w, win_h = capture_dir ? {1440, 900} : {width, height}

      Garnet::Platform::GLFWHost.open(win_w, win_h, win_title, visible: capture_dir.nil?) do |host|
        window = host.window
        editor.selection_modifiers = -> do
          shift = window.key(GLFW::Key::LeftShift).press? || window.key(GLFW::Key::RightShift).press?
          toggle = window.key(GLFW::Key::LeftSuper).press? || window.key(GLFW::Key::RightSuper).press? ||
                   window.key(GLFW::Key::LeftControl).press? || window.key(GLFW::Key::RightControl).press?
          {shift, toggle}
        end

        {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
          use_render_thread = capture_dir.nil?
        {% else %}
          use_render_thread = false
        {% end %}

        sync_renderer : Renderer? = nil
        {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
          render_thread : RenderThread? = nil
          if use_render_thread
            ::GLFW.detach_context
            render_thread = RenderThread.new(window)
          else
            sync_renderer = Renderer.new
          end
        {% else %}
          sync_renderer = Renderer.new
        {% end %}

        {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
          editor.gpu_timings = render_thread.try(&.gpu_timings) || sync_renderer.try(&.gpu_timings)
          editor.frame_profiler = render_thread.try(&.frame_profiler) || sync_renderer.try(&.frame_profiler)
        {% else %}
          editor.gpu_timings = sync_renderer.try(&.gpu_timings)
          editor.frame_profiler = sync_renderer.try(&.frame_profiler)
        {% end %}

        scene_helper = Garnet::Scene.new
        preview_worlds = {} of UInt64 => Garnet::World
        preview_times = {} of UInt64 => Float32
        cached_scene_key : SceneCacheKey? = nil
        cached_scene_draws = [] of Tuple(String, G::Draw3D)
        cached_scene_frame : G::Frame3D? = nil
        cached_game_key : SceneCacheKey? = nil
        cached_game_frame : G::Frame3D? = nil
        pending_scene_job : ViewportJob? = nil
        pending_game_job : ViewportJob? = nil
        last_interact_at : Time::Instant? = nil

        # The World plugins 3D scenes need, for the scene view's worlds and
        # the sandbox stages modes open. Only sandboxes simulate physics; the
        # scene view keeps colliders for queries and foliage footprints but
        # shows the authored state.
        install_world3d = ->(pw : Garnet::World, simulate : Bool) do
          {% if Garnet.has_constant?(:Physics3D) && Garnet::Physics3D.has_constant?(:Scene) %}
            pw.add_plugin(Garnet::Physics3D::Scene::Plugin.new(simulate: simulate))
          {% end %}
          pw.add_plugin(Garnet::Scene::Terrain3DPlugin.new(texture_resolver: resolved_tex))
          pw.add_plugin(Garnet::Scene::WaterPlane3DPlugin.new)
          pw.add_plugin(Garnet::Scene::Foliage3DPlugin.new(texture_resolver: resolved_tex))
          pw.add_plugin(Garnet::Scene::Particles3DPlugin.new)
          pw.add_plugin(Garnet::Scene::LightShafts3DPlugin.new)
          pw.add_plugin(Garnet::Scene::Flipbook3DPlugin.new(texture_resolver: resolved_tex))
          pw.add_plugin(Garnet::Scene::Atmosphere3DPlugin.new(texture_resolver: resolved_tex))
          pw.add_plugin(Garnet::Scene::Model3DLoaderPlugin.new(resolved_model))
          nil
        end
        editor.sandbox_world_setup = ->(pw : Garnet::World) { install_world3d.call(pw, true) }

        sync_world3d = ->(instance : SceneData::Instance, scene_time : Float32) do
          root = instance.root
          return if root.dead?
          # A sandbox stage runs and advances its own World.
          return if editor.sandboxes.any? { |stage| stage.instance.try(&.root.same?(root)) }
          rid = root.object_id
          pw = preview_worlds[rid]?
          unless pw
            pw = Garnet::World.new
            install_world3d.call(pw, false)
            pw.adopt(root) if root.world.nil?
            preview_worlds[rid] = pw
            preview_times[rid] = scene_time
          end
          prev_t = preview_times[rid]? || scene_time
          dt = (scene_time - prev_t).clamp(0_f32, 0.1_f32)
          preview_times[rid] = scene_time
          pw.frame(dt > 0_f32 ? dt : 0.001_f32)
        end

        editor.viewport.scene_renderer = ->(canvas : G::Recorder, instance : SceneData::Instance, camera : Garnet::Entity, target : G::RenderTarget, rect : Garnet::Math::Rect, selected : Garnet::Entity?, draws_out : Array(Tuple(String, G::Draw3D)), editor_mode : Bool) do
          sync_world3d.call(instance, editor.viewport.scene_time)
          live_tick = (editor.viewport.live_scene? || !editor_mode) ? (editor.viewport.scene_time * 30_f32).to_i : 0
          scale_3d = {1.0_f32, 1280_f32 / {rect.width, 1_f32}.max, 800_f32 / {rect.height, 1_f32}.max}.min
          tw = {(rect.width * scale_3d).round.to_i, 16}.max
          th = {(rect.height * scale_3d).round.to_i, 16}.max
          rt = G::RenderTarget.new(tw, th)

          clear_col = Garnet::Color.new(0.11_f32, 0.13_f32, 0.17_f32, 1.0_f32)
          view_mode = editor_mode ? editor.viewport.debug_view : G::DebugView3D::Lit
          job_rect = Garnet::Math::Rect.new(0_f32, 0_f32, tw.to_f32, th.to_f32)

          if sr = sync_renderer
            sync_frame : G::Frame3D? = nil
            drawing = G::Drawing.record do |rec|
              sync_frame = scene_helper.draw_3d(rec, instance.root, camera, rt, job_rect, clear_col, debug_view: view_mode) do |entity, draw|
                if nid = instance.node_id?(entity)
                  draws_out << {nid, draw}
                end
              end
            end
            tex = sr.render(drawing, rt, samples: 1)
            blit_aspect_preserving(canvas, tex, rect)
            sync_frame.not_nil!
          else
            cam_world = scene_helper.world_transform_3d(camera)
            cam_settings = camera[Garnet::Scene::Components::Camera3D]?
            root_id = instance.node_id?(instance.root) || "world"
            sel_id = selected.try { |e| instance.node_id?(e) }
            key = SceneCacheKey.new(
              editor_mode ? editor.document.revision : instance.root.object_id,
              root_id, sel_id, camera.object_id,
              (cam_world[0, 3] * 100_f32).round.to_i,
              (cam_world[1, 3] * 100_f32).round.to_i,
              (cam_world[2, 3] * 100_f32).round.to_i,
              (-cam_world[0, 2] * 1000_f32).round.to_i,
              (-cam_world[1, 2] * 1000_f32).round.to_i,
              (-cam_world[2, 2] * 1000_f32).round.to_i,
              cam_settings.try(&.orthographic?) || false,
              tw, th, editor_mode, live_tick, view_mode,
            )

            out_frame = if editor_mode
                          if cached_scene_key == key && (cf = cached_scene_frame)
                            draws_out.concat(cached_scene_draws)
                            cf
                          else
                            editor_frame : G::Frame3D? = nil
                            drawing = G::Drawing.record do |rec|
                              editor_frame = scene_helper.draw_3d(rec, instance.root, camera, rt, job_rect, clear_col, debug_view: view_mode) do |entity, draw|
                                if nid = instance.node_id?(entity)
                                  draws_out << {nid, draw}
                                end
                              end
                            end
                            frame_val = editor_frame.not_nil!
                            cached_scene_key = key
                            cached_scene_draws = draws_out.dup
                            cached_scene_frame = frame_val
                            pending_scene_job = ViewportJob.new(drawing, tw, th)
                            frame_val
                          end
                        else
                          if cached_game_key == key && (cf = cached_game_frame)
                            cf
                          else
                            game_frame : G::Frame3D? = nil
                            drawing = G::Drawing.record do |rec|
                              game_frame = scene_helper.draw_3d(rec, instance.root, camera, rt, job_rect, clear_col)
                            end
                            frame_val = game_frame.not_nil!
                            cached_game_key = key
                            cached_game_frame = frame_val
                            pending_game_job = ViewportJob.new(drawing, tw, th)
                            frame_val
                          end
                        end

            {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
              if rthread = render_thread
                tex, _ = rthread.latest_scene_tex(editor_mode)
                blit_aspect_preserving(canvas, tex, rect) if tex
              end
            {% end %}
            out_frame
          end
        end

        preview_active = -> do
          editor.mode == "scenes" && editor.docks.active?(:game) && !editor.viewport.game.nil? && !editor.viewport.paused?
        end

        input = U::GLFWInput.new(host.window, router, escape_closes: false,
          on_unhandled_key: ->(key : GLFW::Key, action : GLFW::Action, mods : GLFW::Modifiers) {
            if action.press?
              if preview_active.call
                editor.viewport.paused = true if key.escape?
              else
                handle_shortcut(editor, key, mods)
              end
            end
          },
          on_blur: -> { editor.viewport.end_camera_drag; nil },
          on_unhandled_scroll: ->(x : Float32, y : Float32, delta : Float32) {
            last_interact_at = Time.instant if editor.viewport.inside_scene?(x, y)
            editor.viewport.scroll(x, y, delta)
          },
          on_mouse_button: ->(button : GLFW::MouseButton, action : GLFW::Action, mods : GLFW::Modifiers, x : Float32, y : Float32) {
            if button == GLFW::MouseButton::Button2 || button == GLFW::MouseButton::Button3
              if action.press?
                pan = button == GLFW::MouseButton::Button3 || mods.includes?(GLFW::Modifiers::Shift)
                ok = editor.viewport.begin_camera_drag(x, y, pan: pan)
                last_interact_at = Time.instant if ok
                ok
              else
                editor.viewport.end_camera_drag
              end
            else
              false
            end
          },
          on_mouse_move: ->(x : Float32, y : Float32) {
            if editor.viewport.camera_dragging?
              last_interact_at = Time.instant
              editor.viewport.drag_camera(x, y)
            else
              false
            end
          })

        begin
          Dir.mkdir_p(capture_dir) if capture_dir
          clock = Time.instant
          immediate = true
          active = false
          allow_quit = false
          capture_frames = 0

          until host.closed?
            settling = last_interact_at.try { |t| (Time.instant - t).total_milliseconds < 180.0 } || false
            if capture_dir || immediate
              host.poll_events
            elsif active || settling || editor.jobs_pending?
              GLFW.wait_events(0.008)
            else
              GLFW.wait_events(0.05)
            end
            # Background jobs and the MCP server run on fibers of this thread.
            Fiber.yield if editor.jobs_pending? || editor.mcp

            if host.closed?
              if !allow_quit && capture_dir.nil? && editor.code_pane.dirty?
                host.window.should_close = false
                unless editor.code_pane.confirm_open?
                  editor.code_pane.request_close_all do
                    allow_quit = true
                    host.window.should_close = true
                  end
                end
              else
                break
              end
            end
            break if editor.restart_requested?
            break if frame_capture.try(&.done?)

            fb_w, fb_h = host.framebuffer_size
            lw, lh = host.window.size
            if (capture_dir.nil? && host.window.attribute(GLFW::WindowHint::Iconified) != 0) ||
               fb_w <= 0 || fb_h <= 0 || lw <= 0 || lh <= 0
              immediate = active = false
              next
            end

            now = Time.instant
            scale = {fb_w.to_f32 / lw, fb_h.to_f32 / lh}
            delta = active ? now - clock : Time::Span.zero
            clock = now

            pending_scene_job = nil
            pending_game_job = nil
            pres : WorkshopViewport::Presentation? = nil
            target_image : G::Texture? = nil

            if sr = sync_renderer
              target_image = {% if flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
                               p = editor.prepare_frame(lw.to_f32, lh.to_f32, scale, delta)
                               pres = p
                               d = G::Drawing.record do |canvas|
                                 canvas.scale(*scale)
                                 canvas.draw(p.frame.drawing)
                               end
                               sr.render(d, G::RenderTarget.new(fb_w, fb_h), samples: 1)
                             {% else %}
                               sr.with_frame_targets do
                                 p = editor.prepare_frame(lw.to_f32, lh.to_f32, scale, delta)
                                 pres = p
                                 d = G::Drawing.record do |canvas|
                                   canvas.scale(*scale)
                                   canvas.draw(p.frame.drawing)
                                 end
                                 img = sr.render(d, G::RenderTarget.new(fb_w, fb_h), samples: 1)
                                 sr.present(img, fb_w, fb_h)
                                 img
                               end
                             {% end %}
            else
              p = editor.prepare_frame(lw.to_f32, lh.to_f32, scale, delta)
              pres = p
              d = G::Drawing.record do |canvas|
                canvas.scale(*scale)
                canvas.draw(p.frame.drawing)
              end
              {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
                render_thread.not_nil!.submit(d, fb_w, fb_h, pending_scene_job, pending_game_job)
              {% end %}
            end

            p_val = pres.not_nil!
            editor.viewport.present(p_val)
            input.present(p_val.frame)
            if sr = sync_renderer
              {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
                host.swap_buffers
              {% end %}
              if !screenshots.empty? && (img = target_image)
                png = png_bytes(sr.readback(img))
                screenshots.each(&.call(png))
                screenshots.clear
              end
              if (cdir = capture_dir) && (img = target_image)
                capture_frames += 1
                if capture_frames >= 2
                  save_png(sr, img, File.join(cdir, "editor.png"))
                  break
                end
              end
            end
            {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
              # The render thread reads back the next frame it draws.
              if (thread = render_thread) && !screenshots.empty?
                if image = thread.take_capture
                  png = png_bytes(image)
                  screenshots.each(&.call(png))
                  screenshots.clear
                else
                  thread.request_capture
                end
              end
            {% end %}
            frame_capture.try { |capture| screenshots << capture.saver if capture.frame_drawn }
            active = editor.viewport.live_scene? || editor.jobs_pending? || settling || !screenshots.empty? || editor.view.needs_frame?
            immediate = !screenshots.empty?
          end
        ensure
          {% unless flag?(:garnet_backend_metal) || flag?(:garnet_metal) %}
            render_thread.try &.stop
          {% end %}
          sync_renderer.try &.close
          input.close
          mcp_file.try { |path| File.delete?(path) }
          # Saves the layout and session, and recovery drafts of unsaved scenes.
          editor.close
        end
      end
      exit CLI::EDITOR_RESTART_EXIT if editor.restart_requested?
    end

    # The role profile `garnet edit --profile` chose (or the project's
    # default), or `nil`. An unknown name is reported and ignored.
    private def self.editor_profile(project : Project) : CLI::EditorProfile?
      requested = ENV[CLI::EDITOR_PROFILE_ENV]?.presence
      project.definition.select_editor_profile(requested)
    rescue error : CLI::Error
      STDERR.puts "garnet: #{error.message}"
      nil
    end

    private def self.default_texture_resolver(project : Project) : Proc(String, G::Texture?)?
      {% if Garnet::Graphics.has_constant?(:STBDecoder) %}
        cache = {} of String => G::Texture
        decoder = G::STBDecoder.new
        ->(id : String) : G::Texture? do
          return cache[id] if cache.has_key?(id)
          path = project.resolve_asset_file?(id) || return nil
          tex = G::Texture.load(Garnet::Content::FileSource.new(path), decoder)
          cache[id] = tex
rescue Exception
  nil
        end
      {% else %}
        nil
      {% end %}
    end

    private def self.default_model_loader(project : Project) : Garnet::Scene::Model3DLoaderPlugin::Loader?
      {% if Garnet.has_constant?(:GLTF) %}
        decoder = {% if Garnet::Graphics.has_constant?(:STBDecoder) %}G::STBDecoder.new{% else %}nil{% end %}
        ->(id : String) : Array(G::Draw3D)? do
          path = project.resolve_asset_file?(id) || return nil
          base_dir = File.dirname(path)
          asset = Garnet::GLTF.load(
            Garnet::Content::FileSource.new(path),
            resolve: ->(uri : String) : Garnet::Content::Source {
              Garnet::Content::FileSource.new(File.expand_path(uri, base_dir))
            },
            decoder: decoder,
          )
          asset.pose.draws
        rescue Exception
          nil
        end
      {% else %}
        nil
      {% end %}
    end

    # Auto-discovers `.glb` / `.gltf` models inside the project's `assets/models/`
    # directory as palette placeables.
    def self.discover_model_placeables(project : Project) : Array(Placeable)
      Garnet::Editor.discover_model_placeables(project)
    end
  end
end

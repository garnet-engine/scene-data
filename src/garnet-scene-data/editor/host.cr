require "compress/zlib"
require "digest/crc32"
require "garnet-platform"
require "garnet-platform/ui_input"
{% if flag?(:garnet_host_appkit) && flag?(:darwin) %}
  require "garnet-platform-appkit"
{% elsif flag?(:garnet_host_win32) && flag?(:win32) %}
  require "garnet-platform-win32"
{% elsif flag?(:garnet_host_wayland) && flag?(:linux) %}
  require "garnet-platform-wayland"
{% elsif flag?(:garnet_host_sdl3) %}
  require "garnet-platform-sdl3"
{% else %}
  require "garnet-platform-glfw/platform"
{% end %}
{% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
  require "garnet-renderer-metal"
  require "./metal_surface"
{% else %}
  require "garnet-renderer-gl"
{% end %}
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-jobs/snapshot_cell"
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

    {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
      alias Renderer = Garnet::Metal::Renderer
    {% else %}
      alias Renderer = Garnet::OpenGL::Renderer
    {% end %}

    # Cache key guarding 3D viewport re-renders when neither the scene document,
    # selection, camera pose, viewport size, nor animation tick changed.
    record SceneCacheKey, revision : UInt64, root : Garnet::Entity?, root_id : String, selected_id : String?,
      camera : Garnet::Entity, eye_x : Int32, eye_y : Int32, eye_z : Int32,
      fwd_x : Int32, fwd_y : Int32, fwd_z : Int32, ortho : Bool,
      width : Int32, height : Int32, editor_mode : Bool, live_tick : Int32,
      debug_view : G::DebugView3D

    # Encapsulates a single 3D viewport render job (drawing + target size) so
    # the render thread can execute it off the UI thread.
    record ViewportJob, drawing : G::Drawing, width : Int32, height : Int32,
      samples : Int32 = 1

    # Non-blocking background writer thread that flushes raw `.grtf` Preview
    # frame thumbnails to disk with zero compression so profiling stays fast.
    class RawSnapshotWriter
      MAX_PENDING = 48

      @mutex = Thread::Mutex.new
      @cond = Thread::ConditionVariable.new
      @idle_cond = Thread::ConditionVariable.new
      @queue = Deque(Tuple(String, G::Image)).new
      @writing = false
      @stop = false
      @stopped = false
      @thread : Garnet::OwnerThread? = nil

      def initialize
        @thread = Garnet::Editor.owner_thread("garnet-editor-frame-writer") { run_loop }
      end

      def enqueue(path : String, image : G::Image) : Nil
        @mutex.synchronize do
          return if @stop
          @queue.shift if @queue.size >= MAX_PENDING
          @queue << {path, image}
          @cond.signal
        end
      end

      def flush(timeout : Time::Span = 2.seconds) : Nil
        deadline = Time.instant + timeout
        @mutex.synchronize do
          while (!@queue.empty? || @writing) && !@stop
            remaining = deadline - Time.instant
            break if remaining <= Time::Span.zero
            @idle_cond.wait(@mutex, remaining) { break }
          end
        end
      end

      def stop : Nil
        flush
        @mutex.synchronize do
          @stop = true
          @cond.signal
          until @stopped
            @idle_cond.wait(@mutex)
          end
        end
        @thread = nil
      end

      private def run_loop : Nil
        loop do
          item : Tuple(String, G::Image)? = nil
          should_stop = false
          @mutex.synchronize do
            while @queue.empty? && !@stop
              @cond.wait(@mutex)
            end
            if !@queue.empty?
              item = @queue.shift
              @writing = true
            else
              should_stop = @stop
            end
          end
          break if should_stop
          if pair = item
            begin
              Profiler::RawFrameSnapshot.write(pair[0], pair[1])
            rescue IO::Error | ArgumentError
            ensure
              @mutex.synchronize do
                @writing = false
                @idle_cond.broadcast if @queue.empty?
              end
            end
          end
        end
      ensure
        @mutex.synchronize do
          @stopped = true
          @idle_cond.broadcast
        end
      end
    end

    # GPU-downscales *src_tex* (optionally cropped to *crop_rect*) into a tiny
    # reusable RGBA8 thumbnail texture (max `256×160`) and reads back only the
    # downscaled pixels, with `frame_profiler` and `gpu_timings` temporarily
    # paused so the capture never perturbs the profiled frame's metrics.
    def self.capture_preview_thumbnail(
      renderer,
      src_tex : G::Texture,
      crop_rect : Tuple(Int32, Int32, Int32, Int32)?,
      thumb_tex : G::Texture?,
      *,
      max_w : Int32 = 256,
      max_h : Int32 = 160,
    ) : Tuple(G::Texture?, G::Image?)
      sw = src_tex.width
      sh = src_tex.height
      return {thumb_tex, nil} if sw <= 0 || sh <= 0

      rx, ry, rw, rh = if rect = crop_rect
                         x0 = rect[0].clamp(0, sw - 1)
                         y0 = rect[1].clamp(0, sh - 1)
                         w0 = rect[2].clamp(1, sw - x0)
                         h0 = rect[3].clamp(1, sh - y0)
                         {x0, y0, w0, h0}
                       else
                         {0, 0, sw, sh}
                       end

      scale = {1.0_f32, max_w.to_f32 / rw, max_h.to_f32 / rh}.min
      tw = {(rw * scale).round.to_i32, 16}.max
      th = {(rh * scale).round.to_i32, 16}.max

      prev_prof = renderer.frame_profiler.enabled?
      prev_gpu = renderer.gpu_timings.try(&.enabled?) || false
      renderer.frame_profiler.enabled = false
      renderer.gpu_timings.try(&.enabled = false)
      begin
        region = G::TextureRegion.new(src_tex, rx, ry, rw, rh)
        drawing = G::Drawing.record do |rec|
          rec.draw_image(region, tw.to_f32, th.to_f32)
        end
        target_tex = if (existing = thumb_tex) && existing.width == tw && existing.height == th
                       renderer.render_into_texture(drawing, existing, samples: 1)
                       existing
                     else
                       renderer.release(thumb_tex) if thumb_tex
                       renderer.render(drawing, G::RenderTarget.new(tw, th), samples: 1)
                     end
        image = renderer.readback(target_tex)
        {target_tex, image}
      rescue
        {thumb_tex, nil}
      ensure
        renderer.frame_profiler.enabled = prev_prof
        renderer.gpu_timings.try(&.enabled = prev_gpu)
      end
    end

    {% if flag?(:darwin) && !(flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
      @[Link(framework: "OpenGL")]
      lib LibCGL
        fun get_current_context = CGLGetCurrentContext : Void*
        fun lock_context = CGLLockContext(ctx : Void*) : Int32
        fun unlock_context = CGLUnlockContext(ctx : Void*) : Int32
      end
    {% end %}

    # Dedicated OS render thread (`Garnet::OwnerThread` /
    # `Fiber::ExecutionContext::Isolated`) owning the renderer (`OpenGL::Renderer`
    # or `Metal::Renderer`) and window presentation, keeping GPU work and
    # presentation off the main UI thread.
    class RenderThread
      record FramePacket, drawing : G::Drawing, width : Int32, height : Int32,
        scene_job : ViewportJob?, game_job : ViewportJob?, seq : UInt64 = 0_u64,
        snapshot_path : String? = nil,
        game_rect : Tuple(Int32, Int32, Int32, Int32)? = nil,
        ui_capture : UIPixelCapture? = nil

      @queue_mutex = Thread::Mutex.new
      @cond = Thread::ConditionVariable.new
      @ready_cond = Thread::ConditionVariable.new
      @done_cond = Thread::ConditionVariable.new
      @pending : FramePacket?
      @submitted_seq : UInt64 = 0_u64
      @completed_seq : UInt64 = 0_u64
      @latest_scene_tex = Garnet::SnapshotCell(G::Texture?).new(nil)
      @latest_game_tex = Garnet::SnapshotCell(G::Texture?).new(nil)
      @game_tex_alloc_version = Atomic(UInt64).new(0_u64)
      @stop = false
      @stop_flag = Atomic(Bool).new(false)
      @stopped = false
      @ready = false
      @renderer_ref : Renderer? = nil
      @init_error : Exception?
      @thread : Garnet::OwnerThread?
      @capture_wanted = false
      @captured : G::Image?
      @frames_rendered = Atomic(UInt64).new(0_u64)
      @scene_jobs_rendered = Atomic(UInt64).new(0_u64)

      # The render thread's renderer timings (set before `#initialize` returns).
      getter gpu_timings : G::GPUTimings?
      # The render thread's frame profiler (set before `#initialize` returns).
      getter frame_profiler : G::FrameProfiler?

      {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
        @presenter : MetalLayerPresenter? = nil
      {% end %}

      def initialize(@window : Garnet::Platform::Window, @snapshot_writer : RawSnapshotWriter? = nil)
        {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
          @presenter = MetalLayerPresenter.new(@window.native_handles.metal_layer)
        {% end %}
        start_thread
      end

      private def start_thread : Nil
        @thread = Garnet::Editor.owner_thread("garnet-editor-render") { run_loop }
        @queue_mutex.synchronize do
          until @ready || @init_error
            @ready_cond.wait(@queue_mutex)
          end
          if err = @init_error
            raise err
          end
        end
      end

      def frames_rendered : UInt64
        @frames_rendered.get(:acquire)
      end

      def scene_jobs_rendered : UInt64
        @scene_jobs_rendered.get(:acquire)
      end

      def latest_scene_tex(editor_mode : Bool = true) : Tuple(G::Texture?, UInt64)
        editor_mode ? @latest_scene_tex.load_versioned : @latest_game_tex.load_versioned
      end

      def game_tex_alloc_version : UInt64
        @game_tex_alloc_version.get(:acquire)
      end

      def pending? : Bool
        @queue_mutex.synchronize { !@pending.nil? }
      end

      def submit(drawing : G::Drawing, width : Int32, height : Int32,
                 scene_job : ViewportJob? = nil, game_job : ViewportJob? = nil,
                 snapshot_path : String? = nil,
                 game_rect : Tuple(Int32, Int32, Int32, Int32)? = nil,
                 ui_capture : UIPixelCapture? = nil) : Nil
        @queue_mutex.synchronize do
          @submitted_seq &+= 1
          merged_scene = scene_job || @pending.try(&.scene_job)
          merged_game = game_job || @pending.try(&.game_job)
          @pending = FramePacket.new(drawing, width, height, merged_scene, merged_game, @submitted_seq,
            snapshot_path: snapshot_path, game_rect: game_rect, ui_capture: ui_capture || @pending.try(&.ui_capture))
          @cond.signal
        end
      end

      def wait_idle(timeout : Time::Span = 150.milliseconds) : Nil
        @queue_mutex.synchronize do
          return if @stop
          target_seq = @submitted_seq
          deadline = Time.instant + timeout
          while @completed_seq < target_seq && !@stop
            remaining = deadline - Time.instant
            break if remaining <= Time::Span.zero
            @done_cond.wait(@queue_mutex, remaining) { break }
          end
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
        @stop_flag.set(true, :release)
        @queue_mutex.synchronize do
          @stop = true
          @pending = nil
          {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
            @renderer_ref.try &.request_abort
          {% end %}
          @cond.signal
          @done_cond.broadcast
          until @stopped
            @done_cond.wait(@queue_mutex)
          end
        end
        @thread = nil
      end

      private def with_gpu_lock(&)
        {% if flag?(:darwin) && !(flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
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

      private def create_renderer : Renderer
        {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
          created = Garnet::Metal::Renderer.new
          created.auto_collect_interval = 3.seconds
          created.parallel_for = ->(count : Int32, body : Proc(Int32, Nil)) do
            Garnet::Jobs.shared.parallel_for(count, chunk_size: 1) do |range, _|
              range.each { |idx| body.call(idx) }
            end
          end
          created
        {% else %}
          @window.make_gl_context_current
          with_gpu_lock do
            @window.gl_swap_interval = 1
            created = Garnet::OpenGL::Renderer.new
            created.auto_collect_interval = 3.seconds
            created
          end
        {% end %}
      end

      private def run_loop : Nil
        renderer : Renderer? = nil
        prev_tex : G::Texture? = nil
        cur_tex : G::Texture? = nil
        prev_game_tex : G::Texture? = nil
        cur_game_tex : G::Texture? = nil
        thumb_tex : G::Texture? = nil
        cached_ui_drawing : G::Drawing? = nil
        cached_ui_w = 0
        cached_ui_h = 0
        cached_ui_draws : Array(G::Draw)? = nil
        cached_ui_ephemeral = [] of G::Mesh
        non_simple_ui_drawing : G::Drawing? = nil
        begin
          r = create_renderer
          renderer = r
          @gpu_timings = r.gpu_timings
          @frame_profiler = r.frame_profiler
          @queue_mutex.synchronize do
            @renderer_ref = r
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
            # Wake the main UI thread as soon as we claim the queued slot so
            # it can prepare the next frame in parallel with GPU rendering at
            # a steady VSync cadence without overwriting `@pending`.
            @window.wake_events if !pkt.game_job.nil? || !pkt.scene_job.nil?

            reallocated = false
            if capture_job = pkt.ui_capture
              with_gpu_lock { capture_job.render(r) }
              @window.wake_events
            end
            profiling_frame = r.begin_profile_frame
            profile_ended = false
            begin
              # Present the editor UI immediately on the very first frame so
              # the window never sits blank while initial 3D scene shaders and
              # textures warm up.
              if @frames_rendered.get(:relaxed) == 0_u64 && pkt.width > 0 && pkt.height > 0 && (!pkt.scene_job.nil? || !pkt.game_job.nil?)
                with_gpu_lock do
                  {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
                    r.with_frame_targets do
                      img = r.with_pass_hint("editor.ui") do
                        r.render(pkt.drawing, G::RenderTarget.new(pkt.width, pkt.height), samples: 1)
                      end
                      @presenter.try &.present(r, img)
                    end
                  {% else %}
                    r.with_frame_targets do
                      img = r.with_pass_hint("editor.ui") do
                        r.render(pkt.drawing, G::RenderTarget.new(pkt.width, pkt.height), samples: 1)
                      end
                      r.present(img, pkt.width, pkt.height)
                    end
                  {% end %}
                end
              end
              break if @stop_flag.get(:acquire)
              if job = pkt.scene_job
                if (existing = cur_tex) && existing.width == job.width && existing.height == job.height
                  with_gpu_lock do
                    r.render_into_texture(job.drawing, existing, samples: job.samples)
                  end
                  @scene_jobs_rendered.add(1_u64, :release)
                else
                  new_tex = with_gpu_lock do
                    r.release(prev_tex) if prev_tex
                    r.render(job.drawing, G::RenderTarget.new(job.width, job.height), samples: job.samples)
                  end
                  prev_tex = cur_tex
                  cur_tex = new_tex
                  @latest_scene_tex.publish(new_tex)
                  @scene_jobs_rendered.add(1_u64, :release)
                  @window.wake_events
                  reallocated = true
                end
              end
              break if @stop_flag.get(:acquire)
              if gjob = pkt.game_job
                if (existing = cur_game_tex) && existing.width == gjob.width && existing.height == gjob.height
                  with_gpu_lock do
                    r.render_into_texture(gjob.drawing, existing, samples: gjob.samples)
                  end
                  @scene_jobs_rendered.add(1_u64, :release)
                else
                  new_tex = with_gpu_lock do
                    r.release(prev_game_tex) if prev_game_tex
                    r.render(gjob.drawing, G::RenderTarget.new(gjob.width, gjob.height), samples: gjob.samples)
                  end
                  prev_game_tex = cur_game_tex
                  cur_game_tex = new_tex
                  @latest_game_tex.publish(new_tex)
                  @game_tex_alloc_version.add(1_u64, :release)
                  @scene_jobs_rendered.add(1_u64, :release)
                  reallocated = true
                end
              end
              break if @stop_flag.get(:acquire)
              if reallocated
                cached_ui_drawing = nil
                cached_ui_draws = nil
                cached_ui_ephemeral.each { |mesh| r.release(mesh) }
                cached_ui_ephemeral.clear
                non_simple_ui_drawing = nil
                @window.wake_events
              end

              if pkt.width > 0 && pkt.height > 0 && !@stop_flag.get(:acquire)
                with_gpu_lock do
                  capture = @queue_mutex.synchronize { @capture_wanted }
                  snap_path = pkt.snapshot_path
                  need_2d_snap = !snap_path.nil? && cur_game_tex.nil?
                  direct_draws : Array(G::Draw)? = nil
                  unless capture || need_2d_snap
                    if pkt.drawing.same?(cached_ui_drawing) && pkt.width == cached_ui_w && pkt.height == cached_ui_h && (cached = cached_ui_draws)
                      direct_draws = cached
                    elsif !pkt.drawing.same?(non_simple_ui_drawing)
                      if flattened = r.flatten_simple_2d?(pkt.drawing, pkt.width, pkt.height)
                        cached_ui_ephemeral.each { |mesh| r.release(mesh) }
                        cached_ui_ephemeral.clear
                        batched = G::DrawBatcher2D.batch(flattened, cached_ui_ephemeral)
                        cached_ui_drawing = pkt.drawing
                        cached_ui_w = pkt.width
                        cached_ui_h = pkt.height
                        cached_ui_draws = batched
                        direct_draws = batched
                      else
                        non_simple_ui_drawing = pkt.drawing
                      end
                    end
                  end
                  {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
                    r.with_frame_targets do
                      img = r.with_pass_hint("editor.ui") do
                        if draws = direct_draws
                          r.render(draws, G::RenderTarget.new(pkt.width, pkt.height))
                        else
                          r.render(pkt.drawing, G::RenderTarget.new(pkt.width, pkt.height), samples: 1)
                        end
                      end
                      if capture
                        readback = r.readback(img)
                        @queue_mutex.synchronize do
                          @captured = readback
                          @capture_wanted = false
                        end
                        @window.wake_events
                      end
                      @presenter.try &.present(r, img)
                      if need_2d_snap && (spath = snap_path) && (writer = @snapshot_writer)
                        thumb_tex, thumb_img = Host.capture_preview_thumbnail(r, img, pkt.game_rect, thumb_tex)
                        writer.enqueue(spath, thumb_img) if thumb_img
                      end
                    end
                  {% else %}
                    if draws = direct_draws
                      r.with_pass_hint("editor.ui") do
                        r.present(draws, pkt.width, pkt.height)
                      end
                    else
                      r.with_frame_targets do
                        img = r.with_pass_hint("editor.ui") do
                          r.render(pkt.drawing, G::RenderTarget.new(pkt.width, pkt.height), samples: 1)
                        end
                        if capture
                          readback = r.readback(img)
                          @queue_mutex.synchronize do
                            @captured = readback
                            @capture_wanted = false
                          end
                          @window.wake_events
                        end
                        r.present(img, pkt.width, pkt.height)
                        if need_2d_snap && (spath = snap_path) && (writer = @snapshot_writer)
                          thumb_tex, thumb_img = Host.capture_preview_thumbnail(r, img, pkt.game_rect, thumb_tex)
                          writer.enqueue(spath, thumb_img) if thumb_img
                        end
                      end
                    end
                  {% end %}
                  r.end_profile_frame(profiling_frame)
                  profile_ended = true
                  if !need_2d_snap && (spath = snap_path) && (gtex = cur_game_tex) && (writer = @snapshot_writer)
                    thumb_tex, thumb_img = Host.capture_preview_thumbnail(r, gtex, nil, thumb_tex)
                    writer.enqueue(spath, thumb_img) if thumb_img
                  end
                  {% unless flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
                    @window.swap_gl_buffers
                  {% end %}
                end
                # If no frame was queued during this render, wake the main UI
                # thread immediately after VSync so live preview stays paced.
                if (!pkt.game_job.nil? || !pkt.scene_job.nil?) && !pending?
                  @window.wake_events
                end
              end
            rescue ex
              {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
                break if ex.is_a?(Garnet::Metal::AbortedError)
              {% end %}
              # Log and recover on the next frame instead of letting a
              # transient single-frame error permanently exit the render
              # thread and freeze the editor window.
              STDERR.puts "Garnet::Editor::Host frame render error: #{ex.inspect_with_backtrace}"
              cached_ui_drawing = nil
              cached_ui_draws = nil
              cached_ui_ephemeral.each { |mesh| r.release(mesh) }
              cached_ui_ephemeral.clear
              non_simple_ui_drawing = nil
              @queue_mutex.synchronize do
                @capture_wanted = false
              end
            ensure
              unless profile_ended
                with_gpu_lock { r.end_profile_frame(profiling_frame) } rescue nil
              end
            end
            next if pkt.width <= 0 || pkt.height <= 0
            @frames_rendered.add(1_u64, :release)
            @queue_mutex.synchronize do
              @completed_seq = pkt.seq if pkt.seq > @completed_seq
              @done_cond.broadcast
            end
          end
        rescue ex
          @queue_mutex.synchronize do
            @init_error = ex unless @ready
            @ready_cond.signal
            @done_cond.broadcast
          end
          STDERR.puts "Garnet::Editor::Host render thread error: #{ex.inspect_with_backtrace}" if @ready
        ensure
          @queue_mutex.synchronize { @renderer_ref = nil }
          if r = renderer
            @latest_scene_tex.publish(nil)
            @latest_game_tex.publish(nil)
            with_gpu_lock do
              cached_ui_ephemeral.each { |mesh| r.release(mesh) }
              cached_ui_ephemeral.clear
              r.release(cur_tex) if cur_tex
              r.release(prev_tex) if prev_tex
              r.release(cur_game_tex) if cur_game_tex
              r.release(prev_game_tex) if prev_game_tex
              r.release(thumb_tex) if thumb_tex
              r.collect
              r.close
            end
          end
          {% unless flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
            @window.detach_gl_context
          {% end %}
          @queue_mutex.synchronize do
            @stopped = true
            @done_cond.broadcast
          end
        end
      end
    end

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

    # Opens a desktop window through whichever `garnet-platform-*` host shard
    # was compiled in (`appkit`, `win32`, `wayland`, `sdl3`, or `glfw`).
    def self.open_window(options : Garnet::Platform::WindowOptions, &)
      {% if flag?(:garnet_host_appkit) && flag?(:darwin) %}
        Garnet::Platform::AppKitHost.open(options) { |window| yield window }
      {% elsif flag?(:garnet_host_win32) && flag?(:win32) %}
        Garnet::Platform::Win32Host.open(options) { |window| yield window }
      {% elsif flag?(:garnet_host_wayland) && flag?(:linux) %}
        Garnet::Platform::WaylandHost.open(options) { |window| yield window }
      {% elsif flag?(:garnet_host_sdl3) %}
        Garnet::Platform::SDL3Host.open(options) { |window| yield window }
      {% else %}
        Garnet::Platform::GLFWPlatformHost.open(options) { |window| yield window }
      {% end %}
    end

    # The keymap chord (see `Chord`) for a neutral key press. ⌘ and Ctrl are
    # both the command modifier.
    def self.chord(key : Garnet::Input::Key, mods : Garnet::Input::Modifiers) : String
      Chord.from(key.to_s.downcase,
        mod: mods.super? || mods.control?,
        alt: mods.alt?,
        shift: mods.shift?)
    end

    # Runs the command a key press is bound to in the active mode.
    def self.handle_shortcut(editor : Workspace, key : Garnet::Input::Key, mods : Garnet::Input::Modifiers) : Bool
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
                 configure_scene : Proc(Garnet::World, Nil)? = nil,
                 configure_preview : Proc(Garnet::World, Nil)? = nil,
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
        configure_scene: configure_scene,
        configure_preview: configure_preview,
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
                 extensions : Extensions = Extensions.new,
                 configure_scene : Proc(Garnet::World, Nil)? = nil,
                 configure_preview : Proc(Garnet::World, Nil)? = nil) : Nil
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
        configure_scene: configure_scene,
        configure_preview: configure_preview,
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
                              configure_scene : Proc(Garnet::World, Nil)?,
                              configure_preview : Proc(Garnet::World, Nil)?,
                              configure_registry : Proc(SceneData::Registry, Nil)?) : Nil
      resolved_dir = project_dir || ENV["GARNET_PROJECT"]? || CLI::Project.find(Dir.current) ||
                     raise Error.new("No #{CLI::Project::FILENAME} found")
      project = Project.open(resolved_dir)
      active_session : ProjectSession? = nil
      resolve_asset = ->(id : String) : String? do
        project.resolve_asset_file?(id) ||
        active_session.try { |session| session.database.entry?(id).try { |entry| File.join(session.database.root, entry.path) } }
      end
      resolved_tex = texture_resolver || default_texture_resolver(project, resolve_asset)
      resolved_model = default_model_loader(project, resolve_asset)
      resolved_lod_model = default_lod_model_loader(project, resolve_asset)

      registry_factory = ->(_proj : Project) do
        reg = SceneData::Registry.new
        reg.model_loader = resolved_model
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
      active_session = session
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
        editor.image_loader = editor.code_pane.image_loader
      {% end %}

      router = U::Router.new(on_error: ->(error : Exception) { editor.report(error) })
      win_title = title || "Garnet Editor — #{project.name}"
      win_w, win_h = capture_dir ? {1440, 900} : {width, height}
      graphics_api = {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
                       Garnet::Platform::GraphicsAPI::Metal
                     {% else %}
                       Garnet::Platform::GraphicsAPI::OpenGL
                     {% end %}
      window_options = Garnet::Platform::WindowOptions.new(
        width: win_w,
        height: win_h,
        title: win_title,
        visible: capture_dir.nil?,
        graphics_api: graphics_api,
      )

      open_window(window_options) do |window|
        use_render_thread = capture_dir.nil?

        snapshot_writer = RawSnapshotWriter.new
        sync_thumb_tex : G::Texture? = nil
        last_sync_game_tex : G::Texture? = nil
        sync_renderer : Renderer? = nil
        render_thread : RenderThread? = nil
        {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
          sync_presenter : MetalLayerPresenter? = nil
        {% end %}
        if use_render_thread
          {% unless flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
            window.detach_gl_context
          {% end %}
          render_thread = RenderThread.new(window, snapshot_writer)
        else
          sync_renderer = Renderer.new
          {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
            sync_renderer.parallel_for = ->(count : Int32, body : Proc(Int32, Nil)) do
              Garnet::Jobs.shared.parallel_for(count, chunk_size: 1) do |range, _|
                range.each { |idx| body.call(idx) }
              end
            end
            sync_presenter = MetalLayerPresenter.new(window.native_handles.metal_layer) if capture_dir.nil?
          {% end %}
        end

        editor.preview_snapshot_flusher = -> do
          render_thread.try &.wait_idle
          snapshot_writer.flush
        end

        editor.gpu_timings = render_thread.try(&.gpu_timings) || sync_renderer.try(&.gpu_timings)
        editor.frame_profiler = render_thread.try(&.frame_profiler) || sync_renderer.try(&.frame_profiler)
        if ui_rthread = render_thread
          editing_tick = 0_u64
          editor.ui_external_revision = -> do
            input_key = router.idle_input_key
            editing_tick &+= 1 unless input_key
            {input_key, editing_tick, ui_rthread.game_tex_alloc_version}.hash
          end
        end

        scene_helper = Garnet::Scene.new
        world_times = {} of Garnet::World => Float32
        world_doc_revs = {} of Garnet::World => UInt64
        scene_settle_until = Time.instant + 2.seconds
        cached_scene_key : SceneCacheKey? = nil
        cached_scene_draws = [] of Tuple(String, G::Draw3D)
        cached_scene_frame : G::Frame3D? = nil
        cached_game_key : SceneCacheKey? = nil
        cached_game_frame : G::Frame3D? = nil
        pending_scene_job : ViewportJob? = nil
        pending_game_job : ViewportJob? = nil
        last_interact_at : Time::Instant? = nil

        # The World plugins 3D scenes need, matching `DefaultPlugins`:
        # - Scene view (`simulate: false`) keeps colliders for queries and
        #   foliage footprints while preserving the authored state.
        # - Game Preview and sandboxes (`simulate: true`) run full physics,
        #   character locomotion, `CameraFollow3D`, triggers, and floating popups
        #   so camera framing and world behavior match a standalone player build.
        install_world3d = ->(pw : Garnet::World, simulate : Bool) do
          {% if Garnet.has_constant?(:Physics3D) && Garnet::Physics3D.has_constant?(:Scene) %}
            pw.add_plugin(Garnet::Physics3D::Scene::Plugin.new(simulate: simulate))
            {% if Garnet::Physics3D::Scene.has_constant?(:TriggersPlugin) %}
              pw.require_plugin(Garnet::Physics3D::Scene::TriggersPlugin) if simulate
            {% end %}
          {% end %}
          pw.add_plugin(Garnet::Scene::Terrain3DPlugin.new(texture_resolver: resolved_tex))
          pw.add_plugin(Garnet::Scene::WaterPlane3DPlugin.new)
          pw.add_plugin(Garnet::Scene::Foliage3DPlugin.new(texture_resolver: resolved_tex))
          pw.add_plugin(Garnet::Scene::Particles3DPlugin.new)
          pw.add_plugin(Garnet::Scene::LightShafts3DPlugin.new)
          pw.add_plugin(Garnet::Scene::Flipbook3DPlugin.new(texture_resolver: resolved_tex))
          pw.add_plugin(Garnet::Scene::Atmosphere3DPlugin.new(texture_resolver: resolved_tex))
          if simulate
            pw.resource(Garnet::SceneData::AnimationLibrary) { editor.animation_library }
            pw.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: editor.registry))
            pw.require_plugin(Garnet::Scene::CharacterController3DPlugin)
            pw.require_plugin(Garnet::Scene::CameraFollow3DPlugin)
            pw.require_plugin(Garnet::Scene::FloatingPopupPlugin)
            {% if Garnet.has_constant?(:Behaviors) && Garnet::Behaviors.has_constant?(:Plugins) %}
              pw.add_plugins(Garnet::Behaviors::Plugins.new)
            {% end %}
            configure_preview.try &.call(pw)
          else
            configure_scene.try &.call(pw)
          end
          pw.add_plugin(Garnet::Scene::Model3DLoaderPlugin.new(resolved_model, lod_loader: resolved_lod_model))
          nil
        end
        editor.sandbox_world_setup = ->(pw : Garnet::World) { install_world3d.call(pw, true) }
        editor.preview_world_setup = ->(pw : Garnet::World, _inst : SceneData::Instance) do
          unless world_times.has_key?(pw)
            install_world3d.call(pw, true)
            world_times[pw] = 0_f32
            pw.frame(0.001_f32)
          end
          nil
        end

        # Mode activation can create a sandbox immediately. Install its loaders first.
        editor.restore_session(activate: scene.nil?) unless capture_dir
        # A Preview running when Rebuild Editor restarted the editor resumes.
        editor.resume_preview unless capture_dir
        ENV[CLI::EDITOR_BUILD_ERRORS_ENV]?.try { |log| editor.show_build_errors(log) unless log.empty? }
        ENV["GARNET_EDITOR_MODE"]?.try { |mode_id| editor.set_mode(mode_id) if editor.plugins.mode?(mode_id) }

        sync_world3d = ->(instance : SceneData::Instance, scene_time : Float32, editor_mode : Bool) do
          root = instance.root
          return if root.dead?
          # A sandbox stage runs and advances its own World.
          return if editor.sandboxes.any? { |stage| stage.instance.try(&.root.same?(root)) }
          pw = root.world || begin
            created = Garnet::World.new
            created.adopt(root)
            created
          end
          first_sync = !world_times.has_key?(pw)
          if first_sync
            install_world3d.call(pw, !editor_mode)
            world_times[pw] = scene_time
            scene_settle_until = Time.instant + 2.seconds if editor_mode
          end
          # In Preview mode (!editor_mode), `viewport.advance(delta)` (or
          # `viewport.step`) already advances `pw.schedule` once per frame.
          # Only run a single bootstrap frame on first sight so 3D plugins
          # initialize before the first draw without double-stepping gameplay.
          if !editor_mode
            pw.frame(0.001_f32) if first_sync
            return
          end
          doc_rev = editor.document.revision
          doc_changed = world_doc_revs[pw]? != doc_rev
          if doc_changed
            world_doc_revs[pw] = doc_rev
            scene_settle_until = Time.instant + 1.5.seconds
          end
          now_sync = Time.instant
          jobs_busy = !pw.jobs.idle?
          if jobs_busy
            scene_settle_until = now_sync + 0.75.seconds
          end
          should_tick = first_sync || doc_changed || editor.viewport.live_scene? || jobs_busy || now_sync < scene_settle_until
          return unless should_tick
          prev_struct = pw.structure_revision
          prev_t = world_times[pw]
          dt = (scene_time - prev_t).clamp(0_f32, 0.1_f32)
          world_times[pw] = scene_time
          pw.frame(dt > 0_f32 ? dt : 0.001_f32)
          if pw.structure_revision != prev_struct
            scene_settle_until = now_sync + 1.second
          end
        end

        game_tick = 0
        editor.viewport.scene_renderer = ->(canvas : G::Recorder, instance : SceneData::Instance, camera : Garnet::Entity, target : G::RenderTarget, rect : Garnet::Math::Rect, selected : Garnet::Entity?, draws_out : Array(Tuple(String, G::Draw3D)), editor_mode : Bool) do
          sync_world3d.call(instance, editor.viewport.scene_time, editor_mode)
          live_tick = if !editor_mode
                        game_tick &+= 1 unless editor.viewport.paused?
                        game_tick
                      elsif editor.viewport.live_scene?
                        (editor.viewport.scene_time * 60_f32).to_i
                      else
                        0
                      end
          phys_w = {target.width.to_f32, rect.width}.max
          phys_h = {target.height.to_f32, rect.height}.max
          scale_3d = {1.0_f32, 1280_f32 / {phys_w, 1_f32}.max, 800_f32 / {phys_h, 1_f32}.max}.min
          tw = {(phys_w * scale_3d).round.to_i, 16}.max
          th = {(phys_h * scale_3d).round.to_i, 16}.max
          rt = G::RenderTarget.new(tw, th)

          clear_col = Garnet::Color.new(0.11_f32, 0.13_f32, 0.17_f32, 1.0_f32)
          view_mode = editor_mode ? editor.viewport.debug_view : G::DebugView3D::Lit
          job_rect = Garnet::Math::Rect.new(0_f32, 0_f32, tw.to_f32, th.to_f32)

          # A cached texture may still show an earlier camera or screen.
          # Submit interactive surfaces with their owning editor frame.
          if !sync_renderer && editor.viewport.collecting_panels?
            scene_helper.draw_3d(canvas, instance.root, camera, rt, rect, clear_col) do |owner, draw|
              editor.viewport.record_panel_draw(owner, draw)
            end
          elsif sr = sync_renderer
            sync_frame : G::Frame3D? = nil
            drawing = G::Drawing.record do |rec|
              sync_frame = scene_helper.draw_3d(rec, instance.root, camera, rt, job_rect, clear_col, debug_view: view_mode) do |entity, draw|
                editor.viewport.record_panel_draw(entity, draw) unless editor_mode
                if nid = instance.node_id?(entity)
                  draws_out << {nid, draw}
                end
              end
            end
            tex = sr.render(drawing, rt, samples: 1)
            last_sync_game_tex = tex unless editor_mode
            blit_aspect_preserving(canvas, tex, rect)
            sync_frame.not_nil!
          else
            cam_world = scene_helper.world_transform_3d(camera)
            cam_settings = camera[Garnet::Scene::Components::Camera3D]?
            root_id = instance.node_id?(instance.root) || "world"
            sel_id = selected.try { |e| instance.node_id?(e) }
            world_struct_rev = instance.root.world.try(&.structure_revision) || 0_u64
            key = SceneCacheKey.new(
              editor_mode ? {editor.document.revision, world_struct_rev}.hash : (instance.root.world.try(&.revision) || 0_u64),
              editor_mode ? nil : instance.root, root_id, sel_id, camera,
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

            if rthread = render_thread
              tex, _ = rthread.latest_scene_tex(editor_mode)
              blit_aspect_preserving(canvas, tex, rect) if tex
            end
            out_frame
          end
        end

        input = Garnet::Platform::UIInput.new(window, router, escape_closes: false,
          on_unhandled_key: ->(key : Garnet::Input::Key, transition : Garnet::Input::Transition, mods : Garnet::Input::Modifiers) {
            if transition.press? && !editor.preview_keyboard?(router)
              handle_shortcut(editor, key, mods)
            end
          },
          on_unhandled_scroll: ->(x : Float32, y : Float32, delta : Float32) {
            last_interact_at = Time.instant if editor.viewport.inside_scene?(x, y)
            editor.viewport.scroll(x, y, delta)
          },
          on_unhandled_drop: ->(paths : Array(String), _x : Float32, _y : Float32) {
            editor.command { editor.drop_files(paths) }
            nil
          })
        editor.drag_session = -> { router.drag }
        editor.dynamic_components_wake = -> { window.wake_events }

        begin
          Dir.mkdir_p(capture_dir) if capture_dir
          clock = Time.instant
          immediate = true
          active = false
          allow_quit = false
          capture_frames = 0
          window_focused = window.focused?
          cached_scaled_src : G::Drawing? = nil
          cached_scaled_factor = {0_f32, 0_f32}
          cached_scaled_drawing : G::Drawing? = nil
          last_idle_key : UInt64? = nil
          idle_key = ->(fb_w : Int32, fb_h : Int32, lw : Int32, lh : Int32) do
            if state = editor.idle_state_key(router)
              scene_tex_ver = render_thread.try(&.latest_scene_tex(true).[1]) || 0_u64
              game_tex_ver = render_thread.try(&.latest_scene_tex(false).[1]) || 0_u64
              scene_jobs_done = render_thread.try(&.scene_jobs_rendered) || 0_u64
              {fb_w, fb_h, lw, lh, scene_tex_ver, game_tex_ver, scene_jobs_done, state}.hash
            end
          end

          until window.closed?
            # A camera drag (right or middle button, routed as UI events) keeps frames coming.
            last_interact_at = Time.instant if editor.viewport.camera_dragging?
            settling = last_interact_at.try { |t| (Time.instant - t).total_milliseconds < 180.0 } || false
            unless capture_dir || immediate
              wait_timeout = if editor.viewport.running?
                               16.milliseconds
                             elsif active || settling || editor.jobs_pending?
                               8.milliseconds
                             else
                               50.milliseconds
                             end
              window.wait_events(wait_timeout)
            end
            had_events = false
            window.poll_events do |event|
              had_events = true
              window_focused = event.focused if event.kind.focus?
              if window_focused && event.kind.key? && !event.transition.release? && (event.modifiers.super? || event.modifiers.control?)
                next if editor.dispatch_toolbar_shortcut(chord(event.key, event.modifiers), router, repeat: event.transition.repeat?)
              end
              if editor.sync_preview_input(router, focused: window_focused)
                case event.kind
                when .key?
                  router.blur if router.focused?
                  editor.viewport.forward_key(event.key, event.transition, event.modifiers) unless event.key.unknown?
                  next
                when .text?
                  event.text.each_char { |ch| editor.viewport.forward_text(ch) }
                  next
                end
              end
              input.handle(event)
            end
            if editor.poll_ui_devices(input, router, focused: window_focused && !window.iconified?) { |pads| window.poll_gamepads(pads) }
              had_events = true
            end
            # Background jobs and the MCP server run on fibers of this thread.
            Fiber.yield if editor.jobs_pending? || editor.mcp

            if window.closed?
              if !allow_quit && capture_dir.nil? && editor.code_pane.dirty?
                window.close_requested = false
                unless editor.code_pane.confirm_open?
                  editor.code_pane.request_close_all do
                    allow_quit = true
                    window.close_requested = true
                  end
                end
              else
                break
              end
            end
            break if editor.restart_requested?
            break if frame_capture.try(&.done?)

            # Backpressure during live preview/scene playback: wait for
            # RenderThread to claim `@pending` at the next VSync edge instead of
            # preparing tiny 2 ms frames that overwrite `@pending` and spike GC.
            if capture_dir.nil? && screenshots.empty? && editor.viewport.running? && (rthread = render_thread) && rthread.pending?
              next
            end

            fb_w, fb_h = window.framebuffer_size
            lw, lh = window.logical_size
            if (capture_dir.nil? && window.iconified?) ||
               fb_w <= 0 || fb_h <= 0 || lw <= 0 || lh <= 0
              immediate = active = false
              next
            end

            # True idle fast-path: when no input events arrived, nothing is
            # animating, and background polls didn't change any state, skip full
            # UI layout, 3D scene extraction, and GPU presentation completely.
            if capture_dir.nil? && !immediate && !had_events && !active && !settling &&
               !editor.viewport.running? && screenshots.empty? && router.idle_input_key &&
               Time.instant >= scene_settle_until
              editor.poll_idle
              next if last_idle_key && idle_key.call(fb_w, fb_h, lw, lh) == last_idle_key
            end

            editor.sync_preview_input(router, focused: window_focused)

            now = Time.instant
            scale = {fb_w.to_f32 / lw, fb_h.to_f32 / lh}
            delta = active ? now - clock : Time::Span.zero
            clock = now

            pending_scene_job = nil
            pending_game_job = nil
            last_sync_game_tex = nil
            pres : WorkshopViewport::Presentation? = nil
            capture_done = false

            {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
              window.sync_metal_layer(fb_w, fb_h, scale[0].to_f64)
            {% end %}

            if sr = sync_renderer
              target_image : G::Texture? = nil
              sr.with_frame_targets do
                p = editor.prepare_frame(lw.to_f32, lh.to_f32, scale, delta)
                editor.take_ui_capture.try(&.render(sr))
                pres = p
                d = G::Drawing.record do |canvas|
                  canvas.scale(*scale)
                  canvas.draw(p.frame.drawing)
                end
                img = sr.render(d, G::RenderTarget.new(fb_w, fb_h), samples: 1)
                target_image = img
                {% if flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
                  sync_presenter.try &.present(sr, img)
                {% else %}
                  sr.present(img, fb_w, fb_h)
                {% end %}
                if spath = editor.take_preview_snapshot_path
                  if gtex = last_sync_game_tex
                    sync_thumb_tex, thumb_img = Host.capture_preview_thumbnail(sr, gtex, nil, sync_thumb_tex)
                    snapshot_writer.enqueue(spath, thumb_img) if thumb_img
                  else
                    sync_thumb_tex, thumb_img = Host.capture_preview_thumbnail(sr, img, editor.game_panel_pixel_rect(scale), sync_thumb_tex)
                    snapshot_writer.enqueue(spath, thumb_img) if thumb_img
                  end
                end
                unless screenshots.empty?
                  png = png_bytes(sr.readback(img))
                  screenshots.each(&.call(png))
                  screenshots.clear
                end
                if cdir = capture_dir
                  capture_frames += 1
                  if capture_frames >= 2
                    save_png(sr, img, File.join(cdir, "editor.png"))
                    capture_done = true
                  end
                end
              end
            else
              p = editor.prepare_frame(lw.to_f32, lh.to_f32, scale, delta)
              pres = p
              d = if p.frame.drawing.same?(cached_scaled_src) && scale == cached_scaled_factor && (sd = cached_scaled_drawing)
                    sd
                  else
                    built = G::Drawing.record do |canvas|
                      canvas.scale(*scale)
                      canvas.draw(p.frame.drawing)
                    end
                    cached_scaled_src = p.frame.drawing
                    cached_scaled_factor = scale
                    cached_scaled_drawing = built
                    built
                  end
              snap_path = editor.take_preview_snapshot_path
              grect = snap_path ? editor.game_panel_pixel_rect(scale) : nil
              render_thread.not_nil!.submit(d, fb_w, fb_h, pending_scene_job, pending_game_job, snap_path, grect, editor.take_ui_capture)
            end

            p_val = pres.not_nil!
            editor.viewport.present(p_val)
            # Present can consume a focus request. Draw the new caret before idling.
            drawn_input = router.idle_input_key
            input.present(p_val.frame)
            if sync_renderer
              {% unless flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}
                window.swap_gl_buffers
              {% end %}
              break if capture_done
            end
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
            frame_capture.try { |capture| screenshots << capture.saver if capture.frame_drawn }
            active = editor.viewport.running? || editor.jobs_pending? || settling ||
                     !screenshots.empty? || frame_capture.try(&.needs_frame?) || editor.view.needs_frame?
            immediate = !screenshots.empty? || (!sync_renderer.nil? && editor.viewport.running?)
            last_idle_key = if pending_scene_job.nil? && pending_game_job.nil? && !active && !immediate &&
                               drawn_input == router.idle_input_key
                              idle_key.call(fb_w, fb_h, lw, lh)
                            end
          end
        ensure
          window.visible = false unless capture_dir
          render_thread.try &.stop
          if sr = sync_renderer
            if st = sync_thumb_tex
              sr.release(st)
            end
            sr.close
          end
          snapshot_writer.stop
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

    private def self.default_texture_resolver(project : Project,
                                              resolve_asset : Proc(String, String?)? = nil) : Proc(String, G::Texture?)?
      {% if Garnet::Graphics.has_constant?(:STBDecoder) %}
        lock = Thread::Mutex.new
        cache = {} of String => G::Texture
        decoder = G::STBDecoder.new
        ->(id : String) : G::Texture? do
          cached = lock.synchronize { cache[id]? }
          return cached if cached
          path = (resolve_asset ? resolve_asset.call(id) : project.resolve_asset_file?(id)) || return nil
          tex = G::Texture.load(Garnet::Content::FileSource.new(path), decoder)
          lock.synchronize { cache[id] = tex }
rescue Exception
  nil
        end
      {% else %}
        nil
      {% end %}
    end

    private def self.default_model_loader(project : Project,
                                          resolve_asset : Proc(String, String?)? = nil) : Garnet::Scene::Model3DLoaderPlugin::Loader?
      {% if Garnet.has_constant?(:GLTF) %}
        lock = Thread::Mutex.new
        cache = {} of Tuple(String, Time) => Array(G::Draw3D)
        tex_cache = {} of String => G::Texture
        tex_lock = Mutex.new
        decoder = {% if Garnet::Graphics.has_constant?(:STBDecoder) %}G::STBDecoder.new{% else %}nil{% end %}
        ->(id : String) : Array(G::Draw3D)? do
          path = (resolve_asset ? resolve_asset.call(id) : project.resolve_asset_file?(id)) || return nil
          mtime = File.info(path).modification_time
          key = {path, mtime}
          cached = lock.synchronize { cache[key]? }
          return cached if cached
          base_dir = File.dirname(path)
          asset = Garnet::GLTF.load(
            Garnet::Content::FileSource.new(path),
            resolve: ->(uri : String) : Garnet::Content::Source {
              Garnet::Content::FileSource.new(File.expand_path(uri, base_dir))
            },
            decoder: decoder,
            texture_cache: tex_cache,
            texture_cache_lock: tex_lock,
          )
          draws = asset.pose.draws
          lock.synchronize { cache[key] = draws }
        rescue Exception
          nil
        end
      {% else %}
        nil
      {% end %}
    end

    private def self.default_lod_model_loader(project : Project,
                                              resolve_asset : Proc(String, String?)? = nil) : Garnet::Scene::Model3DLoaderPlugin::LODLoader?
      {% if Garnet.has_constant?(:GLTF) %}
        lock = Thread::Mutex.new
        cache = {} of Tuple(String, Time) => Array(Garnet::Scene::Components::LODDrawablesLevel3D)
        tex_cache = {} of String => G::Texture
        tex_lock = Mutex.new
        decoder = {% if Garnet::Graphics.has_constant?(:STBDecoder) %}G::STBDecoder.new{% else %}nil{% end %}
        ->(id : String) : Array(Garnet::Scene::Components::LODDrawablesLevel3D)? do
          path = (resolve_asset ? resolve_asset.call(id) : project.resolve_asset_file?(id)) || return nil
          mtime = File.info(path).modification_time
          key = {path, mtime}
          cached = lock.synchronize { cache[key]? }
          return cached if cached
          base_dir = File.dirname(path)
          asset = Garnet::GLTF.load(
            Garnet::Content::FileSource.new(path),
            resolve: ->(uri : String) : Garnet::Content::Source {
              Garnet::Content::FileSource.new(File.expand_path(uri, base_dir))
            },
            decoder: decoder,
            texture_cache: tex_cache,
            texture_cache_lock: tex_lock,
          )
          levels = if asset.has_lods?
                     asset.pose.lod_chain.map do |tier|
                       Garnet::Scene::Components::LODDrawablesLevel3D.new(tier.draws, tier.min_screen_fraction, tier.error)
                     end
                   else
                     [Garnet::Scene::Components::LODDrawablesLevel3D.new(asset.pose.draws, 0_f32, 0_f32)]
                   end
          lock.synchronize { cache[key] = levels }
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

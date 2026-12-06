{% skip_file unless flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}

require "glfw"
require "garnet-platform-glfw/objc"
require "garnet-renderer-metal"

@[Link(framework: "QuartzCore")]
@[Link(framework: "CoreGraphics")]
lib LibGarnetMetalLayer
  struct CGSize
    width : Float64
    height : Float64
  end

  fun color_space_create = CGColorSpaceCreateWithName(name : Void*) : Void*
  fun color_space_release = CGColorSpaceRelease(space : Void*) : Void
end

module Garnet::Editor
  # Attaches a `CAMetalLayer` to a `ClientAPI::None` GLFW `NSWindow` so
  # `Garnet::Metal::Renderer` can present directly into the window while
  # keeping `GLFW` event handling, `Garnet::UI::GLFWInput`, cursors, file
  # drops, and tablet pen hooks intact.
  class MetalSurface
    private alias ObjC = Garnet::Platform::ObjC

    @window : ::GLFW::Window
    @layer : Void*
    @content_view : Void*
    @sel_next_drawable : Void*
    @sel_texture : Void*
    @sel_set_contents_scale : Void*
    @sel_set_drawable_size : Void*
    @last_width = 0
    @last_height = 0
    @last_scale = 0.0
    @closed = false

    def initialize(@window : ::GLFW::Window)
      @sel_next_drawable = ObjC.sel("nextDrawable")
      @sel_texture = ObjC.sel("texture")
      @sel_set_contents_scale = ObjC.sel("setContentsScale:")
      @sel_set_drawable_size = ObjC.sel("setDrawableSize:")
      @layer = Pointer(Void).null
      @content_view = Pointer(Void).null

      begin
        attach_layer
      rescue ex
        close
        raise ex
      end
    end

    private def attach_layer : Nil
      ObjC.autorelease do
        ObjC.load_framework("QuartzCore")
        layer_cls = ObjC.cls("CAMetalLayer")
        raise Garnet::Graphics::BackendError.new("CAMetalLayer class unavailable") if layer_cls.null?

        raw_layer = ObjC::Msg.send(layer_cls, ObjC.sel("layer"))
        raise Garnet::Graphics::BackendError.new("Failed to create CAMetalLayer") if raw_layer.null?
        @layer = LibGarnetObjC.retain(raw_layer)

        device = ::Metal::Device.default
        begin
          send_void_ptr(@layer, ObjC.sel("setDevice:"), device.to_unsafe)
        ensure
          device.close
        end
        send_void_u64(@layer, ObjC.sel("setPixelFormat:"), ::Metal::PixelFormat::BGRA8Unorm_sRGB.value)
        send_void_bool(@layer, ObjC.sel("setFramebufferOnly:"), true)
        send_void_bool(@layer, ObjC.sel("setOpaque:"), true)
        send_void_bool(@layer, ObjC.sel("setDisplaySyncEnabled:"), true)

        srgb_name = ObjC.constant("kCGColorSpaceSRGB")
        unless srgb_name.null?
          color_space = LibGarnetMetalLayer.color_space_create(srgb_name)
          unless color_space.null?
            send_void_ptr(@layer, ObjC.sel("setColorspace:"), color_space)
            LibGarnetMetalLayer.color_space_release(color_space)
          end
        end

        ns_window = @window.cocoa_window
        @content_view = ObjC::Msg.send(ns_window, ObjC.sel("contentView"))
        raise Garnet::Graphics::BackendError.new("NSWindow has no contentView") if @content_view.null?
        send_void_bool(@content_view, ObjC.sel("setWantsLayer:"), true)
        send_void_ptr(@content_view, ObjC.sel("setLayer:"), @layer)
      end

      fb_w, fb_h = @window.framebuffer_size
      lw, _ = @window.size
      scale = lw > 0 ? fb_w.to_f64 / lw : 1.0
      sync_drawable_size(fb_w, fb_h, scale)
    end

    # Synchronizes the layer's backing pixel size and scale factor with the
    # window framebuffer. Call on the main thread before presenting.
    def sync_drawable_size(width : Int32, height : Int32, scale : Float64) : Nil
      return if @closed || @layer.null? || width <= 0 || height <= 0
      return if width == @last_width && height == @last_height && scale == @last_scale
      @last_width = width
      @last_height = height
      @last_scale = scale
      ObjC.autorelease do
        send_void_f64(@layer, @sel_set_contents_scale, scale) if scale > 0.0
        send_void_size(@layer, @sel_set_drawable_size, LibGarnetMetalLayer::CGSize.new(width: width.to_f64, height: height.to_f64))
      end
    end

    # Acquires the next `CAMetalDrawable` and presents *texture* into it using
    # *renderer*. Safe to call from a dedicated render thread. Returns `false`
    # when the drawable is temporarily unavailable (e.g. occluded window).
    def present(renderer : Garnet::Metal::Renderer, texture : Garnet::Graphics::Texture) : Bool
      return false if @closed || @layer.null?
      ::Metal.autoreleasepool do
        drawable_ptr = ObjC::Msg.send(@layer, @sel_next_drawable)
        return false if drawable_ptr.null?
        tex_ptr = ObjC::Msg.send(drawable_ptr, @sel_texture)
        return false if tex_ptr.null?
        drawable = ::Metal::Drawable.from_native(drawable_ptr)
        return false unless drawable
        destination = ::Metal::Texture.from_native(tex_ptr)
        unless destination
          drawable.close
          return false
        end
        begin
          renderer.present(texture, drawable, destination)
          true
        ensure
          destination.close
          drawable.close
        end
      end
    end

    def close : Nil
      return if @closed
      @closed = true
      ObjC.autorelease do
        unless @content_view.null? || @window.closed?
          send_void_ptr(@content_view, ObjC.sel("setLayer:"), Pointer(Void).null)
        end
        unless @layer.null?
          LibGarnetObjC.release(@layer)
          @layer = Pointer(Void).null
        end
      end
      @content_view = Pointer(Void).null
    end

    private def send_void_ptr(receiver : Void*, selector : Void*, argument : Void*) : Nil
      Proc(Void*, Void*, Void*, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(receiver, selector, argument)
    end

    private def send_void_u64(receiver : Void*, selector : Void*, value : UInt64) : Nil
      Proc(Void*, Void*, UInt64, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(receiver, selector, value)
    end

    private def send_void_bool(receiver : Void*, selector : Void*, value : Bool) : Nil
      Proc(Void*, Void*, Bool, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(receiver, selector, value)
    end

    private def send_void_f64(receiver : Void*, selector : Void*, value : Float64) : Nil
      Proc(Void*, Void*, Float64, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(receiver, selector, value)
    end

    private def send_void_size(receiver : Void*, selector : Void*, size : LibGarnetMetalLayer::CGSize) : Nil
      Proc(Void*, Void*, LibGarnetMetalLayer::CGSize, Nil).new(ObjC::Msg::SEND, Pointer(Void).null).call(receiver, selector, size)
    end
  end

  # `ClientAPI::None` GLFW window paired with a `MetalSurface` (`CAMetalLayer`)
  # for native Metal presentation on macOS.
  class MetalGLFWHost
    getter window : ::GLFW::Window
    getter surface : MetalSurface

    def self.open(width : Int32, height : Int32, title : String, visible = true, &)
      ::GLFW.run do
        ::GLFW.default_window_hints
        ::GLFW.window_hint(::GLFW::WindowHint::ClientAPI, ::GLFW::ClientAPI::None)
        ::GLFW.window_hint(::GLFW::WindowHint::Visible, visible)
        window = ::GLFW::Window.new(width, height, title)
        surface = MetalSurface.new(window)
        host = new(window, surface)
        begin
          yield host
        ensure
          host.close
        end
      end
    end

    private def initialize(@window : ::GLFW::Window, @surface : MetalSurface)
    end

    def framebuffer_size : Tuple(Int32, Int32)
      @window.framebuffer_size
    end

    def logical_size : Tuple(Int32, Int32)
      @window.size
    end

    def closed? : Bool
      @window.closed? || @window.should_close?
    end

    def poll_events : Bool
      ::GLFW.poll_events
      !closed?
    end

    def wait_events(timeout : Time::Span) : Nil
      ::GLFW.wait_events(timeout.total_seconds)
    end

    def sync_drawable_size(width : Int32, height : Int32, scale : Float64) : Nil
      @surface.sync_drawable_size(width, height, scale)
    end

    def present(renderer : Garnet::Metal::Renderer, texture : Garnet::Graphics::Texture) : Bool
      @surface.present(renderer, texture)
    end

    def close : Nil
      @surface.close
      @window.close unless @window.closed?
    end
  end
end

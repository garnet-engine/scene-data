{% skip_file unless flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}

require "garnet-renderer-metal"

@[Link("objc")]
lib LibGarnetEditorMetalObjC
  fun selector = sel_registerName(name : UInt8*) : Void*
end

module Garnet::Editor
  # Presents a `Garnet::Graphics::Texture` into any desktop host's
  # `CAMetalLayer*` (`Garnet::Platform::Window#native_handles.metal_layer`) via
  # `Garnet::Metal::Renderer#present`, independent of whether the window comes
  # from `garnet-platform-appkit`, `garnet-platform-sdl3`, or
  # `garnet-platform-glfw`.
  class MetalLayerPresenter
    @layer : Void*
    @sel_next_drawable : Void*
    @sel_texture : Void*
    @send : Void*

    def initialize(@layer : Void*)
      raise Garnet::Graphics::BackendError.new("Window has no CAMetalLayer") if @layer.null?
      @sel_next_drawable = LibGarnetEditorMetalObjC.selector("nextDrawable")
      @sel_texture = LibGarnetEditorMetalObjC.selector("texture")
      @send = LibC.dlsym(Pointer(Void).new(-2_i64.unsafe_as(UInt64)), "objc_msgSend")

      device = ::Metal::Device.default
      begin
        Proc(Void*, Void*, Void*, Nil).new(@send, Pointer(Void).null).call(
          @layer, LibGarnetEditorMetalObjC.selector("setDevice:"), device.to_unsafe
        )
      ensure
        device.close
      end
    end

    # Acquires the next `CAMetalDrawable` and presents *texture* into it using
    # *renderer*. Safe to call from a dedicated render thread. Returns `false`
    # when the drawable is temporarily unavailable (e.g. occluded window).
    def present(renderer : Garnet::Metal::Renderer, texture : Garnet::Graphics::Texture) : Bool
      return false if @layer.null?
      ::Metal.autoreleasepool do
        drawable_ptr = msg_send(@layer, @sel_next_drawable)
        return false if drawable_ptr.null?
        tex_ptr = msg_send(drawable_ptr, @sel_texture)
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

    private def msg_send(receiver : Void*, selector : Void*) : Void*
      Proc(Void*, Void*, Void*).new(@send, Pointer(Void).null).call(receiver, selector)
    end
  end
end

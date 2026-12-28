require "garnet-graphics/image_downscale"

module Garnet::SceneData::MaterialGraphPreview
  # Keep decoded pixels out of the per-texel evaluation path. One cache serves
  # the visible nodes, their nested function calls and the pinned preview.
  class TextureCache
    MAX_ENTRIES =  32
    MAX_EDGE    = 256

    @images = {} of Tuple(String, Bool, Bool) => TextureSample?

    def initialize(@resolve : Proc(String, Garnet::Graphics::Texture?)?)
    end

    def fetch(asset : String, *, normal = false, data = false) : TextureSample?
      return if asset.empty?
      key = {asset, normal, data}
      @images.fetch(key) do
        @images.shift if @images.size >= MAX_ENTRIES
        @images[key] = TextureCache.decode(@resolve.try(&.call(asset)), normal, data)
      end
    end

    def self.decode(texture, normal, data)
      resource = texture.try(&.resource) || return
      source = resource.source.as?(Garnet::Content::Source) || return
      decoder = resource.decoder || return
      image = source.open { |io| decoder.decode(io) }
      # A packed height channel is raw data. Do not apply gamma correction,
      # unpremultiply it, or normalize its RGB as a direction when shrinking.
      if data && (image.width > MAX_EDGE || image.height > MAX_EDGE)
        image = G::Image.new(image.width, image.height, image.pixels, image.row_stride, G::ColorSpace::Linear)
      end
      TextureSample.new(image.downscale(MAX_EDGE, normal_map: normal), normal || data)
    rescue ArgumentError | IO::Error | Garnet::Error
      # Unavailable or unsupported source data is a preview miss.
      nil
    end
  end

  # RGBA8 images are top-down. Interpolate in linear light, leaving alpha
  # linear and converting premultiplied colors back to straight at the end.
  class TextureSample
    @bytes : Bytes
    @stride : Int32
    @width : Int32
    @height : Int32
    @srgb : Bool
    @premultiplied : Bool

    def initialize(image : Garnet::Graphics::Image, raw : Bool)
      @bytes = image.bytes
      @stride = image.row_stride
      @width = image.width
      @height = image.height
      @srgb = !raw && image.color_space.srgb?
      @premultiplied = !raw && image.alpha_mode.premultiplied?
    end

    def sample(u : Float64, v : Float64) : Sample
      return Sample.new(0.0) unless u.finite? && v.finite?
      x = (u - u.floor) * @width - 0.5
      y = (v - v.floor) * @height - 0.5
      x0, y0 = x.floor.to_i, y.floor.to_i
      a = mix(texel(x0, y0), texel(x0 + 1, y0), x - x0)
      b = mix(texel(x0, y0 + 1), texel(x0 + 1, y0 + 1), x - x0)
      color = mix(a, b, y - y0)
      if @premultiplied && color[3] > 0.0
        3.times { |i| color[i] /= color[3] }
      end
      color
    end

    private def texel(x, y)
      offset = (y % @height) * @stride + (x % @width) * 4
      Sample.new do |i|
        value = @bytes[offset + i] / 255.0
        @srgb && i < 3 ? Garnet::Color.srgb_to_linear(value).to_f64 : value
      end
    end

    private def mix(a, b, weight)
      Sample.new { |i| a[i] + (b[i] - a[i]) * weight }
    end
  end
end

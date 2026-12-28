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

    # Graph texture nodes use repeating bilinear sampling. Standard mesh
    # maps carry independent wrap modes and a filter for each sampler.
    def sample(u : Float64, v : Float64, sampler : G::Sampler3D? = nil) : Sample
      return Sample.new(0.0) unless u.finite? && v.finite?
      wrap_u = sampler.try(&.wrap_u) || G::Wrap3D::Repeat
      wrap_v = sampler.try(&.wrap_v) || G::Wrap3D::Repeat
      x = coordinate(u, wrap_u) * @width
      y = coordinate(v, wrap_v) * @height
      if sampler && sampler.mag.nearest?
        color = texel(x.floor.to_i, y.floor.to_i, wrap_u, wrap_v)
      else
        x -= 0.5
        y -= 0.5
        x0, y0 = x.floor.to_i, y.floor.to_i
        a = mix(texel(x0, y0, wrap_u, wrap_v), texel(x0 + 1, y0, wrap_u, wrap_v), x - x0)
        b = mix(texel(x0, y0 + 1, wrap_u, wrap_v), texel(x0 + 1, y0 + 1, wrap_u, wrap_v), x - x0)
        color = mix(a, b, y - y0)
      end
      if @premultiplied && color[3] > 0.0
        3.times { |i| color[i] /= color[3] }
      end
      color
    end

    # Keep both bilinear taps inside the selected cell, even at UV 0 or 1.
    def cell(u, v, columns, rows, index)
      slice = index.floor.clamp(0.0, columns * rows - 1.0)
      x = (slice % columns + inset(u, columns, @width)) / columns
      y = ((slice / columns).floor + inset(v, rows, @height)) / rows
      sample(x, y)
    end

    private def inset(value, count, size)
      margin = 0.5 * (count / size).clamp(0.0, 1.0)
      value.clamp(margin, 1.0 - margin)
    end

    def grid_size(columns, rows)
      {columns.floor.clamp(1.0, @width.to_f64), rows.floor.clamp(1.0, @height.to_f64)}
    end

    private def coordinate(value, wrap)
      return value.clamp(0.0, 1.0) if wrap.clamp?
      return 1.0 - ((value % 2.0) - 1.0).abs if wrap.mirror?
      value - value.floor
    end

    private def texel(x, y, wrap_u, wrap_v)
      x = wrap_u.repeat? ? x % @width : x.clamp(0, @width - 1)
      y = wrap_v.repeat? ? y % @height : y.clamp(0, @height - 1)
      offset = y * @stride + x * 4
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

module Garnet::SceneData::MaterialAssets
  private alias V2 = Garnet::Math::Vec2
  private alias V3 = Garnet::Math::Vec3
  private alias Coordinates = StaticArray(V2, G::Mesh3D::MAX_UV_SETS)

  private record ScreenVertex, x : Float32, y : Float32, position : V3,
    normal : V3, uvs : Coordinates, tangent : V3?, handedness : Float32

  # The mesh fragment shader uses the authored tangent and its handedness
  # when available. Otherwise solve for increasing U and V once per triangle
  # using the normal map's own UV set, before the screen-space Y flip.
  private record TangentFrame, tangent : V3, positive_v : V3 do
    def self.derive(a, b, c, index)
      return if a.tangent
      ab = b.uvs[index] - a.uvs[index]
      ac = c.uvs[index] - a.uvs[index]
      det = ab.cross(ac)
      return if det.abs < 1e-9_f32
      x = b.position - a.position
      y = c.position - a.position
      sign = det < 0 ? -1_f32 : 1_f32
      new((x * ac.y - y * ab.y) * sign, (y * ab.x - x * ac.x) * sign)
    end

    def self.apply(normal, tangent, sign, derived, encoded, scale)
      direction = tangent || derived.try(&.tangent) || return normal
      axis = direction - normal * normal.dot(direction)
      return normal if axis.length_squared < 1e-12_f32
      t = axis.normalized
      b = normal.cross(t)
      sign = b.dot(derived.positive_v) if derived
      b = b * -1 if sign < 0
      result = t * ((encoded[0] * 2 - 1) * scale) + b * ((encoded[1] * 2 - 1) * scale) + normal * (encoded[2] * 2 - 1)
      result.length_squared > 1e-12_f32 ? result.normalized : normal
    end
  end

  private record PreviewMap, image : MaterialGraphPreview::TextureSample, sampler : G::Sampler3D, uv_set : Int32 do
    def sample(uvs, region = nil)
      uv = uvs[uv_set]
      u, v = region ? region.uv(uv.x, uv.y) : {uv.x, uv.y}
      image.sample(u.to_f64, v.to_f64, sampler)
    end
  end

  # Resolve just the maps needed for this view. ORM and occlusion often
  # share one packed image, even when their sampling coordinates differ.
  private class PreviewMaps
    getter normal : PreviewMap?
    @extra_sets = [] of Int32
    @base : PreviewMap?
    @packed : PreviewMap?
    @occlusion : PreviewMap?
    @emission : PreviewMap?

    def initialize(@material : G::Material3D, view)
      if view.in?(:lit, :albedo) || !@material.alpha.opaque?
        if image = MaterialGraphPreview::TextureCache.decode(@material.texture, normal: false, data: false)
          @base = PreviewMap.new(image, @material.sampler, @material.uv_set)
        end
      end
      return unless phys = @material.physical
      @normal = decode(phys.normal_map, normal: true) if view.in?(:lit, :normals)
      @packed = decode(phys.metallic_roughness_map) if view.in?(:lit, :roughness, :metallic)
      @occlusion = decode_occlusion(phys) if view.in?(:lit, :occlusion)
      @emission = decode(phys.emissive_map, data: false) if view.in?(:lit, :emission)
      {@normal, @packed, @occlusion, @emission}.each do |map|
        next unless map
        set = map.uv_set
        @extra_sets << set unless set == @material.uv_set || @extra_sets.includes?(set)
      end
    end

    private def decode_occlusion(phys)
      occlusion = phys.occlusion_map || return
      packed = phys.metallic_roughness_map
      if packed && packed.texture.resource.same?(occlusion.texture.resource) && (map = @packed)
        return PreviewMap.new(map.image, occlusion.sampler, occlusion.uv_set)
      end
      decode(occlusion)
    end

    private def decode(map, normal = false, data = true)
      return unless map
      image = MaterialGraphPreview::TextureCache.decode(map.texture, normal, data) || return
      PreviewMap.new(image, map.sampler, map.uv_set)
    end

    def interpolate(a, b, c, w0, w1, w2, uv, normal, derived)
      coords = Coordinates.new(uv)
      @extra_sets.each { |j| coords[j] = a.uvs[j] * w0 + b.uvs[j] * w1 + c.uvs[j] * w2 }
      sign = 1_f32
      if (ta = a.tangent) && (tb = b.tangent) && (tc = c.tangent)
        tangent = ta * w0 + tb * w1 + tc * w2
        sign = a.handedness * w0 + b.handedness * w1 + c.handedness * w2
      end
      sample(coords, normal, tangent, sign, derived)
    end

    private def sample(uvs, normal, tangent, sign, derived)
      phys = @material.physical
      color = Garnet::Color::WHITE
      if base = @base
        rgba = base.sample(uvs, @material.region)
        color = Garnet::Color.new(rgba[0].to_f32, rgba[1].to_f32, rgba[2].to_f32, rgba[3].to_f32)
      end
      metallic = phys.try(&.metallic) || 0_f32
      roughness = phys.try(&.roughness) || 0.5_f32
      emission = phys.try(&.emission) || Garnet::Color::BLACK
      ao = 1_f32
      if packed = @packed
        channels = packed.sample(uvs)
        roughness *= channels[1].to_f32
        metallic *= channels[2].to_f32
      end
      if phys && (occlusion = @occlusion)
        ao += (occlusion.sample(uvs)[0].to_f32 - 1_f32) * phys.occlusion_strength
      end
      if emissive = @emission
        rgb = emissive.sample(uvs)
        emission = Garnet::Color.new(emission.red * rgb[0].to_f32, emission.green * rgb[1].to_f32, emission.blue * rgb[2].to_f32)
      end
      if phys && (map = @normal)
        mapped = TangentFrame.apply(normal, tangent, sign, derived, map.sample(uvs), phys.normal_scale)
      end
      MaterialGraphPreview::Surface::Pixel.new(color, metallic, roughness, emission, ao, mapped)
    end
  end
end

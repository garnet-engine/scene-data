require "garnet-graphics"
require "garnet-scene"
require "./material_assets"

module Garnet::SceneData
  class Registry
    # Loads the 3D draws of a model asset by reference, for scene thumbnails
    # and headless tools without a running World.
    property model_loader : Proc(String, Array(Graphics::Draw3D)?)?
  end

  # Renders a scene document to a CPU thumbnail (`Graphics::Thumbnail`) by
  # building the scene tree and rasterizing its 3D meshes, models, terrains,
  # water planes, or 2D sprites.
  module SceneThumbnail
    alias G = Garnet::Graphics
    alias S = Garnet::Scene::Components
    alias M = Garnet::Math::Mat4
    alias V = Garnet::Math::Vec3

    SIZE         =       96
    TERRAIN_COLS =       40
    TERRAIN_ROWS =       32
    WATER_MARGIN = 1.25_f32

    private DEFAULT_LAYERS = {
      Garnet::Color.srgb(0.84_f32, 0.77_f32, 0.60_f32),
      Garnet::Color.srgb(0.32_f32, 0.56_f32, 0.28_f32),
      Garnet::Color.srgb(0.49_f32, 0.40_f32, 0.29_f32),
      Garnet::Color.srgb(0.42_f32, 0.44_f32, 0.46_f32),
    }

    private class Context
      getter registry : Registry
      getter draws = [] of G::Draw3D
      getter waters = [] of Tuple(M, S::WaterPlane3D)
      getter? has_terrain = false
      @models = {} of String => Array(G::Draw3D)?
      @materials = {} of String => G::Material3D?

      def initialize(@registry : Registry)
      end

      def mark_terrain : Nil
        @has_terrain = true
      end

      def model_draws(asset : String) : Array(G::Draw3D)?
        return @models[asset] if @models.has_key?(asset)
        @models[asset] = @registry.model_loader.try(&.call(asset))
      end

      def material_for(id : String) : G::Material3D?
        return @materials[id] if @materials.has_key?(id)
        @materials[id] = resolve_material(id)
      end

      private def resolve_material(id : String) : G::Material3D?
        database = @registry.asset_database || return nil
        entry = database.entry?(id) || return nil
        text = File.read(File.join(database.root, entry.path))
        doc = DataDocument.new(@registry, text)
        return nil unless MaterialAssets.material_schema?(doc.schema.id)
        MaterialAssets.build(@registry, doc.schema.id, doc.resolved)
      rescue
        nil
      end
    end

    # Renders scene *source* built with *registry* to thumbnail bytes, or
    # `nil` when the scene has no visible geometry or fails to build.
    def self.render(registry : Registry, source : Content::Source, *, size : Int32 = SIZE) : Bytes?
      text = source.open(&.gets_to_end)
      render_text(registry, text, size: size)
    rescue
      nil
    end

    # Renders scene JSON *text* built with *registry* to thumbnail bytes, or
    # `nil` when the scene has no visible geometry or fails to build.
    def self.render_text(registry : Registry, text : String, *, size : Int32 = SIZE) : Bytes?
      instance = registry.build(text)
      begin
        ctx = Context.new(registry)
        collect_3d(instance.root, M.identity, ctx)
        append_waters(ctx)
        unless ctx.draws.empty?
          pitch = ctx.has_terrain? ? 0.56_f32 : 0.45_f32
          return G::Thumbnail.render(ctx.draws, size: size, yaw: 0.6_f32, pitch: pitch)
        end

        sprites = [] of G::Draw3D
        collect_2d(instance.root, M.identity, sprites)
        return nil if sprites.empty?
        G::Thumbnail.render(sprites, size: size, yaw: 0_f32, pitch: 0_f32)
      ensure
        instance.root.kill! unless instance.root.dead?
      end
    rescue
      nil
    end

    private def self.visible?(entity : Garnet::Entity) : Bool
      return false if entity.dead? || entity.has_component?(Garnet::Disabled)
      if vis = entity[S::Visibility]?
        return false unless vis.visible?
      end
      true
    end

    private def self.collect_3d(entity : Garnet::Entity, parent : M, ctx : Context) : Nil
      return unless visible?(entity)
      world = if transform = entity[S::Transform3D]?
                parent * transform.matrix
              else
                parent
              end
      mat_ref = entity[S::MaterialRef3D]?
      collect_drawables(entity, world, mat_ref, ctx)
      collect_model(entity, world, mat_ref, ctx)
      collect_terrain(entity, world, ctx)
      if water = entity[S::WaterPlane3D]?
        ctx.waters << {world, water}
      end
      entity.children.each { |child| collect_3d(child, world, ctx) }
    end

    private def self.collect_drawables(entity : Garnet::Entity, world : M,
                                       mat_ref : S::MaterialRef3D?, ctx : Context) : Nil
      if mesh_draw = entity[S::MeshDrawable3D]?
        mat = override_material(mat_ref, 0, mesh_draw.material, ctx)
        ctx.draws << G::Draw3D.new(mesh_draw.mesh, world, material: mat)
      end
      if drawables = entity[S::Drawables3D]?
        index = 0
        drawables.each do |draw|
          mat = override_material(mat_ref, index, draw.material, ctx)
          ctx.draws << G::Draw3D.new(draw.mesh, world * draw.transform, material: mat)
          index += 1
        end
      end
    end

    private def self.collect_model(entity : Garnet::Entity, world : M,
                                   mat_ref : S::MaterialRef3D?, ctx : Context) : Nil
      model = entity[S::Model3D]? || return
      return if model.asset.empty?
      draws = ctx.model_draws(model.asset) || return
      base = if model.scale != 1.0_f32
               world * M.identity.scale(model.scale, model.scale, model.scale)
             else
               world
             end
      draws.each_with_index do |draw, index|
        mat = override_material(mat_ref, index, draw.material, ctx)
        ctx.draws << G::Draw3D.new(draw.mesh, base * draw.transform, material: mat)
      end
    end

    private def self.override_material(mat_ref : S::MaterialRef3D?, index : Int32,
                                       fallback : G::Material3D, ctx : Context) : G::Material3D
      id = mat_ref.try(&.material_for(index)) || return fallback
      ctx.material_for(id) || fallback
    end

    private def self.collect_terrain(entity : Garnet::Entity, world : M, ctx : Context) : Nil
      terrain = entity[S::Terrain3D]? || return
      ctx.mark_terrain
      mesh = build_terrain_mesh(terrain, ctx.registry)
      mat = G::Material3D.new(terrain.tint, casts_shadow: false, double_sided: false)
      ctx.draws << G::Draw3D.new(mesh, world, material: mat)
    end

    private def self.build_terrain_mesh(terrain : S::Terrain3D, registry : Registry) : G::Mesh3D
      cols = {terrain.columns, TERRAIN_COLS}.min
      rows = {terrain.rows, TERRAIN_ROWS}.min
      layers = terrain_layer_colors(terrain, registry)
      splat = decode_texture(terrain.splat_texture || resolve_texture(registry, terrain.splat_asset))

      count = cols * rows
      positions = Array(Float32).new(count * 3)
      colors = Array(Float32).new(count * 4)
      indices = Array(UInt32).new((cols - 1) * (rows - 1) * 6)
      half_w = terrain.width * 0.5_f32
      half_d = terrain.depth * 0.5_f32

      rows.times do |row|
        vz = row.to_f32 / (rows - 1).to_f32
        lz = -half_d + vz * terrain.depth
        cols.times do |col|
          ux = col.to_f32 / (cols - 1).to_f32
          lx = -half_w + ux * terrain.width
          height = terrain.sample_local_height(lx, lz)
          positions << lx << height << lz
          color = terrain_vertex_color(terrain, lx, lz, ux, vz, height, layers, splat)
          colors << color.red << color.green << color.blue << 1.0_f32
        end
      end

      (rows - 1).times do |row|
        (cols - 1).times do |col|
          i0 = (row * cols + col).to_u32
          i1 = i0 + 1_u32
          i2 = i0 + cols.to_u32
          i3 = i2 + 1_u32
          indices << i0 << i2 << i1 << i1 << i2 << i3
        end
      end

      G::Mesh3D.new(G::Stream(Float32).new(positions), G::Stream(UInt32).new(indices),
        colors: G::Stream(Float32).new(colors))
    end

    private def self.terrain_layer_colors(terrain : S::Terrain3D,
                                          registry : Registry) : Tuple(Garnet::Color, Garnet::Color, Garnet::Color, Garnet::Color)
      atlas = decode_texture(terrain.atlas_texture || resolve_texture(registry, terrain.atlas_asset))
      return DEFAULT_LAYERS unless atlas && atlas.width >= 2 && atlas.height >= 2
      hw = atlas.width // 2
      hh = atlas.height // 2
      {
        average_quad(atlas, 0, 0, hw, hh),
        average_quad(atlas, hw, 0, atlas.width - hw, hh),
        average_quad(atlas, 0, hh, hw, atlas.height - hh),
        average_quad(atlas, hw, hh, atlas.width - hw, atlas.height - hh),
      }
    end

    private def self.average_quad(image : G::Image, ox : Int32, oy : Int32, width : Int32, height : Int32) : Garnet::Color
      step_x = {width // 16, 1}.max
      step_y = {height // 16, 1}.max
      sum_r, sum_g, sum_b = 0.0, 0.0, 0.0
      samples = 0
      bytes = image.bytes
      stride = image.row_stride
      srgb = image.color_space.srgb?
      y = oy
      while y < oy + height
        x = ox
        while x < ox + width
          offset = y * stride + x * 4
          r = bytes[offset] / 255.0_f32
          g = bytes[offset + 1] / 255.0_f32
          b = bytes[offset + 2] / 255.0_f32
          sum_r += srgb ? Garnet::Color.srgb_to_linear(r) : r
          sum_g += srgb ? Garnet::Color.srgb_to_linear(g) : g
          sum_b += srgb ? Garnet::Color.srgb_to_linear(b) : b
          samples += 1
          x += step_x
        end
        y += step_y
      end
      return Garnet::Color::WHITE if samples == 0
      Garnet::Color.new((sum_r / samples).to_f32, (sum_g / samples).to_f32, (sum_b / samples).to_f32, 1.0_f32)
    end

    private def self.terrain_vertex_color(terrain : S::Terrain3D, lx : Float32, lz : Float32,
                                          ux : Float32, vz : Float32, height : Float32,
                                          layers : Tuple(Garnet::Color, Garnet::Color, Garnet::Color, Garnet::Color),
                                          splat : G::Image?) : Garnet::Color
      w0, w1, w2, w3 = splat_weights(terrain, lx, lz, ux, vz, height, splat)
      r = layers[0].red * w0 + layers[1].red * w1 + layers[2].red * w2 + layers[3].red * w3
      g = layers[0].green * w0 + layers[1].green * w1 + layers[2].green * w2 + layers[3].green * w3
      b = layers[0].blue * w0 + layers[1].blue * w1 + layers[2].blue * w2 + layers[3].blue * w3
      if water_y = terrain.water_y
        if height < water_y + 0.35_f32
          wet = ((water_y + 0.35_f32 - height) / 0.9_f32).clamp(0.0_f32, 0.35_f32)
          scale = 1.0_f32 - wet
          r *= scale
          g *= scale
          b *= scale
        end
      end
      Garnet::Color.new(r, g, b, 1.0_f32)
    end

    private def self.splat_weights(terrain : S::Terrain3D, lx : Float32, lz : Float32,
                                   ux : Float32, vz : Float32, height : Float32,
                                   splat : G::Image?) : Tuple(Float32, Float32, Float32, Float32)
      if img = splat
        px = (ux * (img.width - 1)).round.to_i.clamp(0, img.width - 1)
        py = (vz * (img.height - 1)).round.to_i.clamp(0, img.height - 1)
        offset = py * img.row_stride + px * 4
        bytes = img.bytes
        w0 = bytes[offset] / 255.0_f32
        w1 = bytes[offset + 1] / 255.0_f32
        w2 = bytes[offset + 2] / 255.0_f32
        w3 = (1.0_f32 - w0 - w1 - w2).clamp(0.0_f32, 1.0_f32)
        total = {w0 + w1 + w2 + w3, 0.001_f32}.max
        return {w0 / total, w1 / total, w2 / total, w3 / total}
      end
      normal = terrain.sample_local_normal(lx, lz)
      slope = (1.0_f32 - normal.y).clamp(0.0_f32, 1.0_f32)
      water_y = terrain.water_y || -0.32_f32
      rock = ((slope - terrain.cliff_slope * 0.65_f32) / 0.25_f32).clamp(0.0_f32, 1.0_f32)
      sand = (1.0_f32 - ((height - (water_y + 0.65_f32)) / 1.4_f32)).clamp(0.0_f32, 1.0_f32) * (1.0_f32 - rock)
      grass = (1.0_f32 - sand - rock).clamp(0.0_f32, 1.0_f32)
      total = {sand + grass + rock, 0.001_f32}.max
      {sand / total, grass / total, 0.0_f32, rock / total}
    end

    private def self.append_waters(ctx : Context) : Nil
      return if ctx.waters.empty?
      span = horizontal_span(ctx.draws)
      ctx.waters.each do |(world, water)|
        width, depth = clamped_water_size(water, span)
        mesh = water_quad(width, depth)
        color = blend_color(water.shallow_color, water.deep_color, 0.35_f32)
        mat = G::Material3D.new(color, casts_shadow: false, double_sided: true)
        ctx.draws << G::Draw3D.new(mesh, world, material: mat)
      end
    end

    private def self.horizontal_span(draws : Array(G::Draw3D)) : Tuple(Float32, Float32)?
      return nil if draws.empty?
      min_x, max_x = Float32::INFINITY, -Float32::INFINITY
      min_z, max_z = Float32::INFINITY, -Float32::INFINITY
      draws.each do |draw|
        bounds = draw.mesh.bounds
        {bounds.minimum.x, bounds.maximum.x}.each do |corner_x|
          {bounds.minimum.z, bounds.maximum.z}.each do |corner_z|
            pt = draw.transform.transform_point(V.new(corner_x, bounds.minimum.y, corner_z))
            min_x = pt.x if pt.x < min_x
            max_x = pt.x if pt.x > max_x
            min_z = pt.z if pt.z < min_z
            max_z = pt.z if pt.z > max_z
          end
        end
      end
      return nil unless min_x.finite? && max_x > min_x && max_z > min_z
      {max_x - min_x, max_z - min_z}
    end

    private def self.clamped_water_size(water : S::WaterPlane3D,
                                        span : Tuple(Float32, Float32)?) : Tuple(Float32, Float32)
      return {water.width, water.depth} unless span
      max_w = {span[0] * WATER_MARGIN, 10.0_f32}.max
      max_d = {span[1] * WATER_MARGIN, 10.0_f32}.max
      { {water.width, max_w}.min, {water.depth, max_d}.min }
    end

    private def self.water_quad(width : Float32, depth : Float32) : G::Mesh3D
      hw = width * 0.5_f32
      hd = depth * 0.5_f32
      G::Mesh3D.new(
        G::Stream(Float32).new([
          -hw, 0_f32, -hd,
          hw, 0_f32, -hd,
          hw, 0_f32, hd,
          -hw, 0_f32, hd,
        ]),
        G::Stream(UInt32).new([0_u32, 3_u32, 1_u32, 1_u32, 3_u32, 2_u32]),
      )
    end

    private def self.blend_color(first : Garnet::Color, second : Garnet::Color, amount : Float32) : Garnet::Color
      inv = 1.0_f32 - amount
      Garnet::Color.new(
        first.red * inv + second.red * amount,
        first.green * inv + second.green * amount,
        first.blue * inv + second.blue * amount,
        1.0_f32,
      )
    end

    private def self.collect_2d(entity : Garnet::Entity, parent : M, draws : Array(G::Draw3D)) : Nil
      return unless visible?(entity)
      world = parent
      if placement = entity[S::Placement]?
        world = world * placement.matrix
      end
      if affine = entity[S::Affine]?
        world = world * affine.matrix
      end
      if transform = entity[S::Transform]?
        world = world * M.identity.translate(transform.x, transform.y)
          .rotate_z(transform.angle)
          .scale(transform.scale_x, transform.scale_y, 1_f32)
      end
      if sprite = entity[G::Components::Sprite]?
        append_sprite_draw(sprite, world, draws)
      end
      entity.children.each { |child| collect_2d(child, world, draws) }
    end

    private def self.append_sprite_draw(sprite : G::Components::Sprite, world : M, draws : Array(G::Draw3D)) : Nil
      return unless sprite.width > 0_f32 && sprite.height > 0_f32
      x0 = -sprite.anchor_x * sprite.width
      y0 = -sprite.anchor_y * sprite.height
      x1 = x0 + sprite.width
      y1 = y0 + sprite.height
      u0, u1 = sprite.flip_x? ? {1_f32, 0_f32} : {0_f32, 1_f32}
      v0, v1 = sprite.flip_y? ? {1_f32, 0_f32} : {0_f32, 1_f32}
      # Flip Y into Y-up thumbnail space so 2D scenes render upright.
      z = draws.size * 0.001_f32
      mesh = G::Mesh3D.new(
        G::Stream(Float32).new([
          x0, -y1, z,
          x1, -y1, z,
          x1, -y0, z,
          x0, -y0, z,
        ]),
        G::Stream(UInt32).new([0_u32, 1_u32, 2_u32, 0_u32, 2_u32, 3_u32]),
        uvs: G::Stream(Float32).new([
          u0, v1,
          u1, v1,
          u1, v0,
          u0, v0,
        ]),
      )
      flip_y = M.identity.scale(1_f32, -1_f32, 1_f32)
      mat = G::Material3D.new(sprite.tint, sprite.region.texture,
        alpha: G::Alpha3D::Cutout, cutoff: 0.1_f32, unlit: true, double_sided: true,
        region: sprite.region)
      draws << G::Draw3D.new(mesh, flip_y * world * flip_y, material: mat)
    end

    private def self.resolve_texture(registry : Registry, asset : String?) : G::Texture?
      return nil if asset.nil? || asset.empty?
      registry.material_textures.try(&.call(asset))
    end

    private def self.decode_texture(texture : G::Texture?) : G::Image?
      resource = texture.try(&.resource) || return nil
      source = resource.source.as?(Content::Source)
      decoder = resource.decoder
      return nil unless source && decoder
      source.open { |io| decoder.decode(io) }
    rescue
      nil
    end
  end

  class SceneImporter
    def version : Int32
      2
    end

    def thumbnail(source : Content::Source, settings : JSON::Any) : Bytes?
      SceneThumbnail.render(@registry, source)
    end
  end
end

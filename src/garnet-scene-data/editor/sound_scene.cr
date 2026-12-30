module Garnet::Editor
  class SoundMode
    @scene_zones = false
    @overlay_revision : Tuple(UInt64, UInt64)?
    @overlay_map : Audio::AcousticMap?

    private def setup_sound_scene
      setup_scene_audition
      context.commands.register("sound.zone_3d", "Toggle 3D acoustic zone editor", category: "Sound", mode: "sound",
        enabled: -> { !!scene_map.try(&.zones.present?) }) { toggle_zone_stage }
      context.commands.register("sound.edit_zones", "Edit acoustic zones in Sound", category: "Sound", mode: "scenes",
        enabled: -> { @scene_zones && !!scene_map.try(&.zones.present?) }) do
        open_zone_stage
        context.switch_mode("sound")
      end
      context.commands.register("sound.place_loop", "Place pinned clip as a 3D loop", category: "Sound", mode: "sound",
        enabled: -> { can_place_loop? }) { place_loop }
      context.commands.register("sound.view_zones", "View acoustic zones in Scenes", category: "Sound", mode: "sound",
        enabled: -> { !!scene_map.try(&.zones.present?) }) { view_scene_zones }
      context.commands.register("sound.toggle_zones", "Toggle acoustic zone overlay", category: "Sound", mode: "scenes",
        enabled: -> { @scene_zones || !!scene_map.try(&.zones.present?) }) { toggle_scene_zones }
      context.contributions.overlay("sound.zones") do |overlay|
        if @scene_zones && (map = scene_map)
          context.workbench.as?(Workspace).try &.viewport.draw_sound_zones(overlay, map, @zone_name)
        end
      end
      context.contributions.gizmo("sound.range", Workspace::AUDIO_LOOP_COMPONENT,
        draw: ->SoundRange.draw(GizmoContext), drag: ->(c : GizmoContext, handle : String, start : GizmoContext::Point) { SoundRange.drag(c, handle, start).as(GizmoDrag?) })
    end

    private def can_place_loop? : Bool
      !!(context.workbench.as?(Workspace) && context.registry.schema?(Workspace::AUDIO_LOOP_COMPONENT) &&
        context.registry.schema?(Transform::TYPE) && selected_clip)
    end

    private def place_loop
      workspace = context.workbench.as(Workspace)
      entry = selected_clip || return
      assets = context.assets || return
      payload = AssetDrag.payload(assets, [entry.guid])
      return if workspace.drop_assets(payload).empty?
      workspace.viewport.view2d = false
      context.switch_mode("scenes")
      workspace.viewport.frame_selection
    end

    # Read the open document while Sound is inactive. Undo, redo or an MCP
    # edit can change the map without a refresh of the mixer inspector.
    private def scene_map
      file = mix_file || return
      stamp = {file.document.object_id, file.document.revision}
      if stamp != @overlay_revision
        @overlay_map = file.document.tree["acoustics"]?.try { |node| Audio::AcousticMap.from_json_any(node) }
        @overlay_revision = stamp
      end
      @overlay_map
    end

    private def toggle_scene_zones
      @scene_zones = !@scene_zones
      @seen = nil
    end

    private def view_scene_zones
      @scene_zones = true
      @seen = nil
      context.switch_mode("scenes")
      viewport = context.workbench.as?(Workspace).try(&.viewport) || return
      viewport.view2d = false
      zones = scene_map.try(&.zones) || return
      zone = zones[@zone_name.to_s]? || zones.values.first? || return
      radius = zone.radius.try(&.to_f32) || zone.half_size.try(&.to_vec3.length) || return
      viewport.frame_audio_region(zone.center.to_vec3, radius)
    end
  end

  # Radii are listener distances in world units, independent of object scale.
  module SoundRange
    private alias V = Garnet::Math::Vec3
    private COLOR = Garnet::Color.new(0.24_f32, 0.88_f32, 0.76_f32, 0.76_f32)
    private AXES  = {V.new(1_f32, 0_f32, 0_f32), V.new(0_f32, 1_f32, 0_f32), V.new(0_f32, 0_f32, 1_f32)}

    private def self.radius(c)
      value = c.value(Workspace::AUDIO_LOOP_COMPONENT, "range")
      (value.try(&.as_f?) || value.try(&.as_i64?) || 18).to_f32
    end

    def self.draw(c : GizmoContext) : Nil
      return if c.view2d?
      range = radius(c)
      AXES.each { |axis| c.ring(c.origin, range, axis, COLOR, 1.3_f32, 48) }
      {% if Garnet::SceneData.has_constant?(:SpatialAudio) %}
        if source = c.entity[Garnet::Audio::Scene::LoopSource]?
          inner = range * source.falloff.inner.to_f32
          c.ring(c.origin, inner, c.projection.forward, COLOR, 1_f32, 48) if inner > 0
        end
      {% end %}
      normal = c.projection.forward
      side = normal.cross(AXES[1]).normalized? || AXES[0]
      up = side.cross(normal).normalized
      {side, up, side * -1_f32, up * -1_f32}.each_with_index do |direction, i|
        handle = "range-#{i}"
        if pt = c.handle(handle, c.origin + direction * range)
          c.dot(pt, c.hovered?(handle) ? Garnet::Color::WHITE : COLOR, 5_f32)
        end
      end
    end

    def self.drag(c : GizmoContext, handle : String, start : GizmoContext::Point) : GizmoDrag?
      return if c.view2d? || !handle.starts_with?("range-")
      origin = c.origin
      normal = c.projection.forward
      initial = c.projection.ray(*start).on_plane(origin, normal) || return
      offset = radius(c) - (initial - origin).length
      FieldDrag.new(c.document, c.id, Workspace::AUDIO_LOOP_COMPONENT, "range") do |point|
        c.projection.ray(*point).on_plane(origin, normal).try { |hit| ((hit - origin).length + offset).to_f64 }
      end
    end
  end
end

class Garnet::Editor::WorkshopViewport
  def draw_sound_zones(overlay, map, selected) : Nil
    return if view2d?
    paint_zone_map(overlay, map, selected)
  end

  private def paint_zone_map(overlay, map, selected, preview : Garnet::Audio::AcousticZone? = nil)
    map.zones.each do |name, zone|
      active = name == selected
      zone = preview if active && preview
      color = active ? Garnet::Color.new(1_f32, 0.76_f32, 0.35_f32, 0.94_f32) : Garnet::Color.new(0.28_f32, 0.84_f32, 0.92_f32, 0.58_f32)
      draw_sound_boundary(overlay, zone, 0.0, color, active ? 2_f32 : 1.2_f32)
      if active && zone.fade > 0
        draw_sound_boundary(overlay, zone, zone.fade, Garnet::Color.new(color.red, color.green, color.blue, 0.45_f32), 1_f32)
      end
    end
  end

  private def draw_sound_boundary(overlay, zone, inset, color, width)
    pos = zone.center.to_vec3
    if size = zone.half_size
      half = size.to_vec3 - V.one * inset.to_f32
      draw_guide_box(overlay.canvas, overlay.projection, pos, half, color, width)
    elsif radius = zone.radius
      return if radius <= inset
      3.times { |axis| draw_ring_3d(overlay.canvas, overlay.projection, pos, (radius - inset).to_f32, axis, color, width) }
    end
  end
end

require "./sound_zone_stage"
require "./sound_scene_audition"

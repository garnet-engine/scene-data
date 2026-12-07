require "garnet-ui"
require "garnet-graphics"

module Garnet::Editor
  # A plugin that shows one kind of asset in the Assets mode's Preview
  # panel: an image at full size, a model or scene on a sandbox stage with
  # an orbit camera, a sound's waveform with playback. The mode asks every
  # previewer whether it `#previews?` the selected asset and opens the one
  # with the highest `#priority`.
  #
  # ```
  # @[Garnet::Editor::Plugin(id: "game.dialogue_preview")]
  # class DialoguePreviewer < Garnet::Editor::AssetPreviewer
  #   def previews?(database : Garnet::Content::AssetDatabase, entry : Garnet::Content::AssetDatabase::Entry) : Bool
  #     entry.kind == "dialogue"
  #   end
  #
  #   def open(context : Garnet::Editor::Context, entry : Garnet::Content::AssetDatabase::Entry) : Garnet::Editor::AssetPreview
  #     view = Garnet::UI::Widgets.panel
  #     Garnet::UI.build(view, context.font) { |gui| gui.label(File.read(context.assets.not_nil!.absolute(entry.path))) }
  #     Garnet::Editor::AssetPreview.new(view)
  #   end
  # end
  # ```
  @[PluginKind(mode: "assets")]
  abstract class AssetPreviewer < EditorPlugin
    # Which previewer wins when several show an asset: the highest.
    # Built-in previewers use 0.
    def priority : Int32
      0
    end

    # Whether this previewer shows *entry*.
    abstract def previews?(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Bool

    # Opens a preview of *entry*. The mode puts `AssetPreview#view` in its
    # Preview panel, calls `AssetPreview#refresh` every frame while it
    # shows, and `AssetPreview#close` (then kills the view) when another
    # asset is selected or the mode closes.
    abstract def open(context : Context, entry : Content::AssetDatabase::Entry) : AssetPreview

    # The previewer of *entry* among *plugins*, if any shows it.
    def self.for(plugins : PluginSet, database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : AssetPreviewer?
      plugins.plugins(AssetPreviewer).select(&.previews?(database, entry)).max_by?(&.priority)
    end
  end

  # An open asset preview (see `AssetPreviewer#open`): its view, plus what
  # runs every frame and when it closes.
  class AssetPreview
    getter view : Garnet::Entity
    getter controls : Garnet::Entity?

    def initialize(@view : Garnet::Entity, *, @controls : Garnet::Entity? = nil,
                   @refresh : Proc(Nil)? = nil, @close : Proc(Nil)? = nil)
    end

    # Called every frame while the preview shows.
    def refresh : Nil
      @refresh.try(&.call)
    end

    # Called once, when the preview goes away; releases what it opened.
    def close : Nil
      @close.try(&.call)
      @close = nil
    end
  end

  # Built-in previewer: textures and color lookup tables at full size,
  # fitted to the panel, with their pixel size.
  @[Plugin(id: "assets.preview.image")]
  class ImagePreviewer < AssetPreviewer
    KINDS = {"texture", "lut"}

    def previews?(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Bool
      KINDS.includes?(entry.kind)
    end

    def open(context : Context, entry : Content::AssetDatabase::Entry) : AssetPreview
      database = context.assets || raise ArgumentError.new("Previewing an asset needs an open project")
      texture = context.load_image(File.join(database.root, entry.path))
      view = UI::Widgets.panel(UI::Style.new(layout: Layout::Style.new(grow: 1_f32, padding: 6_f32, gap: 6_f32, min_width: 0_f32, min_height: 0_f32)))
      view << UI::Semantics.new(:image, entry.path, test_id: "asset-preview-image")
      UI.build(view, context.font) do |gui|
        canvas = gui.panel(UI::Style.new(layout: Layout::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32)))
        canvas << UI::ContentPaint.new do |recorder, width, height|
          image = texture || context.thumbnails.texture(database, entry.guid)
          ImagePreviewer.draw_fitted(recorder, image, width, height) if image
        end
        size = texture.try { |found| "#{found.width} × #{found.height} px" } || "Image not loaded"
        gui.label(size, size: 11)
      end
      AssetPreview.new(view)
    end

    # Draws *texture* centred in a *width* × *height* box, as large as it
    # fits without cropping or stretching, never larger than its pixels × 4.
    def self.draw_fitted(recorder : Graphics::Recorder, texture : Graphics::Texture, width : Float32, height : Float32) : Nil
      return if texture.width <= 0 || texture.height <= 0 || width <= 0 || height <= 0
      scale = {width / texture.width, height / texture.height, 4_f32}.min
      drawn_width = texture.width * scale
      drawn_height = texture.height * scale
      recorder.save do
        recorder.translate((width - drawn_width) / 2, (height - drawn_height) / 2)
        recorder.draw_image(Graphics::TextureRegion.new(texture), drawn_width, drawn_height)
      end
    end
  end

  # Built-in previewer: 3D models and scenes on a sandbox stage (floor,
  # sky, sun) seen through an orbit camera: drag to orbit, scroll to zoom
  # (see `SandboxStage` and `Context#sandbox_view`).
  @[Plugin(id: "assets.preview.stage")]
  class StagePreviewer < AssetPreviewer
    MODEL_COMPONENT = "garnet.model3d"

    def previews?(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Bool
      entry.kind.in?("model", "scene")
    end

    def open(context : Context, entry : Content::AssetDatabase::Entry) : AssetPreview
      is_model = entry.kind == "model"
      stage = context.open_sandbox(floor: !is_model, lighting: true)
      subject_id = ""
      begin
        StagePreviewer.add_fill_light(stage) if is_model
        subject_id = StagePreviewer.place(stage, entry)
        stage.start
        stage.frame
        stage.advance(0.0)
      rescue error
        context.close_sandbox(stage)
        raise error
      end
      framed = StagePreviewer.frame_loaded_bounds(stage, subject_id)
      view = context.sandbox_view(stage)
      view << UI::Semantics.new(:image, entry.path, test_id: "asset-preview-stage")
      refresh_proc = -> do
        framed = StagePreviewer.frame_loaded_bounds(stage, subject_id) unless framed
        nil
      end
      AssetPreview.new(view, refresh: refresh_proc, close: -> { context.close_sandbox(stage) })
    end

    # Adds a soft underside/back fill light so models stay readable as the user
    # orbits around them in any direction.
    def self.add_fill_light(stage : SandboxStage) : Nil
      return unless stage.registry.schema?("garnet.light3d")
      stage.place(name: "Fill Light") do |draft, id|
        draft.add_component(id, "garnet.light3d", {
          "kind"      => JSON::Any.new("directional"),
          "direction" => JSON::Any.new([JSON::Any.new(0.55), JSON::Any.new(-0.45), JSON::Any.new(-0.65)]),
          "intensity" => JSON::Any.new(0.95),
          "color"     => JSON::Any.new([JSON::Any.new(0.78), JSON::Any.new(0.86), JSON::Any.new(1.0), JSON::Any.new(1.0)]),
        })
      end
    end

    # Fits *stage*'s orbit camera to *subject_id*'s loaded 3D mesh bounds,
    # returning true once geometry was present and framed.
    def self.frame_loaded_bounds(stage : SandboxStage, subject_id : String) : Bool
      root = stage.instance.try(&.[subject_id]?) || return false
      bounds = collect_bounds(root, Garnet::Math::Mat4.identity) || return false
      min_pt, max_pt = bounds
      center = Garnet::Math::Vec3.new(
        (min_pt.x + max_pt.x) * 0.5_f32,
        (min_pt.y + max_pt.y) * 0.5_f32,
        (min_pt.z + max_pt.z) * 0.5_f32)
      half = Garnet::Math::Vec3.new(
        (max_pt.x - min_pt.x) * 0.5_f32,
        (max_pt.y - min_pt.y) * 0.5_f32,
        (max_pt.z - min_pt.z) * 0.5_f32)
      radius = ::Math.sqrt(half.x.to_f64 * half.x + half.y.to_f64 * half.y + half.z.to_f64 * half.z).to_f32
      return false unless radius > 1e-4_f32
      half_fov = 21.0 * ::Math::PI / 180.0
      distance = ((radius / ::Math.sin(half_fov)) * 1.15).to_f32.clamp(0.8_f32, 200_f32)
      stage.look_at(center, distance)
      true
    end

    private def self.collect_bounds(entity : Garnet::Entity, parent : Garnet::Math::Mat4) : {Garnet::Math::Vec3, Garnet::Math::Vec3}?
      return nil if entity.dead?
      world = if transform = entity[Garnet::Scene::Components::Transform3D]?
                parent * transform.matrix
              else
                parent
              end
      acc : {Garnet::Math::Vec3, Garnet::Math::Vec3}? = nil
      if drawables = entity[Garnet::Scene::Components::Drawables3D]?
        drawables.each do |draw|
          acc = merge_mesh_bounds(acc, draw.mesh.bounds, world * draw.transform)
        end
      end
      entity.children.each do |child|
        if child_bounds = collect_bounds(child, world)
          acc = merge_pair(acc, child_bounds)
        end
      end
      acc
    end

    private def self.merge_mesh_bounds(acc : {Garnet::Math::Vec3, Garnet::Math::Vec3}?,
                                       bounds : Garnet::Math::Bounds3D,
                                       matrix : Garnet::Math::Mat4) : {Garnet::Math::Vec3, Garnet::Math::Vec3}
      lo, hi = bounds.minimum, bounds.maximum
      origin = matrix.transform_point(lo)
      result = merge_pair(acc, {origin, origin})
      {lo.x, hi.x}.each do |corner_x|
        {lo.y, hi.y}.each do |corner_y|
          {lo.z, hi.z}.each do |corner_z|
            pt = matrix.transform_point(Garnet::Math::Vec3.new(corner_x, corner_y, corner_z))
            result = merge_pair(result, {pt, pt})
          end
        end
      end
      result
    end

    private def self.merge_pair(acc : {Garnet::Math::Vec3, Garnet::Math::Vec3}?,
                                other : {Garnet::Math::Vec3, Garnet::Math::Vec3}) : {Garnet::Math::Vec3, Garnet::Math::Vec3}
      return other unless acc
      {
        Garnet::Math::Vec3.new({acc[0].x, other[0].x}.min, {acc[0].y, other[0].y}.min, {acc[0].z, other[0].z}.min),
        Garnet::Math::Vec3.new({acc[1].x, other[1].x}.max, {acc[1].y, other[1].y}.max, {acc[1].z, other[1].z}.max),
      }
    end

    # Puts *entry* on *stage*: a scene as a placed instance, a model on a
    # node with a `garnet.model3d` component.
    def self.place(stage : SandboxStage, entry : Content::AssetDatabase::Entry) : String
      if entry.kind == "scene"
        stage.place(entry.reference, name: File.basename(entry.path))
      else
        stage.place(name: File.basename(entry.path)) do |draft, id|
          draft.add_component(id, MODEL_COMPONENT, {"asset" => JSON::Any.new(entry.reference)})
        end
      end
    end
  end
end

require "./spine_previewer"
require "./audio_thumbnails"
require "./audio_previewer"

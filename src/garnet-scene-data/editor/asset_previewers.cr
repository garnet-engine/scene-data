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

    def initialize(@view : Garnet::Entity, *, @refresh : Proc(Nil)? = nil, @close : Proc(Nil)? = nil)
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
      view = UI::Widgets.panel(UI::Style.new(layout: Layout::Style.new(grow: 1_f32, gap: 6_f32, min_height: 0_f32)))
      view << UI::Semantics.new(:image, entry.path, test_id: "asset-preview-image")
      UI.build(view, context.font) do |gui|
        canvas = gui.panel(UI::Style.new(layout: Layout::Style.new(grow: 1_f32, min_height: 0_f32, basis: 0_f32)))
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
      stage = context.open_sandbox(floor: true, lighting: true)
      begin
        StagePreviewer.place(stage, entry)
        stage.start
        stage.frame
      rescue error
        context.close_sandbox(stage)
        raise error
      end
      view = context.sandbox_view(stage)
      view << UI::Semantics.new(:image, entry.path, test_id: "asset-preview-stage")
      AssetPreview.new(view, close: -> { context.close_sandbox(stage) })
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

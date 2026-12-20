require "../world_ui"
require "./ui_preview_data"

# HUD controls and dismissible overlays take priority over world surfaces.
class Garnet::UI::Frame
  def blocks_world_pointer?(x : Float32, y : Float32) : Bool
    !!(dismissible || hit(x, y))
  end
end

module Garnet::Editor
  # Scene and Game each own their panels. Keep the widget trees (including
  # their input state) until an authored dependency actually changes.
  class WorldPanels
    private alias U = Garnet::UI
    private alias Panel = U::WorldUI3D
    private alias Placement = SceneData::Standard3D::WorldPanel
    private record Mounted, config : Placement, database : UInt64,
      screen : SceneData::AssetDocument, revision : UInt64,
      theme : SceneData::AssetDocument?, theme_revision : UInt64?, panel : Panel do
      def current?(config, database, screen) : Bool
        self.config == config && self.database == database && self.screen.same?(screen) &&
          revision == screen.revision && theme_revision == theme.try(&.revision)
      end
    end

    @mounted = {} of Entity => Mounted
    @errors = {} of Entity => String
    @pending = {} of Entity => Placement
    @registration : Garnet::Scene::DrawableExtractor?
    getter last_action : String?

    def empty? : Bool
      @mounted.empty?
    end

    def sync(context : Context, instance : SceneData::Instance) : Nil
      world = instance.root.world || return close
      session = context.session || return close
      @pending.clear
      world.query(Placement) do |owner, config|
        @pending[owner] = config if config.screen.try(&.presence) && instance.node_id?(owner)
      end
      @errors.reject! { |owner, _| !@pending.has_key?(owner) }
      @mounted.keys.each { |owner| detach(owner) unless @pending.has_key?(owner) }
      @pending.each { |owner, config| refresh(context, session, owner, config) }
      if empty?
        unregister
      else
        @registration ||= Panel.register(world)
      end
    end

    private def refresh(context, session, owner, config)
      ref = config.screen || return
      previous = @mounted[owner]?
      # Leave a project-installed panel and its bindings alone.
      if existing = owner[Panel::Component]?
        unless existing.panel.same?(previous.try(&.panel))
          detach(owner)
          return
        end
      end
      screen = asset(session, ref, "ui")
      database = session.database.object_id
      return if existing && previous.try(&.current?(config, database, screen))
      detach(owner)
      tree = screen.tree
      theme = tree["theme"]?.try(&.as_s?).try { |id| asset(session, id, "theme") }
      component = mount(context, config, tree, theme)
      panel = component.panel
      owner << component
      @mounted[owner] = Mounted.new(config, database, screen, screen.revision, theme, theme.try(&.revision), panel)
      @errors.delete(owner)
    rescue error
      panel.try(&.close)
      detach(owner)
      message = "World UI (#{ref}): #{error.message}"
      context.log(message) unless @errors[owner]? == message
      @errors[owner] = message
    end

    private def asset(session, ref, kind)
      raise ArgumentError.new("Missing #{kind} asset #{ref}") unless session.database.entry?(ref).try(&.kind) == kind
      session.document(ref).document
    end

    private def mount(context, config, tree, theme)
      style = theme ? U::ThemeAsset.from_any(theme.tree).to_theme : U::Theme.dark
      doc = U::Declarative::Document.from_any(tree, size_class: "desktop")
      schema = U::Declarative::ModelSchema.find(doc.model_name)
      preview = UIPreviewData.new({} of String => String, context, schema)
      preview.collect(doc.root)
      ctx = U::Declarative::MountContext.new(context.font, style, values: preview.values, model: preview.model,
        textures: preview.textures, on_action: ->(id : String) {
        @last_action = id
        context.log("World UI (#{config.screen}) → #{id}")
        nil
      })
      config.mount(preview.preview_document(doc.root, ctx), ctx)
    end

    def advance(delta : Time::Span) : Nil
      @mounted.each_value(&.panel.advance(delta))
    end

    def layout : Nil
      @mounted.each_value(&.panel.layout)
    end

    private def detach(owner)
      item = @mounted.delete(owner) || return
      if !owner.dead? && owner[Panel::Component]?.try(&.panel.same?(item.panel))
        owner.delete(Panel::Component)
      end
      item.panel.close
    end

    private def unregister
      @registration.try(&.close)
      @registration = nil
    end

    def close : Nil
      @mounted.keys.each { |owner| detach(owner) }
      @errors.clear
      @pending.clear
      @last_action = nil
      unregister
    end
  end
end

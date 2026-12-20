require "garnet-ui"
require "./standard_3d"

# The player supplies its own document loader, fonts, bindings and actions.
# Attach the returned component to the placement's owner. Register WorldUI3D
# once per world and close each mounted panel when its owner unloads.
struct Garnet::SceneData::Standard3D::WorldPanel
  def mount(document : Garnet::UI::Declarative::Document,
            context : Garnet::UI::Declarative::MountContext) : Garnet::UI::WorldUI3D::Component
    panel = Garnet::UI::WorldUI3D.mount(document, context,
      Garnet::Graphics::RenderTarget.new(pixel_width, pixel_height),
      world_width: world_width, double_sided: double_sided?)
    Garnet::UI::WorldUI3D::Component.new(panel, interactive: interactive?)
  end
end

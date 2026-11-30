require "../editor"

module Garnet::Editor
  alias Matrix = Garnet::Math::Mat4
  alias Vector = Garnet::Math::Vec3
  alias SceneComponents = Garnet::Scene::Components

  alias ViewportProjection = Garnet::Graphics::ViewportProjection
end

require "./transform"

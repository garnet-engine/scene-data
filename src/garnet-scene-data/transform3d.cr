require "../garnet-scene-data"
require "garnet-scene"

module Garnet::SceneData
  record Transform3D, position : Garnet::Math::Vec3 = Garnet::Math::Vec3.new, rotation : Garnet::Math::Vec3 = Garnet::Math::Vec3.new, scale : Garnet::Math::Vec3 = Garnet::Math::Vec3.one do
    alias Vector = Garnet::Math::Vec3
    alias Matrix = Garnet::Math::Mat4
    alias SceneComponents = Garnet::Scene::Components
    TYPE     = "garnet.transform3d"
    POSITION = %w(x y z)
    ROTATION = %w(rx ry rz)
    SCALE    = %w(sx sy sz)
    DEGREES  = (::Math::PI / 180).to_f32

    private def self.fields : Array(SceneData::Field)
      (POSITION + ROTATION).map do |key|
        SceneData::Field.new(key, :number, minimum: -10000.0, maximum: 10000.0, default: JSON::Any.new(0.0))
      end + SCALE.map do |key|
        SceneData::Field.new(key, :number, minimum: 0.01, maximum: 1000.0, default: JSON::Any.new(1.0))
      end
    end

    BINDING = SceneData::Binding(Transform3D).new(
      SceneData::Schema.new(TYPE, 1, fields, label: "Transform", category: "Core",
        description: "Position, Euler rotation, and scale in 3D space"),
      read: ->(p : SceneData::Properties) {
        new(Vector.new(p.number("x").to_f32, p.number("y").to_f32, p.number("z").to_f32),
          Vector.new(p.number("rx").to_f32, p.number("ry").to_f32, p.number("rz").to_f32),
          Vector.new(p.number("sx").to_f32, p.number("sy").to_f32, p.number("sz").to_f32))
      },
      write: ->(value : Transform3D) {
        values = SceneData::Registry::Values.new
        {POSITION, ROTATION, SCALE}.zip({value.position, value.rotation, value.scale}).each do |keys, vector|
          keys.each_with_index { |key, index| values[key] = JSON::Any.new(vector[index].to_f64) }
        end
        values
      },
    )

    def self.register(registry : SceneData::Registry) : Nil
      registry.register(BINDING, SceneComponents::Transform3D) { |value| value.component }
    end

    def component : SceneComponents::Transform3D
      matrix = Matrix.identity.translate(position.x, position.y, position.z)
        .rotate_y(rotation.y * DEGREES).rotate_x(rotation.x * DEGREES).rotate_z(rotation.z * DEGREES)
        .scale(scale.x, scale.y, scale.z)
      SceneComponents::Transform3D.new(matrix)
    end
  end

end

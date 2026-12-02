require "spec"
require "../src/garnet-scene-data/standard_2d"

private alias SD = Garnet::SceneData
private alias S2 = Garnet::SceneData::Standard2D
private alias SC = Garnet::Scene::Components

private SOURCE_2D = <<-JSON
  {"version":1,"root":{"id":"stage","children":[
  {"id":"board","components":[
    {"type":"garnet.transform2d","version":1,"values":{"x":4,"y":2,"angle":90,"scale_x":2}},
    {"type":"garnet.sprite2d","version":1,"values":{"width":16,"height":22,"anchor_x":0,"anchor_y":0,"tint":[0.5,0.25,1,1]}}],
   "children":[{"id":"camera","components":[
    {"type":"garnet.camera2d","version":1,"values":{"zoom":2,"fit_x":-1,"fit_y":-1,"fit_width":18,"fit_height":24}}]}]}
  ]}}
  JSON

describe Garnet::SceneData::Standard2D do
  it "builds 2D transforms, sprites and cameras from authored values" do
    registry = SD::Registry.new
    S2.register(registry)
    document = SD::Document.new(registry, SOURCE_2D)
    board = document.preview["board"]
    transform = board[SC::Transform]
    transform.x.should eq(4_f32)
    transform.y.should eq(2_f32)
    transform.angle.should be_close((::Math::PI / 2).to_f32, 0.0001)
    transform.scale_x.should eq(2_f32)
    sprite = board[Garnet::Graphics::Components::Sprite]
    sprite.width.should eq(16_f32)
    sprite.anchor_x.should eq(0_f32)
    sprite.tint.blue.should eq(1_f32)
    camera = document.preview["camera"][SC::Camera2D]
    camera.fit.should eq({-1_f32, -1_f32, 18_f32, 24_f32})
    camera.clear_color.should_not be_nil
  end

  it "edits 2D components live and reads a running transform back" do
    registry = SD::Registry.new
    S2.register(registry)
    document = SD::Document.new(registry, SOURCE_2D)
    Garnet::World.new.adopt(document.preview.root)
    board = document.preview["board"]
    document.edit_live { |draft| draft.set("board", "garnet.transform2d", "x", JSON::Any.new(10.0)) }
    document.preview["board"].should be(board)
    board[SC::Transform].x.should eq(10_f32)
    board << SC::Transform.new(3, 5, ::Math::PI, 1, 1)
    values = registry.live_values(board, "garnet.transform2d") || fail "No live values"
    values["x"].should eq(JSON::Any.new(3.0))
    values["angle"].as_f.should be_close(180.0, 0.001)
  end

  it "uses the texture resolver and draws a white rectangle without a texture" do
    texture = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(2, 2, Bytes.new(16, 255_u8)))
    sprite = S2::Sprite2D.new(texture: "tex", width: 4, height: 4)
    sprite.component(->(id : String) { id == "tex" ? texture : nil }).region.texture.should eq(texture)
    S2::Sprite2D.new.component.region.texture.should eq(Garnet::Graphics::Drawing.white)
    S2::Camera2D.new.fit.should be_nil
  end
end

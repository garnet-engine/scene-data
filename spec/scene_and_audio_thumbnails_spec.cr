require "spec"
require "../src/garnet-scene-data"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/standard_2d"
require "../src/garnet-scene-data/world_3d"
require "../src/garnet-scene-data/scene_thumbnail"
require "../src/garnet-scene-data/editor/audio_thumbnails"

private def make_colored_cube_draw(color : Garnet::Color) : Garnet::Graphics::Draw3D
  mesh = Garnet::Graphics::Mesh3D.new(
    Garnet::Graphics::Stream(Float32).new([
      -1_f32, -1_f32, 0_f32,
      1_f32, -1_f32, 0_f32,
      1_f32, 1_f32, 0_f32,
      -1_f32, 1_f32, 0_f32,
    ]),
    Garnet::Graphics::Stream(UInt32).new([0_u32, 1_u32, 2_u32, 0_u32, 2_u32, 3_u32]),
  )
  Garnet::Graphics::Draw3D.new(mesh, material: Garnet::Graphics::Material3D.new(color, double_sided: true))
end

private def count_opaque_pixels(image : Garnet::Graphics::Image) : Int32
  opaque = 0
  (image.width * image.height).times do |idx|
    opaque += 1 if image.bytes[idx * 4 + 3] > 0_u8
  end
  opaque
end

describe Garnet::SceneData::SceneThumbnail do
  it "renders a 3D scene with models via SceneImporter#thumbnail" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    registry.asset("models/crate.glb", "model")
    registry.model_loader = ->(id : String) do
      id == "models/crate.glb" ? [make_colored_cube_draw(Garnet::Color.srgb(0.85_f32, 0.35_f32, 0.2_f32))] : nil
    end

    scene_json = {
      "version" => 1,
      "root"    => {
        "id"       => "root",
        "name"     => "Root",
        "children" => [
          {
            "id"         => "crate",
            "name"       => "Crate",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 0.0, "y" => 0.0, "z" => 0.0}},
              {"type" => "garnet.model3d", "version" => 1, "values" => {"asset" => "models/crate.glb"}},
            ],
          },
        ],
      },
    }.to_json

    importer = Garnet::SceneData::SceneImporter.new(registry)
    bytes = importer.thumbnail(Garnet::Content::MemorySource.new(scene_json.to_slice), JSON::Any.new({} of String => JSON::Any))
    bytes.should_not be_nil
    image = Garnet::Graphics::Thumbnail.decode(bytes || Bytes.empty) || fail "Expected valid GTHB thumbnail"
    image.width.should eq(Garnet::SceneData::SceneThumbnail::SIZE)
    count_opaque_pixels(image).should be > 500
  end

  it "renders terrain and water plane scenes with vertex colors" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)

    scene_json = {
      "version" => 1,
      "root"    => {
        "id"       => "island",
        "name"     => "Island",
        "children" => [
          {
            "id"         => "ground",
            "name"       => "Ground",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {} of String => JSON::Any},
              {
                "type"    => "garnet.terrain3d",
                "version" => 1,
                "values"  => {
                  "width"   => 40.0,
                  "depth"   => 40.0,
                  "columns" => 4,
                  "rows"    => 4,
                  "heights" => [
                    -1.0, -0.5, -0.5, -1.0,
                    -0.5, 4.0, 4.0, -0.5,
                    -0.5, 4.0, 5.0, -0.5,
                    -1.0, -0.5, -0.5, -1.0,
                  ],
                  "water_y" => 0.0,
                },
              },
            ],
          },
          {
            "id"         => "sea",
            "name"       => "Sea",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"y" => 0.0}},
              {"type" => "garnet.water_plane3d", "version" => 1, "values" => {"width" => 80.0, "depth" => 80.0}},
            ],
          },
        ],
      },
    }.to_json

    bytes = Garnet::SceneData::SceneThumbnail.render_text(registry, scene_json, size: 64)
    bytes.should_not be_nil
    image = Garnet::Graphics::Thumbnail.decode(bytes || Bytes.empty) || fail "Expected valid terrain thumbnail"
    count_opaque_pixels(image).should be > 500
  end

  it "renders 2D sprite scenes head-on" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard2D.register(registry)

    scene_json = {
      "version" => 1,
      "root"    => {
        "id"       => "root2d",
        "name"     => "Root 2D",
        "children" => [
          {
            "id"         => "banner",
            "name"       => "Banner",
            "components" => [
              {"type" => "garnet.transform2d", "version" => 1, "values" => {"x" => 10.0, "y" => 20.0}},
              {
                "type"    => "garnet.sprite2d",
                "version" => 1,
                "values"  => {"width" => 64.0, "height" => 32.0, "tint" => [0.2, 0.8, 0.4, 1.0]},
              },
            ],
          },
        ],
      },
    }.to_json

    bytes = Garnet::SceneData::SceneThumbnail.render_text(registry, scene_json, size: 64)
    bytes.should_not be_nil
    image = Garnet::Graphics::Thumbnail.decode(bytes || Bytes.empty) || fail "Expected valid 2D scene thumbnail"
    count_opaque_pixels(image).should be > 200
  end

  it "renders variant scenes that instance another scene asset" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    registry.asset("models/lantern.glb", "model")
    registry.model_loader = ->(id : String) do
      id == "models/lantern.glb" ? [make_colored_cube_draw(Garnet::Color.srgb(0.95_f32, 0.78_f32, 0.3_f32))] : nil
    end

    base_json = {
      "version" => 1,
      "root"    => {
        "id"         => "lantern",
        "name"       => "Lantern",
        "components" => [
          {"type" => "garnet.transform3d", "version" => 1, "values" => {} of String => JSON::Any},
          {"type" => "garnet.model3d", "version" => 1, "values" => {"asset" => "models/lantern.glb"}},
        ],
      },
    }.to_json
    registry.scene_asset("props.lantern", base_json)

    variant_json = {
      "version" => 1,
      "root"    => {
        "id"       => "street_lantern",
        "name"     => "Street Lantern",
        "instance" => "props.lantern",
      },
    }.to_json

    bytes = Garnet::SceneData::SceneThumbnail.render_text(registry, variant_json, size: 64)
    bytes.should_not be_nil
    image = Garnet::Graphics::Thumbnail.decode(bytes || Bytes.empty) || fail "Expected valid variant scene thumbnail"
    count_opaque_pixels(image).should be > 300
  end
end

describe Garnet::Editor::AudioThumbnail do
  it "classifies music, dialogue, and sound effects from kind, path, and settings" do
    Garnet::Editor::AudioThumbnail.category("music", "assets/audio/baloa_cove.music.json").should eq(Garnet::Editor::AudioThumbnail::Category::Music)
    Garnet::Editor::AudioThumbnail.category("voice", "assets/audio/tideweave_cast.voice.json").should eq(Garnet::Editor::AudioThumbnail::Category::Dialogue)
    Garnet::Editor::AudioThumbnail.category("sfxbank", "assets/audio/tideweave_core.sfxbank.json").should eq(Garnet::Editor::AudioThumbnail::Category::Sfx)

    Garnet::Editor::AudioThumbnail.category("sound", "assets/audio/music/flute.wav").should eq(Garnet::Editor::AudioThumbnail::Category::Music)
    Garnet::Editor::AudioThumbnail.category("sound", "assets/audio/dialogue/nerea_echo_plaza.wav").should eq(Garnet::Editor::AudioThumbnail::Category::Dialogue)
    Garnet::Editor::AudioThumbnail.category("sound", "assets/audio/sfx/spear_slash_01.wav").should eq(Garnet::Editor::AudioThumbnail::Category::Sfx)
    Garnet::Editor::AudioThumbnail.category("sound", "assets/audio/click.wav").should eq(Garnet::Editor::AudioThumbnail::Category::Sfx)

    music_settings = JSON.parse(%({"bus":"music"}))
    Garnet::Editor::AudioThumbnail.category("sound", "assets/audio/theme.wav", music_settings).should eq(Garnet::Editor::AudioThumbnail::Category::Music)
    vo_settings = JSON.parse(%({"category":"dialogue"}))
    Garnet::Editor::AudioThumbnail.category("sound", "assets/audio/line01.wav", vo_settings).should eq(Garnet::Editor::AudioThumbnail::Category::Dialogue)
  end

  it "renders distinct waveform thumbnails per category and paints corner badges" do
    peaks = Array(Float32).new(28) { |idx| 0.2_f32 + 0.75_f32 * ((idx % 7) / 6.0_f32) }
    music_bytes = Garnet::Editor::AudioThumbnail.render_peaks(peaks, Garnet::Editor::AudioThumbnail::Category::Music, size: 64)
    sfx_bytes = Garnet::Editor::AudioThumbnail.render_peaks(peaks, Garnet::Editor::AudioThumbnail::Category::Sfx, size: 64)
    music_img = Garnet::Graphics::Thumbnail.decode(music_bytes) || fail "Bad music thumbnail"
    sfx_img = Garnet::Graphics::Thumbnail.decode(sfx_bytes) || fail "Bad sfx thumbnail"
    music_img.width.should eq(64)
    music_img.bytes.should_not eq(sfx_img.bytes)

    drawing = Garnet::Graphics::Drawing.record do |canvas|
      Garnet::Editor::AudioThumbnail.paint_badge(canvas, 88_f32, 88_f32, "sound", "assets/audio/music/flute.wav")
      Garnet::Editor::AudioThumbnail.paint_badge(canvas, 88_f32, 88_f32, "sound", "assets/audio/dialogue/koa_cove_greeting.wav")
      Garnet::Editor::AudioThumbnail.paint_badge(canvas, 88_f32, 88_f32, "sound", "assets/audio/sfx/spear_slash_01.wav")
    end
    drawing.empty?.should be_false
  end
end

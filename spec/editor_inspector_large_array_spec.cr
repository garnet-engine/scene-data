require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/world_3d"
require "../src/garnet-scene-data/editor/workspace"

private def large_array_test_font : Garnet::Text::FontFamily
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
end

describe "Garnet::Editor::Workspace large array inspector fields" do
  it "summarizes large array properties instead of exceeding the UI node limit" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::World3D.register(registry)

    heights = Array(JSON::Any).new(6912) do |index|
      value = case index
              when 0 then -1.5
              when 1 then 12.25
              else        2.0
              end
      JSON::Any.new(value)
    end
    scene = {
      "version" => 1,
      "root"    => {
        "id"       => "root",
        "children" => [
          {
            "id"         => "terrain",
            "name"       => "Island Terrain",
            "components" => [
              {
                "type"    => "garnet.terrain3d",
                "version" => 1,
                "values"  => {
                  "columns" => 96,
                  "rows"    => 72,
                  "heights" => heights,
                },
              },
            ],
          },
        ],
      },
    }.to_json

    # Workspace uses the output directory as the file navigator root.
    # A shared temp directory with thousands of files exhausts the UI
    # budget before the terrain inspector can be measured.
    root = File.tempname("garnet-large-array-spec")
    Dir.mkdir(root)
    output = File.join(root, "scene.json")
    editor = Garnet::Editor::Workspace.new(scene, large_array_test_font, output, registry: registry, selected: "terrain")
    begin
      editor.prepare_frame(1200_f32, 800_f32, {1_f32, 1_f32}, 16.milliseconds)

      found = nil.as(String?)
      editor.view.entity.world.try &.query(Garnet::UI::Semantics) do |_, sem|
        if sem.test_id == "array-summary:garnet.terrain3d.heights"
          found = sem.label
        end
      end
      found.should eq("6912 values (-1.5 .. 12.25)")
    ensure
      editor.close
      File.delete?(output)
      Dir.delete(root)
    end
  end
end

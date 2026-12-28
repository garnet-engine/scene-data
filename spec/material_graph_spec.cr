require "spec"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/editor/material_view"

private alias SD = Garnet::SceneData
private alias G = Garnet::Graphics

private def check_material_frames(doc : T) forall T
  id = doc.nodes.keys.first
  x = doc.nodes[id].x
  edits = [
    Garnet::UIGraph::AddGroup.new("water", "Water", [id], rect: Garnet::UIGraph::Rect.new(30.0, 40.0, 300.0, 220.0)),
    Garnet::UIGraph::AddComment.new("note", "Foam", Garnet::UIGraph::Rect.new(20.0, 10.0, 140.0, 70.0)),
  ] of Garnet::UIGraph::Operation
  doc.apply_json(SD::MaterialGraphOps.ui_operations_to_json(edits))
  doc.to_ui_graph.group?("water").should_not be_nil
  move = Garnet::UIGraph::MoveNodes.new([id], 50.0, 30.0, groups: ["water"], comments: ["note"])
  doc.apply_json(SD::MaterialGraphOps.ui_operations_to_json([move] of Garnet::UIGraph::Operation))
  doc.nodes[id].x.should eq(x + 50)
  (doc.to_ui_graph.group?("water") || fail "Missing annotation").rect.x.should eq(80)
  (doc.to_ui_graph.comment?("note") || fail "Missing annotation").rect.y.should eq(40)
  doc.undo.should be_true
  (doc.to_ui_graph.group?("water") || fail "Missing annotation").rect.x.should eq(30)
  doc.nodes[id].x.should eq(x)
  doc.redo.should be_true
  copy = T.new(doc.to_json)
  (copy.to_ui_graph.comment?("note") || fail "Missing annotation").text.should eq("Foam")
  (copy.to_ui_graph.group?("water") || fail "Missing annotation").nodes.should eq([id])
  before = doc.tree
  expect_raises(SD::Error) do
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"update_comment","id":"note","text":"Changed"},
       {"op":"update_group","id":"water","nodes":["missing"]}]
      JSON
  end
  doc.tree.should eq(before)
  copy.apply_json([JSON.parse({op: "remove_node", id: id}.to_json)])
  (copy.to_ui_graph.group?("water") || fail "Missing annotation").nodes.should be_empty
end

describe "PBR Standard Material Schema and Multi-Shape Previews" do
  it "round trips graph and function frames and notes without changing shader inputs" do
    graph = SD::MaterialGraphDocument.blank
    key = SD::MaterialProgram.source_key(SD::MaterialGraphCompiler.compile(graph))
    check_material_frames(graph)
    check_material_frames(SD::MaterialFunctionDocument.stock("wind_sway"))
    SD::MaterialProgram.source_key(SD::MaterialGraphCompiler.compile(graph)).should eq(key)
  end

  it "marks canvas shaders animated only when the output reads time" do
    graph = SD::MaterialGraphDocument.blank("sprite")
    SD::MaterialGraphCompiler.compile(graph).canvas_animated?.should be_false
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","id":"clock","type":"time"},
      {"op":"connect","from":["clock","time"],"to":["out","alpha"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.canvas_animated?.should be_true
  end

  it "keeps legacy .material.json backward compatible while exposing full PhysicalMaterial3D PBR fields" do
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    # Provide an sRGB texture to verify physical data maps auto-promote to linear.
    srgb_tex = G::Texture.new(G::Image.new(2, 2, Bytes.new(16, 128_u8), color_space: :srgb))
    registry.material_textures = ->(id : String) { id.empty? ? nil : srgb_tex }
    %w[tex/albedo.png tex/normal.png tex/orm.png tex/ao.png tex/emissive.png].each do |tex_path|
      registry.asset(tex_path, "texture")
    end

    legacy = %({"version":1,"schema":"garnet.material_asset","schema_version":1,"value":{"tint":[0.5,0.4,0.3,1],"double_sided":false}})
    pbr_base = <<-JSON
      {
        "version": 1,
        "schema": "garnet.material_asset",
        "schema_version": 1,
        "value": {
          "tint": [0.8, 0.7, 0.6, 1.0],
          "metallic": 0.85,
          "roughness": 0.25,
          "emission": [0.2, 0.5, 1.0, 1.0],
          "emission_strength": 2.0,
          "normal_map": "tex/normal.png",
          "normal_scale": 1.5,
          "normal_uv_set": 1,
          "orm_map": "tex/orm.png",
          "orm_uv_set": 2,
          "occlusion_map": "tex/ao.png",
          "occlusion_strength": 0.75,
          "occlusion_uv_set": 1,
          "emissive_map": "tex/emissive.png",
          "emissive_uv_set": 3
        }
      }
      JSON
    pbr_child = <<-JSON
      {
        "version": 1,
        "schema": "garnet.material_asset",
        "schema_version": 1,
        "value": {
          "base": "mat.pbr_base",
          "roughness": 0.1
        }
      }
      JSON

    library = Garnet::Scene::MaterialLibrary3D.new
    failures = SD::MaterialAssets.publish(registry, {
      "mat.legacy"    => legacy,
      "mat.pbr_base"  => pbr_base,
      "mat.pbr_child" => pbr_child,
    }, library)
    failures.should be_empty

    leg = library["mat.legacy"]? || fail "No mat.legacy"
    leg.double_sided?.should be_false
    leg_phys = leg.physical || fail "No legacy physical"
    leg_phys.metallic.should eq(0_f32)
    leg_phys.roughness.should eq(0.5_f32)

    base = library["mat.pbr_base"]? || fail "No mat.pbr_base"
    phys = base.physical || fail "No base physical"
    phys.metallic.should be_close(0.85_f32, 0.001_f32)
    phys.roughness.should be_close(0.25_f32, 0.001_f32)
    phys.emission.blue.should be_close(2.0_f32, 0.01_f32)
    phys.normal_scale.should be_close(1.5_f32, 0.001_f32)
    phys.occlusion_strength.should be_close(0.75_f32, 0.001_f32)
    nmap = phys.normal_map || fail "No normal map"
    nmap.uv_set.should eq(1)
    nmap.texture.resource.info.color_space.linear?.should be_true
    (phys.metallic_roughness_map || fail "No ORM map").uv_set.should eq(2)
    (phys.occlusion_map || fail "No occlusion map").uv_set.should eq(1)
    (phys.emissive_map || fail "No emissive map").uv_set.should eq(3)

    child = library["mat.pbr_child"]? || fail "No mat.pbr_child"
    child_phys = child.physical || fail "No child physical"
    child_phys.metallic.should be_close(0.85_f32, 0.001_f32)
    child_phys.roughness.should be_close(0.1_f32, 0.001_f32)

    extracted = Garnet::Editor::Workspace.material_values(base)
    extracted["metallic"].as_f.should be_close(0.85, 0.001)
    extracted["roughness"].as_f.should be_close(0.25, 0.001)
    extracted["emission_strength"].as_f.should be_close(2.0, 0.01)
    extracted["normal_uv_set"].as_i64.should eq(1)
    extracted["orm_uv_set"].as_i64.should eq(2)
    extracted["emissive_uv_set"].as_i64.should eq(3)
  end

  it "renders distinct previews across shapes, lighting rigs, debug views, orbit angles, and valid PNGs" do
    mat = G::Material3D.new(
      Garnet::Color.new(0.85_f32, 0.35_f32, 0.15_f32, 1_f32),
      physical: G::PhysicalMaterial3D.new(0.7_f32, 0.2_f32)
    )
    sphere = SD::MaterialAssets.preview(mat, shape: :sphere, size: 48)
    cube = SD::MaterialAssets.preview(mat, shape: :cube, size: 48)
    plane = SD::MaterialAssets.preview(mat, shape: :plane, size: 48)
    cyl = SD::MaterialAssets.preview(mat, shape: :cylinder, size: 48)
    sphere.bytes.should_not eq(cube.bytes)
    cube.bytes.should_not eq(plane.bytes)
    sphere.bytes.should_not eq(cyl.bytes)

    dusk = SD::MaterialAssets.preview(mat, shape: :sphere, size: 48, lighting: :dusk)
    unlit = SD::MaterialAssets.preview(mat, shape: :sphere, size: 48, lighting: :unlit)
    sphere.bytes.should_not eq(dusk.bytes)
    dusk.bytes.should_not eq(unlit.bytes)

    normals = SD::MaterialAssets.preview(mat, shape: :sphere, size: 48, debug_view: :normals)
    rough = SD::MaterialAssets.preview(mat, shape: :sphere, size: 48, debug_view: :roughness)
    uvs = SD::MaterialAssets.preview(mat, shape: :sphere, size: 48, debug_view: :uvs)
    comp = SD::MaterialAssets.preview(mat, shape: :sphere, size: 48, debug_view: :complexity, alu_estimate: 96)
    normals.bytes.should_not eq(rough.bytes)
    uvs.bytes.should_not eq(comp.bytes)

    orbited = SD::MaterialAssets.preview(mat, shape: :cube, size: 48, yaw: 1.5_f32, pitch: -0.3_f32)
    cube.bytes.should_not eq(orbited.bytes)

    png = SD::MaterialAssets.encode_png(sphere)
    png[0, 8].should eq(Bytes[137, 80, 78, 71, 13, 10, 26, 10])
    png.size.should be > 64
  end
end

describe "MaterialGraphNodes, MaterialGraphDocument, and MaterialFunctionDocument" do
  it "edits parameter groups and slider limits together without changing instance bindings" do
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"expose_parameter","node":"out","port":"roughness","name":"finish","default":0.5},
        {"op":"add_node","type":"texture_sample","id":"image"},
        {"op":"expose_parameter","node":"image","port":"texture","name":"pattern","group":"Paint"}
      ]
      JSON
    original = graph.to_json
    graph.apply_json([JSON.parse(%({"op":"set_parameter","name":"finish","to":"grain","label":"Grain size","group":" Paint ","range":[0.1,0.9]}))])
    edited = graph.to_json
    loaded = SD::MaterialGraphDocument.new(edited)
    fields = SD::MaterialGraphCompiler.compile(loaded).schema_fields
    fields.find!(&.key.==("pattern")).group.should eq("Paint")
    field = fields.find!(&.key.==("finish"))
    field.group.should eq("Paint")
    field.label.should eq("Grain size")
    field.minimum.should eq(0.1)
    field.maximum.should eq(0.9)
    graph.undo.should be_true
    graph.to_json.should eq(original)
    graph.redo.should be_true
    graph.to_json.should eq(edited)
    revision = graph.revision
    ["[1,0]", "[0,0]", "[0.6,1]", "[0]", "[0,1,2]", %(["0",1])].each do |range|
      expect_raises(SD::Error) do
        graph.apply_json([JSON.parse(%({"op":"set_parameter","name":"grain","group":"Broken","range":#{range}}))])
      end
    end
    expect_raises(SD::Error) do
      graph.apply_json([JSON.parse(%({"op":"set_input","node":"out","port":"roughness","value":1.0}))])
    end
    graph.revision.should eq(revision)
    graph.to_json.should eq(edited)
    graph.apply_json([JSON.parse(%({"op":"set_parameter","name":"grain","group":"","range":null}))])
    parameter = graph.parameters.find!(&.binding.==("finish"))
    parameter.group.should eq("General")
    parameter.minimum.should be_nil
    parameter.maximum.should be_nil
  end

  it "registers 60+ core built-in material nodes across all categories and domains" do
    reg = SD::MaterialGraphNodes::Registry.default
    reg.size.should be >= 60
    %w[
      float vec2 vec3 vec4 color bool texture_param static_switch
      add sub mul div pow sqrt abs neg floor ceil fract mod sin cos tan atan2
      min max clamp saturate lerp smoothstep step remap one_minus exp log
      make_vec2 make_vec3 make_vec4 split_vec swizzle dot cross normalize length distance reflect refract transform_dir
      texture_sample normal_sample triplanar_sample uv_coords uv_tiling_offset uv_rotate uv_parallax panner
      time world_pos object_pos view_pos world_normal view_dir vertex_color fresnel depth_fade scene_color screen_uv facing quality_branch
      noise_value noise_perlin noise_voronoi checker gradient_linear gradient_radial
      blend_overlay blend_multiply blend_screen hsv_to_rgb rgb_to_hsv desaturate contrast layer_blend
      surface_output unlit_output decal_output post_output sprite_output terrain_layer_output
    ].each do |node_id|
      reg.node?(node_id).should_not be_nil
    end
    %w[surface unlit decal post sprite terrain_layer].each do |dom|
      reg.domain?(dom).should_not be_nil
    end
  end

  it "changes exposed defaults without dropping parameter metadata and restores them on undo" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"noise_value","id":"n","position":[20,50],"inputs":{"scale":1.0}},
        {"op":"expose_parameter","node":"n","port":"scale","name":"scale_amount","default":2.0,"range":[0.5,8.0],"group":"Noise"}
      ]
      JSON
    before = SD::MaterialGraphCompiler.compile(graph)
    graph.nodes["n"].inputs["scale"].as_f.should eq(2.0)
    graph.apply_json(JSON.parse(%([{"op":"set_input","node":"n","port":"scale","value":5.0}])).as_a)
    after = SD::MaterialGraphCompiler.compile(graph)
    after.uniforms.first.default.as_f.should eq(5.0)
    after.uniforms.first.group.should eq("Noise")
    after.uniforms.first.maximum.should eq(8.0)
    SD::MaterialProgram.source_key(after).should_not eq(SD::MaterialProgram.source_key(before))
    graph.undo.should be_true
    SD::MaterialProgram.source_key(SD::MaterialGraphCompiler.compile(graph)).should eq(SD::MaterialProgram.source_key(before))
  end

  it "preserves inherited and overridden values through repeated parameter renames and a reload" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"noise_value","id":"n"},
        {"op":"expose_parameter","node":"n","port":"scale","name":"grain_scale","default":2.0,"group":"Noise","range":[0.5,8.0]}
      ]
      JSON
    original = graph.to_json
    graph.apply_json(JSON.parse(%([{"op":"rename_parameter","name":"grain_scale","to":"size"}])).as_a)
    graph.undo.should be_true
    graph.to_json.should eq(original)
    graph.redo.should be_true
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"rename_parameter","name":"size","to":"flake_size"},
        {"op":"set_input","node":"n","port":"scale","value":4.0}
      ]
      JSON
    loaded = SD::MaterialGraphDocument.new(graph.to_json)
    loaded.parameters.first.name.should eq("flake_size")
    compiled = SD::MaterialGraphCompiler.compile(loaded)
    field = compiled.uniforms.first
    field.name.should eq("grain_scale")
    field.label.should eq("Flake size")
    field.maximum.should eq(8.0)
    field.group.should eq("Noise")
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    schema = SD::MaterialAssets.register_graph_schema(registry, "test", compiled.schema_fields)
    docs = {
      "parent"   => {version: 1, schema: schema, schema_version: 1, value: {grain_scale: 3.0}}.to_json,
      "child"    => {version: 1, schema: schema, schema_version: 1, value: {base: "parent"}}.to_json,
      "override" => {version: 1, schema: schema, schema_version: 1, value: {base: "child", grain_scale: 6.0}}.to_json,
      "fresh"    => {version: 1, schema: schema, schema_version: 1, value: SD::Registry::Values.new}.to_json,
    }
    resolver = SD::MaterialAssets::Resolver.new(registry, docs)
    resolver.resolve_with_origins("fresh")[1]["grain_scale"].as_f.should eq(4.0)
    resolver.resolve_with_origins("child")[1]["grain_scale"].as_f.should eq(3.0)
    resolver.resolve_with_origins("child")[2]["grain_scale"].should eq("inherited:parent")
    resolver.resolve_with_origins("override")[1]["grain_scale"].as_f.should eq(6.0)
  end

  it "protects texture bindings, explicit labels and parameter names against accidental reassignment" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"texture_sample","id":"t"},
        {"op":"expose_parameter","node":"t","port":"texture","name":"bark_map","label":"Bark surface","default":"textures/oak"},
        {"op":"expose_parameter","node":"out","port":"roughness","name":"finish"},
        {"op":"rename_parameter","name":"bark_map","to":"diffuse_map"}
      ]
      JSON
    loaded = SD::MaterialGraphDocument.new(graph.to_json)
    texture = SD::MaterialGraphCompiler.compile(loaded).textures.first
    texture.name.should eq("bark_map")
    texture.label.should eq("Bark surface")
    texture.default_asset.should eq("textures/oak")
    before = loaded.to_json
    rev = loaded.revision
    ["bark_map", "diffuse_map", "bad name", "0", ""].each do |target|
      expect_raises(SD::Error) do
        loaded.apply_json(JSON.parse([{op: "rename_parameter", name: "finish", to: target}].to_json).as_a)
      end
      loaded.to_json.should eq(before)
      loaded.revision.should eq(rev)
    end
    expect_raises(SD::Error, /already in use/) do
      loaded.apply_json(JSON.parse(%([{"op":"expose_parameter","node":"out","port":"metallic","name":"bark_map"}])).as_a)
    end
    loaded.to_json.should eq(before)
    loaded.apply_json(JSON.parse(%([{"op":"rename_parameter","name":"diffuse_map","to":"bark_map","label":"Oak bark"}])).as_a)
    restored = loaded.tree["parameters"].as_a.find! { |item| item["name"].as_s == "bark_map" }
    restored["binding"]?.should be_nil
    restored["label"].as_s.should eq("Oak bark")
  end

  it "supports all invertible MaterialGraphDocument operations with undo/redo, cycle & type checks" do
    doc = SD::MaterialGraphDocument.blank("surface")
    doc.nodes.has_key?("out").should be_true

    ops = JSON.parse(<<-JSON).as_a
      [
        {"op": "add_node", "id": "n_tex", "type": "texture_sample", "position": [120, 140], "inputs": {"texture": {"asset": "textures/bark_albedo"}}},
        {"op": "add_node", "id": "n_noise", "type": "noise_value", "position": [120, 320], "inputs": {"scale": 6.0}},
        {"op": "connect", "from": ["n_tex", "rgb"], "to": ["out", "base_color"]},
        {"op": "connect", "from": ["n_noise", "out"], "to": ["out", "roughness"]},
        {"op": "set_input", "node": "n_noise", "port": "scale", "value": 8.5},
        {"op": "expose_parameter", "node": "n_noise", "port": "scale", "name": "bark_scale", "range": [0.5, 16.0], "group": "Bark"},
        {"op": "move_nodes", "nodes": ["n_tex"], "delta": [40, -20]},
        {"op": "add_static_switch", "id": "sw_wet", "keyword": "USE_WET", "default": true, "position": [300, 120]},
        {"op": "set_domain", "domain": "surface", "blend": "cutout", "double_sided": true, "casts_shadow": false}
      ]
      JSON
    doc.apply_json(ops)
    doc.revision.should eq(1_u64)
    doc.nodes["n_tex"].x.should eq(160.0)
    doc.nodes["n_tex"].y.should eq(120.0)
    doc.nodes["n_noise"].inputs["scale"].as_f.should eq(8.5)
    doc.parameters.size.should eq(1)
    doc.parameters.first.name.should eq("bark_scale")
    doc.settings.blend.should eq("cutout")
    doc.settings.double_sided?.should be_true
    doc.variant_count.should eq(2)

    # Reject incompatible type connection (Texture2D -> Float)
    expect_raises(SD::Error, /Cannot connect Texture2D/) do
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op": "add_node", "id": "tp", "type": "texture_param", "position": [0, 0]},
          {"op": "connect", "from": ["tp", "texture"], "to": ["out", "roughness"]}
        ]
        JSON
    end
    # Atomic rollback kept graph clean.
    doc.nodes.has_key?("tp").should be_false

    # Reject cycle
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "add_node", "id": "a", "type": "add", "position": [0, 0]},
        {"op": "add_node", "id": "b", "type": "mul", "position": [100, 0]},
        {"op": "connect", "from": ["a", "out"], "to": ["b", "a"]}
      ]
      JSON
    expect_raises(SD::Error, /cycle/) do
      doc.apply_json(JSON.parse(%([{"op": "connect", "from": ["b", "out"], "to": ["a", "a"]}])).as_a)
    end

    # Disconnect + unexpose + collapse_to_function + undo/redo
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "disconnect", "to": ["out", "roughness"]},
        {"op": "unexpose_parameter", "name": "bark_scale"}
      ]
      JSON
    doc.parameters.should be_empty
    doc.edges.any? { |e| e.to_node == "out" && e.to_port == "roughness" }.should be_false

    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "collapse_to_function", "nodes": ["a", "b"], "path": "materials/fn/math_pair.matfn.json", "id": "fn_math"}
      ]
      JSON
    doc.nodes.has_key?("a").should be_false
    doc.nodes.has_key?("b").should be_false
    doc.nodes["fn_math"].type.should eq("function_call")
    doc.collapsed_functions["materials/fn/math_pair.matfn.json"]?.should_not be_nil

    doc.undo.should be_true
    doc.nodes.has_key?("a").should be_true
    doc.nodes.has_key?("fn_math").should be_false
    doc.redo.should be_true
    doc.nodes.has_key?("fn_math").should be_true
  end

  it "provides all 5 stock built-in MaterialFunctionDocument templates" do
    SD::MaterialFunctionDocument::STOCK_TEMPLATES.each do |tpl|
      fn = SD::MaterialFunctionDocument.stock(tpl)
      fn.validate
      fn.inputs.should_not be_empty
      fn.outputs.should_not be_empty
      fn.nodes.size.should be >= 3
      fn.to_ui_graph.nodes.size.should eq(fn.nodes.size)
    end
  end
end

describe "MaterialGraphCompiler and Per-Node 2D Preview Renderer" do
  it "partitions vertex and fragment chains and counts shared work in both stages" do
    %w[surface unlit].each do |domain|
      graph = SD::MaterialGraphDocument.blank(domain)
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"time","id":"wave"},
          {"op":"add_node","type":"make_vec3","id":"lift"},
          {"op":"connect","from":["wave","sin_time"],"to":["lift","y"]},
          {"op":"connect","from":["lift","out"],"to":["out","world_offset"]}
        ]
        JSON
      vertex = SD::MaterialGraphCompiler.compile(graph)
      vertex.ok?.should be_true
      before, after = vertex.slang.split("[shader(\"fragment\")]")
      before.should contain("meshVertex(")
      before.should contain("n_wave_sin_time")
      before.should contain("mgVertexOffset(input, draw.environment[22].w)")
      before.should contain("mul(draw.previousViewProjection, float4(previousOffset, 0.0))")
      before.should contain("n_wave_time = sampleTime;")
      after.should_not contain("n_wave_sin_time")
      graph.apply_json([JSON.parse({op: "connect", from: ["wave", "time"], to: ["out", "alpha"]}.to_json)])
      both = SD::MaterialGraphCompiler.compile(graph)
      both.slang.split("[shader(\"fragment\")]").last.should contain("n_wave_time = garnetTime();")
      both.stats.alu_estimate.should be > vertex.stats.alu_estimate
      graph.apply_json([JSON.parse(%({"op":"disconnect","to":["out","world_offset"]}))])
      SD::MaterialGraphCompiler.compile(graph).slang.should_not contain("meshVertex(")
    end
  end

  it "uses the stock vertex stage for a zero offset unless it is exposed" do
    graph = SD::MaterialGraphDocument.blank
    compile = -> { SD::MaterialGraphCompiler.compile(graph) }
    compile.call.vertex_entry.should be_nil
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"out","port":"world_offset","value":[0,2,0]}))])
    compile.call.slang.should contain("float3 offset = float3(0.0, 2.0, 0.0);")
    graph.apply_json([JSON.parse(%({"op":"expose_parameter","node":"out","port":"world_offset","name":"shift","default":[0,0,0]}))])
    exposed = compile.call
    exposed.vertex_entry.should_not be_nil
    exposed.slang.should contain("float3 offset = parameters.shift;")
    exposed.slang.should_not contain("mgVertexOffset")
    exposed.slang.should contain("mul(draw.previousViewProjection, float4(offset, 0.0))")
    graph.apply_json([JSON.parse(%({"op":"set_domain","domain":"sprite"}))])
    compile.call.vertex_entry.should be_nil
  end

  it "keeps the projection block private to decal draws" do
    graph = SD::MaterialGraphDocument.blank("decal")
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.slang.should contain("float4 mgDecalProjector[7];")
    result.slang.should contain("garnetSceneDepth(input.position.xy)")
    result.slang.should contain("alpha *= mgDecalWeight;")
    result.uniforms.should be_empty
    result.stats.uniform_bytes.should eq(112)
    result.stats.texture_samples.should eq(1)
    result.reads_scene_depth?.should be_false
    surface = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.blank("surface"))
    surface.slang.should_not contain("mgDecalProjector")
    graph.apply_json([JSON.parse(%({"op":"expose_parameter","node":"out","port":"opacity","name":"mgDecalProjector"}))])
    SD::MaterialGraphCompiler.compile(graph).diagnostics.map(&.code).should contain("projector_binding")
  end

  it "shades terrain, decals and surfaces with authored PBR channels" do
    %w[terrain_layer decal surface].each do |domain|
      graph = SD::MaterialGraphDocument.blank(domain)
      compile = -> { SD::MaterialGraphCompiler.compile(graph) }
      original = compile.call.slang
      original.should contain("physicalLight(baseColor, worldN, viewDir, L, metallic, roughness)")
      original.should_not contain("float3 authoredNormal")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_input","node":"out","port":"normal","value":[0,1,0]},
         {"op":"set_input","node":"out","port":"metallic","value":0.75},
         {"op":"set_input","node":"out","port":"roughness","value":0.25}]
        JSON
      literal = compile.call.slang
      literal.should contain("float3 authoredNormal = float3(0.0, 1.0, 0.0);")
      literal.should contain("input.worldNormal = worldN;")
      literal.should contain("metallic = saturate(0.75);")
      literal.should contain("roughness = saturate(0.25);")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"add_node","type":"vec3","id":"axis"},
         {"op":"connect","from":["axis","value"],"to":["out","normal"]},
         {"op":"add_node","type":"float","id":"factor"},
         {"op":"connect","from":["factor","value"],"to":["out","metallic"]},
         {"op":"connect","from":["factor","value"],"to":["out","roughness"]}]
        JSON
      wired = compile.call.slang
      wired.should contain("float3 authoredNormal = n_axis_value;")
      wired.should contain("metallic = saturate(n_factor_value);")
      wired.should contain("roughness = saturate(n_factor_value);")
    end
  end

  it "controls directional shadow reception and clear coat separately on physical outputs" do
    %w[terrain_layer decal surface].each do |domain|
      graph = SD::MaterialGraphDocument.blank(domain)
      original = SD::MaterialGraphCompiler.compile(graph)
      original.slang.should contain("garnetShadowPCSS(worldPos, receiverN, L, input.position.xy)")
      original.slang.should_not contain("coatWeight")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_input","node":"out","port":"receive_shadow","value":0},
         {"op":"set_input","node":"out","port":"coat_roughness","value":0.35},
         {"op":"add_node","type":"vertex_color","id":"paint"},
         {"op":"connect","from":["paint","a"],"to":["out","coat"]}]
        JSON
      coated = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.new(graph.to_json))
      coated.ok?.should be_true
      coated.slang.should_not contain("garnetShadowPCSS")
      coated.slang.should contain("float coatWeight = saturate(n_paint_a);")
      coated.slang.should contain("float coatRoughness = saturate(0.35);")
      coated.slang.should contain("float3 coatN = worldN;")
      coated.stats.per_light_alu.should be > original.stats.per_light_alu
      coated.stats.vertex_alu.should eq(original.stats.vertex_alu)
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"remove_node","id":"paint"},
         {"op":"set_input","node":"out","port":"receive_shadow","value":1}]
        JSON
      SD::MaterialGraphCompiler.compile(graph).slang.should eq(original.slang)
    end
  end

  it "offsets terrain along the mesh normal only for active height controls" do
    graph = SD::MaterialGraphDocument.blank("terrain_layer")
    compile = -> { SD::MaterialGraphCompiler.compile(graph) }
    compile.call.vertex_entry.should be_nil
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"out","port":"height","value":0.75}))])
    compile.call.slang.should contain("worldN * (0.75 - 0.5)")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"time","id":"wave"},
       {"op":"connect","from":["wave","time"],"to":["out","height"]}]
      JSON
    result = compile.call
    result.slang.should contain("return worldN * (n_wave_time - 0.5);")
    result.slang.should contain("previousOffset = mgVertexOffset")
    result.slang.split("[shader(\"fragment\")]").last.should_not contain("n_wave_time")
  end

  it "opts mesh outputs into environment fog without charging existing graphs or canvas passes" do
    %w[surface terrain_layer decal unlit sprite post].each do |domain|
      doc = SD::MaterialGraphDocument.blank(domain)
      before = SD::MaterialGraphCompiler.compile(doc)
      before.slang.should_not contain("garnetFog(")
      output = doc.node_registry.node(doc.nodes["out"].type)
      if domain.in?("post", "sprite")
        output.input?("fog").should be_nil
        next
      end
      doc.apply_json([JSON.parse(%({"op":"set_input","node":"out","port":"fog","value":1}))])
      result = SD::MaterialGraphCompiler.compile(doc)
      result.ok?.should be_true
      result.slang.should contain("garnetFog(")
      result.stats.fragment_alu.should be > before.stats.fragment_alu
      result.stats.vertex_alu.should eq(before.stats.vertex_alu)
      doc.apply_json([JSON.parse(%({"op":"set_input","node":"out","port":"fog","value":0}))])
      SD::MaterialGraphCompiler.compile(doc).slang.should eq(before.slang)
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"add_node","type":"vertex_color","id":"paint"},
         {"op":"connect","from":["paint","a"],"to":["out","fog"]}]
        JSON
      painted = SD::MaterialGraphCompiler.compile(doc)
      painted.slang.should contain("saturate(n_paint_a)")
    end
  end

  it "previews sky rays and packs the camera basis before canvas controls" do
    graph = SD::MaterialGraphDocument.blank("post")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"sky_direction","id":"sky"},
       {"op":"connect","from":["sky","direction"],"to":["out","color"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.stats.uniform_bytes.should eq(48)
    SD::MaterialGraphCompiler.compile_output(graph, "sky", "height").ok?.should be_true
    result.canvas_slang.should_not(be_nil).should contain("float4 mgSkyBasis[3];")
    height = SD::MaterialGraphPreview.render_node(graph, "sky", port: "height", size: 2)
    height.bytes[0].should be > height.bytes[8]
    uv = SD::MaterialGraphPreview.render_node(graph, "sky", port: "uv", size: 2)
    uv.bytes[0].should be < uv.bytes[4]
    invalid = SD::MaterialGraphDocument.blank("surface")
    invalid.apply_json([JSON.parse(%({"op":"add_node","type":"sky_direction","id":"bad"}))])
    SD::MaterialGraphCompiler.compile(invalid).diagnostics.map(&.code).should contain("sky_domain")
  end

  it "previews a repeating particle lifetime and binds it in vertex and fragment stages" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"particle_info","id":"p"},
       {"op":"connect","from":["p","age"],"to":["out","world_offset"]},
       {"op":"connect","from":["p","remaining"],"to":["out","color"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.stats.uniform_bytes.should eq(16)
    result.uniforms.should be_empty
    result.slang.should contain("parameters.mgParticleState")
    result.vertex_entry.should_not be_nil
    age = SD::MaterialGraphPreview.render_node(graph, "p", port: "age", size: 1, time: 1.25)
    life = SD::MaterialGraphPreview.render_node(graph, "p", port: "remaining", size: 1, time: 0.75)
    age.bytes.should eq(life.bytes)
    local = SD::MaterialGraphPreview.render_node(graph, "p", port: "uv", size: 2)
    local.bytes[0].should_not eq(local.bytes[4])
    result.slang.should contain("input.texcoord1")
    result.slang.should contain("input.texcoord2")
    age.bytes[0].should eq((Garnet::Color.linear_to_srgb(0.25_f32) * 255).round.to_u8)
    SD::MaterialGraphCompiler.compile_output(graph, "p", "seed").ok?.should be_true
  end

  it "diagnoses particle state on incompatible draw types" do
    %w[post sprite decal terrain_layer unlit].each do |domain|
      graph = SD::MaterialGraphDocument.blank(domain)
      graph.apply_json([JSON.parse(%({"op":"add_node","type":"particle_info","id":"p"}))])
      graph.apply_json([JSON.parse(%({"op":"add_node","type":"terrain_splat","id":"t"}))]) if domain == "unlit"
      SD::MaterialGraphCompiler.compile(graph).diagnostics.map(&.code).should contain("particle_domain")
    end
  end

  it "shares painted weights across terrain height and surface channels with four-corner previews" do
    graph = SD::MaterialGraphDocument.blank("terrain_layer")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"terrain_splat","id":"paint"},
       {"op":"add_node","type":"terrain_blend","id":"mix","inputs":{"values":[0,1,0,0]}},
       {"op":"connect","from":["paint","weights"],"to":["mix","weights"]},
       {"op":"connect","from":["mix","rgb"],"to":["out","base_color"]},
       {"op":"connect","from":["mix","value"],"to":["out","height"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.slang.should contain("occlusionMap.SampleLevel(input.texcoord, 0.0)")
    result.slang.should contain("occlusionMap.Sample(input.texcoord)")
    result.stats.uniform_bytes.should eq(16)
    result.stats.texture_samples.should eq(2)
    result.uniforms.should be_empty
    image = SD::MaterialGraphPreview.render_node(graph, "mix", port: "value", size: 2)
    mask = SD::MaterialGraphPreview.render_node(graph, "paint", port: "grass", size: 2)
    image.bytes.should eq(mask.bytes)
    image.bytes[4].should eq((Garnet::Color.linear_to_srgb(0.5625_f32) * 255).round.to_u8)
    SD::MaterialGraphCompiler.compile_output(graph, "paint", "grass").ok?.should be_true
    # A fragment-only layer color must not prevent height displacement.
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"screen_uv","id":"screen"},
       {"op":"connect","from":["screen","uv"],"to":["mix","earth"]}]
      JSON
    separated = SD::MaterialGraphCompiler.compile(graph)
    separated.ok?.should be_true
    separated.slang.scan("float3 n_mix_rgb =").size.should eq(1)
  end

  it "reserves the splat sampler and rejects incompatible domains" do
    graph = SD::MaterialGraphDocument.blank("terrain_layer")
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"terrain_splat","id":"paint"}))])
    4.times do |i|
      graph.apply_json([JSON.parse(%({"op":"add_node","type":"texture_sample","id":"layer#{i}","inputs":{"texture":"map#{i}"}}))])
    end
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.textures.map(&.binding).sort!.should eq([0, 3, 4, 6])
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"texture_sample","id":"extra","inputs":{"texture":"fifth"}}))])
    SD::MaterialGraphCompiler.compile(graph).diagnostics.map(&.code).should contain("texture_budget")
    graph.apply_json([JSON.parse(%({"op":"set_domain","domain":"sprite"}))])
    SD::MaterialGraphCompiler.compile(graph).diagnostics.map(&.code).should contain("terrain_domain")
  end

  it "samples terrain heightmaps at explicit LOD and preserves shared fragment reads" do
    graph = SD::MaterialGraphDocument.blank("terrain_layer")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"texture_sample","id":"heightmap","inputs":{"texture":"cliffs"}},
       {"op":"connect","from":["heightmap","r"],"to":["out","height"]},
       {"op":"connect","from":["heightmap","g"],"to":["out","roughness"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.slang.should contain("normalMap.SampleLevel(baseUV, 0.0)")
    result.slang.should contain("normalMap.Sample(baseUV)")
    result.stats.texture_samples.should eq(2)
  end

  it "lights a sprite normal map in the canvas, mesh and software previews" do
    graph = SD::MaterialGraphDocument.blank("sprite")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"normal_sample","id":"bump","inputs":{"texture":"stone"}},
       {"op":"connect","from":["bump","normal"],"to":["out","normal"]},
       {"op":"set_input","node":"out","port":"emission","value":[0,0.25,0]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    canvas = result.canvas_slang || fail result.diagnostics.to_json
    canvas.should contain("sampleAux(baseUV)")
    canvas.should_not contain("input.worldTangent")
    result.textures.first.linear?.should be_true
    image = G::Image.new(1, 1, Bytes[255, 128, 127, 255], color_space: G::ColorSpace::Linear)
    textures = SD::MaterialGraphPreview::TextureCache.new(->(id : String) { G::Texture.new(image) if id == "stone" })
    render = -> { SD::MaterialGraphPreview.render_node(graph, "out", size: 1, textures: textures).bytes }
    render.call[0, 3].should eq(Bytes[0, 137, 0])
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_input","node":"out","port":"light_direction","value":[1,0,0]},
       {"op":"set_input","node":"out","port":"light_color","value":[1,0,0]}]
      JSON
    render.call[0, 3].should eq(Bytes[255, 137, 0])
    lit = SD::MaterialGraphCompiler.compile(graph)
    lit.slang.should contain("dot(spriteNormal, spriteLight)")
    (lit.canvas_slang || fail lit.diagnostics.to_json).should contain("dot(spriteNormal, spriteLight)")
  end

  it "diagnoses missing and excess vertex textures at their nodes" do
    graph = SD::MaterialGraphDocument.blank("terrain_layer")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"texture_sample","id":"missing"},
       {"op":"connect","from":["missing","r"],"to":["out","height"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.diagnostics.any? { |issue| issue.node_id == "missing" && issue.code == "vertex_texture" }.should be_true
    graph.apply_json([JSON.parse(%({"op":"disconnect","to":["out","height"]}))])
    last = "map0"
    5.times do |i|
      id = "map#{i}"
      graph.apply_json([JSON.parse({op: "add_node", type: "texture_sample", id: id, inputs: {texture: id}}.to_json)])
      graph.apply_json([JSON.parse({op: "connect", from: [last, "rgb"], to: [id, "uv"]}.to_json)]) if i > 0
      last = id
    end
    graph.apply_json([JSON.parse({op: "connect", from: [last, "r"], to: ["out", "height"]}.to_json)])
    result = SD::MaterialGraphCompiler.compile(graph)
    result.diagnostics.any? { |issue| issue.node_id == "map4" && issue.code == "vertex_texture_budget" }.should be_true
  end

  it "keeps layer normal maps in the fragment stage when height displaces terrain" do
    graph = SD::MaterialGraphDocument.blank("terrain_layer")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"layer_blend","id":"rock","inputs":{"height_b":0.95}},
       {"op":"add_node","type":"normal_sample","id":"bump","inputs":{"texture":"stone"}},
       {"op":"connect","from":["bump","normal"],"to":["rock","normal_b"]},
       {"op":"connect","from":["rock","normal"],"to":["out","normal"]},
       {"op":"connect","from":["rock","height"],"to":["out","height"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    vertex, pixel = result.slang.split("[shader(\"fragment\")]")
    vertex.should contain("worldN * (n_rock_height - 0.5)")
    vertex.should_not contain("n_bump")
    pixel.should contain("n_bump_normal")
    pixel.should contain("authoredNormal = n_rock_normal")
  end

  it "only requests a color capture for connected mesh readers in the selected tier" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","quality_mode":"both","preview_quality":"low"},
       {"op":"add_node","type":"scene_color","id":"grab"},
       {"op":"add_node","type":"scene_color","id":"detached"},
       {"op":"add_node","type":"quality_branch","id":"q"},
       {"op":"connect","from":["grab","rgb"],"to":["q","high"]},
       {"op":"connect","from":["q","out"],"to":["out","color"]}]
      JSON
    low = SD::MaterialGraphCompiler.compile(graph)
    low.reads_scene_color?.should be_false
    high = low.alternate || fail "Missing high quality program"
    high.reads_scene_color?.should be_true
    high.slang.should contain("emissiveMap.Sample(orientedUV(")
    high.slang.should_not contain("base.Sample(")
    high.slang.should contain("input.position.xy * draw.sceneDepthParams.xy")
    JSON.parse(high.to_json)["reads_scene_color"].as_bool.should be_true
    %w[post sprite].each do |domain|
      canvas = SD::MaterialGraphDocument.blank(domain)
      canvas.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"add_node","type":"scene_color","id":"grab"},
         {"op":"connect","from":["grab","rgb"],"to":["out","color"]}]
        JSON
      result = SD::MaterialGraphCompiler.compile(canvas)
      result.reads_scene_color?.should be_false
      (result.canvas_slang || fail "missing canvas").should contain("mg_image(baseUV)")
    end
  end

  it "reserves a single mesh sampler for all scene reads and reports conflicts" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"scene_color","id":"grab"},
       {"op":"add_node","type":"scene_color","id":"other"},
       {"op":"connect","from":["grab","rgb"],"to":["other","uv"]},
       {"op":"connect","from":["other","rgb"],"to":["out","color"]}]
      JSON
    4.times do |i|
      graph.apply_json([JSON.parse({op: "add_node", type: "texture_sample", id: "t#{i}", inputs: {texture: "tex#{i}"}}.to_json)])
    end
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.textures.map(&.binding).sort!.should eq([0, 3, 4, 5])
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"texture_sample","id":"t4","inputs":{"texture":"last"}}))])
    SD::MaterialGraphCompiler.compile(graph).diagnostics.any? { |issue| issue.code == "texture_budget" && issue.message.includes?("Scene Color") }.should be_true
  end

  it "requests scene depth only for active Depth Fade and explains incompatible blend modes" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"depth_fade","id":"shore"}))])
    SD::MaterialGraphCompiler.compile(graph).reads_scene_depth?.should be_false
    graph.apply_json([JSON.parse(%({"op":"connect","from":["shore","out"],"to":["out","alpha"]}))])
    SD::MaterialGraphCompiler.compile(graph).diagnostics.any? { |issue| issue.node_id == "shore" && issue.code == "depth_blend" }.should be_true
    graph.apply_json([JSON.parse(%({"op":"set_domain","blend":"blend"}))])
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.reads_scene_depth?.should be_true
    result.reads_scene_color?.should be_false
  end

  it "points at fragment-only nodes used to offset vertices" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"scene_color","id":"screen"},
        {"op":"connect","from":["screen","rgb"],"to":["out","world_offset"]}
      ]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_false
    result.diagnostics.any? { |issue| issue.node_id == "screen" && issue.code == "vertex_stage" }.should be_true
  end

  it "maps a connected factor to linear, smooth and constant RGBA stops and saves the ramp" do
    graph = SD::MaterialGraphDocument.blank("sprite")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"float","id":"factor","inputs":{"value":0.125}},
        {"op":"add_node","type":"color_ramp","id":"ramp","inputs":{"stops":[[0,1,0,0,0],[0.5,0,1,0,0.5],[1,0,0,1,1]]}},
        {"op":"connect","from":["factor","value"],"to":["ramp","factor"]},
        {"op":"connect","from":["ramp","out"],"to":["out","color"]},
        {"op":"connect","from":["ramp","alpha"],"to":["out","alpha"]}
      ]
      JSON
    graph = SD::MaterialGraphDocument.new(graph.to_json)
    sample = -> { SD::MaterialGraphPreview.render_node(graph, "ramp", size: 1).bytes }
    sample.call.should eq(Bytes[225, 137, 0, 255])
    SD::MaterialGraphPreview.render_node(graph, "ramp", size: 1, port: "alpha").bytes[0].should eq(99)
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"ramp","port":"interpolation","value":"smooth"}))])
    sample.call[1].should eq(110)
    SD::MaterialGraphCompiler.compile(graph).slang.should contain("smoothstep(")
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"ramp","port":"interpolation","value":"constant"}))])
    sample.call.should eq(Bytes[255, 0, 0, 255])
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"factor","port":"value","value":0.5}))])
    sample.call.should eq(Bytes[0, 255, 0, 255])
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"factor","port":"value","value":3}))])
    sample.call.should eq(Bytes[0, 0, 255, 255])
    [%([]), %([[0,0,0,0,1],[0,1,1,1,1]]), %([[0,0,0,0,1],[1,1,1,1,2]])].each do |bad|
      expect_raises(SD::Error) do
        graph.apply_json([JSON.parse(%({"op":"set_input","node":"ramp","port":"stops","value":#{bad}}))])
      end
      sample.call.should eq(Bytes[0, 0, 255, 255])
    end
  end

  it "uses gradient noise at lattice points and true checker masks even for negative UVs" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"vec2","id":"uv","inputs":{"value":[-0.5,0]}},
        {"op":"add_node","type":"noise_perlin","id":"grain"},
        {"op":"add_node","type":"checker","id":"mask","inputs":{"scale":[1,1]}},
        {"op":"connect","from":["uv","value"],"to":["grain","uv"]},
        {"op":"connect","from":["uv","value"],"to":["mask","uv"]}
      ]
      JSON
    SD::MaterialGraphPreview.render_node(graph, "grain", size: 1).bytes.should eq(Bytes[188, 188, 188, 255])
    SD::MaterialGraphPreview.render_node(graph, "mask", size: 1).bytes.should eq(Bytes[255, 255, 255, 255])
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"mask","port":"scale","value":[0,1]}))])
    SD::MaterialGraphPreview.render_node(graph, "mask", size: 1).bytes.should eq(Bytes[0, 0, 0, 255])
  end

  it "repeats seeded patterns across both UV seams, including Voronoi cell IDs" do
    [{"noise_value", "out"}, {"noise_perlin", "out"}, {"noise_voronoi", "distance"}, {"noise_voronoi", "cell"}].each do |kind, port|
      graph = SD::MaterialGraphDocument.blank
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"uv_tiling_offset","id":"coords"},
          {"op":"add_node","type":"#{kind}","id":"grain","inputs":{"pattern":"tile","scale":3.25,"seed":-17,"octaves":4}},
          {"op":"connect","from":["coords","out"],"to":["grain","uv"]}
        ]
        JSON
      sample = -> { SD::MaterialGraphPreview.render_node(graph, "grain", size: 8, port: port).bytes }
      reference = sample.call
      reference.to_a.uniq.size.should be > 3
      [[-1, 0], [0, 1], [3, -5]].each do |offset|
        graph.apply_json([JSON.parse({op: "set_input", node: "coords", port: "offset", value: offset}.to_json)])
        sample.call.should eq(reference)
      end
      graph.apply_json([JSON.parse(%({"op":"set_input","node":"grain","port":"seed","value":23}))])
      sample.call.should_not eq(reference)
    end
  end

  it "budgets octaves, supports wired seeds and preserves the legacy pattern on older documents" do
    graph = SD::MaterialGraphDocument.blank("sprite")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"noise_perlin","id":"grain","inputs":{"scale":3.25}},
        {"op":"add_node","type":"float","id":"seed","inputs":{"value":7}},
        {"op":"connect","from":["seed","value"],"to":["grain","seed"]},
        {"op":"connect","from":["grain","out"],"to":["out","color"]}
      ]
      JSON
    sample = -> { SD::MaterialGraphPreview.render_node(graph, "grain", size: 8).bytes }
    first = sample.call
    initial = SD::MaterialGraphCompiler.compile(graph)
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"grain","port":"octaves","value":4}))])
    sample.call.should_not eq(first)
    result = SD::MaterialGraphCompiler.compile(graph)
    result.stats.alu_estimate.should be > initial.stats.alu_estimate
    result.canvas_slang.should_not be_nil
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"grain","port":"gain","value":0}))])
    sample.call.should eq(first)
    legacy = SD::MaterialGraphDocument.blank
    legacy.nodes["old"] = SD::MaterialGraphNode.new("old", "noise_perlin")
    loaded = SD::MaterialGraphDocument.new(legacy.to_json)
    loaded.nodes["old"].noise_pattern.should eq("legacy")
    SD::MaterialGraphCompiler.compile(loaded).slang.should contain("n_old_period = -1.0;")
    graph.nodes["grain"].inputs["pattern"].as_s.should eq("free")
  end

  it "traces the first height crossing and selects packed linear channels" do
    doc = SD::MaterialGraphDocument.blank("unlit")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"texture_param","id":"map","inputs":{"texture":"ridge"}},
        {"op":"add_node","type":"vec2","id":"start","inputs":{"value":[0.625,0.5]}},
        {"op":"add_node","type":"vec3","id":"eye","inputs":{"value":[1,0,1]}},
        {"op":"add_node","type":"parallax_occlusion","id":"trace","inputs":{"depth":0.25,"quality":"low"}},
        {"op":"connect","from":["map","texture"],"to":["trace","texture"]},
        {"op":"connect","from":["start","value"],"to":["trace","uv"]},
        {"op":"connect","from":["eye","value"],"to":["trace","view"]},
        {"op":"connect","from":["trace","out"],"to":["out","color"]}
      ]
      JSON
    # Along this ray the red height rises linearly from 0 to 1.
    image = G::Image.new(4, 1, Bytes[255, 255, 0, 64, 255, 255, 0, 64, 0, 255, 0, 64, 0, 255, 0, 64])
    textures = SD::MaterialGraphPreview::TextureCache.new(->(id : String) { G::Texture.new(image) if id == "ridge" })
    render = ->(port : String) { SD::MaterialGraphPreview.render_node(doc, "trace", port: port, textures: textures, size: 1).bytes }
    render.call("out").should eq(Bytes[188, 188, 0, 255])
    render.call("hit_depth")[0].should eq(188)
    result = SD::MaterialGraphCompiler.compile(doc)
    result.ok?.should be_true
    result.textures.size.should eq(1)
    result.textures.first.binding.in?(3, 4, 5).should be_true
    result.stats.texture_samples.should eq(9)
    result.slang.should contain("SampleGrad")
    {"g" => 0, "b" => 255, "a" => 224}.each do |channel, expected|
      doc.apply_json([JSON.parse({op: "set_input", node: "trace", port: "channel", value: channel}.to_json)])
      render.call("hit_depth")[0].should eq(expected)
    end
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"trace","port":"depth","value":0}))])
    render.call("out").should eq(Bytes[207, 188, 0, 255])
    SD::MaterialGraphPreview.render_node(doc, "trace", size: 1).bytes.should eq(Bytes[207, 188, 0, 255])
  end

  it "expands the stock occlusion function with a texture argument and reports the trace budget" do
    fn = SD::MaterialFunctionDocument.stock("parallax_pom")
    fn.inputs[1].data_type.should eq("Texture2D")
    doc = SD::MaterialGraphDocument.blank("sprite")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"function_call","id":"relief","inputs":{"function":"stone","in_1":"wall"}},
        {"op":"connect","from":["relief","out_1"],"to":["out","alpha"]}
      ]
      JSON
    result = SD::MaterialGraphCompiler.compile(doc, functions: {"stone" => fn})
    result.ok?.should be_true
    result.textures.first.default_asset.should eq("wall")
    result.stats.texture_samples.should eq(17)
    result.canvas_slang.should be_nil
    result.diagnostics.any?(&.code.==("canvas_unsupported")).should be_true
  end

  it "keeps positions in mesh space and builds one tangent frame for both direction conversions" do
    doc = SD::MaterialGraphDocument.blank("sprite")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"transform_dir","id":"project","inputs":{"space":"world_to_tangent"}},
        {"op":"add_node","type":"transform_dir","id":"restore"},
        {"op":"connect","from":["project","out"],"to":["restore","dir"]},
        {"op":"connect","from":["restore","out"],"to":["out","color"]}
      ]
      JSON
    result = SD::MaterialGraphCompiler.compile(doc)
    result.ok?.should be_true
    result.canvas_slang.should be_nil
    result.diagnostics.any? { |issue| issue.code == "canvas_unsupported" && issue.node_id == "project" }.should be_true
    result.slang.scan(/float3 mgTangent =/).size.should eq(1)
    result.slang.should contain("input.worldTangent")
    result.slang.should contain("ddx(worldPos)")
    doc.apply_json([JSON.parse(%({"op":"add_node","type":"object_pos","id":"local"}))])
    pos = SD::MaterialGraphCompiler.compile_output(doc, "local", "xyz")
    pos.slang.should contain("input.objectPosition")
    pos.slang.should_not contain("mgTangent")
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"project","port":"space","value":"oops"}))])
    invalid = SD::MaterialGraphCompiler.compile(doc)
    invalid.slang.should be_empty
    invalid.diagnostics.any? { |issue| issue.code == "invalid_direction_space" && issue.node_id == "project" }.should be_true
  end

  it "respects wired view and normal directions in Fresnel and parallax thumbnails" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"vec3","id":"side","inputs":{"value":[2,0,0]}},
        {"op":"add_node","type":"fresnel","id":"edge"},
        {"op":"connect","from":["side","value"],"to":["edge","view"]},
        {"op":"add_node","type":"uv_parallax","id":"offset","inputs":{"height":1,"depth":0.5}},
        {"op":"connect","from":["side","value"],"to":["offset","view"]}
      ]
      JSON
    pixel = ->(id : String) { SD::MaterialGraphPreview.render_node(doc, id, size: 1).bytes }
    pixel.call("edge").should eq(Bytes[255, 255, 255, 255])
    pixel.call("offset").should eq(Bytes[137, 188, 0, 255])
    doc.apply_json([JSON.parse(%({"op":"connect","from":["side","value"],"to":["edge","normal"]}))])
    pixel.call("edge").should eq(Bytes[0, 0, 0, 255])
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"offset","port":"height","value":0.5}))])
    pixel.call("offset").should eq(Bytes[188, 188, 0, 255])
  end

  it "shares swizzle aliases, repeats and short masks with the shader" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"swizzle","id":"pack","inputs":{"in":[0.25,0.5,1,0],"mask":"BxrG"}}
      ]
      JSON
    result = SD::MaterialGraphCompiler.compile_output(doc, "pack", "out")
    result.slang.should contain(".zxxy;")
    SD::MaterialGraphPreview.render_node(doc, "pack", size: 1).bytes.should eq(Bytes[255, 137, 137, 255])
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"pack","port":"mask","value":"ag"}))])
    SD::MaterialGraphPreview.render_node(doc, "pack", size: 1).bytes.should eq(Bytes[0, 188, 188, 255])
    SD::MaterialGraphPreview.render_node(doc, "pack", size: 1, channel: 3).bytes[0].should eq(188)
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"pack","port":"mask","value":"q"}))])
    result = SD::MaterialGraphCompiler.compile_output(doc, "pack", "out")
    result.diagnostics.any? { |issue| issue.code == "invalid_swizzle" && issue.node_id == "pack" }.should be_true
  end

  it "preserves signed directions through normalization, reflection and refraction" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"normalize","id":"down","inputs":{"in":[0,-2,0]}},
        {"op":"add_node","type":"reflect","id":"up"},
        {"op":"connect","from":["down","out"],"to":["up","i"]},
        {"op":"add_node","type":"refract","id":"bend","inputs":{"i":[1,0,0],"n":[0,-1,0],"eta":0.5}},
        {"op":"add_node","type":"refract","id":"tir","inputs":{"i":[1,0,0],"eta":1.5}}
      ]
      JSON
    pixel = ->(node : String) { SD::MaterialGraphPreview.render_node(doc, node, size: 1).bytes }
    pixel.call("up").should eq(Bytes[0, 255, 0, 255])
    pixel.call("bend").should eq(Bytes[188, 239, 0, 255])
    pixel.call("tir").should eq(Bytes[0, 0, 0, 255])
  end

  it "previews hue, saturation and value and round trips chromatic and neutral colors" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"rgb_to_hsv","id":"encode"},
        {"op":"add_node","type":"hsv_to_rgb","id":"decode"},
        {"op":"connect","from":["encode","hsv"],"to":["decode","hsv"]}
      ]
      JSON
    {
      [0, 1, 0]       => Bytes[156, 255, 255, 255],
      [0, 0, 1]       => Bytes[213, 255, 255, 255],
      [1, 0, 1]       => Bytes[235, 255, 255, 255],
      [0.5, 0.5, 0.5] => Bytes[0, 0, 188, 255],
      [0, 0, 0]       => Bytes[0, 0, 0, 255],
    }.each do |rgb, hsv|
      doc.apply_json([JSON.parse({op: "set_input", node: "encode", port: "rgb", value: rgb}.to_json)])
      SD::MaterialGraphPreview.render_node(doc, "encode", size: 1).bytes.should eq(hsv)
      result = SD::MaterialGraphPreview.render_node(doc, "decode", size: 1).bytes
      rgb.each_with_index { |value, i| result[i].should eq((Garnet::Color.linear_to_srgb(value.to_f32) * 255).round.to_i) }
    end
  end

  it "casts scalar math inputs and outputs like the generated shader" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"vec3","id":"source","inputs":{"value":[0.25,0.1,0]}},
        {"op":"add_node","type":"add","id":"sum","inputs":{"b":0.25}},
        {"op":"connect","from":["source","value"],"to":["sum","a"]},
        {"op":"add_node","type":"swizzle","id":"alpha","inputs":{"mask":"w"}},
        {"op":"connect","from":["sum","out"],"to":["alpha","in"]},
        {"op":"add_node","type":"atan2","id":"angle","inputs":{"x":1,"y":0}}
      ]
      JSON
    pixel = ->(node : String) { SD::MaterialGraphPreview.render_node(doc, node, size: 1).bytes }
    pixel.call("sum").should eq(Bytes[188, 188, 188, 255])
    pixel.call("alpha").should eq(Bytes[188, 188, 188, 255])
    pixel.call("angle").should eq(Bytes[0, 0, 0, 255])
  end

  it "samples wired textures at the receiving UV, including individual channels and padded sRGB rows" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"texture_param","id":"map","inputs":{"texture":{"asset":"atlas"}}},
        {"op":"add_node","type":"texture_sample","id":"image","inputs":{"texture":"unused"}},
        {"op":"connect","from":["map","texture"],"to":["image","texture"]},
        {"op":"add_node","type":"uv_tiling_offset","id":"shift","inputs":{"offset":[-0.5,0]}},
        {"op":"connect","from":["shift","out"],"to":["image","uv"]},
        {"op":"connect","from":["image","g"],"to":["out","roughness"]}
      ]
      JSON
    loaded = [] of String
    image = G::Image.new(2, 2, Bytes[10, 20, 30, 0, 40, 50, 60, 128, 0, 0, 0, 0,
      70, 80, 90, 255, 100, 110, 120, 255, 0, 0, 0, 0], row_stride: 12)
    textures = SD::MaterialGraphPreview::TextureCache.new(->(id : String) {
      loaded << id
      G::Texture.new(image) if id == "atlas"
    })
    render = ->(port : String) { SD::MaterialGraphPreview.render_node(doc, "image", size: 2, port: port, textures: textures).bytes }
    render.call("rgba").should eq(Bytes[40, 50, 60, 255, 10, 20, 30, 255, 100, 110, 120, 255, 70, 80, 90, 255])
    render.call("g")[0, 3].should eq(Bytes[50, 50, 50])
    render.call("a")[0, 3].should eq(Bytes[188, 188, 188])
    SD::MaterialGraphPreview.render_node(doc, "image", size: 2, port: "rgba", channel: 2, textures: textures).bytes[0].should eq(60)
    material = SD::MaterialGraphPreview.preview_material(doc, textures: textures)
    expected = [20, 50, 80, 110].sum { |x| Garnet::Color.srgb_to_linear(x / 255.0) } / 4
    material.physical.should_not(be_nil).roughness.should be_close(expected, 0.0001)
    loaded.should eq(["atlas"])
  end

  it "previews triplanar projections and decodes normal maps as linear data" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"triplanar_sample","id":"rock","inputs":{"texture":"tile"}},
        {"op":"add_node","type":"vec3","id":"axis","inputs":{"value":[1,0,0]}},
        {"op":"add_node","type":"normal_sample","id":"bump","inputs":{"texture":"tile","strength":1}}
      ]
      JSON
    image = G::Image.new(2, 1, Bytes[255, 128, 255, 255, 0, 128, 255, 255])
    textures = SD::MaterialGraphPreview::TextureCache.new(->(id : String) { G::Texture.new(image) if id == "tile" })
    render = ->(id : String) { SD::MaterialGraphPreview.render_node(graph, id, size: 2, textures: textures).bytes }
    render.call("rock")[0].should eq(255)
    graph.apply_json([JSON.parse(%({"op":"connect","from":["axis","value"],"to":["rock","normal"]}))])
    render.call("rock")[0].should eq(188)
    normal = render.call("bump")
    normal[0].should eq(normal[2])
    normal[1].should be > 0
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"bump","port":"strength","value":0}))])
    render.call("bump")[0, 3].should eq(Bytes[0, 0, 255])
  end

  it "follows exposed texture defaults through function extraction and caches missing assets" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"texture_sample","id":"foam","inputs":{"texture":"unused"}},
        {"op":"expose_parameter","node":"foam","port":"texture","name":"overlay","default":"foam.png"},
        {"op":"connect","from":["foam","rgb"],"to":["out","base_color"]}
      ]
      JSON
    loaded = [] of String
    textures = SD::MaterialGraphPreview::TextureCache.new(->(id : String) {
      loaded << id
      G::Texture.new(G::Image.new(1, 1, Bytes[128, 0, 0, 255], color_space: G::ColorSpace::Linear)) if id == "foam.png"
    })
    SD::MaterialGraphPreview.render_node(graph, "foam", size: 1, textures: textures).bytes.should eq(Bytes[188, 0, 0, 255])
    graph.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["foam"],"path":"sample"}))])
    functions = {"sample" => SD::MaterialFunctionDocument.new(graph.collapsed_functions["sample"])}
    SD::MaterialGraphPreview.preview_material(graph, functions: functions, textures: textures).tint.red.should be_close(0.502, 0.001)
    2.times { textures.fetch("missing").should be_nil }
    loaded.should eq(["foam.png", "missing"])
  end

  it "emits a canvas entry for sprite and post graphs and warns when a graph needs mesh inputs" do
    %w[sprite post].each do |domain|
      doc = SD::MaterialGraphDocument.blank(domain)
      doc.settings.blend.should eq("blend")
      result = SD::MaterialGraphCompiler.compile(doc)
      canvas = result.canvas_slang || fail "Missing canvas entry"
      canvas.should contain("import garnet.draw2d;")
      canvas.should contain("vk::binding(4, 0)")
      canvas.should contain("finishDraw(")
      result.canvas_lines["out"].should be > 0
      result.slang.should contain("import garnet.lighting;")
      doc.apply_json(JSON.parse(%([{"op":"add_node","type":"world_pos","id":"position"},{"op":"connect","from":["position","xyz"],"to":["out","color"]}])).as_a)
      mesh = SD::MaterialGraphCompiler.compile(doc)
      mesh.ok?.should be_true
      mesh.canvas_slang.should be_nil
      mesh.diagnostics.find!(&.code.==("canvas_unsupported")).node_id.should eq("position")
    end
    SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.blank("surface")).canvas_slang.should be_nil
  end

  it "removes stale canvas stages on mesh-only reload and preserves the last valid program on malformed input" do
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    program, defaults = registry.material_programs["garnet.material_asset.stylized_lit"]
    canvas = G::Fragment2D.custom("canvas", spirv: program.spirv, parameter_size: program.parameter_size + 16)
    packed = SD::MaterialProgram.dump("mixed", program, defaults, canvas: canvas)
    schema = SD::MaterialProgram.load(packed, registry)
    values = SD::Registry::Values.new
    pass = SD::MaterialAssets.canvas_pass(registry, schema, values, time: 3.25_f32)
    pass.parameter_bytes.size.should eq(program.parameter_size + 16)
    IO::ByteFormat::SystemEndian.decode(Float32, pass.parameter_bytes[-16, 4]).should eq(3.25_f32)
    invalid = JSON.parse(packed)
    invalid["canvas"].as_h["spirv"] = JSON::Any.new("AAAA")
    expect_raises(ArgumentError, /Invalid SPIR-V/) { SD::MaterialProgram.load(invalid.to_json, registry) }
    registry.material_canvases[schema].should be(pass.fragment)
    SD::MaterialProgram.load(SD::MaterialProgram.dump("mixed", program, defaults), registry)
    expect_raises(ArgumentError, /No canvas program/) { SD::MaterialAssets.canvas_pass(registry, schema, values) }
  end

  it "displays a vector component as grayscale and rejects missing channels" do
    doc = SD::MaterialGraphDocument.blank("unlit")
    doc.apply_json([JSON.parse(%({"op":"add_node","type":"vec2","id":"coords","inputs":{"value":[0,1]}}))])
    second = SD::MaterialGraphCompiler.compile_output(doc, "coords", "value", channel: 1)
    second.ok?.should be_true
    second.slang.should contain("_src.y")
    pixel = SD::MaterialGraphPreview.render_node(doc, "coords", port: "value", size: 1, channel: 1)
    pixel.bytes.should eq(Bytes[255, 255, 255, 255])
    expect_raises(SD::Error, /Unknown channel/) do
      SD::MaterialGraphCompiler.compile_output(doc, "coords", "value", channel: 2)
    end
  end

  it "isolates an output from unrelated errors, parameters and texture bindings" do
    doc = SD::MaterialGraphDocument.blank("surface")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"noise_value","id":"preview_sink"},
        {"op":"expose_parameter","node":"preview_sink","port":"scale","name":"frequency"},
        {"op":"add_node","type":"one_minus","id":"mask"},
        {"op":"connect","from":["preview_sink","out"],"to":["mask","x"]},
        {"op":"add_node","type":"texture_sample","id":"base","inputs":{"texture":"base.png"}},
        {"op":"add_node","type":"function_call","id":"unfinished"},
        {"op":"expose_parameter","node":"out","port":"roughness","name":"finish"}
      ]
      JSON
    original = doc.to_json
    revision = doc.revision
    SD::MaterialGraphCompiler.compile(doc).ok?.should be_false
    result = SD::MaterialGraphCompiler.compile_output(doc, "mask", "out")
    result.ok?.should be_true
    result.domain.should eq("unlit")
    result.uniforms.map(&.name).should eq(["frequency"])
    result.textures.should be_empty
    result.node_lines.keys.sort!.should eq(%w[mask preview_sink preview_sink_])
    expect_raises(SD::Error, /Unknown output/) { SD::MaterialGraphCompiler.compile_output(doc, "mask", "missing") }
    doc.to_json.should eq(original)
    doc.revision.should eq(revision)
  end

  it "bakes the saved branch and skips inactive inputs without losing shared dependencies" do
    doc = SD::MaterialGraphDocument.blank("sprite")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"texture_sample","id":"foam","inputs":{"texture":"foam.png"}},
        {"op":"add_node","type":"world_pos","id":"world"},
        {"op":"add_node","type":"quality_branch","id":"quality"},
        {"op":"connect","from":["world","xyz"],"to":["quality","high"]},
        {"op":"connect","from":["foam","rgba"],"to":["quality","low"]},
        {"op":"add_static_switch","id":"wet","keyword":"WET","group":"Water"},
        {"op":"connect","from":["quality","out"],"to":["wet","true_val"]},
        {"op":"connect","from":["wet","out"],"to":["out","color"]}
      ]
      JSON
    off = SD::MaterialGraphCompiler.compile(doc)
    off.ok?.should be_true
    off.canvas_slang.should_not be_nil
    off.textures.should be_empty
    off.stats.texture_samples.should eq(0)
    JSON.parse(off.to_json)["stats"]["branches"].should eq(JSON.parse(%({"wet":"false_val"})))
    off.node_lines.keys.sort!.should eq(%w[out wet])
    off.slang.should_not contain("#ifdef WET")

    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"set_input","node":"wet","port":"default","value":true},
        {"op":"set_input","node":"wet","port":"keyword","value":"wet_foam"}
      ]
      JSON
    saved = SD::MaterialGraphDocument.new(doc.to_json)
    switch = saved.switches.first
    {switch.keyword, switch.default, switch.group}.should eq({"WET_FOAM", true, "Water"})
    high = SD::MaterialGraphCompiler.compile(saved)
    high.canvas_slang.should be_nil
    high.node_lines.keys.should contain("world")
    high.textures.should be_empty
    saved.apply_json([JSON.parse(%({"op":"set_input","node":"quality","port":"tier","value":"low"}))])
    low = SD::MaterialGraphCompiler.compile(saved)
    low.canvas_slang.should_not be_nil
    low.stats.texture_samples.should eq(1)
    low.textures.size.should eq(1)
    JSON.parse(low.to_json)["stats"]["branches"].should eq(JSON.parse(%({"wet":"true_val","quality":"low"})))
    low.node_lines.keys.should_not contain("world")

    saved.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"connect","from":["foam","a"],"to":["out","alpha"]},
        {"op":"set_input","node":"wet","port":"default","value":false}
      ]
      JSON
    shared = SD::MaterialGraphCompiler.compile(saved)
    shared.stats.texture_samples.should eq(1)
    shared.node_lines.keys.sort!.should eq(%w[foam out wet])
  end

  it "deterministically compiles MaterialGraphDocument to Slang with reflection, stats, and 4 backends" do
    doc = SD::MaterialGraphDocument.blank("surface")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "add_node", "id": "c1", "type": "color", "position": [80, 100], "inputs": {"value": [0.9, 0.3, 0.1, 1.0]}},
        {"op": "add_node", "id": "n1", "type": "noise_voronoi", "position": [80, 260], "inputs": {"scale": 5.0}},
        {"op": "connect", "from": ["c1", "rgb"], "to": ["out", "base_color"]},
        {"op": "connect", "from": ["n1", "distance"], "to": ["out", "roughness"]},
        {"op": "expose_parameter", "node": "c1", "port": "value", "name": "albedo_tint", "group": "Surface"},
        {"op": "expose_parameter", "node": "n1", "port": "scale", "name": "cell_scale", "range": [1.0, 20.0], "group": "Pattern"}
      ]
      JSON

    first = SD::MaterialGraphCompiler.compile(doc, id: "bark_mat")
    second = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.new(doc.to_json), id: "bark_mat")
    first.ok?.should be_true
    first.slang.should eq(second.slang) # deterministic output!
    first.slang.should contain("import garnet.lighting;")
    first.slang.should contain("struct BarkMatParameters")
    first.slang.should contain("[Color]")
    first.slang.should contain("[Range(1.0, 20.0)]")
    first.slang.should contain("float4 barkMatFragment(Varyings input")
    first.uniforms.map(&.name).should eq(["albedo_tint", "cell_scale"])
    first.stats.alu_estimate.should be > 30
    first.stats.uniform_bytes.should eq(32)
    first.backends.map(&.backend).should eq(%w[SPIR-V MSL GLSL HLSL])
    first.backends.all? { |backend| backend.ok.nil? }.should be_true

    # Variant budget check
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "set_domain", "domain": "surface", "variant_budget": 2},
        {"op": "add_static_switch", "id": "sw1", "keyword": "FEAT_A"},
        {"op": "add_static_switch", "id": "sw2", "keyword": "FEAT_B"}
      ]
      JSON
    over = SD::MaterialGraphCompiler.compile(doc, id: "bark_mat")
    over.stats.variant_count.should eq(4)
    over.stats.over_budget?.should be_true
    over.ok?.should be_false
    over.diagnostics.any?(&.code.==("variant_budget")).should be_true
  end

  it "reflects parameters and reports line-mapped diagnostics for .slang shaders" do
    valid = <<-SLANG
      import garnet.lighting;
      struct LavaParameters {
          [Color] [Label("Lava Glow")] float3 glowColor;
          [Range(0, 10)] [Label("Flow Speed")] float flowSpeed;
          [Toggle] [Label("Pulse")] float pulse;
      };
      [[vk::binding(9, 0)]] ConstantBuffer<LavaParameters> parameters;
      [[vk::binding(10, 0)]] Texture2D<float4> noiseTex;
      [shader("fragment")]
      float4 lavaFragment(Varyings input) : SV_Target {
          float n = noiseTex.Sample(input.texcoord).r;
          return float4(parameters.glowColor * (n + sin(parameters.flowSpeed)), 1.0);
      }
      SLANG
    res = SD::MaterialGraphCompiler.compile_slang(valid, id: "lava")
    res.ok?.should be_true
    res.entry_point.should eq("lavaFragment")
    res.uniforms.map(&.name).should eq(%w[glowColor flowSpeed pulse])
    res.uniforms[0].color.should be_true
    res.uniforms[1].minimum.should eq(0.0)
    res.uniforms[1].maximum.should eq(10.0)
    res.uniforms[2].toggle.should be_true
    res.textures.map(&.name).should eq(%w[noiseTex])
    res.stats.texture_samples.should eq(1)
    res.schema_fields.map(&.key).should eq(%w[glowColor flowSpeed pulse noiseTex])

    broken = <<-SLANG
      import garnet.lighting;
      struct BrokenParameters {
          float missingSemi
      };
      float4 noAttr(Varyings input) {
          return float4(1.0);
      SLANG
    bad = SD::MaterialGraphCompiler.compile_slang(broken, id: "broken")
    bad.ok?.should be_false
    bad.diagnostics.any? { |diag| diag.line == 3 && diag.message.includes?("';'") }.should be_true
    bad.diagnostics.any? { |diag| diag.code == "missing_entry" }.should be_true
    bad.diagnostics.any?(&.message.includes?("Unclosed '{'")).should be_true
  end

  it "previews declared function defaults, caller overrides and connected inputs" do
    fn = SD::MaterialFunctionDocument.stock("wind_sway")
    functions = {"wind" => fn}
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"function_call","id":"wind_call","inputs":{"function":"wind"}},
        {"op":"add_node","type":"float","id":"strength","inputs":{"value":0.8}},
        {"op":"connect","from":["wind_call","out_0"],"to":["out","roughness"]}
      ]
      JSON
    # At 2 radians per second both peaks should equal the amplitude.
    peak = Math::PI / 4 + Math::PI
    amplitude = SD::MaterialGraphPreview.render_node(fn, "in_amp", size: 1)
    amplitude.bytes[0].should be > 0
    SD::MaterialGraphPreview.render_node(fn, "out_0", size: 1, time: peak).bytes.should eq(amplitude.bytes)
    SD::MaterialGraphPreview.render_node(graph, "wind_call", size: 1, time: peak, functions: functions).bytes.should eq(amplitude.bytes)
    sample = ->(time : Float64) { (SD::MaterialGraphPreview.preview_material(graph, time: time, functions: functions).physical || fail "No physical material").roughness }
    sample.call(0.0).should eq(0.0_f32)
    sample.call(peak).should be_close(0.15, 0.0001)
    graph.apply_json(JSON.parse(%([{"op":"set_input","node":"wind_call","port":"in_0","value":0.4}])).as_a)
    sample.call(peak).should be_close(0.4, 0.0001)
    graph.apply_json(JSON.parse(%([{"op":"connect","from":["strength","value"],"to":["wind_call","in_0"]}])).as_a)
    sample.call(peak).should be_close(0.8, 0.0001)
  end

  it "rejects malformed defaults and stale call slots without overwriting the function" do
    fn = SD::MaterialFunctionDocument.stock("wind_sway")
    original = fn.to_json
    expect_raises(SD::Error, /already exists/) do
      fn.apply_json([JSON.parse(%({"op":"set_input","node":"in_amp","port":"name","value":"frequency"}))])
    end
    expect_raises(SD::Error, /Expected Float/) do
      fn.apply_json([JSON.parse(%({"op":"set_input","node":"in_amp","port":"default","value":"bad"}))])
    end
    expect_raises(SD::Error, /already exists/) do
      fn.apply_json([JSON.parse(%({"op":"add_input","name":"frequency","type":"Float"}))])
    end
    expect_raises(SD::Error, /Unknown port type/) do
      fn.apply_json([JSON.parse(%({"op":"add_output","name":"bad","type":"Vec5"}))])
    end
    fn.to_json.should eq(original)
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"function_call","id":"call","inputs":{"function":"wind","in_30":1}}))])
    unresolved = graph.to_ui_graph
    fallback = unresolved.node_type?(unresolved.node("call")) || fail "Missing call"
    fallback.inputs.map(&.name).should eq(["in_30"])
    result = SD::MaterialGraphCompiler.compile(graph, functions: {"wind" => fn})
    result.ok?.should be_false
    result.diagnostics.first.node_id.should eq("call")
    result.diagnostics.first.message.should contain("in_30")
  end

  it "edits the declared default and preserves call bindings across function port renames" do
    fn = SD::MaterialFunctionDocument.blank("Intensity")
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"function_call","id":"curve","inputs":{"function":"fn"}},
        {"op":"connect","from":["curve","out_0"],"to":["out","roughness"]}
      ]
      JSON
    functions = {"fn" => fn}
    compile = -> { SD::MaterialGraphCompiler.compile(graph, functions: functions) }
    before = compile.call.slang
    fn.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"set_input","node":"in_0","port":"default","value":0.625},
        {"op":"set_input","node":"in_0","port":"name","value":"gain"},
        {"op":"set_input","node":"out_0","port":"name","value":"amount"}
      ]
      JSON
    fn.inputs.first.default.as_f.should eq(0.625)
    saved = SD::MaterialFunctionDocument.new(fn.to_json)
    saved.inputs.first.name.should eq("gain")
    saved.outputs.first.name.should eq("amount")
    compile.call.ok?.should be_true
    compile.call.slang.should contain("0.625")
    fn.undo.should be_true
    compile.call.slang.should eq(before)
    fn.redo.should be_true
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"curve","port":"in_0","value":0.875}))])
    compile.call.slang.should contain("0.875")
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"curve","port":"in_0","value":null}))])
    compile.call.slang.should contain("0.625")
  end

  it "keeps repeated calls independent and terminates recursive previews" do
    leaf = SD::MaterialFunctionDocument.blank("Leaf")
    wrapper = SD::MaterialFunctionDocument.blank("Wrapper")
    wrapper.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"function_call","id":"left","inputs":{"function":"leaf","in_0":0.2}},
        {"op":"add_node","type":"function_call","id":"right","inputs":{"function":"leaf","in_0":0.6}},
        {"op":"add_node","type":"add","id":"sum"},
        {"op":"connect","from":["left","out_0"],"to":["sum","a"]},
        {"op":"connect","from":["right","out_0"],"to":["sum","b"]},
        {"op":"connect","from":["sum","out"],"to":["out_0","value"]}
      ]
      JSON
    functions = {"leaf" => leaf, "wrapper" => wrapper}
    pixel = -> { SD::MaterialGraphPreview.render_node(wrapper, "out_0", size: 1, functions: functions).bytes[0] }
    pixel.call.should eq((Garnet::Color.linear_to_srgb(0.8_f32) * 255).round.to_u8)
    wrapper.apply_json(JSON.parse(%([{"op":"set_input","node":"left","port":"function","value":"wrapper"}])).as_a)
    pixel.call.should eq((Garnet::Color.linear_to_srgb(0.6_f32) * 255).round.to_u8)
  end

  it "renders real 2D CPU per-node preview thumbnails for graph nodes" do
    doc = SD::MaterialGraphDocument.blank("surface")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "add_node", "id": "chk", "type": "checker", "position": [80, 100], "inputs": {"scale": [4.0, 4.0]}},
        {"op": "add_node", "id": "grad", "type": "gradient_radial", "position": [80, 220]},
        {"op": "add_node", "id": "mix", "type": "lerp", "position": [260, 160]},
        {"op": "connect", "from": ["chk", "out"], "to": ["mix", "a"]},
        {"op": "connect", "from": ["grad", "out"], "to": ["mix", "b"]},
        {"op": "connect", "from": ["mix", "out"], "to": ["out", "base_color"]}
      ]
      JSON
    img_chk = SD::MaterialGraphPreview.render_node(doc, "chk", size: 32)
    img_grad = SD::MaterialGraphPreview.render_node(doc, "grad", size: 32)
    img_mix = SD::MaterialGraphPreview.render_node(doc, "mix", size: 32)
    {img_chk.width, img_chk.height}.should eq({32, 32})
    img_chk.bytes.should_not eq(img_grad.bytes)
    img_mix.bytes.should_not eq(img_chk.bytes)
    drawing = SD::MaterialGraphPreview.node_drawing(img_mix)
    drawing.should_not be_nil
  end
end

describe Garnet::Editor::MaterialBuild do
  it "filters the report to the material entry and discards incomplete or incompatible counts" do
    result = SD::MaterialGraphCompiler.compile_slang(SD::ShaderDocument::DEFAULT_SOURCE, id: "test")
    counts = {instructions: 24, functions: 1, image_reads: 3, image_writes: 0, branches: 2, loops: 0}
    families = {metal: counts, gl: counts, vulkan: counts}
    entry = {program: "surface", stage: "fragment", name: result.entry_point, spirv: families, directory: "/private"}
    other = entry.merge({name: "unused"})
    build = Garnet::Editor::MaterialBuild
    build.read_counts(result, {schema: 1, entries: [other, entry]}.to_json)
    result.compiled_stages.map(&.name).should eq([result.entry_point])
    JSON.parse(result.to_json)["compiled_stages"][0]["directory"]?.should be_nil
    build.read_counts(result, {schema: 2, entries: [entry]}.to_json)
    result.compiled_stages.should be_empty
    build.read_counts(result, {schema: 1, entries: [entry.merge({spirv: {gl: counts}})]}.to_json)
    result.compiled_stages.should be_empty
    build.read_counts(result, "truncated")
    result.compiled_stages.should be_empty
    result.diagnostics.last.code.should eq("shader_stats")
    result.ok?.should be_true
  end

  it "distinguishes an unchecked shader from a failed build and preserves the previous program" do
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    result = SD::MaterialGraphCompiler.compile_slang(SD::ShaderDocument::DEFAULT_SOURCE, id: "test")
    result.backends.all? { |status| status.ok.nil? }.should be_true
    previous = registry.material_programs.values.first
    registry.material_programs["garnet.material_asset.test"] = previous
    Garnet::Editor::MaterialBuild.compile(result, registry, File.join(Dir.tempdir, "garnet-no-compiler-#{Random::Secure.hex(8)}"))
    result.ok?.should be_false
    result.backends.all? { |status| status.ok == false }.should be_true
    result.compiled_stages.should be_empty
    registry.material_programs["garnet.material_asset.test"].should eq(previous)
  end

  it "Fog volume integrates density in world units and accounts for the full quality cost" do
    # Ordinary graph bake keys include the serialized defaults.
    SD::MaterialGraphDocument.blank.settings.render_defaults.to_json.should_not contain("volume")
    doc = SD::MaterialGraphDocument.blank("volume")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"set_input","node":"out","port":"density","value":0.69314718},
        {"op":"set_domain","quality_mode":"both","preview_quality":"low"}
      ]
      JSON
    SD::MaterialGraphPreview.preview_material(doc).tint.alpha.should be_close(0.5, 0.001)
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","id":"p","type":"volume_uvw"},
        {"op":"add_node","id":"map","type":"volume_sample","inputs":{"texture":"mist","columns":2,"rows":2}},
        {"op":"connect","from":["p","out"],"to":["map","uvw"]},
        {"op":"connect","from":["map","r"],"to":["out","density"]}
      ]
      JSON
    low = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.new(doc.to_json))
    low.ok?.should be_true
    low.reads_scene_depth?.should be_true
    low.stats.texture_samples.should eq(17)
    high = low.alternate || fail "Missing high quality volume"
    high.stats.texture_samples.should eq(49)
    high.stats.alu_estimate.should be > low.stats.alu_estimate
    high.slang.should contain("input.objectPosition + 0.5")
    doc.apply_json([JSON.parse(%({"op":"set_domain","domain":"unlit"}))])
    doc.apply_json([JSON.parse(%({"op":"set_domain","domain":"volume"}))])
    doc.settings.blend.should eq("blend")
    doc.settings.double_sided?.should be_true
    doc.settings.casts_shadow?.should be_false
  end

  {% if flag?(:material_native) %}
    it "builds every mesh output with per-instance cutout" do
      SD::MaterialGraphNodes.builtin_domains.each do |domain|
        doc = SD::MaterialGraphDocument.blank(domain.id)
        compiled = SD::MaterialGraphCompiler.compile(doc, id: "check_#{domain.id}")
        compiled.slang.should contain("draw.material.x == 1.0")
        registry = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(compiled, registry, ENV["GARNET_HOME"])
        fail compiled.diagnostics.to_json unless compiled.ok?
        compiled.backends.all?(&.ok).should be_true
        stages = compiled.compiled_stages
        stages.size.should eq(compiled.canvas_slang || domain.id == "volume" ? 2 : 1)
        stages.first.name.should eq(compiled.entry_point)
        stages.first.stage.should eq("fragment")
        stages.last.program.should eq("canvas") if compiled.canvas_slang
        stages.each do |stage|
          stage.spirv.keys.sort!.should eq(%w[gl metal vulkan])
          stage.spirv.each_value { |counts| counts.instructions.should be > 0 }
        end
        report = JSON.parse(compiled.to_json)["compiled_stages"]
        report[0]["spirv"]["metal"]["instructions"].should eq(stages.first.spirv["metal"].instructions)
        report[0]["directory"]?.should be_nil
        material = SD::MaterialAssets.build(registry, SD::MaterialAssets::PREFIX + compiled.id, SD::Registry::Values.new)
        material.double_sided?.should eq(domain.id == "volume")
        material.unlit?.should eq(domain.id.in?("unlit", "post", "volume"))
      end
    end

    it "builds an exposed graph, loads generated stages and retains them on Slang errors" do
      registry = SD::Registry.new
      SD::Standard3D.register(registry)
      doc = SD::MaterialGraphDocument.blank
      doc.apply_json(JSON.parse(%([{"op":"expose_parameter","node":"out","port":"roughness","name":"finish","group":"Surface detail","range":[0.0,1.0]}])).as_a)
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","id":"bark","type":"texture_sample","position":[0,0],"inputs":{"texture":{"asset":"bark.png"}}},
          {"op":"expose_parameter","node":"bark","port":"texture","name":"grain_map","group":"Surface detail"},
          {"op":"connect","from":["bark","rgb"],"to":["out","base_color"]}
        ]
        JSON
      graph = SD::MaterialGraphCompiler.compile(doc, id: "paint")
      graph.slang.should contain("base.Sample(")
      graph.textures.first.binding.should eq(0)
      registry.asset("bark.png", "texture")
      registry.material_textures = ->(id : String) { G::Drawing.white if id == "bark.png" }
      Garnet::Editor::MaterialBuild.compile(graph, registry, ENV["GARNET_HOME"])
      fail graph.diagnostics.to_json unless graph.ok?
      graph.backends.all?(&.ok).should be_true
      graph.compiled_stages.first.spirv["vulkan"].image_reads.should be > 0
      schema = "garnet.material_asset.paint"
      player = SD::Registry.new
      SD::MaterialProgram.load(SD::MaterialProgram.dump(graph, registry), player).should eq(schema)
      [registry, player].each do |loaded|
        fields = loaded.data_schema(schema).fields
        finish = fields.find!(&.key.==("finish"))
        finish.group.should eq("Surface detail")
        finish.minimum.should eq(0.0)
        finish.maximum.should eq(1.0)
        fields.find!(&.key.==("grain_map")).group.should eq("Surface detail")
      end
      mat = SD::MaterialAssets.build(registry, schema, {"finish" => JSON::Any.new(0.75)})
      mat.texture.should eq(G::Drawing.white)
      program = mat.program.not_nil!
      program.spirv.size.should be > 20
      [program.glsl, program.essl, program.hlsl, program.metal, program.metal_ios].each { |source| source.should_not be_empty }
      SD::ShaderMaterials.encode(program.parameter_field?("finish").not_nil!, mat.parameters.not_nil!).as_f.should be_close(0.75, 0.001)
      invalid = SD::MaterialGraphCompiler.compile_slang(SD::ShaderDocument::DEFAULT_SOURCE.sub("normalize(input.worldNormal)", "missingSymbol()"), id: "paint")
      Garnet::Editor::MaterialBuild.compile(invalid, registry, ENV["GARNET_HOME"])
      invalid.ok?.should be_false
      invalid.diagnostics.to_json.should contain("missingSymbol")
      registry.material_programs[schema].first.should be(program)
    end
  {% end %}
end

describe SD::MaterialGraphCompiler::Expansion do
  it "keeps one exposed sampler and the canvas program after extracting a texture sample" do
    graph = SD::MaterialGraphDocument.blank("sprite")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"texture_sample","id":"foam"},
        {"op":"expose_parameter","node":"foam","port":"texture","name":"overlay","default":"foam.png"},
        {"op":"connect","from":["foam","rgb"],"to":["out","color"]}
      ]
      JSON
    before = SD::MaterialGraphCompiler.compile(graph)
    graph.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["foam"],"path":"sample"}))])
    functions = {"sample" => SD::MaterialFunctionDocument.new(graph.collapsed_functions["sample"])}
    result = SD::MaterialGraphCompiler.compile(graph, functions: functions)
    result.textures.should eq(before.textures)
    result.ok?.should be_true
    result.canvas_slang.should_not be_nil
  end

  it "keeps independent fallbacks when a shared wire feeds exposed inputs" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"float","id":"source","inputs":{"value":0.25}},
        {"op":"add_node","type":"add","id":"sum"},
        {"op":"expose_parameter","node":"sum","port":"b","name":"right","default":0.5},
        {"op":"expose_parameter","node":"sum","port":"a","name":"left","default":0.0},
        {"op":"connect","from":["source","value"],"to":["sum","a"]},
        {"op":"connect","from":["source","value"],"to":["sum","b"]},
        {"op":"connect","from":["sum","out"],"to":["out","color"]}
      ]
      JSON
    original = graph.to_json
    expect_raises(SD::Error, /outside the selection/) do
      graph.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["source","sum"],"path":"bad"}))])
    end
    graph.to_json.should eq(original)
    graph.collapsed_functions.should be_empty
    graph.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["sum"],"path":"mix","id":"call"}))])
    functions = {"mix" => SD::MaterialFunctionDocument.new(graph.collapsed_functions["mix"])}
    functions["mix"].inputs.map(&.name).should eq(%w[left right])
    graph.edges.count(&.to_node.==("call")).should eq(2)
    graph.apply_json([JSON.parse(%({"op":"disconnect","to":["call","in_1"]}))])
    expanded = SD::MaterialGraphCompiler::Expansion.new(functions).expand(graph)
    incoming = expanded.edges.select(&.to_node.==("call__sum")).to_h { |edge| {edge.to_port, edge.from_node} }
    incoming["a"].should eq("source")
    incoming["b"].should eq(expanded.parameters.find!(&.binding.==("right")).node)
    pixel = SD::MaterialGraphPreview.render_node(graph, "call", functions: functions, size: 1)
    pixel.bytes[0].should eq((Garnet::Color.linear_to_srgb(0.75_f32) * 255).round.to_u8)
  end

  it "preserves exposed defaults, stable instance keys and metadata through extraction and reload" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"float","id":"level","inputs":{"value":0.5}},
        {"op":"expose_parameter","node":"level","port":"value","name":"level_gain"},
        {"op":"add_node","type":"mul","id":"fade"},
        {"op":"connect","from":["level","value"],"to":["fade","a"]},
        {"op":"expose_parameter","node":"fade","port":"b","name":"gain","default":0.5,"range":[0,1],"label":"Light intensity","group":"Lighting"},
        {"op":"rename_parameter","name":"gain","to":"intensity"},
        {"op":"connect","from":["fade","out"],"to":["out","color"]}
      ]
      JSON
    original = graph.to_json
    before = SD::MaterialGraphCompiler.compile(graph)
    graph.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["level","fade"],"path":"scale","id":"call"}))])
    functions = {"scale" => SD::MaterialFunctionDocument.new(graph.collapsed_functions["scale"])}
    loaded = SD::MaterialGraphDocument.new(graph.to_json)
    loaded.parameters.size.should eq(2)
    loaded.nodes.has_key?("level").should be_true
    param = loaded.parameters.find!(&.name.==("intensity"))
    param.node.should eq("call")
    param.binding.should eq("gain")
    functions["scale"].inputs[param.port.lchop("in_").to_i].name.should eq("intensity")
    after = SD::MaterialGraphCompiler.compile(loaded, functions: functions)
    after.ok?.should be_true
    after.uniforms.should eq(before.uniforms)
    after.slang.should contain("parameters.gain")
    preview = SD::MaterialGraphCompiler.compile_output(loaded, "call", "out_0", functions: functions)
    preview.uniforms.should eq(before.uniforms)
    pixel = SD::MaterialGraphPreview.render_node(loaded, "call", functions: functions, size: 1)
    pixel.bytes[0].should eq((Garnet::Color.linear_to_srgb(0.25_f32) * 255).round.to_u8)
    graph.undo.should be_true
    graph.to_json.should eq(original)
    graph.redo.should be_true
    graph.to_json.should eq(loaded.to_json)
  end

  it "rejects a selection that leaves and re-enters the function without publishing it" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"add","id":"first"},
        {"op":"add_node","type":"add","id":"middle"},
        {"op":"add_node","type":"add","id":"last"},
        {"op":"connect","from":["first","out"],"to":["middle","a"]},
        {"op":"connect","from":["middle","out"],"to":["last","a"]}
      ]
      JSON
    original = graph.to_json
    expect_raises(SD::Error, /cycle/) do
      graph.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["first","last"],"path":"loop"}))])
    end
    graph.to_json.should eq(original)
    graph.collapsed_functions.should be_empty
  end

  it "extracts wide functions with one pin per source and preserves fan-out and existing node IDs" do
    graph = SD::MaterialGraphDocument.blank("surface")
    ops = Array(JSON::Any).new(5) do |i|
      JSON.parse({op: "add_node", type: "float", id: "v#{i}", inputs: {value: i * 0.1}}.to_json)
    end
    sums = %w[fn_in_0 fn_out_1 sum]
    sums.each_with_index do |id, i|
      ops << JSON.parse({op: "add_node", type: "add", id: id}.to_json)
      ops << JSON.parse({op: "connect", from: ["v#{i * 2}", "value"], to: [id, "a"]}.to_json)
      ops << JSON.parse({op: "connect", from: ["v#{(i * 2 + 1) % 5}", "value"], to: [id, "b"]}.to_json)
      ops << JSON.parse({op: "connect", from: [id, "out"], to: ["out", %w[metallic roughness ao][i]]}.to_json)
    end
    ops << JSON.parse(%({"op":"connect","from":["sum","out"],"to":["out","alpha"]}))
    graph.apply_json(ops)
    original = graph.to_json
    graph.apply_json([JSON.parse({op: "collapse_to_function", nodes: sums, path: "wide", id: "call"}.to_json)])
    fn = SD::MaterialFunctionDocument.new(graph.collapsed_functions["wide"])
    fn.inputs.size.should eq(5)
    fn.outputs.size.should eq(3)
    sums.each { |id| fn.nodes[id].type.should eq("add") }
    graph.edges.count(&.to_node.==("call")).should eq(5)
    graph.edges.count(&.from_node.==("call")).should eq(4)
    functions = {"wide" => fn}
    reloaded = SD::MaterialGraphDocument.new(graph.to_json)
    reloaded.validate
    reloaded.to_ui_graph.validate.should be_empty
    canvas = reloaded.to_ui_graph(functions)
    call = canvas.node_type?(canvas.node("call")) || fail "Missing call"
    call.inputs.size.should eq(5)
    call.outputs.size.should eq(3)
    result = SD::MaterialGraphCompiler.compile(reloaded, functions: functions)
    result.ok?.should be_true
    SD::MaterialGraphCompiler.compile_output(reloaded, "call", "out_2", functions: functions).ok?.should be_true
    pixel = SD::MaterialGraphPreview.render_node(reloaded, "call", port: "out_2", functions: functions, size: 1)
    pixel.bytes[0].should eq((Garnet::Color.linear_to_srgb(0.4_f32) * 255).round.to_u8)
    graph.undo.should be_true
    graph.to_json.should eq(original)
    graph.redo.should be_true
    graph.to_json.should eq(reloaded.to_json)
  end

  it "inlines a collapsed function without mutating the editable graph or silently forwarding missing calls" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","type":"float","id":"level","position":[20,50],"inputs":{"value":0.35}},
        {"op":"connect","from":["level","value"],"to":["out","roughness"]},
        {"op":"collapse_to_function","nodes":["level"],"id":"sample","path":"finish.matfn.json"}
      ]
      JSON
    serialized = graph.to_json
    fn = SD::MaterialFunctionDocument.new(graph.collapsed_functions["finish.matfn.json"])
    result = SD::MaterialGraphCompiler.compile(graph, functions: {"finish.matfn.json" => fn})
    result.ok?.should be_true
    result.slang.should contain("n_sample__level_value")
    graph.to_json.should eq(serialized)
    key = SD::MaterialProgram.source_key(result)
    graph.apply_json(JSON.parse(%([{"op":"move_nodes","nodes":["sample"],"delta":[23,17]}])).as_a)
    moved = SD::MaterialGraphCompiler.compile(graph, functions: {"finish.matfn.json" => fn})
    SD::MaterialProgram.source_key(moved).should eq(key)
    changed = SD::MaterialFunctionDocument.new(fn.to_json.sub("0.35", "0.85"))
    rebuilt = SD::MaterialGraphCompiler.compile(graph, functions: {"finish.matfn.json" => changed})
    rebuilt.ok?.should be_true
    SD::MaterialProgram.source_key(rebuilt).should_not eq(key)
    missing = SD::MaterialGraphCompiler.compile(graph)
    missing.ok?.should be_false
    missing.diagnostics.first.node_id.should eq("sample")
  end
end

describe SD::MaterialProgram do
  it "detects a shadow-only graph edit when validating a saved bake" do
    graph = SD::MaterialGraphDocument.blank
    before = SD::MaterialGraphCompiler.compile(graph)
    key = SD::MaterialProgram.source_key(before)
    graph.apply_json(JSON.parse(%([{"op":"set_domain","casts_shadow":false}])).as_a)
    after = SD::MaterialGraphCompiler.compile(graph)
    after.slang.should eq(before.slang)
    SD::MaterialProgram.source_key(after).should_not eq(key)
    SD::MaterialProgram.source_key(before).should eq(key)
    graph.undo.should be_true
    SD::MaterialProgram.source_key(SD::MaterialGraphCompiler.compile(graph)).should eq(key)
  end

  it "uses graph defaults in a player with only a bake and preserves explicit overrides" do
    origin = SD::Registry.new
    SD::Standard3D.register(origin)
    program, defaults = origin.material_programs["garnet.material_asset.stylized_lit"]
    render = SD::MaterialRenderDefaults.new("additive", double_sided: false, casts_shadow: false, unlit: true)
    packed = SD::MaterialProgram.dump("glow", program, defaults, render_defaults: render)
    registry = SD::Registry.new
    schema = SD::MaterialProgram.load(packed, registry)
    values = SD::Registry::Values.new
    [values, registry.data_values(schema, values, "glow")].each do |fields|
      material = SD::MaterialAssets.build(registry, schema, fields)
      material.alpha.additive?.should be_true
      material.double_sided?.should be_false
      material.casts_shadow?.should be_false
      material.unlit?.should be_true
    end
    custom = JSON.parse(%({"alpha":"opaque","double_sided":true,"casts_shadow":true,"unlit":false})).as_h
    material = SD::MaterialAssets.build(registry, schema, custom)
    material.alpha.opaque?.should be_true
    material.double_sided?.should be_true
    material.casts_shadow?.should be_true
    material.unlit?.should be_false
    invalid = JSON.parse(packed)
    invalid["render_defaults"].as_h["alpha"] = JSON::Any.new("invalid")
    expect_raises(ArgumentError, /Unknown material alpha/) { SD::MaterialProgram.load(invalid.to_json, registry) }
    SD::MaterialAssets.build(registry, schema, values).alpha.additive?.should be_true
  end

  it "loads portable programs with exact stages, reflection and defaults without a compiler" do
    origin = SD::Registry.new
    SD::Standard3D.register(origin)
    program, defaults = origin.material_programs["garnet.material_asset.stylized_lit"]
    packed = SD::MaterialProgram.dump("paint", program, defaults)
    registry = SD::Registry.new
    legacy = JSON.parse(packed)
    legacy.as_h.delete("render_defaults")
    schema = SD::MaterialProgram.load(legacy.to_json, registry)
    schema.should eq("garnet.material_asset.paint")
    surface = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
    surface.alpha.opaque?.should be_true
    surface.double_sided?.should be_true
    surface.casts_shadow?.should be_true
    restored = surface.program || fail "Program was not loaded"
    restored.spirv.should eq(program.spirv)
    restored.metal.should eq(program.metal)
    restored.glsl.should eq(program.glsl)
    restored.parameter_fields.should eq(program.parameter_fields)
    surface.parameters.should eq(defaults)
    broken = JSON.parse(packed)
    broken["fields"][0].as_h["offset"] = JSON::Any.new(65536_i64)
    expect_raises(ArgumentError, /outside the block/) { SD::MaterialProgram.load(broken.to_json, registry) }
    registry.material_programs[schema].first.should be(restored)
    expect_raises(ArgumentError, /conflicts/) { SD::MaterialProgram.load(SD::MaterialProgram.dump("stylized_lit", program, defaults), origin) }
  end
end

private class PreviewStreamSource < Garnet::Content::Source
  getter opens = 0

  def initialize(@source : Garnet::Content::Source)
  end

  def open : IO
    @opens += 1
    @source.open
  end
end

describe "Material preview stream access" do
  it "opens each mesh stream once per render, independent of triangle count" do
    original = SD::MaterialAssets.preview_mesh(:cube)
    positions = PreviewStreamSource.new(original.positions.source)
    indices = PreviewStreamSource.new(original.indices.source)
    mesh = G::Mesh3D.new(G::Stream(Float32).from_source(positions, original.positions.size),
      G::Stream(UInt32).from_source(indices, original.indices.size))
    before = {positions.opens, indices.opens}
    SD::MaterialAssets.preview(G::Material3D.new, mesh: mesh, size: 32)
    positions.opens.should eq(before[0] + 1)
    indices.opens.should eq(before[1] + 1)
  end
end

{% if flag?(:material_native) %}
  describe "Material node palette" do
    it "compiles sky inputs at both precisions on the post canvas" do
      %w[full half].each do |precision|
        graph = SD::MaterialGraphDocument.blank("post")
        graph.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_domain","precision":"#{precision}"},
           {"op":"add_node","id":"sky","type":"sky_direction"},
           {"op":"add_node","id":"image","type":"scene_color"},
           {"op":"connect","from":["sky","uv"],"to":["image","uv"]},
           {"op":"connect","from":["image","rgb"],"to":["out","color"]}]
          JSON
        result = SD::MaterialGraphCompiler.compile(graph, id: "panorama_#{precision}")
        Garnet::Editor::MaterialBuild.compile(result, SD::Registry.new, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        result.canvas_slang.should_not be_nil
      end
    end

    it "generates valid shader code for the built-in processing nodes together" do
      # Terrain and particles have distinct per-draw inputs. Exercise the
      # entire compatible palette in both contexts at both precisions.
      %w[terrain_splat particle_info].each do |excluded|
        palette = SD::MaterialGraphNodes::Registry.default.nodes
        ops = palette.reject { |node| node.id.in?(excluded, "sky_direction") || node.id.ends_with?("_output") || node.id.starts_with?("function_") }.map do |node|
          JSON.parse({op: "add_node", id: "node_#{node.id}", type: node.id}.to_json)
        end
        graph = SD::MaterialGraphDocument.blank
        graph.apply_json(ops)
        result = SD::MaterialGraphCompiler.compile(graph, id: "palette")
        Garnet::Editor::MaterialBuild.compile(result, SD::Registry.new, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        result.backends.all?(&.ok).should be_true
        graph.apply_json([JSON.parse(%({"op":"set_domain","precision":"half"}))])
        reduced = SD::MaterialGraphCompiler.compile(graph, id: "half_palette")
        reduced.stats.half_nodes.should eq(SD::MaterialGraphNode::PRECISION_NODES.size)
        reduced.slang.should contain("step(MGHalf(0.5), n_node_blend_overlay_a.rgb)")
        reduced.slang.should contain("mgEpsilon")
        Garnet::Editor::MaterialBuild.compile(reduced, SD::Registry.new, ENV["GARNET_HOME"])
        fail reduced.diagnostics.to_json unless reduced.ok?
      end
    end
  end
{% end %}

describe "Layered PBR surfaces" do
  it "blends all channels with one height-aware mask and keeps the normal unit length" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","id":"rock","type":"layer_blend"},
       {"op":"set_input","node":"rock","port":"mask","value":0.5},
       {"op":"set_input","node":"rock","port":"metallic_b","value":1.0},
       {"op":"set_input","node":"rock","port":"normal_b","value":[1,0,0]},
       {"op":"set_input","node":"rock","port":"height_b","value":0.75},
       {"op":"set_input","node":"rock","port":"height_a","value":0.25},
       {"op":"connect","from":["rock","metallic"],"to":["out","metallic"]}]
      JSON
    pixel = ->(port : String) { SD::MaterialGraphPreview.render_node(graph, "rock", size: 1, port: port).bytes }
    pixel.call("normal").should eq(Bytes[219, 0, 219, 255])
    pixel.call("metallic")[0].should eq(188)
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"rock","port":"height_strength","value":1.0}))])
    pixel.call("metallic")[0].should eq(255)
    pixel.call("normal").should eq(Bytes[255, 0, 0, 255])
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"rock","port":"mask","value":0.0}))])
    pixel.call("metallic")[0].should eq(0)
    pixel.call("normal").should eq(Bytes[0, 0, 255, 255])
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    %w[base_color normal metallic roughness ao emission alpha height].each do |port|
      result.slang.should contain("n_rock_#{port} =")
    end
  end
end

describe "Surface layer stack" do
  it "swaps reusable layer materials, preserves source inheritance and restores the graph without mutating it" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","instance_layers":true},{"op":"add_layer","id":"moss","title":"Moss"},
       {"op":"set_input","node":"moss","port":"mask","value":1},
       {"op":"set_input","node":"moss","port":"layer_source","value":"values"},
       {"op":"set_input","node":"moss","port":"base_color_b","value":[0,1,0]}]
      JSON
    original = doc.to_json
    result = SD::MaterialGraphCompiler.compile(doc)
    result.ok?.should be_true
    result.textures.should be_empty
    registry = SD::Registry.new
    SD::MaterialAssets.register(registry)
    schema = SD::MaterialAssets.register_graph_schema(registry, "cliff", result.schema_fields)
    fields = registry.data_schema(schema).fields
    fields.map(&.key).select(&.starts_with?("mgLayer")).should eq(%w[mgLayerOrder_moss mgLayerEnabled_moss mgLayerAsset_moss])
    fields.find!(&.key.==("mgLayerAsset_moss")).reference_type.should eq("material")
    standard = SD::MaterialAssets::STANDARD
    sources = {
      "salt"   => {version: 1, schema: standard, value: {tint: [1, 0, 0, 0.6], metallic: 0.1, roughness: 0.3}}.to_json,
      "wet"    => {version: 1, schema: standard, value: {base: "salt", roughness: 0.12, emission: [0, 0, 1, 1], emission_strength: 2}}.to_json,
      "cliff"  => {version: 1, schema: schema, value: {mgLayerAsset_moss: "wet"}}.to_json,
      "coast"  => {version: 1, schema: schema, value: {base: "cliff"}}.to_json,
      "plain"  => {version: 1, schema: schema, value: {base: "cliff", mgLayerAsset_moss: nil}}.to_json,
      "bad"    => {version: 1, schema: schema, value: {mgLayerAsset_moss: "coast"}}.to_json,
      "mapped" => {version: 1, schema: standard, value: {texture: "algae"}}.to_json,
      "wrong"  => {version: 1, schema: schema, value: {mgLayerAsset_moss: "mapped"}}.to_json,
    }
    registry.asset("algae", "texture")
    resolver = SD::MaterialAssets::Resolver.new(registry, sources)
    _, values, origins = resolver.resolve_with_origins("coast")
    origins["mgLayerAsset_moss"].should eq("inherited:cliff")
    resolver.independent_values("coast").keys.should eq(["mgLayerAsset_moss"])
    pixel = SD::MaterialGraphPreview::Surface.new(doc, :lit, values: values).sample(0.5, 0.5)
    pixel.color.red.should eq(1)
    pixel.color.alpha.should be_close(0.6, 0.001)
    pixel.metallic.should be_close(0.1, 0.001)
    pixel.roughness.should be_close(0.12, 0.001)
    pixel.emission.blue.should eq(2)
    plain = resolver.resolve("plain")[1]
    SD::MaterialGraphPreview::Surface.new(doc, :lit, values: plain).sample(0.5, 0.5).color.green.should eq(1)
    expect_raises(SD::Error, /standard material/) { resolver.resolve("bad") }
    expect_raises(SD::Error, /texture/) { resolver.resolve("wrong") }
    doc.to_json.should eq(original)
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"moss","port":"layer_source","value":"full"}))])
    mapped = SD::MaterialGraphCompiler.compile(doc)
    mapped.ok?.should be_true
    mapped.textures.size.should eq(5)
    mapped.stats.texture_samples.should eq(5)
    doc.apply_json([JSON.parse(%({"op":"add_node","type":"texture_sample","id":"extra","inputs":{"texture":"sand"}}))])
    SD::MaterialGraphCompiler.compile(doc).diagnostics.map(&.code).should contain("texture_budget")
  end

  it "samples all five source maps on the swatch and rejects incompatible inherited maps" do
    doc = SD::MaterialGraphDocument.blank
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","instance_layers":true},{"op":"add_layer","id":"rock"},
       {"op":"set_input","node":"rock","port":"mask","value":1},
       {"op":"set_input","node":"rock","port":"layer_source","value":"full"}]
      JSON
    registry = SD::Registry.new
    SD::MaterialAssets.register(registry)
    registry.asset("stone", "texture")
    schema = SD::MaterialAssets.register_graph_schema(registry, "shore", SD::MaterialGraphCompiler.compile(doc).schema_fields)
    standard = SD::MaterialAssets::STANDARD
    sources = {
      "source" => {version: 1, schema: standard, value: {texture: "stone", normal_map: "stone", orm_map: "stone",
                                                         emissive_map: "stone", occlusion_map: "stone", metallic: 1,
                                                         roughness: 1, emission: [1, 1, 1, 1], occlusion_strength: 0.5}}.to_json,
      "child" => {version: 1, schema: standard, value: {base: "source", tint: nil}}.to_json,
      "shore" => {version: 1, schema: schema, value: {mgLayerAsset_rock: "child"}}.to_json,
    }
    resolver = SD::MaterialAssets::Resolver.new(registry, sources)
    image = G::Image.new(1, 1, Bytes[64, 128, 255, 255], color_space: :linear)
    textures = SD::MaterialGraphPreview::TextureCache.new(->(id : String) { G::Texture.new(image) if id == "stone" })
    values = resolver.resolve("shore")[1]
    pixel = SD::MaterialGraphPreview::Surface.new(doc, :lit, textures: textures, values: values).sample(0.5, 0.5)
    pixel.color.red.should be_close(64.0 / 255, 0.001)
    pixel.emission.green.should be_close(128.0 / 255, 0.001)
    pixel.metallic.should eq(1)
    pixel.roughness.should be_close(128.0 / 255, 0.001)
    normal = pixel.normal || fail "Expected mapped layer normal"
    normal.x.should be < -0.4
    pixel.ao.should be_close(0.5 + 32.0 / 255, 0.001)
    resolver.valid_layer?(schema, "mgLayerAsset_rock", "child").should be_true
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"rock","port":"layer_source","value":"pbr"}))])
    SD::MaterialAssets.register_graph_schema(registry, "shore", SD::MaterialGraphCompiler.compile(doc).schema_fields)
    resolver.valid_layer?(schema, "mgLayerAsset_rock", "child").should be_false
    expect_raises(SD::Error, /occlusion_map/) { resolver.resolve("shore") }
  end

  it "opts into stable layer controls without changing the graph wiring or variant count" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_layer","id":"moss","title":"Soft moss"},{"op":"add_layer","id":"snow"}]
      JSON
    original = SD::MaterialGraphCompiler.compile(graph)
    original.uniforms.should be_empty
    edges = graph.edges.dup
    graph.apply_json([JSON.parse(%({"op":"set_domain","instance_layers":true}))])
    result = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.new(graph.to_json))
    result.ok?.should be_true
    result.stats.variant_count.should eq(original.stats.variant_count)
    result.stats.uniform_bytes.should eq(16)
    result.schema_fields.map(&.key).should eq(%w[mgLayerOrder_moss mgLayerEnabled_moss mgLayerOrder_snow mgLayerEnabled_snow])
    result.schema_fields.map(&.default).to_json.should eq("[0.0,true,1.0,true]")
    result.schema_fields.first.label.should eq("Soft moss")
    graph.edges.should eq(edges)
    graph.apply_json([JSON.parse(%({"op":"set_domain","instance_layers":false}))])
    SD::MaterialGraphCompiler.compile(graph).slang.should eq(original.slang)
    graph.undo.should be_true
    graph.settings.instance_layers?.should be_true
  end

  it "keeps inactive overrides across opt-out, save and re-enable without swallowing unrelated errors" do
    registry = SD::Registry.new
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json([JSON.parse(%({"op":"add_layer","id":"snow"}))])
    register = -> { SD::MaterialAssets.register_graph_schema(registry, "peak", SD::MaterialGraphCompiler.compile(graph).schema_fields) }
    schema = register.call
    source = {version: 1, schema: schema, value: {mgLayerEnabled_snow: false}}.to_json
    doc = SD::DataDocument.new(registry, source)
    sources = {"rock" => doc.to_json}
    resolver = SD::MaterialAssets::Resolver.new(registry, sources)
    _, resolved, origins = resolver.resolve_with_origins("rock")
    resolved.has_key?("mgLayerEnabled_snow").should be_false
    origins.has_key?("mgLayerEnabled_snow").should be_false
    expect_raises(SD::Error, "Unknown property") do
      SD::DataDocument.new(registry, source.sub("mgLayerEnabled_snow", "unknown"))
    end
    graph.apply_json([JSON.parse(%({"op":"set_domain","instance_layers":true}))])
    register.call
    resolver.resolve("rock")[1]["mgLayerEnabled_snow"].as_bool.should be_false
  end

  it "keeps escaped layer ids distinct and rejects conflicting parameter bindings" do
    SD::MaterialLayers.order_key("ice-cap").should_not eq(SD::MaterialLayers.order_key("ice_2dcap"))
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","instance_layers":true},{"op":"add_layer","id":"moss"},
       {"op":"expose_parameter","node":"moss","port":"mask","name":"mgLayerOrder_moss","default":0.5}]
      JSON
    SD::MaterialGraphCompiler.compile(graph).diagnostics.map(&.code).should contain("instance_layer_binding")
  end

  it "does not reuse a removed layer's dormant overrides for a new layer after reopening" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_layer","id":"layer1"},{"op":"remove_layer","id":"layer1"}]
      JSON
    SD::MaterialGraphDocument.new(graph.to_json).next_layer_number.should eq(2)
    graph.undo.should be_true
    graph.next_layer_number.should eq(1)
  end

  it "diagnoses oversized dynamic stacks while allowing the same fixed graph" do
    graph = SD::MaterialGraphDocument.blank
    9.times { |i| graph.apply_json([JSON.parse({op: "add_layer", id: "coat#{i}"}.to_json)]) }
    SD::MaterialGraphCompiler.compile(graph).ok?.should be_true
    graph.apply_json([JSON.parse(%({"op":"set_domain","instance_layers":true}))])
    SD::MaterialGraphCompiler.compile(graph).diagnostics.map(&.code).should contain("instance_layer_limit")
  end

  it "keeps base connections, per-layer instance bindings and displacement through reorder and removal" do
    graph = SD::MaterialGraphDocument.blank
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","id":"grain","type":"float"},
       {"op":"connect","from":["grain","value"],"to":["out","roughness"]},
       {"op":"expose_parameter","node":"out","port":"metallic","name":"base_metal","default":0.25},
       {"op":"set_input","node":"out","port":"world_offset","value":[0,1,0]}]
      JSON
    base = SD::MaterialGraphPreview.preview_material(graph)
    graph.apply_json([JSON.parse(%({"op":"add_layer","id":"moss"}))])
    SD::MaterialGraphPreview.preview_material(graph).tint.should eq(base.tint)
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"expose_parameter","node":"moss","port":"mask","name":"coverage","default":0.75},
       {"op":"add_layer","id":"snow"},
       {"op":"set_input","node":"snow","port":"mask","value":1.0},
       {"op":"set_input","node":"snow","port":"base_color_b","value":[1,1,1]}]
      JSON
    graph.nodes["out"].inputs["world_offset"].to_json.should eq("[0,1,0]")
    graph.parameters.first.port.should eq("metallic_a")
    SD::MaterialGraphPreview.preview_material(graph).tint.red.should eq(1.0_f32)
    graph.apply_json([JSON.parse(%({"op":"move_layer","id":"moss","direction":"up"}))])
    graph.edges.should contain(SD::MaterialGraphEdge.new("grain", "value", "snow", "roughness_a"))
    graph.parameters.first.node.should eq("snow")
    graph.parameters.last.node.should eq("moss")
    graph.parameters.last.binding.should eq("coverage")
    SD::MaterialGraphPreview.preview_material(graph).tint.red.should eq(0.25_f32)
    SD::MaterialGraphCompiler.compile(graph).ok?.should be_true
    graph.apply_json([JSON.parse(%({"op":"remove_layer","id":"snow"})), JSON.parse(%({"op":"remove_layer","id":"moss"}))])
    graph.edges.should contain(SD::MaterialGraphEdge.new("grain", "value", "out", "roughness"))
    graph.parameters.first.node.should eq("out")
    graph.parameters.first.port.should eq("metallic")
    graph.parameters.size.should eq(1)
    graph.undo.should be_true
    graph.nodes.has_key?("snow").should be_true
    graph.apply_json([JSON.parse(%({"op":"disconnect","to":["out","normal"]}))])
    before = graph.tree
    expect_raises(SD::Error) { graph.apply_json([JSON.parse(%({"op":"remove_layer","id":"moss"}))]) }
    graph.tree.should eq(before)
  end
end

describe "Packaged quality branches" do
  it "loads a pre-existing pair of source keys and detects a changed mobile default" do
    # Saved by the desktop compiler for Tideweave's wet sand. Use the built-in
    # program as a stand-in so this check needs no shader compiler or game assets.
    low = "ee86499d11a8d24087132ebe194c01d5447ac8606f612967f0707f940d33b818"
    high = "ee23156399a5737144532e45f662d6b93eac44a1c64a8497178d49a628942664"
    key = "4cceb7ff1a7ea52eddb56b014fbed3043944e7936c01904510107f7b4ad71212"
    origin = SD::Registry.new
    SD::MaterialAssets.register(origin)
    program, defaults = origin.material_programs["garnet.material_asset.stylized_lit"]
    stages = [low, high].map do |source|
      JSON.parse(SD::MaterialProgram.dump("sand", program, defaults, source_key: source))
    end
    bundle = {version: 3, id: "sand", source_key: key, mobile_quality: "low", low: stages[0], high: stages[1]}
    player = SD::Registry.new
    player.material_quality = "mobile"
    schema = SD::MaterialProgram.load(bundle.to_json, player)
    player.material_tiers[schema].select("mobile").key.should eq(low)
    player.material_tiers[schema].select("desktop").key.should eq(high)
    changed = bundle.merge({mobile_quality: "high"})
    expect_raises(ArgumentError, /Invalid material quality bundle/) do
      SD::MaterialProgram.load(changed.to_json, player)
    end
    player.material_tiers[schema].select("mobile").key.should eq(low)
  end

  it "selects a shared tier, hashes both programs and keeps preview choice out of bake identity" do
    doc = SD::MaterialGraphDocument.blank("unlit")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"quality_branch","id":"detail","inputs":{"low":[1,0,0,1],"high":[0,1,0,1]}},
       {"op":"connect","from":["detail","out"],"to":["out","color"]},
       {"op":"set_domain","quality_mode":"both","preview_quality":"low"}]
      JSON
    low = SD::MaterialGraphCompiler.compile(doc)
    low.stats.variant_count.should eq(2)
    SD::MaterialGraphPreview.preview_material(doc).tint.red.should eq(1)
    JSON.parse(low.to_json)["quality"].as_s.should eq("low")
    key = SD::MaterialProgram.source_key(low)
    doc.apply_json([JSON.parse(%({"op":"set_domain","preview_quality":"high"}))])
    high = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.new(doc.to_json))
    SD::MaterialProgram.source_key(high).should eq(key)
    high.slang.should_not eq(low.slang)
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"detail","port":"low","value":[0,0,1,1]}))])
    changed = SD::MaterialGraphCompiler.compile(doc)
    changed.slang.should eq(high.slang)
    SD::MaterialProgram.source_key(changed).should_not eq(key)
    doc.apply_json([JSON.parse(%({"op":"set_domain","variant_budget":1}))])
    SD::MaterialGraphCompiler.compile(doc).ok?.should be_false
    doc.apply_json([JSON.parse(%({"op":"set_domain","quality_mode":"low"}))])
    SD::MaterialGraphCompiler.compile(doc).ok?.should be_true
    SD::MaterialGraphPreview.preview_material(doc).tint.blue.should eq(1)
    expect_raises(SD::Error) { doc.apply_json([JSON.parse(%({"op":"set_domain","mobile_quality":"ultra"}))]) }
  end

  it "keeps tier-specific texture overrides while pruning inactive samples from the socket preview" do
    doc = SD::MaterialGraphDocument.blank("unlit")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","id":"foam","type":"texture_sample","inputs":{"texture":"foam.png"}},
       {"op":"add_node","id":"inner","type":"quality_branch"},
       {"op":"add_node","id":"outer","type":"quality_branch"},
       {"op":"connect","from":["foam","rgba"],"to":["inner","high"]},
       {"op":"connect","from":["inner","out"],"to":["outer","high"]},
       {"op":"connect","from":["outer","out"],"to":["out","color"]},
       {"op":"set_domain","quality_mode":"both","preview_quality":"low"}]
      JSON
    low = SD::MaterialGraphCompiler.compile(doc)
    low.stats.variant_count.should eq(2)
    low.textures.should be_empty
    low.schema_fields.map(&.key).should contain("tex_foam")
    SD::MaterialGraphCompiler.compile_output(doc, "outer", "out").textures.should be_empty
    doc.apply_json([JSON.parse(%({"op":"set_domain","preview_quality":"high","mobile_quality":"high"}))])
    high = SD::MaterialGraphCompiler.compile(doc)
    SD::MaterialProgram.source_key(high).should_not eq(SD::MaterialProgram.source_key(low))
    high.textures.map(&.name).should eq(["tex_foam"])
    SD::MaterialGraphCompiler.compile_output(doc, "outer", "out").textures.should eq(high.textures)
    expect_raises(ArgumentError, /second quality tier/) { SD::MaterialProgram.dump(high, SD::Registry.new) }
  end

  it "discards duplicate programs when quality is behind a disabled switch" do
    doc = SD::MaterialGraphDocument.blank("unlit")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","id":"q","type":"quality_branch"},
       {"op":"add_static_switch","id":"wet","keyword":"WET","default":false},
       {"op":"connect","from":["q","out"],"to":["wet","true_val"]},
       {"op":"connect","from":["wet","out"],"to":["out","color"]},
       {"op":"set_domain","quality_mode":"both","variant_budget":2}]
      JSON
    result = SD::MaterialGraphCompiler.compile(doc)
    result.ok?.should be_true
    JSON.parse(result.to_json)["packaged_tiers"].as_i.should eq(1)
    result.stats.variant_count.should eq(2)
  end
end

describe "Mesh sampler allocation" do
  it "uses every slot for a color or data map and preserves sampler roles through a bake" do
    (0..5).each do |colors|
      doc = SD::MaterialGraphDocument.blank
      5.times do |i|
        type = i < colors ? "texture_sample" : "normal_sample"
        doc.apply_json([JSON.parse(%({"op":"add_node","id":"t#{i}","type":"#{type}","inputs":{"texture":"map#{i}"}}))])
      end
      result = SD::MaterialGraphCompiler.compile(doc)
      result.ok?.should be_true
      result.textures.map(&.binding).sort!.should eq([0, 3, 4, 5, 6])

      texture = G::Texture.new(G::Image.new(1, 1, Bytes[64, 128, 192, 255], color_space: :srgb))
      registry = SD::Registry.new
      registry.material_textures = ->(id : String) { texture if id.starts_with?("map") }
      program = G::Fragment3D.new(G::Shaders::Mesh3D::MESH3D_FRAGMENT)
      packed = SD::MaterialProgram.dump(result, program, nil)
      schema = SD::MaterialProgram.load(packed, registry)
      material = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
      result.textures.each_with_index do |tex, i|
        resolved = tex.binding == 0 ? material.texture : material.physical_maps[tex.binding - 3].try(&.texture)
        (resolved || fail "Missing #{tex.name}").resource.info.color_space.linear?.should eq(i >= colors)
      end
      doc.apply_json([JSON.parse(%({"op":"add_node","id":"sixth","type":"texture_sample","inputs":{"texture":"extra"}}))])
      over = SD::MaterialGraphCompiler.compile(doc)
      over.diagnostics.count { |item| item.code == "texture_budget" }.should eq(1)
    end
  end
end

describe "Quality texture budgets" do
  it "counts only selected samples but keeps both tiers' editable texture defaults in the player" do
    doc = SD::MaterialGraphDocument.blank("unlit")
    ops = [JSON.parse(%({"op":"set_domain","quality_mode":"both"}))]
    5.times do |i|
      ops << JSON.parse(%({"op":"add_node","type":"quality_branch","id":"q#{i}"}))
      %w[low high].each do |tier|
        id = "#{tier}#{i}"
        ops << JSON.parse(%({"op":"add_node","type":"texture_sample","id":"#{id}"}))
        ops << JSON.parse(%({"op":"expose_parameter","node":"#{id}","port":"texture","name":"image_#{id}","default":"#{id}"}))
        ops << JSON.parse(%({"op":"connect","from":["#{id}","rgba"],"to":["q#{i}","#{tier}"]}))
      end
    end
    ops << JSON.parse(%({"op":"connect","from":["q0","out"],"to":["out","color"]}))
    doc.apply_json(ops)
    result = SD::MaterialGraphCompiler.compile(doc)
    result.ok?.should be_true
    result.textures.size.should eq(5)
    result.schema_fields.size.should eq(10)
    program = G::Fragment3D.new(G::Shaders::Mesh3D::MESH3D_FRAGMENT)
    schema = SD::MaterialAssets::PREFIX + result.id
    live = SD::Registry.new
    live.install_material_program(schema, {program, nil}, nil)
    packed = SD::MaterialProgram.dump(result, live, alternate: live)
    player = SD::Registry.new
    SD::MaterialProgram.load(packed, player)
    %w[high low].each do |tier|
      player.material_quality = tier
      player.material_samplers[schema].map(&.name).should eq(Array.new(5) { |i| "image_#{tier}#{i}" })
      player.data_schema(schema).field?("image_low0").should_not be_nil
      player.data_schema(schema).field?("image_high0").should_not be_nil
    end
  end
end

describe "Vertex interpolation" do
  it "moves a chain into the vertex stage and reuses one varying across fragment consumers" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"float","id":"weight","inputs":{"value":0.75}},
       {"op":"add_node","type":"mul","id":"square"},
       {"op":"connect","from":["weight","value"],"to":["square","a"]},
       {"op":"connect","from":["weight","value"],"to":["square","b"]},
       {"op":"add_node","type":"vertex_interpolator","id":"blend"},
       {"op":"connect","from":["square","out"],"to":["blend","in"]},
       {"op":"connect","from":["blend","out"],"to":["out","color"]},
       {"op":"connect","from":["blend","out"],"to":["out","alpha"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.new(graph.to_json))
    result.ok?.should be_true
    vertex, fragment = result.slang.split("[shader(\"fragment\")]")
    result.stats.vertex_alu.should be > 0
    result.stats.fragment_alu.should eq(result.stats.alu_estimate - result.stats.vertex_alu)
    vertex.should contain("n_square_out")
    vertex.should contain("mgLink0 = ")
    vertex.should_not contain("mgLink1")
    fragment.should_not contain("n_square_out")
    fragment.should contain("n_blend_out = mgLink0")
    SD::MaterialGraphPreview.preview_material(graph).tint.red.should be_close(0.5625, 0.001)
    SD::MaterialGraphCompiler.compile_output(graph, "blend", "out").vertex_entry.should_not be_nil
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"blend","port":"stage","value":"pixel"}))])
    bypassed = SD::MaterialGraphCompiler.compile(graph)
    bypassed.vertex_entry.should be_nil
    bypassed.slang.should contain("n_square_out")
    bypassed.stats.fragment_alu.should be > result.stats.fragment_alu
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"blend","port":"stage","value":"vertex"}))])
    graph.apply_json([JSON.parse(%({"op":"connect","from":["square","out"],"to":["out","alpha"]}))])
    SD::MaterialGraphCompiler.compile(graph).slang.split("[shader(\"fragment\")]").last.should contain("n_square_out")
  end

  it "diagnoses unsupported domains, fragment inputs, feedback and exhausted varying slots" do
    graph = SD::MaterialGraphDocument.blank("sprite")
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"vertex_interpolator","id":"fade"}))])
    compile = -> { SD::MaterialGraphCompiler.compile(graph) }
    compile.call.diagnostics.any? { |issue| issue.code == "interpolator_domain" && issue.node_id == "fade" }.should be_true
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","domain":"surface"},
       {"op":"add_node","type":"scene_color","id":"screen"},
       {"op":"connect","from":["screen","rgb"],"to":["fade","in"]}]
      JSON
    compile.call.diagnostics.any? { |issue| issue.code == "vertex_stage" && issue.node_id == "screen" }.should be_true
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"disconnect","to":["fade","in"]},
       {"op":"connect","from":["fade","out"],"to":["out","world_offset"]}]
      JSON
    compile.call.diagnostics.any? { |issue| issue.code == "vertex_stage" && issue.node_id == "fade" }.should be_true
    graph.apply_json([JSON.parse(%({"op":"disconnect","to":["out","world_offset"]}))])
    3.times { |i| graph.apply_json([JSON.parse(%({"op":"add_node","type":"vertex_interpolator","id":"slot#{i}"}))]) }
    compile.call.ok?.should be_true
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"vertex_interpolator","id":"slot3"}))])
    compile.call.diagnostics.any? { |issue| issue.code == "interpolator_budget" && issue.node_id == "slot3" }.should be_true
  end

  it "reserves slots only for the active quality branch" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","quality_mode":"both","preview_quality":"low"},
       {"op":"add_node","type":"vertex_interpolator","id":"fade"},
       {"op":"add_node","type":"quality_branch","id":"q"},
       {"op":"connect","from":["fade","out"],"to":["q","high"]},
       {"op":"connect","from":["q","out"],"to":["out","color"]}]
      JSON
    low = SD::MaterialGraphCompiler.compile(graph)
    low.vertex_entry.should be_nil
    high = low.alternate || fail "Missing high quality program"
    high.vertex_entry.should_not be_nil
    JSON.parse(high.to_json)["interpolators"]["fade"].as_i.should eq(0)
  end
end

{% if flag?(:material_native) %}
  describe "Compiled vertex interpolators" do
    it "keeps stock pass registers and appends four matching custom payloads in a baked shader" do
      graph = SD::MaterialGraphDocument.blank
      ops = [] of JSON::Any
      %w[base_color emission roughness metallic].each_with_index do |port, i|
        ops << JSON.parse(%({"op":"add_node","type":"vertex_interpolator","id":"v#{i}","inputs":{"in":[0.1,0.3,0.4,1]}}))
        ops << JSON.parse(%({"op":"connect","from":["v#{i}","out"],"to":["out","#{port}"]}))
      end
      graph.apply_json(ops)
      result = SD::MaterialGraphCompiler.compile(graph, id: "channels")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      result.compiled_stages.find!(&.stage.==("vertex")).name.should eq(result.vertex_entry)
      vertex = player.material_vertices[schema]
      fragment = player.material_programs[schema][0]
      {vertex, fragment}.each do |stage|
        {stage.glsl, stage.essl, stage.metal, stage.metal_ios, stage.hlsl}.each { |source| source.should_not be_empty }
        stage.spirv.should_not be_empty
      end
      stock = G::Shaders::Mesh3D::MESH3D_VERTEX.hlsl
      signature = ->(source : String, name : String) do
        source.split("struct SPIRV_Cross_#{name}").last.split("};").first.scan(/: (TEXCOORD\d+|SV_Position);/).map(&.[1])
      end
      expected = signature.call(stock, "Output") + %w[TEXCOORD11 TEXCOORD12 TEXCOORD13 TEXCOORD14]
      signature.call(vertex.hlsl, "Output").should eq(expected)
      signature.call(fragment.hlsl, "Input").should eq(expected)
    end
  end
{% end %}

describe "Custom mesh lighting" do
  it "sums two artist responses in one light loop and leaves shared math outside it" do
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"scene_light","id":"key"},
       {"op":"add_node","type":"float","id":"edge","inputs":{"value":0.6}},
       {"op":"add_node","type":"step","id":"band"},
       {"op":"connect","from":["edge","value"],"to":["band","edge"]},
       {"op":"connect","from":["key","ndotl"],"to":["band","x"]},
       {"op":"add_node","type":"sum_lights","id":"toon"},
       {"op":"connect","from":["band","out"],"to":["toon","response"]},
       {"op":"add_node","type":"sum_lights","id":"fill"},
       {"op":"connect","from":["key","directional"],"to":["fill","response"]},
       {"op":"connect","from":["fill","rgb"],"to":["out","emission"]},
       {"op":"set_input","node":"out","port":"coat","value":1},
       {"op":"connect","from":["toon","rgb"],"to":["out","diffuse_light"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(SD::MaterialGraphDocument.new(graph.to_json))
    result.diagnostics.should be_empty
    source = result.slang
    source.scan(/garnetLight\(/).size.should eq(1)
    JSON.parse(result.stats.to_json)["per_light_alu"].as_i.should be > 0
    JSON.parse(result.stats.to_json)["per_light_samples"].as_i.should eq(0)
    source.should contain("garnetShadowPCSS")
    source.should_not contain("physicalLight(")
    before, inside = source.split("garnetLight(")
    before.should contain("n_edge_value")
    inside.should contain("n_band_out")
    SD::MaterialGraphPreview.render_node(graph, "toon", size: 1).bytes[0].should eq(255)
    source.should contain("baseColor * n_toon_rgb")
    source.should contain("garnetIndirect(input)")
    preview = SD::MaterialGraphCompiler.compile_output(graph, "band", "out")
    preview.slang.should contain("garnetLight(0,")
    preview.slang.should_not contain("n_toon")
    graph.apply_json([JSON.parse(%({"op":"disconnect","to":["out","diffuse_light"]}))])
    SD::MaterialGraphCompiler.compile(graph).slang.should contain("physicalLight(")
  end

  it "validates only active light loops and rejects vertex and canvas dependencies" do
    graph = SD::MaterialGraphDocument.blank("unlit")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"sum_lights","id":"a"},
       {"op":"add_node","type":"quality_branch","id":"quality","inputs":{"tier":"low"}},
       {"op":"connect","from":["a","rgb"],"to":["quality","high"]},
       {"op":"add_node","type":"sum_lights","id":"b"},
       {"op":"connect","from":["quality","out"],"to":["b","response"]},
       {"op":"connect","from":["b","rgb"],"to":["out","color"]}]
      JSON
    compile = -> { SD::MaterialGraphCompiler.compile(graph) }
    compile.call.ok?.should be_true
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"quality","port":"tier","value":"high"}))])
    compile.call.diagnostics.any? { |issue| issue.code == "nested_lights" && issue.node_id == "b" }.should be_true
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"indirect_light","id":"ambient"},
       {"op":"connect","from":["ambient","rgb"],"to":["out","world_offset"]}]
      JSON
    compile.call.diagnostics.any? { |issue| issue.code == "vertex_stage" && issue.node_id == "ambient" }.should be_true
    graph = SD::MaterialGraphDocument.blank("post")
    graph.apply_json([JSON.parse(%({"op":"add_node","type":"scene_light","id":"key"}))])
    compile.call.diagnostics.any? { |issue| issue.code == "lighting_domain" }.should be_true
  end
end

{% if flag?(:material_native) %}
  describe "Compiled custom lighting" do
    it "shares a light chain between the first light and the full loop on a displaced mesh" do
      graph = SD::MaterialGraphDocument.blank("unlit")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"add_node","type":"scene_light","id":"light"},
         {"op":"add_node","type":"sum_lights","id":"total"},
         {"op":"add_node","type":"indirect_light","id":"bounce"},
         {"op":"add_node","type":"blend_screen","id":"mix"},
         {"op":"connect","from":["light","ndotl"],"to":["total","response"]},
         {"op":"connect","from":["light","visibility"],"to":["out","alpha"]},
         {"op":"connect","from":["total","rgb"],"to":["mix","base"]},
         {"op":"connect","from":["bounce","rgb"],"to":["mix","blend"]},
         {"op":"connect","from":["mix","out"],"to":["out","color"]},
         {"op":"set_input","node":"out","port":"world_offset","value":[0,1,0]}]
        JSON
      result = SD::MaterialGraphCompiler.compile(graph, id: "light_mix")
      result.slang.should contain("garnetLight(0,")
      result.slang.should contain("garnetLight(mgIndex,")
      registry = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, registry, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
    end
  end
{% end %}

private def precision_graph(domain = "unlit")
  graph = SD::MaterialGraphDocument.blank(domain)
  graph.apply_json(JSON.parse(<<-JSON).as_a)
    [{"op":"add_node","type":"add","id":"sum","inputs":{"a":1.0,"b":0.00025}},
     {"op":"expose_parameter","node":"sum","port":"b","name":"delta"},
     {"op":"add_node","type":"sub","id":"diff","inputs":{"b":1.0,"precision":"full"}},
     {"op":"connect","from":["sum","out"],"to":["diff","a"]},
     {"op":"connect","from":["diff","out"],"to":["out","color"]}]
    JSON
  graph
end

describe "Material arithmetic precision" do
  it "resolves graph, tier and node precision without changing the instance layout" do
    graph = precision_graph("sprite")
    before = SD::MaterialGraphCompiler.compile(graph)
    before.slang.should_not contain("MGHalf")
    graph.apply_json([JSON.parse(%({"op":"set_domain","precision":"tier","quality_mode":"both","preview_quality":"low"}))])
    graph = SD::MaterialGraphDocument.new(graph.to_json)
    low = SD::MaterialGraphCompiler.compile(graph)
    high = low.alternate || fail "Missing high quality"
    low.slang.should contain("MGHalf(parameters.delta)")
    low.slang.should contain("float n_diff_out = (n_sum_out - ")
    low.canvas_slang.to_s.should contain("MGHalf(parameters.delta)")
    low.uniforms.should eq(before.uniforms)
    high.slang.should eq(before.slang)
    SD::MaterialGraphCompiler.compile_output(graph, "diff", "out").slang.should contain("MGHalf(parameters.delta)")
    JSON.parse(low.stats.to_json)["half_nodes"].as_i.should eq(1)
    graph.apply_json([JSON.parse(%({"op":"set_input","node":"sum","port":"precision","value":"full"}))])
    full = SD::MaterialGraphCompiler.compile(graph)
    full.slang.should eq(before.slang)
    SD::MaterialProgram.source_key(full).should_not eq(SD::MaterialProgram.source_key(low))
    graph.undo.should be_true
    SD::MaterialGraphCompiler.compile(graph).slang.should eq(low.slang)
  end

  it "applies the same precision to a calculation used by both shader stages" do
    graph = precision_graph
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","precision":"half"},
       {"op":"connect","from":["sum","out"],"to":["out","world_offset"]}]
      JSON
    result = SD::MaterialGraphCompiler.compile(graph)
    result.ok?.should be_true
    result.stats.half_nodes.should eq(1)
    result.slang.scan("MGHalf(parameters.delta)").size.should eq(2)
    result.slang.should contain("float3 offset = float3(n_sum_out")
  end

  it "rejects unknown precision modes and ignores disconnected quality branches" do
    graph = precision_graph
    expect_raises(SD::Error, /precision/) do
      graph.apply_json([JSON.parse(%({"op":"set_domain","precision":"auto_magic"}))])
    end
    expect_raises(SD::Error, /precision/) do
      graph.apply_json([JSON.parse(%({"op":"set_input","node":"sum","port":"precision","value":true}))])
    end
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_input","node":"sum","port":"precision","value":"half"},
       {"op":"add_node","type":"quality_branch","id":"tier"},
       {"op":"connect","from":["diff","out"],"to":["tier","low"]},
       {"op":"connect","from":["tier","out"],"to":["out","color"]}]
      JSON
    SD::MaterialGraphCompiler.compile(graph).slang.should_not contain("MGHalf")
    graph.apply_json([JSON.parse(%({"op":"set_domain","quality_mode":"low"}))])
    SD::MaterialGraphCompiler.compile(graph).slang.should contain("MGHalf(parameters.delta)")
  end
end

{% if flag?(:material_native) %}
  describe "Native material precision" do
    it "keeps full-width uniforms and emits reduced arithmetic only on supported targets" do
      graph = precision_graph
      graph.apply_json([JSON.parse(%({"op":"set_domain","precision":"half"}))])
      result = SD::MaterialGraphCompiler.compile(graph, id: "mixed_math")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      stage = player.material_programs[schema][0]
      stage.metal.should contain("half(")
      stage.metal_ios.should contain("half(")
      stage.hlsl.should contain("min16float")
      stage.glsl.should_not contain("float16_t")
      stage.essl.should_not contain("float16_t")
      result.stats.uniform_bytes.should eq(16)
    end
  end
{% end %}

describe SD::MaterialGraphPreview do
  it "preserves varying inputs through a deep graph in both thumbnails and the material preview" do
    doc = SD::MaterialGraphDocument.blank
    operations = [JSON.parse(%({"op":"add_node","id":"clock","type":"time"}))]
    previous = ["clock", "time"]
    256.times do |i|
      id = "step#{i}"
      operations << JSON.parse({op: "add_node", type: "add", id: id, inputs: {b: 0.001}}.to_json)
      operations << JSON.parse({op: "connect", from: previous, to: [id, "a"]}.to_json)
      previous = [id, "out"]
    end
    operations << JSON.parse({op: "connect", from: previous, to: ["out", "roughness"]}.to_json)
    doc.apply_json(operations)
    {0.0, 0.25}.each do |time|
      value = (time + 0.256).to_f32
      pixel = SD::MaterialGraphPreview.render_node(doc, previous.first, size: 2, time: time)
      pixel.bytes[0].should eq((Garnet::Color.linear_to_srgb(value) * 255).round.to_u8)
      material = SD::MaterialGraphPreview.preview_material(doc, time: time)
      material.physical.should_not(be_nil).roughness.should be_close(value, 0.00001)
    end
  end

  it "keeps every UV sample through 1024 operations and a shared function boundary" do
    doc = SD::MaterialGraphDocument.blank
    ops = [JSON.parse(%({"op":"add_node","id":"coords","type":"uv_coords"}))]
    previous = ["coords", "uv"]
    1024.times do |i|
      id = "flip#{i}"
      ops << JSON.parse({op: "add_node", type: "one_minus", id: id}.to_json)
      ops << JSON.parse({op: "connect", from: previous, to: [id, "x"]}.to_json)
      previous = [id, "out"]
    end
    ops << JSON.parse(%({"op":"add_node","id":"pass","type":"function_call","inputs":{"function":"identity"}}))
    ops << JSON.parse({op: "connect", from: previous, to: ["pass", "in_0"]}.to_json)
    ops << JSON.parse(%({"op":"add_node","id":"product","type":"mul"}))
    {"a", "b"}.each do |port|
      ops << JSON.parse({op: "connect", from: ["pass", "out_0"], to: ["product", port]}.to_json)
    end
    doc.apply_json(ops)
    functions = {"identity" => SD::MaterialFunctionDocument.blank}
    image = SD::MaterialGraphPreview.render_node(doc, "product", functions: functions, size: 4)
    16.times do |i|
      u = (i % 4 + 0.5_f32) / 4
      image.bytes[4 * i].should eq((Garnet::Color.linear_to_srgb(u * u) * 255).round.to_u8)
    end
  end

  it "ignores inactive wires and terminates on cycles loaded directly from disk" do
    doc = SD::MaterialGraphDocument.new(<<-JSON)
      {"nodes":{"loop":{"type":"add","inputs":{"b":0.5}},
                "switch":{"type":"static_switch","inputs":{"default":false,"false_val":[0.25,0.25,0.25,1]}}},
       "edges":[{"from":["loop","out"],"to":["loop","a"]},
                {"from":["loop","out"],"to":["switch","true_val"]}]}
      JSON
    SD::MaterialGraphPreview.render_node(doc, "loop", size: 2).bytes[0].should eq(0)
    SD::MaterialGraphPreview.render_node(doc, "switch", size: 2).bytes[0].should eq(137)
  end
end

describe "Material channel inspection" do
  it "uses base texture color and opacity in lit and channel views" do
    texture = G::Texture.new(G::Image.new(2, 1, Bytes[128, 0, 0, 255, 0, 255, 0, 0]))
    tint = Garnet::Color.new(1_f32, 0.5_f32, 0.5_f32, 0.75_f32)
    mat = G::Material3D.new(tint, texture, alpha: G::Alpha3D::Cutout, unlit: true)
    draw = ->(view : Symbol) { SD::MaterialAssets.preview(mat, shape: :quad, size: 32, debug_view: view, pitch: 0_f32, yaw: 0_f32).bytes }
    [:lit, :albedo, :roughness, :normals].each do |view|
      image = draw.call(view)
      image[4 * (16 * 32 + 22) + 3].should eq(0)
      image[4 * (16 * 32 + 9) + 3].should eq(255)
      image[4 * (16 * 32 + 9), 3].should eq(Bytes[128, 0, 0]) if view.in?(:lit, :albedo)
    end
  end

  it "applies the atlas region and combines texture and tint alpha once" do
    texture = G::Texture.new(G::Image.new(2, 1, Bytes[0, 255, 0, 255, 255, 0, 0, 128]))
    mat = G::Material3D.new(Garnet::Color.new(0.5_f32, 1_f32, 1_f32, 0.5_f32),
      region: G::TextureRegion.new(texture, x: 1, width: 1), alpha: G::Alpha3D::Blend, unlit: true)
    image = SD::MaterialAssets.preview(mat, shape: :quad, size: 31, pitch: 0_f32, yaw: 0_f32)
    image.bytes[4 * (15 * 31 + 15), 4].should eq(Bytes[188, 0, 0, 64])
  end

  it "respects map clamp, mirror, repeat and nearest filtering at tile boundaries" do
    plane = G::Mesh3D::PLANE
    texture = G::Texture.new(G::Image.new(2, 1, Bytes[0, 0, 0, 255, 255, 0, 0, 255], color_space: G::ColorSpace::Linear))
    sample = ->(wrap : G::Wrap3D, u : Float32) {
      mesh = G::Mesh3D.new(plane.positions, plane.indices, G::Stream(Float32).new([u, 0.5_f32] * 4))
      map = G::MaterialMap3D.new(texture, G::Sampler3D.new(G::Filter::Nearest, wrap))
      mat = G::Material3D.new(physical: G::PhysicalMaterial3D.new(occlusion_map: map))
      SD::MaterialAssets.preview(mat, mesh: mesh, size: 32, pitch: 0_f32, yaw: 0_f32, debug_view: :occlusion).bytes[4 * (16 * 32 + 16)]
    }
    sample.call(G::Wrap3D::Clamp, 1.125_f32).should eq(255)
    sample.call(G::Wrap3D::Mirror, 1.125_f32).should eq(255)
    sample.call(G::Wrap3D::Mirror, 2.125_f32).should eq(0)
    sample.call(G::Wrap3D::Repeat, 1.125_f32).should eq(0)
  end

  it "combines maps from independent UV sets in the lit view with primary fallback" do
    plane = G::Mesh3D::PLANE
    left = G::Stream(Float32).new([0.25_f32, 0.5_f32] * 4)
    right = G::Stream(Float32).new([0.75_f32, 0.5_f32] * 4)
    mesh = G::Mesh3D.new(plane.positions, plane.indices, left, extra_uvs: [right])
    texture = G::Texture.new(G::Image.new(2, 1, Bytes[0, 128, 0, 255, 255, 0, 255, 255], color_space: G::ColorSpace::Linear))
    data = G::MaterialMap3D.new(texture, uv_set: 3)
    emission = Garnet::Color.new(0.1_f32, 0.1_f32, 0.1_f32)
    maps = G::PhysicalMaterial3D.new(1, 1, emission, metallic_roughness_map: data, occlusion_map: data,
      emissive_map: G::MaterialMap3D.new(texture, uv_set: 1))
    mapped = G::Material3D.new(texture: texture, uv_set: 1, physical: maps)
    flat = G::Material3D.new(Garnet::Color.new(1_f32, 0_f32, 1_f32), physical: G::PhysicalMaterial3D.new(
      0, 128_f32 / 255, Garnet::Color.new(0.1_f32, 0_f32, 0.1_f32), occlusion_map: data))
    draw = ->(mat : G::Material3D) { SD::MaterialAssets.preview(mat, mesh: mesh, size: 32, pitch: 0_f32, yaw: 0_f32).bytes[4 * (16 * 32 + 16), 3] }
    draw.call(mapped).should eq(draw.call(flat))
    draw.call(mapped).should_not eq(draw.call(G::Material3D.new(flat.tint, physical: G::PhysicalMaterial3D.new(
      0, 128_f32 / 255, Garnet::Color.new(0.1_f32, 0_f32, 0.1_f32)))))
  end

  it "maps normals through UV gradients or authored tangent handedness" do
    quad = SD::MaterialAssets.preview_mesh(:quad)
    texture = G::Texture.new(G::Image.new(1, 1, Bytes[128, 255, 128, 255], color_space: G::ColorSpace::Linear))
    tangents = G::Stream(Float32).new([1_f32, 0_f32, 0_f32, -1_f32] * 4)
    flipped = G::Mesh3D.new(quad.positions, quad.indices, quad.uvs, quad.normals, tangents: tangents)
    degenerate = G::Mesh3D.new(quad.positions, quad.indices, G::Stream(Float32).new([0_f32] * 8), quad.normals)
    draw = ->(mesh : G::Mesh3D, scale : Float32, view : Symbol) {
      phys = G::PhysicalMaterial3D.new(normal_map: G::MaterialMap3D.new(texture), normal_scale: scale)
      SD::MaterialAssets.preview(G::Material3D.new(physical: phys), mesh: mesh, debug_view: view, size: 32, pitch: 0_f32, yaw: 0_f32).bytes[4 * (16 * 32 + 16), 3]
    }
    draw.call(quad, 1_f32, :normals)[1].should eq(255)
    draw.call(flipped, 1_f32, :normals)[1].should eq(0)
    draw.call(quad, 0_f32, :normals).should eq(Bytes[188, 188, 255])
    draw.call(degenerate, 1_f32, :normals).should eq(Bytes[188, 188, 255])
    draw.call(quad, 1_f32, :lit).should_not eq(draw.call(flipped, 1_f32, :lit))
  end

  it "decodes packed data once and samples the UV set selected by each map" do
    plane = G::Mesh3D::PLANE
    coords = G::Stream(Float32).new([1.25_f32, -0.25_f32] * 4)
    mesh = G::Mesh3D.new(plane.positions, plane.indices, plane.uvs, extra_uvs: [coords])
    pixels = Bytes[0, 128, 255, 255, 255, 0, 0, 255]
    sampler = G::Sampler3D.new(wrap_u: G::Wrap3D::Repeat)
    map = G::MaterialMap3D.new(G::Texture.new(G::Image.new(2, 1, pixels, color_space: G::ColorSpace::Linear)), sampler, uv_set: 1)
    physical = G::PhysicalMaterial3D.new(0.5, 0.5, Garnet::Color::WHITE,
      metallic_roughness_map: map, occlusion_map: map, occlusion_strength: 0.5, emissive_map: map)
    material = G::Material3D.new(physical: physical)
    center = ->(view : Symbol) { SD::MaterialAssets.preview(material, mesh: mesh, size: 32, debug_view: view, pitch: 0_f32, yaw: 0_f32).bytes[4 * (16 * 32 + 16), 3] }
    center.call(:roughness).should eq(Bytes[137, 137, 137])
    center.call(:metallic).should eq(Bytes[188, 188, 188])
    center.call(:occlusion).should eq(Bytes[188, 188, 188])
    center.call(:emission).should eq(Bytes[0, 188, 255])
  end

  it "only exposes channels available in each mesh domain" do
    %w[surface unlit sprite post terrain_layer decal].each do |domain|
      graph = SD::MaterialGraphDocument.blank(domain)
      SD::MaterialAssets::DEBUG_VIEWS.each do |view|
        next if view.in?(:lit, :complexity)
        if SD::MaterialGraphCompiler.debug_channel?(domain, view)
          result = SD::MaterialGraphCompiler.compile_debug(graph, view)
          result.ok?.should be_true
          result.canvas_slang.should be_nil
        else
          expect_raises(ArgumentError) { SD::MaterialGraphCompiler.compile_debug(graph, view) }
        end
      end
    end
  end

  it "renders graph occlusion and emission in software previews" do
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_input","node":"out","port":"ao","value":0.25},
       {"op":"set_input","node":"out","port":"emission","value":[0,1,0]}]
      JSON
    material = SD::MaterialGraphPreview.preview_material(graph)
    center = ->(view : Symbol) { SD::MaterialAssets.preview(material, size: 32, debug_view: view).bytes[4 * (16 * 32 + 16), 3] }
    center.call(:occlusion).should eq(Bytes[137, 137, 137])
    center.call(:emission).should eq(Bytes[0, 255, 0])
  end

  it "keeps graph inputs, vertex position and alpha coverage without lighting or fog" do
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","blend":"cutout"},
       {"op":"set_input","node":"out","port":"fog","value":1.0},
       {"op":"set_input","node":"out","port":"world_offset","value":[0.1,0,0]},
       {"op":"expose_parameter","node":"out","port":"roughness","name":"smooth"}]
      JSON
    before = graph.to_json
    normal = SD::MaterialGraphCompiler.compile(graph)
    result = SD::MaterialGraphCompiler.compile_debug(graph, :roughness)
    result.ok?.should be_true
    result.vertex_entry.should_not be_nil
    result.uniforms.should eq(normal.uniforms)
    result.slang.should contain("parameters.smooth")
    result.slang.should contain("float3(roughness)")
    result.slang.should contain("alpha < draw.material.y")
    result.slang.should_not contain("garnetFog(")
    result.slang.should_not contain("physicalLight(")
    graph.to_json.should eq(before)
    SD::MaterialGraphCompiler.compile(graph).slang.should eq(normal.slang)
  end
end

describe "Software graph surfaces" do
  it "applies layer visibility, rank and renamed bindings to a private graph" do
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","instance_layers":true},
       {"op":"expose_parameter","node":"out","port":"roughness","name":"grain","default":0.4},
       {"op":"rename_parameter","name":"grain","to":"finish"},
       {"op":"add_layer","id":"a"},
       {"op":"add_layer","id":"b"},
       {"op":"set_input","node":"a","port":"base_color_b","value":[1,0,0]},
       {"op":"set_input","node":"b","port":"base_color_b","value":[0,1,0]},
       {"op":"set_input","node":"a","port":"mask","value":1},
       {"op":"set_input","node":"b","port":"mask","value":1}]
      JSON
    before = graph.to_json
    values = SD::Registry::Values.new
    read = -> { SD::MaterialGraphPreview::Surface.new(graph, :lit, values: values).sample(0.5, 0.5) }
    read.call.color.green.should eq(1_f32)
    values["mgLayerOrder_a"] = JSON::Any.new(2.0)
    read.call.color.red.should eq(1_f32)
    values["mgLayerEnabled_a"] = JSON::Any.new(false)
    read.call.color.green.should eq(1_f32)
    values["mgLayerEnabled_b"] = JSON::Any.new(false)
    values["grain"] = JSON::Any.new(0.8)
    read.call.roughness.should eq(0.8_f32)
    graph.to_json.should eq(before)
  end

  it "samples graph channels at mesh UVs and discards masked pixels" do
    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"add_node","type":"uv_coords","id":"coords"},
       {"op":"add_node","type":"split_vec","id":"channels"},
       {"op":"connect","from":["coords","uv"],"to":["channels","in"]},
       {"op":"connect","from":["channels","x"],"to":["out","roughness"]},
       {"op":"connect","from":["channels","x"],"to":["out","alpha"]}]
      JSON
    surface = SD::MaterialGraphPreview::Surface.new(graph, :roughness)
    draw = ->(material : G::Material3D) do
      SD::MaterialAssets.preview(material, surface: surface, debug_view: :roughness, shape: :quad,
        size: 32, yaw: 0_f32, pitch: 0_f32).bytes
    end
    left = (16 * 32 + 9) * 4
    right = (16 * 32 + 22) * 4
    opaque = draw.call(G::Material3D.new)
    opaque[left].should be_close(137, 1)
    opaque[right].should be_close(225, 1)
    opaque[left + 3].should eq(255)
    masked = draw.call(G::Material3D.new(alpha: :cutout, cutoff: 0.5))
    masked[left + 3].should eq(0)
    masked[right + 3].should eq(255)
    surface.prepare(1024)
    surface.sample(0.25, 0.5).roughness.should be_close(0.25, 0.004)
    surface.sample(0.75, 0.5).roughness.should be_close(0.75, 0.004)
    surface.sample(1.25, 0.5).roughness.should eq(1_f32)
    surface.prepare(32)
    surface.sample(0.25, 0.5).roughness.should eq(0.25_f32)
  end
end

describe "Packed material textures" do
  it "isolates array cells, blends adjacent volume slices and follows Garnet's cube face order" do
    image = G::Image.new(3, 2, Bytes[
      255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
      255, 255, 0, 255, 255, 0, 255, 255, 0, 255, 255, 255,
    ])
    cache = SD::MaterialGraphPreview::TextureCache.new(->(id : String) { G::Texture.new(image) if id == "atlas" })
    doc = SD::MaterialGraphDocument.blank("unlit")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","id":"bank","type":"texture_param","inputs":{"texture":"atlas"}},
        {"op":"add_node","id":"sheet","type":"array_sample","inputs":{"columns":3,"rows":2,"index":4}},
        {"op":"connect","from":["bank","texture"],"to":["sheet","texture"]},
        {"op":"add_node","id":"cloud","type":"volume_sample","inputs":{"texture":"atlas","columns":3,"rows":2,"uvw":[1,0,0.5]}},
        {"op":"add_node","id":"sky","type":"cube_sample","inputs":{"texture":"atlas"}}
      ]
      JSON
    render = ->(id : String) { SD::MaterialGraphPreview.render_node(doc, id, size: 2, textures: cache).bytes[0, 3] }
    render.call("sheet").should eq(Bytes[255, 0, 255])
    doc.apply_json([JSON.parse(%({"op":"set_input","node":"sheet","port":"index","value":100}))])
    render.call("sheet").should eq(Bytes[0, 255, 255])
    render.call("cloud").should eq(Bytes[188, 188, 188])
    directions = [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0], [0, 0, 1], [0, 0, -1]]
    directions.each_with_index do |dir, i|
      doc.apply_json([JSON.parse({op: "set_input", node: "sky", port: "direction", value: dir}.to_json)])
      render.call("sky").should eq(image.bytes[i*4, 3])
    end
  end

  it "rejects an unbound atlas even behind a texture wire" do
    doc = SD::MaterialGraphDocument.blank("sprite")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","id":"bank","type":"texture_param"},
        {"op":"add_node","id":"sheet","type":"array_sample"},
        {"op":"connect","from":["bank","texture"],"to":["sheet","texture"]},
        {"op":"connect","from":["sheet","rgb"],"to":["out","color"]}
      ]
      JSON
    result = SD::MaterialGraphCompiler.compile(doc)
    result.diagnostics.any? { |diagnostic| diagnostic.code == "missing_atlas" && diagnostic.node_id == "sheet" }.should be_true
  end

  it "separates displacement fetches from the fragment texture bandwidth model" do
    doc = SD::MaterialGraphDocument.blank("terrain_layer")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","id":"cloud","type":"volume_sample","inputs":{"texture":"atlas","columns":3,"rows":2}},
        {"op":"connect","from":["cloud","r"],"to":["out","height"]},
        {"op":"connect","from":["cloud","rgb"],"to":["out","base_color"]}
      ]
      JSON
    result = SD::MaterialGraphCompiler.compile(doc, id: "cliffs")
    fail result.diagnostics.to_json unless result.ok?
    stats = JSON.parse(result.to_json)["stats"]
    stats["vertex_samples"].as_i.should eq(2)
    stats["fragment_samples"].as_i.should eq(2)
    stats["rgba8_bytes_per_fragment"].as_i.should eq(8)
    {% if flag?(:material_native) %}
      Garnet::Editor::MaterialBuild.compile(result, SD::Registry.new, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      report = JSON.parse(result.to_json)["target_bytes"]["surface:vertex"]
      %w[vulkan metal ios hlsl glsl essl].each { |key| report[key].as_i.should be > 0 }
    {% end %}
  end

  it "builds all three samplers with one shared binding and charges both volume reads" do
    doc = SD::MaterialGraphDocument.blank("sprite")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op":"add_node","id":"bank","type":"texture_param","inputs":{"texture":"atlas"}},
        {"op":"add_node","id":"sheet","type":"array_sample"},
        {"op":"add_node","id":"cloud","type":"volume_sample"},
        {"op":"add_node","id":"sky","type":"cube_sample"},
        {"op":"connect","from":["bank","texture"],"to":["sheet","texture"]},
        {"op":"connect","from":["bank","texture"],"to":["cloud","texture"]},
        {"op":"connect","from":["bank","texture"],"to":["sky","texture"]},
        {"op":"add_node","id":"combine","type":"make_vec3"},
        {"op":"connect","from":["sheet","r"],"to":["combine","x"]},
        {"op":"connect","from":["cloud","g"],"to":["combine","y"]},
        {"op":"connect","from":["sky","b"],"to":["combine","z"]},
        {"op":"connect","from":["combine","out"],"to":["out","color"]}
      ]
      JSON
    result = SD::MaterialGraphCompiler.compile(doc, id: "packed")
    fail result.diagnostics.to_json unless result.ok?
    result.textures.map(&.default_asset).should eq(["atlas"])
    result.stats.texture_samples.should eq(4)
    result.canvas_slang.should_not be_nil
    {% if flag?(:material_native) %}
      Garnet::Editor::MaterialBuild.compile(result, SD::Registry.new, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      result.compiled_stages.size.should eq(2)
    {% end %}
  end
end

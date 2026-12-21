require "spec"
require "../src/garnet-scene-data/editor/workspace"

private alias Links = Garnet::Editor::UIComponentLinks
private alias ScreenDoc = Garnet::Editor::UIDocument

private def card_source
  JSON.parse(<<-JSON)
    {"schema":"garnet-ui-v1","root":{"type":"instance","id":"sample","component":"card","overrides":{"title":{"text":"Test"}}},
     "components":{"card":{"root":{"id":"panel","type":"column","children":[
       {"id":"title","type":"label","text":"Guest"},
       {"id":"body","type":"column","slot":true},
       {"id":"icon","type":"instance","component":"badge"}]},
       "inputs":{"name":{"type":"string","targets":[{"id":"title","field":"text"}]}},
       "variants":{"special":{"title":{"text":"Special"}}}},
       "badge":{"root":{"id":"stamp","type":"label","text":"A"}},
       "unused":{"root":{"id":"other","type":"button"}}}}
    JSON
end

private def card_target
  JSON.parse(<<-JSON)
    {"schema":"garnet-ui-v1","root":{"type":"column","id":"party","children":[
      {"type":"instance","id":"first","component":"card","overrides":{"title":{"text":"Nerea"}},
       "slots":{"body":[{"id":"portrait","type":"label","text":"Portrait"}]}},
      {"type":"instance","id":"second","component":"card","variant":"special"}]}}
    JSON
end

private def rename_card_layer(data, from, to)
  op = JSON.parse({op: "update_node", id: from, values: {id: to}}.to_json)
  Links.new(data).edit("card", [op])
end

describe Garnet::Editor::UIComponentLinks do
  it "renames source targets, variants and local overrides as a single undoable edit" do
    source = card_source
    doc = ScreenDoc.new("ui", source)
    edited = doc.tree
    rename_card_layer(edited, "title", "caption")
    doc.apply_json([JSON.parse({op: "replace_document", value: edited}.to_json)])
    edited["root"]["overrides"]["caption"]["text"].should eq("Test")
    edited["components"]["card"]["inputs"]["name"]["targets"][0]["id"].should eq("caption")
    edited["components"]["card"]["variants"]["special"]["caption"]["text"].should eq("Special")
    doc.undo
    doc.tree.should eq(source)
  end

  it "imports nested dependencies and retains instance customizations across saved source renames" do
    source = card_source
    target = card_target
    Links.new(target).pull("ui.library", source, "card")
    target["components"].as_h.keys.sort!.should eq(%w[badge card])
    target = JSON.parse(ScreenDoc.new("ui", target).to_json)
    rename_card_layer(source, "title", "caption")
    rename_card_layer(source, "caption", "heading")
    rename_card_layer(source, "body", "content")
    source["components"]["badge"]["root"].as_h["text"] = JSON::Any.new("B")
    Links.new(target).pull("ui.library", source, "card")
    resolved = Garnet::UI::Declarative::Templates.new(target).resolve(target["root"])
    first = resolved["children"][0]["children"]
    first[0]["text"].should eq("Nerea")
    first[1]["children"][0]["text"].should eq("Portrait")
    first[2]["text"].should eq("B")
    resolved["children"][1]["children"][0]["text"].should eq("Special")
    target["root"]["children"][0]["overrides"]?.try(&.["title"]?).should be_nil
    ScreenDoc.new("ui", target).validate
  end

  it "rejects a removed slot, a name collision, recursive imports and edited snapshots" do
    source = card_source
    target = card_target
    Links.new(target).pull("ui.library", source, "card")
    lost = source.clone
    lost["components"]["card"]["root"]["children"].as_a.delete_at(1)
    expect_raises(ArgumentError, /body/) { Links.new(target.clone).pull("ui.library", lost, "card") }
    expect_raises(ArgumentError, /badge.*ui.other/) { Links.new(target.clone).pull("ui.other", source, "card") }
    cycle = source.clone
    cycle["components"]["badge"].as_h["root"] = JSON.parse(%({"type":"instance","component":"card","id":"loop"}))
    expect_raises(ArgumentError, /ecursive/) { Links.new(target.clone).pull("ui.library", cycle, "card") }
    target["components"]["badge"]["root"].as_h["text"] = JSON::Any.new("Local")
    expect_raises(ArgumentError, /badge/) { Links.new(target).pull("ui.library", source, "card") }
  end
end

describe Garnet::Editor::UIComponentLinks do
  it "updates nested instance overrides only once even if the library renames a nested target" do
    source = card_source
    icon = source["components"]["card"]["root"]["children"][2]
    icon.as_h["overrides"] = JSON.parse(%({"stamp":{"text":"Star"}}))
    target = card_target
    Links.new(target).pull("ui.library", source, "card")
    op = JSON.parse(%({"op":"update_node","id":"stamp","values":{"id":"symbol"}}))
    Links.new(source).edit("badge", [op])
    Links.new(target).pull("ui.library", source, "card")
    target["components"]["card"]["root"]["children"][2]["overrides"]["symbol"]["text"].should eq("Star")
    Links.new(target).pull("ui.library", source, "card")
  end

  it "tracks dependencies inside slot fills and rejects a stale variant before it becomes invisible" do
    source = card_source
    source["components"].as_h["frame"] = JSON.parse(%({"root":{"type":"column","id":"box","slot":true}}))
    source["components"]["card"]["root"]["children"].as_a[2] = JSON.parse(<<-JSON)
      {"id":"inner","type":"instance","component":"frame","slots":{"box":[
        {"id":"icon","type":"instance","component":"badge"}]}}
      JSON
    target = card_target
    Links.new(target).pull("ui.library", source, "card")
    target["components"]["badge"]["root"]["text"].should eq("A")
    source["components"]["card"]["variants"]["special"].as_h["missing"] = JSON.parse(%({"text":"Bad"}))
    expect_raises(ArgumentError, /missing/) { Links.new(target.clone).pull("ui.library", source, "card") }
  end
end

describe Garnet::Editor::UIScreenDiff do
  it "distinguishes reparenting from removal and names token, binding and override changes" do
    before = JSON.parse(<<-JSON)
      {"root":{"type":"column","id":"screen","children":[
        {"id":"bar","type":"row","children":[{"id":"title","type":"label","bind":"name","style":{"foreground":"accent"}}]},
        {"id":"hero","type":"instance","component":"card","overrides":{"caption":{"text":"Old"}}}]}}
      JSON
    after = before.clone
    nodes = after["root"]["children"].as_a
    title = nodes.first["children"].as_a.pop
    nodes << title
    title.as_h["bind"] = JSON::Any.new("hero.name")
    title["style"].as_h["foreground"] = JSON::Any.new("warning")
    nodes[1]["overrides"]["caption"].as_h["text"] = JSON::Any.new("New")
    changes = Garnet::Editor::UIScreenDiff.new(before, after).changes
    fields = changes.to_h { |change| {change.label, change.detail} }
    fields["Screen · title · parent"].should eq("bar → screen")
    fields["Screen · title · style.foreground"].should eq("accent → warning")
    fields["Screen · title · bind"].should eq("name → hero.name")
    fields["Screen · hero · overrides.caption.text"].should eq("Old → New")
    fields.keys.any?(&.includes?("removed")).should be_false
  end
end

describe Garnet::Editor::UIDocumentType do
  it "publishes component link and stable layer key metadata for tools" do
    schema = Garnet::Editor::UIDocumentType.new("ui").document_schema(Garnet::SceneData::Registry.new)
    schema["properties"]["component_links"]["additionalProperties"]["required"].as_a.map(&.as_s).should eq(%w[source digest])
    schema["definitions"]["component"]["properties"]["layer_keys"]["type"].should eq("object")
  end
end

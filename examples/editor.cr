require "garnet-scene-data"
require "garnet-ui-glfw"
require "garnet-platform-glfw"
require "garnet-renderer-gl"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"

class EditorExample
  alias D = Garnet::SceneData
  alias U = Garnet::UI
  alias L = Garnet::Layout
  alias G = Garnet::Graphics
  alias S = Garnet::Scene

  SIDEBAR = 300_f32
  LIGHT   = Garnet::Color.new(0.72_f32, 0.88_f32, 0.97_f32, 1_f32)
  PANEL   = Garnet::Color.new(0.035_f32, 0.066_f32, 0.104_f32, 1_f32)
  ACTION  = Garnet::Color.new(0.09_f32, 0.17_f32, 0.26_f32, 1_f32)
  ACTIVE  = Garnet::Color.new(0.13_f32, 0.38_f32, 0.43_f32, 1_f32)
  WHITE   = G::TextureRegion.new(G::Drawing.white)

  EXAMPLE = <<-JSON
  {"version":1,"root":{"id":"scene","children":[
    {"id":"beacon","factory":"marker","components":[{"type":"position","version":1,"values":{"x":95,"y":95}}]},
    {"id":"signal","factory":"marker","components":[{"type":"position","version":1,"values":{"x":210,"y":180}}]}
  ]}}
  JSON

  @registry = D::Registry.new
  @document : D::Document
  @owner = Garnet::World.new
  @root : Garnet::Entity
  @tree : Garnet::Entity
  @form : Garnet::Entity
  @status : Garnet::Entity
  @selected : String
  @family : Garnet::Text::FontFamily
  @fields = {} of Tuple(String, String) => Tuple(D::Field, U::TextField)
  @field_entities = {} of Tuple(String, String) => Garnet::Entity
  @next_id = 0
  getter ui : U::Root
  getter apply : Garnet::Entity?
  getter preview : Garnet::Entity
  getter document : D::Document

  def initialize(source : String, @output : String?)
    font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    @family = Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
    @registry.register(D::Schema.new("position", 1, [
      D::Field.new("x", :number, minimum: -250.0, maximum: 400.0),
      D::Field.new("y", :number, minimum: -250.0, maximum: 400.0),
    ]), S::Components::Transform) do |values|
      S::Components::Transform.new(x: values.number("x").to_f32, y: values.number("y").to_f32)
    end
    @registry.factory("marker") do |entity|
      entity << G::Components::Sprite.new(WHITE, width: 56_f32, height: 36_f32,
        anchor_x: 0.5_f32, anchor_y: 0.5_f32, tint: Garnet::Color.new(0.24_f32, 0.70_f32, 0.58_f32, 1_f32))
    end
    @document = D::Document.new(@registry, source)
    @preview = @document.preview.root
    @selected = @document.nodes[1]?.try(&.id) || @document.nodes.first.id

    @root = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 12_f32, gap: 8_f32), background: PANEL))
    @tree = U::Widgets.scroll_view(L::Style.new(height: L::Length.points(112), gap: 4_f32))
    @form = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, gap: 5_f32))
    @status = label("Select an entity to edit", 13_f32)
    @root << label("Scene editor", 24_f32)
    @root << label("Hierarchy", 15_f32)
    @root << @tree
    @root << @form
    @root << @status
    @owner.adopt(@root)
    @owner.adopt(@preview)
    @ui = U::Root.new(@root)
    refresh
  end

  def field(type : String, key : String) : Garnet::Entity
    @field_entities[{type, key}]
  end

  private def refresh
    @tree.children.to_a.each &.kill!
    @form.children.to_a.each &.kill!
    @fields.clear
    @field_entities.clear
    @document.nodes.each do |node|
      @tree << button("#{"  " * node.depth}#{node.id}", active: node.id == @selected) do
        @selected = node.id
        refresh
      end
    end

    @form << label("Properties for #{@selected}", 16_f32)
    @document.component_types(@selected).each do |type|
      @registry.schema(type).fields.each do |schema|
        value = @document.property?(@selected, type, schema.key)
        text = value ? (value.as_s? || value.to_json) : ""
        input = U::TextField.new(text, @family, 15_f32)
        entity = U::Widgets.text_field(input, input_style)
        @fields[{type, schema.key}] = {schema, input}
        @field_entities[{type, schema.key}] = entity
        @form << label("#{type}.#{schema.key}", 13_f32)
        @form << entity
      end
    end
    @apply = button("Apply properties") { apply_fields }
    @form << @apply.not_nil!
    @form << button("Add marker here") { add }
    if @document.nodes.first.id != @selected
      parent = @document.nodes.find { |node| node.id == @selected }.not_nil!.parent || ""
      input = U::TextField.new(parent, @family, 15_f32)
      @form << label("Parent ID", 13_f32)
      @form << U::Widgets.text_field(input, input_style)
      @form << button("Move to parent") do
        replace_preview { |draft| draft.reparent(@selected, input.buffer.text) }
      end
      @form << button("Delete selected") do
        replace_preview { |draft| draft.remove(@selected) }
      end
    end
    if output = @output
      @form << button("Save scene") do
        File.write(output, @document.to_json)
        set_status("Scene saved")
      end
    end
  end

  private def apply_fields
    replace_preview do |draft|
      @fields.each do |(type, key), (schema, input)|
        value = input.buffer.text
        property = case schema.kind
                   when .number?
                     number = value.to_f64? || raise D::Error.new("Enter a number for #{key}")
                     raise D::Error.new("Enter a finite number for #{key}") unless number.finite?
                     JSON::Any.new(number)
                   when .boolean?
                     raise D::Error.new("Enter true or false for #{key}") unless value == "true" || value == "false"
                     JSON::Any.new(value == "true")
                   when .text?, .asset?, .entity?, .enum?
                     JSON::Any.new(value)
                   else
                     # Vectors, colors, rotations, lists, records and actions are edited as JSON.
                     begin
                       JSON.parse(value)
                     rescue JSON::ParseException
                       raise D::Error.new("Enter JSON for #{key}")
                     end
                   end
        draft.set(@selected, type, key, property)
      end
    end
  end

  private def add
    loop do
      @next_id += 1
      break unless @document.nodes.any? { |node| node.id == "marker-#{@next_id}" }
    end
    new_id = "marker-#{@next_id}"
    replace_preview do |draft|
      draft.append(@selected, new_id, factory: "marker")
      draft.add_component(new_id, "position", {"x" => JSON::Any.new(70.0), "y" => JSON::Any.new(70.0)})
    end
  end

  private def replace_preview(&block : D::Draft ->) : Nil
    @document.edit { |draft| yield draft }
    next_root = @document.preview.root
    # Edits at a World boundary patch the attached preview in place; otherwise
    # the document publishes a rebuilt preview to swap in.
    unless next_root.same?(@preview)
      @owner.adopt(next_root)
      @preview.kill!
      @preview = next_root
    end
    @selected = @document.nodes.first.id unless @document.nodes.any? { |node| node.id == @selected }
    refresh
    set_status("Scene updated")
  rescue ex : D::Error | ArgumentError | IO::Error
    set_status(ex.message || "Could not update the scene")
  end

  private def label(text : String, size : Float32) : Garnet::Entity
    U::Widgets.label(U::Label.new(text, @family, size, LIGHT))
  end

  private def set_status(text : String)
    @status << U::Caption.new(U::Label.new(text, @family, 13_f32, LIGHT))
  end

  private def button(text : String, active = false, &block : ->) : Garnet::Entity
    style = U::Style.new(layout: L::Style.new(height: L::Length.points(32), shrink: 0_f32, padding: 6_f32),
      background: active ? ACTIVE : ACTION, clip: true)
    entity = U::Widgets.button(U::Label.new(text, @family, 14_f32, LIGHT), style)
    entity[U::Interactive].state.on(:click) do |event|
      event.defer do
        block.call
      rescue error : IO::Error
        set_status(error.message || "Could not write scene")
      end
    end
    entity
  end

  private def input_style : U::Style
    U::Style.new(layout: L::Style.new(height: L::Length.points(32), shrink: 0_f32, padding: 6_f32), background: ACTION)
  end

  def self.press(router : U::Router, frame : U::Frame, entity : Garnet::Entity)
    x = y = 6_f32
    node = entity
    loop do
      box = frame.box(node)
      x += box.x
      y += box.y
      break unless parent = node.parent
      node = parent
    end
    router.move(x, y)
    router.down
    router.up
  end
end

alias EditorScene = Garnet::Scene
alias EditorGraphics = Garnet::Graphics
alias EditorUI = Garnet::UI

source = ARGV[0]?.try { |path| File.read(path) } || EditorExample::EXAMPLE
editor = EditorExample.new(source, ARGV[1]?)
router = EditorUI::Router.new
scene = EditorScene.new
smoke = ENV["GARNET_EDITOR_SMOKE"]? == "1"
Garnet::Platform::GLFWHost.open(860, 680, "Garnet • Scene editor", visible: !smoke) do |host|
  renderer = Garnet::OpenGL::Renderer.new
  input = EditorUI::GLFWInput.new(host.window, router)
  begin
    frames = 0
    until host.closed?
      host.poll_events
      input.poll_gamepad(GLFW::Joystick.new(0))
      break if host.closed?
      width, height = host.framebuffer_size
      w, h = host.window.size
      next unless width > 0 && height > 0 && w > 0 && h > 0
      sidebar = {EditorExample::SIDEBAR, w.to_f32}.min
      frame = editor.ui.layout(sidebar, h.to_f32)
      preview = scene.extract(editor.preview, Garnet::Math::Mat4.identity.translate(sidebar + 24_f32, 36_f32))
      drawing = EditorGraphics::Drawing.record do |canvas|
        canvas.scale(width.to_f32 / w, height.to_f32 / h)
        canvas.draw(preview)
        canvas.draw(frame.drawing)
      end
      output = renderer.render(drawing, EditorGraphics::RenderTarget.new(width, height))
      renderer.present(output, width, height)
      host.swap_buffers
      router.present(frame)
      renderer.collect
      frames += 1
      if smoke && frames == 1
        EditorExample.press(router, frame, editor.field("position", "x"))
        router.text_command(:select_all)
        raise "Editor did not focus data property" unless router.text_input("170")
        EditorExample.press(router, frame, editor.apply.not_nil!)
      elsif smoke
        entity = editor.document.preview["beacon"]
        raise "World preview did not receive edit" unless entity[EditorScene::Components::Transform].x == 170_f32
        raise "Document did not receive edit" unless editor.document.property?("beacon", "position", "x").try(&.as_f?) == 170.0
        puts "Presented editor preview after updating beacon.position.x to 170"
        break
      end
    end
  ensure
    input.close
    renderer.close
    router.close
    editor.ui.close
  end
end

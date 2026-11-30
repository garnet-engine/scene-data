require "garnet-ui-glfw"
require "garnet-platform-glfw"
require "garnet-renderer-gl"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./inspector_plugin"

class BindingsEditor
  alias U = Garnet::UI
  alias L = Garnet::Layout
  alias D = Garnet::SceneData
  alias G = Garnet::Graphics
  alias E = Garnet::Editor

  FIELD_WIDTH  = "width"
  GATE_TYPE    = "example.gate"
  ACTION_TYPE  = "garnet.ui.actions"
  ACTION_FIELD = "on_click"
  COLOR        = Garnet::Color.new(0.16_f32, 0.23_f32, 0.33_f32, 1_f32)

  getter document : D::Document, view : U::Root
  getter stock : Garnet::Entity?, custom : Garnet::Entity?, undo_button : Garnet::Entity?
  getter field : U::TextField?
  @controls : Garnet::Entity
  @status : Garnet::Entity
  @world = Garnet::World.new
  @extensions = E::Extensions.new
  @selected = "west"
  @inspector_revision : UInt64?
  @playing = true

  def initialize(@registry : D::Registry, source : String, @family : Garnet::Text::FontFamily, @output : String?)
    @document = D::Document.new(@registry, source)
    GateInspectorPlugin.register(@extensions, @family)
    @controls = U::Widgets.scroll_view(L::Style.new(width: L::Length.points(340), padding: 14_f32, gap: 8_f32, shrink: 0_f32))
    @status = label("Select a scene instance to edit")
    stage = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row),
      background: Garnet::Color.new(0.055_f32, 0.077_f32, 0.11_f32, 1_f32)))
    stage << @controls
    stage << @document.preview.root
    @world.adopt(stage)
    @view = U::Root.new(stage)
  end

  def frame(width : Float32, height : Float32) : U::Frame
    refresh_inspector unless @inspector_revision == @document.revision
    GateProject.refresh(@world)
    @view.layout(width, height)
  end

  def save(path : String) : Nil
    temp = File.tempfile(".garnet-scene-", ".json", dir: File.dirname(File.expand_path(path)))
    begin
      text = JSON.parse(@document.to_json).to_pretty_json
      temp.puts(text)
      temp.close
      File.rename(temp.path, path)
    ensure
      temp.close unless temp.closed?
      File.delete?(temp.path)
    end
  end

  private def refresh_inspector : Nil
    @inspector_revision = @document.revision
    @controls.children.to_a.each &.kill!
    @status = label("#{@selected.capitalize} instance")
    @controls << @status
    %w(west east).each do |id|
      @controls << button("Select #{id.capitalize}") do
        @selected = id
        @inspector_revision = nil
      end
    end
    @controls << button(@playing ? "Pause scene input" : "Enable scene input") do
      @playing = !@playing
      root = @document.preview.root
      root << root[U::Style].with_enabled(@playing)
      @inspector_revision = nil
    end

    property = E::Property.new(@document, "#{@selected}/gate", GATE_TYPE, FIELD_WIDTH,
      instance: @selected, source_node: "gate")
    @controls << label("Gate width")
    @controls << stock_number(property)
    custom = @extensions.control(property) do |value|
      edit { property.submit(value) }
    end
    if custom
      @custom = custom
      @controls << custom
    end
    @controls << button("Use inherited width") do
      @document.edit_live(expected_revision: property.revision) do |draft|
        draft.reset_override(@selected, "gate", GATE_TYPE, FIELD_WIDTH)
      end
    end

    build_action_control
    undo_button = button("Undo") { @document.undo }
    @undo_button = undo_button
    @controls << undo_button
    @controls << button("Redo") { @document.redo }
    if path = @output
      @controls << button("Save scene") do
        save(path)
        @status << U::Caption.new(U::Label.new("Scene saved", @family, 15_f32))
      end
    end
    @extensions.panels(@document).each { |panel| @controls << panel }
    @extensions.commands.each { |command| @controls << button(command) { @extensions.run(command, @document) } }
  end

  private def stock_number(property : E::Property) : Garnet::Entity
    field = U::TextField.new(property.value.try(&.to_json) || "", @family, 15_f32)
    @field = field
    row = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, gap: 6_f32)))
    row << U::Widgets.text_field(field, U::Style.new(layout: L::Style.new(grow: 1_f32, height: L::Length.points(32), padding: 6_f32),
      background: COLOR))
    stock = button("Apply") do
      value = field.buffer.text.to_f64?
      raise D::Error.new("Enter a finite width") unless value && value.finite?
      property.submit(JSON::Any.new(value))
    end
    @stock = stock
    row << stock
    row
  end

  private def build_action_control : Nil
    property = E::Property.new(@document, "#{@selected}/button", ACTION_TYPE, ACTION_FIELD,
      instance: @selected, source_node: "button")
    current = property.value.try(&.as_h?).try(&.["id"]?.try(&.as_s?))
    @controls << label(current ? "On click: #{current}" : "On click: unbound")
    @registry.actions(D::UIActions::CLICK.id).each do |action|
      target = action.fields.find(&.kind.entity?)
      next unless target && (type = target.reference_type)
      @document.nodes.each do |node|
        next unless node.id.starts_with?("#{@selected}/")
        next unless @document.component_types(node.id).any? { |component| @registry.component_type(component) == type }
        local_id = node.id[(@selected.size + 1)..]
        @controls << button("Bind #{action.id} to #{local_id}") do
          arguments = {target.key => JSON::Any.new(local_id)}
          link = D::ActionLink(U::Event).new(action.id, action.version, arguments)
          property.submit(link.to_value)
        end
      end
    end
    @controls << button("Clear click action") { property.submit(JSON::Any.new(nil)) }
  end

  private def label(text : String) : Garnet::Entity
    U::Widgets.label(U::Label.new(text, @family, 15_f32))
  end

  private def button(text : String, &block : ->) : Garnet::Entity
    control = U::Widgets.button(U::Label.new(text, @family, 15_f32),
      U::Style.new(layout: L::Style.new(height: L::Length.points(32), padding: 5_f32, shrink: 0_f32), background: COLOR))
    control[U::Interactive].state.on(:click) { |event| event.defer { edit { block.call } } }
    control
  end

  private def edit(&) : Nil
    yield
  rescue error : D::Error | ArgumentError | IO::Error
    @status << U::Caption.new(U::Label.new(error.message || "Edit failed", @family, 15_f32))
  end
end

alias BindingUI = Garnet::UI
alias BindingGraphics = Garnet::Graphics

main_path = ARGV[0]? || "#{__DIR__}/main.json"
gate_path = ARGV[1]? || "#{__DIR__}/gate.json"
output = ARGV[2]?
smoke = ENV["GARNET_BINDINGS_SMOKE"]? == "1"
font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
family = Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
registry = ARGV[1]? ? GateProject.registry(File.read(gate_path)) : GateProject.open[0]
editor = BindingsEditor.new(registry, File.read(main_path), family, output)
router = BindingUI::Router.new
scene = editor.document.preview
west = scene["west/gate"]
original_handle = west.handle

Garnet::Platform::GLFWHost.open(900, 660, "Garnet Scene Bindings", visible: !smoke) do |host|
  renderer = Garnet::OpenGL::Renderer.new
  input = BindingUI::GLFWInput.new(host.window, router)
  begin
    frames = 0
    until host.closed?
      host.poll_events
      width, height = host.framebuffer_size
      w, h = host.window.size
      next unless width > 0 && height > 0 && w > 0 && h > 0
      frame = editor.frame(w.to_f32, h.to_f32)
      drawing = BindingGraphics::Drawing.record do |canvas|
        canvas.scale(width.to_f32 / w, height.to_f32 / h)
        canvas.draw(frame.drawing)
      end
      result = renderer.render(drawing, BindingGraphics::RenderTarget.new(width, height), samples: 1)
      renderer.present(result, width, height)
      host.swap_buffers
      router.present(frame)
      renderer.collect
      next unless smoke

      frames += 1
      case frames
      when 1
        raise "Click action did not activate" unless router.activate(scene["west/button"])
        editor.field.not_nil!.buffer.replace_all("78")
        raise "Stock inspector did not activate" unless router.activate(editor.stock.not_nil!)
        raise "Stock width edit failed" unless west[GateProject::Gate].width == 78.0
      when 2
        raise "Plugin inspector did not activate" unless router.activate(editor.custom.not_nil!)
        raise "Plugin width edit failed" unless west[GateProject::Gate].width == 90.0
      when 3
        raise "Undo did not activate" unless router.activate(editor.undo_button.not_nil!)
        raise "Undo failed" unless west[GateProject::Gate].width == 78.0
        raise "Live state changed" unless west.handle == original_handle && west[GateProject::GateState].activations == 1
        raise "Other instance changed" unless scene["east/gate"][GateProject::Gate].width == 108.0
        out_path = output || raise "Pass an output path for the smoke test"
        editor.save(out_path)
        puts "Presented #{frames} frames and saved a scene with live edits and typed actions"
        break
      end
    end
  ensure
    input.close
    router.close
    editor.view.close
    renderer.close
  end
end

require "./workspace"
require "./sandbox_input"

# Sandbox stages in the editor (see `Editor::SandboxStage`): modes open
# them through `Context#open_sandbox`, the editor advances each one every
# frame, and `#sandbox_view` shows one through the viewport's renderer.
class Garnet::Editor::Workspace
  # Installs the World plugins Preview uses (collision, terrain, model
  # loading) on each World a sandbox stage starts; the host sets it.
  property sandbox_world_setup : Proc(Garnet::World, Nil)?
  @sandboxes = [] of E::SandboxStage

  # The open sandbox stages, oldest first.
  def sandboxes : Array(E::SandboxStage)
    @sandboxes.dup
  end

  # Opens a sandbox stage on the editor's registry; the editor advances it
  # every frame until `#close_sandbox`.
  def open_sandbox(*, floor : Bool = true, lighting : Bool = true, pawn : Bool = false,
                   pawn_model : String? = nil, floor_size : Float64 = 40.0) : E::SandboxStage
    stage = E::SandboxStage.new(@registry, floor: floor, lighting: lighting, pawn: pawn,
      pawn_model: pawn_model, floor_size: floor_size, world_setup: @sandbox_world_setup)
    @sandboxes << stage
    stage
  end

  # Stops *stage* and stops advancing it.
  def close_sandbox(stage : E::SandboxStage) : Nil
    stage.stop
    @sandboxes.delete(stage)
  end

  # A panel that draws *stage* through its camera, the way the game view
  # draws Preview; empty until the stage is started. Dragging, the wheel
  # and keys steer the camera while it has focus (see `E::SandboxInput`);
  # other keys fall through to the editor's shortcuts. With *gizmo*, the
  # view draws it on its target node and its handles drag that node.
  def sandbox_view(stage : E::SandboxStage, gizmo : E::SandboxGizmo? = nil) : Entity
    view = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32)))
    view << U::Semantics.new(:image, "Sandbox", test_id: "sandbox-view")
    input = E::SandboxInput.new(stage, gizmo)
    view << U::ContentPaint.new do |canvas, width, height|
      input.view_height = height
      instance = stage.instance
      camera = stage.camera
      next unless instance && camera
      projection = viewport.render(canvas, instance, camera, width, height)
      gizmo.try { |found| projection.try { |view_projection| found.draw(canvas, stage, view_projection) } }
    end
    input.attach(view)
  end

  # Advances every running sandbox stage; called every frame.
  protected def advance_sandboxes(delta : Float64) : Nil
    @sandboxes.each do |stage|
      stage.advance(delta)
    rescue error
      report(error)
      stage.stop
    end
  end

  protected def close_sandboxes : Nil
    @sandboxes.each &.stop
    @sandboxes.clear
  end
end

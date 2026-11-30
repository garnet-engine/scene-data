require "garnet-ui-glfw"
require "garnet-platform-glfw"
require "garnet-renderer-gl"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "option_parser"
require "./workspace"

alias U = Garnet::UI
alias G = Garnet::Graphics
alias E = Garnet::Editor
alias S = Garnet::Scene::Components
alias V = Garnet::Math::Vec3

private def key_command(editor : WorkshopEditor, key : GLFW::Key, mods : GLFW::Modifiers) : Nil
  shortcut = mods.includes?(GLFW::Modifiers::Super) || mods.includes?(GLFW::Modifiers::Control)
  editor.command do
    if shortcut
      editor.save if key.s?
      editor.history(!mods.includes?(GLFW::Modifiers::Shift)) if key.z?
      editor.duplicate_node if key.d?
    else
      case key
      when .escape?              then editor.viewport.cancel
      when .f?                   then editor.viewport.frame_selection
      when .w?                   then editor.set_tool(:move)
      when .e?                   then editor.set_tool(:rotate)
      when .r?                   then editor.set_tool(:scale)
      when .q?                   then editor.set_tool(:select)
      when .f2?                  then editor.begin_rename
      when .delete?, .backspace? then editor.delete_node
      else
      end
    end
  end
end

private def smoke_frame(index : Int32, editor : WorkshopEditor, router : U::Router, frame : U::Frame, font : Garnet::Text::FontFamily) : Bool
  doc = editor.document
  case index
  when 1
    raise "Hierarchy unavailable" if frame.find(test_id: "node:rotor").empty?
    editor.select_node(nil)
    rotor = doc.preview["rotor"]
    matrix = Garnet::Scene.new.world_transform_3d(rotor)
    point = editor.viewport.projection.not_nil!.project(V.new(matrix[0, 3], matrix[1, 3], matrix[2, 3])).not_nil!
    bounds = editor.viewport.scene_bounds.not_nil!
    x, y = bounds.x + point[0], bounds.y + point[1]
    router.move(x, y)
    router.down
    raise "Viewport did not select the rotor" unless editor.selection.get == "rotor"
    router.move(x + 38_f32, y - 15_f32)
    router.up
    raise "Viewport drag did not commit" unless doc.revision == 1
  when 2
    field = frame.find(role: :text_field, label: "rotor.x").first
    authored = doc.configuration("rotor", E::Transform::BINDING).position.x
    displayed = field[U::Editable].field.buffer.text.to_f32
    raise "Inspector did not show the dragged value" unless (authored - displayed).abs < 0.001_f32
    raise "Undid neither drag nor gesture" unless router.activate(frame.find(test_id: "undo").first)
    raise "Drag required more than one undo" unless doc.configuration("rotor", E::Transform::BINDING).position.x == -0.45_f32
  when 3
    field = frame.find(role: :text_field, label: "rotor.sx").first
    field[U::Editable].field.buffer.replace_all("0")
    raise "Invalid field submission unavailable" unless router.activate(field)
    editor.docks.select(:console)
    raise "Invalid edit changed scene" unless doc.configuration("rotor", E::Transform::BINDING).scale.x == 1.35_f32
  when 4
    editor.select_node("crate")
    diagnostic = frame.find(test_id: "diagnostic").first
    raise "Diagnostic click was not dispatched" unless router.activate(diagnostic)
    raise "Diagnostic did not reveal the source" unless editor.selection.get == "rotor"
    raise "Could not start preview" unless router.activate(frame.find(test_id: "play").first)
  when 5
    bounds = editor.viewport.game_panel[U::Bounds].rect.get.not_nil!
    before = doc.preview["rotor"][S::Transform3D].matrix
    router.move(bounds.x + 30_f32, bounds.y + 24_f32)
    router.down
    router.up
    live = editor.viewport.game.not_nil!["rotor"][S::Transform3D].matrix
    raise "Game HUD action did not reach the play instance" if live == before
    raise "Play touched editor state" unless doc.preview["rotor"][S::Transform3D].matrix == before
  when 6
    editor.stop
    editor.docks.select(:project)
  when 7
    asset = frame.accessibility.find(&.test_id.==("asset:beacon")).not_nil!.bounds
    target = editor.viewport.scene_bounds.not_nil!
    router.move(asset.x + asset.width / 2, asset.y + asset.height / 2)
    router.down
    router.move(target.x + target.width * 0.38_f32, target.y + target.height * 0.73_f32)
    router.up
    raise "Asset drop did not create a reusable instance" unless doc.nodes.any?(&.id.starts_with?("beacon-"))
    editor.save
    rebuilt = WorkshopProject.registry(font).build(doc.to_json)
    raise "Saved scene did not reopen" unless rebuilt[editor.selection.get.not_nil!]
    editor.select_node("crate")
  when 8
    raise "Component picker unavailable" unless router.activate(frame.find(test_id: "add-component").first)
  when 9
    raise "Visibility attachment unavailable" unless router.activate(frame.find(test_id: "attach:#{WorkshopProject::VISIBILITY_TYPE}").first)
  when 10
    raise "Visibility component did not attach" unless doc.preview["crate"][S::Visibility].visible?
    raise "Visibility field unavailable" unless router.activate(frame.find(test_id: "field:#{WorkshopProject::VISIBILITY_TYPE}:visible").first)
  when 11
    raise "Visibility field did not apply" unless router.activate(frame.find(test_id: "set:#{WorkshopProject::VISIBILITY_TYPE}:visible").first)
    raise "Visibility field did not reach the scene" if doc.preview["crate"][S::Visibility].visible?
  when 12
    raise "Component removal unavailable" unless router.activate(frame.find(test_id: "remove:#{WorkshopProject::VISIBILITY_TYPE}").first)
    raise "Component removal did not reach the scene" if doc.preview["crate"][S::Visibility]?
    project = dock_smoke_tab(frame, "Project")
    inspector = dock_smoke_tab(frame, "Inspector")
    router.move(project.x + 6_f32, project.y + 10_f32)
    router.down
    router.move(inspector.x + 6_f32, inspector.y + 10_f32)
  when 13
    raise "Tab stacking guide was missing" if frame.find(role: :status, label: "Stack with Inspector").empty?
    router.up
    raise "Project did not stack with Inspector" unless editor.docks.groups.includes?([:inspector, :project])
  when 14
    raise "Tab stacking guide remained after release" unless frame.find(role: :status, label: "Stack with Inspector").empty?
    project = dock_smoke_tab(frame, "Project")
    router.move(project.x + 6_f32, project.y + 10_f32)
    router.down
    router.move(frame.width - 4_f32, frame.height * 0.55_f32)
  when 15
    raise "Window edge split guide was missing" if frame.find(role: :status, label: "Split right").empty?
    router.up
    raise "Project did not split into its own dock" unless editor.docks.groups.includes?([:project])
  when 16
    raise "Split guide remained after release" unless frame.find(role: :status, label: "Split right").empty?
    return true
  end
  false
end

private def dock_smoke_tab(frame : U::Frame, label : String) : Garnet::Layout::Rect
  frame.accessibility.find! { |node| node.role.tab? && node.label == label }.bounds
end

private def verify_visible_turn(before : G::Image, after : G::Image, viewport : Garnet::Layout::Rect, scale : Tuple(Float32, Float32)) : Nil
  # Compare scene pixels below the HUD, excluding button press and hover styling.
  left = (viewport.x * scale[0]).ceil.to_i
  right = ((viewport.x + viewport.width) * scale[0]).floor.to_i
  top = ((viewport.y + 50_f32) * scale[1]).ceil.to_i
  bottom = ((viewport.y + viewport.height) * scale[1]).floor.to_i
  previous, current = Bytes.new(before.pixels.size), Bytes.new(after.pixels.size)
  before.pixels.source.open { |io| io.read_fully(previous) }
  after.pixels.source.open { |io| io.read_fully(current) }
  changed = 0
  (top...bottom).each do |y|
    (left...right).each do |x|
      offset = y * before.row_stride + x * 4
      changed += 1 if (previous[offset].to_i - current[offset].to_i).abs >= 90
    end
  end
  # A high-contrast patch covering at least 0.05% of the viewport is visible
  # at both standard and Retina densities.
  required = {1, (right - left) * (bottom - top) // 2_000}.max
  raise "The rotor turn only changed #{changed} high-contrast pixels (expected at least #{required})" if changed < required
end

# Writes *image* as an uncompressed 32-bit TGA, for screenshots without an encoder dependency.
private def write_tga(image : G::Image, path : String) : Nil
  bytes = Bytes.new(image.pixels.size)
  image.pixels.source.open { |io| io.read_fully(bytes) }
  width, height = image.width, image.height
  header = Bytes.new(18)
  header[2] = 2_u8
  header[12], header[13] = (width & 0xff).to_u8, (width >> 8).to_u8
  header[14], header[15] = (height & 0xff).to_u8, (height >> 8).to_u8
  header[16], header[17] = 32_u8, 0x28_u8
  row = Bytes.new(width * 4)
  File.open(path, "wb") do |file|
    file.write(header)
    height.times do |y|
      width.times do |x|
        offset = y * image.row_stride + x * 4
        row[x * 4], row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3] = bytes[offset + 2], bytes[offset + 1], bytes[offset], 255_u8
      end
      file.write(row)
    end
  end
end

editor_font = "/System/Library/Fonts/Avenir Next.ttc"
if File.file?(editor_font)
  font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(editor_font), face_index: 7_u32)
else
  font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
end
family = Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
session = nil.as(E::ProjectSession?)
if ARGV.first? == "--project"
  begin
    project_path = ARGV[1]? || raise ArgumentError.new("Pass the path to garnet.project.json after --project")
    scene_id = nil.as(String?)
    operation = nil.as(Symbol?)
    argument = nil.as(String?)
    dry_run = false
    OptionParser.parse(ARGV[2..]) do |parser|
      parser.banner = "garnet-workshop --project PROJECT [--scene ID] [--list | --validate | --build PROFILE | --apply FILE [--dry-run]]"
      parser.on("--scene ID", "Open this scene by asset ID") { |id| scene_id = id }
      parser.on("--list", "Print the project assets and profiles") { operation = :list }
      parser.on("--validate", "Import assets and validate every scene") { operation = :validate }
      parser.on("--build PROFILE", "Compile a player using the given profile") { |id| operation = :build; argument = id }
      parser.on("--apply FILE", "Apply a JSON array of scene operations") { |path| operation = :apply; argument = path }
      parser.on("--dry-run", "Validate and print edits without writing them") { dry_run = true }
      parser.on("--help", "Show help") { puts parser; exit }
      parser.invalid_option { |flag| raise ArgumentError.new("Unknown option #{flag}") }
      parser.unknown_args { |before, after| raise ArgumentError.new("Unexpected arguments #{(before + after).join(" ")}") if before.size + after.size > 0 }
    end
    raise ArgumentError.new("--dry-run requires --apply") if dry_run && operation != :apply
    project = E::Project.open(project_path)
    factory = ->(_project : E::Project) { WorkshopProject.registry(family, embedded_assets: false) }
    session = E::ProjectSession.new(project, factory, scene_id)
    case operation
    when :list
      assets = session.database.entries.map do |entry|
        {id: entry.reference, guid: entry.guid, kind: entry.kind, path: entry.path,
         dependencies: entry.dependencies.map { |guid| session.database.entry(guid).reference }}
      end
      profiles = project.profiles.map { |profile| {id: profile.id, target: profile.target, release: profile.release, bundle: profile.bundle} }
      puts({project: project.name, startup: project.startup(session.database), assets: assets, profiles: profiles}.to_json)
      exit
    when :validate
      scenes = session.database.entries("scene").map(&.reference)
      scenes.each { |id| session.activate(id) }
      puts({project: project.name, scenes: scenes, status: "valid"}.to_json)
      exit
    when :apply
      scene = session.active
      operations = JSON.parse(File.read(argument.not_nil!)).as_a.map { |item| Garnet::SceneData::Operation.parse(item) }
      scene.document.apply(operations)
      scene.save unless dry_run
      puts({scene: session.active_id, revision: scene.document.revision, dry_run: dry_run, document: JSON.parse(scene.document.to_json)}.to_json)
      exit
    when :build
      job = E::BuildJob.new(project, project.profile(argument.not_nil!))
      begin
        success = job.wait
        STDERR.print(job.log)
        puts({project: project.name, success: success, output: job.output}.to_json)
      ensure
        job.close
      end
      exit(success ? 0 : 1)
    end
  rescue error : Exception
    STDERR.puts({project: ARGV[1]?, scene: scene_id, message: error.message}.to_json)
    exit 1
  end
end
source = session ? WorkshopProject::DEFAULT_SCENE : (ARGV[0]?.try { |path| File.read(path) } || WorkshopProject::DEFAULT_SCENE)
output = session.try(&.active.path) || ARGV[1]? || File.join(Dir.tempdir, "garnet-workshop.scene.json")
layout = if project = session.try(&.project)
           project.local_path(".garnet/workspace.json")
         else
           ARGV[2]? || "#{output}.layout.json"
         end
smoke = ENV["GARNET_WORKSPACE_SMOKE"]? == "1"
# Saves the third presented frame as a TGA screenshot and exits.
capture_path = ENV["GARNET_WORKSPACE_CAPTURE"]?
presented = 0
project_smoke = session && ENV["GARNET_WORKSPACE_PROJECT_SMOKE"]? == "1"
live_smoke = session && ENV["GARNET_WORKSPACE_LIVE_SMOKE"]? == "1"
live_stage = 0
editor = WorkshopEditor.new(source, family, output, layout, project_session: session)
router = U::Router.new(on_error: ->(error : Exception) { editor.report(error) })

Garnet::Platform::GLFWHost.open(1260, 820, "Garnet Workshop", visible: !(capture_path || smoke || project_smoke || live_smoke)) do |host|
  window = host.window
  editor.selection_modifiers = -> do
    shift = window.key(GLFW::Key::LeftShift).press? || window.key(GLFW::Key::RightShift).press?
    toggle = window.key(GLFW::Key::LeftSuper).press? || window.key(GLFW::Key::RightSuper).press? ||
             window.key(GLFW::Key::LeftControl).press? || window.key(GLFW::Key::RightControl).press?
    {shift, toggle}
  end
  renderer = Garnet::OpenGL::Renderer.new
  input = U::GLFWInput.new(host.window, router, escape_closes: false,
    on_unhandled_key: ->(key : GLFW::Key, action : GLFW::Action, mods : GLFW::Modifiers) {
      key_command(editor, key, mods) if action.press?
    },
    on_unhandled_scroll: ->(x : Float32, y : Float32, delta : Float32) { editor.viewport.scroll(x, y, delta) })
  begin
    frames = 0
    frames_since_collection = 0
    before_turn = nil.as(G::Image?)
    clock = Time.instant
    deadline = clock + (live_smoke ? 180 : 60).seconds
    immediate = true
    active = false
    world = editor.view.entity.world.not_nil!
    # Register refresh events so an exposed or resized window wakes the loop.
    host.window.on_refresh { }
    until host.closed?
      if immediate || active
        host.poll_events
      elsif editor.jobs_pending?
        GLFW.wait_events(0.08)
      else
        GLFW.wait_events
      end
      Fiber.yield if editor.jobs_pending?
      break if host.closed?
      width, height = host.framebuffer_size
      w, h = host.window.size
      if (!smoke && host.window.attribute(GLFW::WindowHint::Iconified) != 0) || width <= 0 || height <= 0 || w <= 0 || h <= 0
        immediate = active = false
        next
      end
      now = Time.instant
      scale = {width.to_f32 / w, height.to_f32 / h}
      presentation = editor.prepare_frame(w.to_f32, h.to_f32, scale, active || smoke ? now - clock : Time::Span.zero)
      frame = presentation.frame
      clock = now
      drawing = G::Drawing.record do |canvas|
        canvas.scale(*scale)
        canvas.draw(frame.drawing)
      end
      capture = renderer.with_frame_targets do
        image = editor.diagnostics.measure(:render_and_submit) do
          target_image = renderer.render(drawing, G::RenderTarget.new(width, height), samples: 1)
          renderer.present(target_image, width, height)
          target_image
        end
        renderer.readback(image) if (smoke && (frames == 4 || frames == 5)) || (capture_path && presented == 2)
      end
      presented += 1
      if (path = capture_path) && presented == 3
        write_tga(capture.not_nil!, path)
        puts "Captured #{width}x#{height} to #{path}"
        break
      end
      editor.diagnostics.measure(:swap_wait) { host.swap_buffers }
      revision = world.revision
      editor.viewport.present(presentation)
      input.present(frame)
      # Presenting new hit regions can change hover/focus and their styles.
      immediate = smoke || !!capture_path || world.revision != revision
      active = editor.viewport.running? || editor.view.needs_frame?
      frames_since_collection += 1
      # Collect synchronously before waiting for events or periodically during
      # continuous playback, so GPU completion is off the hot path.
      if frames_since_collection >= 16 || (!immediate && !active)
        renderer.collect
        frames_since_collection = 0
      end
      if smoke
        frames += 1
        host.window.size = {1110, 735} if frames == 2
        before_turn = capture if frames == 5
        if frames == 6
          bounds = editor.viewport.game_panel[U::Bounds].rect.get.not_nil!
          verify_visible_turn(before_turn.not_nil!, capture.not_nil!, bounds, scale)
        end
        if smoke_frame(frames, editor, router, frame, family)
          puts "Workspace smoke passed across #{frames} presented frames. Saved #{output}"
          break
        end
      end
      if project_smoke
        frames += 1
        raise "Project Play did not finish: #{editor.console_messages.join("\n")}" if Time.instant > deadline
        if frames == 1
          editor.document.edit(record_undo: true) { |draft| draft.rename("workshop", "Unsaved Workshop") }
          raise "Could not start real Play" unless router.activate(frame.find(test_id: "project-play").first)
        elsif !editor.jobs_pending?
          expected = "Player loaded workshop.main (Unsaved Workshop) and presented three frames"
          raise "Play did not use the authored snapshot: #{editor.console_messages.join("\n")}" unless editor.console_messages.includes?(expected)
          raise "Play saved a dirty scene" if File.read(output).includes?("Unsaved Workshop")
          raise "Play touched authoring history" unless editor.document.undo
          puts "Workshop Play built and ran the actual project player with unsaved scene data"
          break
        end
      end
      if live_smoke
        frames += 1
        raise "Live Play did not finish: #{editor.console_messages.join("\n")}" if Time.instant > deadline
        case live_stage
        when 0
          raise "Could not start real Play" unless router.activate(frame.find(test_id: "project-play").first)
          live_stage = 1
        when 1
          if editor.player_connected?
            editor.document.edit(record_undo: true) { |draft| draft.rename("rotor", "Live rotor") }
            live_stage = 2
          elsif !editor.jobs_pending?
            raise "The player exited before connecting: #{editor.console_messages.join("\n")}"
          end
        when 2
          # The edit reaches the player on the next refresh.
          names = editor.build_job.not_nil!.inspector.not_nil!.call("document")["nodes"].as_a.compact_map(&.["name"].as_s?)
          if names.includes?("Live rotor")
            raise "Could not restart the player" unless router.activate(frame.find(test_id: "project-restart").first)
            live_stage = 3
          end
        when 3
          if editor.player_connected?
            names = editor.build_job.not_nil!.inspector.not_nil!.call("document")["nodes"].as_a.compact_map(&.["name"].as_s?)
            raise "Restarted player lost the authored edit" unless names.includes?("Live rotor")
            unless editor.console_messages.any?(&.includes?("restoring the player state"))
              raise "Restart did not carry the player state: #{editor.console_messages.join("\n")}"
            end
            puts "Workshop Play connected to the player, pushed a live edit and restarted it with restored state"
            break
          end
        end
      end
    end
  ensure
    host.window.clear_refresh_callback
    input.close
    router.close
    editor.close
    renderer.close
  end
end

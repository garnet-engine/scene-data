require "./workspace"

# The workspace as the `Editor::Workbench` modes and plugins reach through
# their `Editor::Context`, and the UI for what they contribute.
class Garnet::Editor::Workspace
  @failed_overlays = Set(String).new

  # The component registry the editor was built with.
  def registry : D::Registry
    @registry
  end

  # Loads image files for `#load_image`; the host sets it when the build
  # has an image decoder.
  property image_loader : Proc(String, G::Texture?)?

  # The image file at *path* as a texture, or nil.
  def load_image(path : String) : G::Texture?
    @image_loader.try(&.call(path))
  rescue
    nil
  end

  # The open project, or nil for a single-scene editor.
  def session : E::ProjectSession?
    @project_session
  end

  # The selected scene nodes, the active one last.
  def selected_ids : Array(String)
    @nodes.ids
  end

  # What modes and plugins contributed, once they are attached.
  def contributions : E::Contributions?
    @mode_context.try(&.contributions)
  end

  # Shows the contributed settings pages in the inspector.
  def show_settings : Nil
    select_node(nil)
    @show_settings = true
    @inspector_dirty = true
    docks.select(:inspector)
  end

  private def build_settings : Nil
    context = mode_context
    @inspector << label("Settings", size: 17_f32)
    context.contributions.settings_pages.each do |page|
      section = component_section
      section << Garnet::Name.new("settings:#{page.id}")
      section << label(page.title, size: 14_f32)
      page.schema.description.try { |text| section << label(text, muted: true, size: 11_f32) }
      page.schema.fields.each do |info|
        row = inline
        key = info.key
        page_id = page.id
        commit = ->(value : JSON::Any) { context.settings[page_id, key] = value; nil }
        value_control(row, info, context.setting(page_id, key), "settings:#{page_id}", key, on_commit: commit)
        section << row
      end
      @inspector << section
    end
    @inspector << button("Close Settings", variant: :quiet, test_id: "settings-close") do
      @show_settings = false
      @inspector_dirty = true
    end
  end

  # Draws every contributed overlay; one that raises is logged and skipped
  # from then on.
  private def draw_overlays(overlay : E::OverlayContext) : Nil
    contributions.try &.overlays.each do |item|
      next if @failed_overlays.includes?(item.id)
      begin
        item.draw.call(overlay)
      rescue error
        @failed_overlays << item.id
        report(Garnet::Error.new("Viewport overlay #{item.id} failed and was turned off: #{error.message}"))
      end
    end
  end

  # Rebuilds the status bar when the contributed texts change.
  private def refresh_status_bar : Nil
    items = contributions.try(&.status_items) || [] of E::StatusItem
    # Each shown item with its text: one whose text is nil is hidden.
    shown = items.compact_map do |item|
      text = begin
        item.text.call
      rescue error
        "#{item.id}: #{error.message}"
      end
      {item.id, text} if text
    end
    return if shown == @status_texts && @status_bar[U::Style]?
    @status_texts = shown
    @status_bar.children.to_a.each &.kill!
    @status_bar << U::Style.new(layout: L::Style.new(direction: :row, gap: 14_f32, padding: 3_f32, shrink: 0_f32,
      display: !shown.empty?), background: THEME.color(:surface))
    shown.each do |(id, text)|
      entry = if id == JOBS_STATUS
                button(text, variant: :quiet, test_id: "status:#{id}") { toggle_jobs_popup }
              else
                label(text, muted: true, size: 11_f32)
              end
      entry << Garnet::Name.new("status:#{id}")
      @status_bar << entry
    end
  end
end

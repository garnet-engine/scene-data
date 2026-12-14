require "./modes"

module Garnet::Editor
  class Context
    # The workspace this context belongs to; the built-in modes use it to
    # reach the scene docks and the code editor.
    property! workspace : Workspace
  end

  # The Scenes mode: the hierarchy, viewport, inspector and asset docks.
  @[Mode(id: "scenes", title: "Scenes", order: 10)]
  class ScenesMode < EditorMode
    def view : Garnet::Entity
      context.workspace.docks.entity
    end

    def attachment_sources : Array(AttachmentSource)
      [AttachmentSource.new(:selection) { scene_selection }]
    end

    private def scene_selection : ModeAttachment
      ids = context.selection
      raise ArgumentError.new("Select a scene entity first.") if ids.empty?
      document = context.document
      nodes = document.nodes.to_h { |node| {node.id, node} }
      entities = ids.map do |id|
        node = nodes[id]? || raise ArgumentError.new("The selected entity no longer exists.")
        components = document.component_types(id).to_h do |type|
          {type, document.raw_component_values(id, type)}
        end
        {id: id, name: node.name, parent: node.parent, active: node.active, components: components,
         instance: document.instance_asset(id), origin: document.override_origin(id)}
      end
      title = ids.size == 1 ? "Entity · #{nodes[ids.first].name || ids.first}" : "#{ids.size} scene entities"
      ModeAttachment.new(title, {scene: context.session.try(&.active_id), revision: document.revision,
                                 selection: ids, entities: entities}.to_json)
    end

    def deactivated : Nil
      context.workspace.viewport.cancel
    end
  end

  # The Code mode: the project's files and the code editor.
  @[Mode(id: "code", title: "Code", order: 20)]
  class CodeMode < EditorMode
    @seen_revision : UInt64?

    def view : Garnet::Entity
      context.workspace.code_workspace
    end

    def attachment_sources : Array(AttachmentSource)
      [
        AttachmentSource.new(:file) { code_attachment(:file) },
        AttachmentSource.new(:selection) { code_attachment(:selection) },
        AttachmentSource.new(:diagnostics) { code_attachment(:diagnostics) },
      ]
    end

    private def code_attachment(kind : AttachmentKind) : ModeAttachment
      pane = context.workspace.code_pane
      buffer = pane.active_buffer || raise ArgumentError.new("Open a text file in Code first.")
      path = pane.active_path
      name = if path && (root = context.project_root)
               Path[path].relative_to?(root).try(&.to_posix.to_s) || File.basename(path)
             else
               path ? File.basename(path) : "Untitled"
             end
      case kind
      in .file?
        raise ArgumentError.new("Open a text file in Code first.") unless path
        ModeAttachment.new(name, buffer.text, source_path: path)
      in .selection?
        text = buffer.selected_text.presence || raise ArgumentError.new("Select some code first.")
        ModeAttachment.new("Selection · #{name}", text, source_path: path)
      in .diagnostics?
        items = pane.editor.diagnostics
        raise ArgumentError.new("No diagnostics in the active code file.") if items.empty?
        text = items.map { |diag| "#{diag.line + 1} · #{diag.severity} · #{diag.message}" }.join('\n')
        ModeAttachment.new("Diagnostics · #{name}", text, source_path: path)
      end
    end

    # Saves the open file; with none open, the editor saves the scene.
    def save : Bool
      pane = context.workspace.code_pane
      return false unless pane.active_buffer
      pane.save_active
      true
    end

    # Undoes in the open file. The open scene's history is untouched while
    # editing code, even with no file open.
    def history(undo : Bool) : Bool
      if buffer = context.workspace.code_pane.active_buffer
        undo ? buffer.undo : buffer.redo
      end
      true
    end

    def history_state : {Bool, Bool}?
      buffer = context.workspace.code_pane.active_buffer
      {buffer.try(&.can_undo?) || false, buffer.try(&.can_redo?) || false}
    end

    # Refreshes the Undo and Redo buttons as the open file changes.
    def refresh : Nil
      revision = context.workspace.code_pane.active_buffer.try(&.revision)
      return if revision == @seen_revision
      @seen_revision = revision
      context.workspace.refresh_toolbar
    end
  end
end

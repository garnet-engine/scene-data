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

  # The Data mode: the project's data assets (typed records and tables,
  # see `SceneData::DataDocument`) in a grid with a row editor.
  @[Mode(id: "data", title: "Data", order: 15)]
  class DataMode < EditorMode
    def setup : Nil
      context.commands.register("data.save", "Save Data Assets", category: "Data", mode: "data") { context.workspace.data_save }
      context.commands.register("data.undo", "Undo Data Edit", category: "Data", mode: "data") { context.workspace.data_history(true) }
      context.commands.register("data.redo", "Redo Data Edit", category: "Data", mode: "data") { context.workspace.data_history(false) }
    end

    def view : Garnet::Entity
      context.workspace.data_workspace
    end

    def activated : Nil
      context.workspace.refresh_data_view
    end

    def refresh : Nil
      context.workspace.refresh_data_view
    end

    # Saves the open data assets; with none open, the editor saves the scene.
    def save : Bool
      context.workspace.data_save
    end

    # Undoes in the open data asset; the scene's history is untouched.
    def history(undo : Bool) : Bool
      context.workspace.data_history(undo)
    end

    def history_state : {Bool, Bool}?
      context.workspace.data_history_state
    end

    def history_document : String?
      context.workspace.data_file.try(&.reference)
    end
  end
end

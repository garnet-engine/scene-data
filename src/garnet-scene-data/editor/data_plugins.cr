require "./modes"

module Garnet::Editor
  # Plugin kind for custom in-cell editors per schema or field type in Data mode
  # (for example a curve thumbnail or custom icon picker).
  @[PluginKind(mode: "data")]
  abstract class DataCellEditor < EditorPlugin
    # Whether this custom editor handles *field* in *schema*.
    abstract def matches?(schema : SceneData::Schema, field : SceneData::Field) : Bool

    # Builds the in-cell UI widget for *value* and calls *on_commit* when changed.
    abstract def build(value : JSON::Any?, field : SceneData::Field, font : Garnet::Text::FontFamily,
                       on_commit : Proc(JSON::Any, Nil)) : Garnet::Entity
  end

  # Plugin kind contributing extra pure functions for Data mode column formulas
  # and view filters (`Garnet::Expression::Function`).
  @[PluginKind(mode: "data")]
  abstract class DataFunction < EditorPlugin
    # Returns the expression functions this plugin contributes.
    abstract def functions : Array(Garnet::Expression::Function)
  end

  # Plugin kind for external spreadsheet synchronization (XLSX, Google Sheets, Airtable).
  @[PluginKind(mode: "data")]
  abstract class DataSync < EditorPlugin
    # Human-readable provider name shown in the Data toolbar.
    abstract def label : String

    # Pulls external data from *target* into *document* and returns rows updated.
    abstract def sync_in(document : SceneData::DataDocument, target : String) : Int32

    # Pushes *document* out to *target*.
    abstract def sync_out(document : SceneData::DataDocument, target : String) : Nil
  end

  # Plugin kind for project-specific data validation / lint rules
  # (e.g. "every weapon has an icon", "prices rise with tier").
  @[PluginKind(mode: "data")]
  abstract class DataLint < EditorPlugin
    # Checks *document* (asset reference *reference*) and returns any problems found.
    abstract def check(document : SceneData::DataDocument, reference : String) : Array(SceneData::DataProblem)
  end

  # Combines compile-time discovered Data plugins (`PluginSet`) with runtime
  # registrations so projects, tests, and modes can register cell editors,
  # formula functions, external sync providers, and lint rules uniformly.
  class DataPluginRegistry
    getter cell_editors = [] of DataCellEditor
    getter data_functions = [] of DataFunction
    getter sync_providers = [] of DataSync
    getter linters = [] of DataLint
    getter extra_functions = [] of Garnet::Expression::Function
    getter extra_linters = [] of Proc(SceneData::DataDocument, String, Array(SceneData::DataProblem))

    def register(editor : DataCellEditor) : self
      @cell_editors << editor unless @cell_editors.includes?(editor)
      self
    end

    def register(func_plugin : DataFunction) : self
      @data_functions << func_plugin unless @data_functions.includes?(func_plugin)
      self
    end

    def register(sync : DataSync) : self
      @sync_providers << sync unless @sync_providers.includes?(sync)
      self
    end

    def register(lint : DataLint) : self
      @linters << lint unless @linters.includes?(lint)
      self
    end

    # Registers a standalone pure expression function directly.
    def register_function(function : Garnet::Expression::Function) : self
      @extra_functions << function
      self
    end

    # Registers a standalone lint callback directly.
    def register_lint(&block : SceneData::DataDocument, String -> Array(SceneData::DataProblem)) : self
      @extra_linters << block
      self
    end

    # All `DataCellEditor` plugins from *plugins* plus runtime registrations.
    def all_cell_editors(plugins : PluginSet? = nil) : Array(DataCellEditor)
      list = plugins ? plugins.plugins(DataCellEditor) : [] of DataCellEditor
      list + @cell_editors
    end

    # Finds the first custom cell editor matching (*schema*, *field*), or nil.
    def cell_editor_for(schema : SceneData::Schema, field : SceneData::Field, plugins : PluginSet? = nil) : DataCellEditor?
      all_cell_editors(plugins).find(&.matches?(schema, field))
    end

    # All expression functions contributed by `DataFunction` plugins and runtime registrations.
    def all_functions(plugins : PluginSet? = nil) : Array(Garnet::Expression::Function)
      list = [] of Garnet::Expression::Function
      plugins.try &.plugins(DataFunction).each { |plugin| list.concat(plugin.functions) }
      @data_functions.each { |plugin| list.concat(plugin.functions) }
      list.concat(@extra_functions)
      list
    end

    # All external `DataSync` providers from *plugins* plus runtime registrations.
    def all_sync_providers(plugins : PluginSet? = nil) : Array(DataSync)
      list = plugins ? plugins.plugins(DataSync) : [] of DataSync
      list + @sync_providers
    end

    # Runs every `DataLint` plugin and runtime linter on *document* (*reference*).
    def lint(document : SceneData::DataDocument, reference : String, plugins : PluginSet? = nil) : Array(SceneData::DataProblem)
      problems = [] of SceneData::DataProblem
      plugins.try &.plugins(DataLint).each { |linter| problems.concat(linter.check(document, reference)) }
      @linters.each { |linter| problems.concat(linter.check(document, reference)) }
      @extra_linters.each { |linter| problems.concat(linter.call(document, reference)) }
      problems
    end
  end
end

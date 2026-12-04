require "json"
require "./session"
require "./jobs"

module Garnet::Editor
  # Operations on a project's asset library, shared by every tool: the
  # Assets mode's UI, the editor's MCP tools (`apply_asset_operations`)
  # and the CLI (`garnet asset operations FILE`). A batch applies in order
  # as one undo step, all or nothing:
  #
  # ```json
  # [
  #   {"op": "set_settings", "assets": ["textures/ui/*"], "values": {"mipmaps": false}},
  #   {"op": "set_platform_override", "assets": ["hero"], "platform": "ios", "values": {"compression": "astc_6x6"}},
  #   {"op": "replace_settings", "asset": "hero", "settings": {"mipmaps": true}},
  #   {"op": "move", "asset": "hero", "to": "art/heroes/hero.png"},
  #   {"op": "rename", "asset": "hero", "name": "hero_idle.png"},
  #   {"op": "trash", "asset": "old_crate", "force": false},
  #   {"op": "restore", "guid": "9f1c…"},
  #   {"op": "reimport", "assets": ["hero"]}
  # ]
  # ```
  #
  # Assets are named by logical ID, GUID or asset path; `assets` lists also
  # take path patterns (`*` and `?`, as `File.match?` reads them).
  #
  # * Settings changes are transactions on the assets' import settings
  #   documents (`ProjectSession#import_settings`), checked by each
  #   importer, then saved, which reimports in the background.
  # * Moves and renames keep the GUID and logical ID and rewrite references
  #   by path (`Content::AssetDatabase#plan_move`). `#plan` lists what a
  #   batch would change, for a confirmation.
  # * Trash moves the asset to the project's `.garnet/trash`, refusing
  #   (domain code `asset_in_use`) while other assets depend on it unless
  #   `force` is set; `restore` brings it back with its GUID.
  # * Reimport imports again, keeping the last good artifact if that fails.
  #
  # Failures raise `SceneData::Error` with a domain code from
  # `ERROR_CODES` (domain `"assets"`). Moves, trash and restore need every
  # open document saved and no import running (`busy`), and start a
  # background refresh. Use from the editor thread.
  class AssetOperations
    DOMAIN = "assets"

    # The domain codes of `SceneData::Error`s these operations raise.
    ERROR_CODES = {
      "unknown_asset" => "No asset has that logical ID, GUID or path",
      "path_taken"    => "Another file already has the target path",
      "invalid_name"  => "The new file name is empty, hidden or has a folder in it",
      "asset_in_use"  => "Other assets depend on the asset being trashed; pass force to trash it anyway",
      "not_in_trash"  => "The GUID to restore is not in the project's trash",
      "busy"          => "Assets are importing, or an open document has unsaved edits",
      "import_failed" => "The asset's importer rejected it; its last good artifact stays in use",
      "asset_error"   => "The asset database refused the change",
    }

    OPERATIONS = {"set_settings", "set_platform_override", "replace_settings", "move", "rename", "trash", "restore", "reimport"}

    # One applied batch: its label, and the operations that undo and redo it.
    record Step, label : String, undo : Array(JSON::Any), redo : Array(JSON::Any)

    getter session : ProjectSession
    # Advances whenever a batch, undo or redo changes the library.
    getter revision = 0_u64
    @undo = [] of Step
    @redo = [] of Step

    def initialize(@session : ProjectSession)
    end

    # The project trash, beside the project's other local state.
    def trash_directory : String
      File.join(@session.project.root, ".garnet", "trash")
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    # The label of the batch Undo would revert.
    def undo_label : String?
      @undo.last?.try(&.label)
    end

    # Applies *operations* as one undo step labelled *label* and returns
    # each operation's result. With *revision*, raises `revision_conflict`
    # unless `#revision` still matches. If an operation fails, the ones
    # before it are reverted and the error is raised.
    def apply(operations : Array(JSON::Any), *, label : String? = nil, revision : UInt64? = nil) : Array(JSON::Any)
      if revision && revision != @revision
        raise SceneData::Error.new("The asset library changed (revision #{@revision}, expected #{revision})",
          code: "revision_conflict", expected: revision.to_s, actual: @revision.to_s)
      end
      raise SceneData::Error.new("Pass at least one asset operation", code: "invalid_json") if operations.empty?
      inverses, results = run(operations)
      @undo << Step.new(label || describe(operations), inverses.reverse, operations)
      @redo.clear
      @revision &+= 1
      finish(operations)
      results
    end

    # Reverts the newest batch. Returns false when there is none.
    def undo : Bool
      step = @undo.last? || return false
      run(step.undo)
      @undo.pop
      @redo << step
      @revision &+= 1
      finish(step.undo)
      true
    end

    # Applies the newest undone batch again. Returns false when there is none.
    def redo : Bool
      step = @redo.last? || return false
      inverses, _ = run(step.redo)
      @redo.pop
      @undo << Step.new(step.label, inverses.reverse, step.redo)
      @revision &+= 1
      finish(step.redo)
      true
    end

    # What *operations* would change, without changing anything: for a
    # move or rename its `Content::MovePlan`, for a trash the assets that
    # depend on it, for settings the settings each asset would get. Raises
    # the `SceneData::Error` (with its domain code) `#apply` would.
    def plan(operations : Array(JSON::Any)) : Array(JSON::Any)
      operations.map_with_index do |operation, index|
        object = parse(operation, index)
        case op = object["op"].as_s
        when "move", "rename"
          entry = asset(object, "asset", index)
          target = target_path(op, entry, object, index)
          check_free(entry, target, index)
          JSON.parse(database.plan_move(entry.guid, target).to_json)
        when "trash"
          entry = asset(object, "asset", index)
          JSON::Any.new({"asset" => summary(entry), "dependents" => JSON::Any.new(dependents(entry).map { |item| summary(item) })})
        when "set_settings", "set_platform_override", "replace_settings"
          changes = settings_operations(op, object, index)
          previews = settings_targets(object, index).to_h do |entry|
            {entry.reference, @session.import_settings(entry.guid).document.preview(changes)}
          end
          JSON::Any.new({"settings" => JSON::Any.new(previews)})
        else
          JSON::Any.new({"op" => JSON::Any.new(op)})
        end
      rescue error
        raise wrap(error, index)
      end
    end

    # Reimports *references* on `jobs`, one job for the batch, keeping each
    # asset's last good artifact when its import fails (the failure shows
    # in `Content::AssetDatabase#import_status`). When the job finishes,
    # `#revision` advances and, if every document is saved, the session
    # refreshes so open documents pick up the new artifacts.
    def reimport_in_background(jobs : JobRunner, references : Enumerable(String)) : TypedJob(Array(String))
      tasks = references.compact_map { |reference| database.import_task(database.entry(reference).guid) }
      job = jobs.submit("Reimport #{tasks.size == 1 ? database.entry(tasks[0].guid).reference : "#{tasks.size} assets"}", category: "import") do |progress|
        failures = [] of String
        tasks.each_with_index do |task, index|
          progress.check!
          begin
            task.run
          rescue ex : Exception
            failures << "#{task.guid}: #{ex.message}"
          end
          progress.report((index + 1) / tasks.size, "#{index + 1} of #{tasks.size}")
        end
        failures
      end
      job.on_finish do |_finished|
        @revision &+= 1
        @session.refresh if !@session.refreshing? && @session.saved?
      end
      job
    end

    # The assets that depend on *entry* and would lose it if it were trashed.
    def dependents(entry : Content::AssetDatabase::Entry) : Array(Content::AssetDatabase::Entry)
      database.used_by(entry.guid)
    end

    # Everything tools show about *entry*: `#summary`, its revision, import
    # settings and their sidecar reference, its import `status`
    # (`#status`), what it uses and what uses it (*depth* levels each),
    # and references that resolve to nothing.
    def details(entry : Content::AssetDatabase::Entry, depth : Int32 = 1) : JSON::Any
      result = summary(entry).as_h
      result["revision"] = JSON::Any.new(entry.revision)
      result["settings"] = entry.settings
      result["sidecar"] = JSON::Any.new(@session.sidecar_reference(entry.guid))
      result["status"] = status(entry)
      result["uses"] = JSON::Any.new(database.uses(entry.guid, depth).map { |item| summary(item) })
      result["used_by"] = JSON::Any.new(database.used_by(entry.guid, depth).map { |item| summary(item) })
      result["unresolved"] = JSON::Any.new(entry.unresolved.map { |reference| JSON::Any.new(reference) })
      JSON::Any.new(result)
    end

    # *entry*'s import status: `state` is `imported`, `failed` (with
    # `message`; the last good artifact stays in use), `stale` (not
    # imported with its current source and settings yet), `source` (no
    # importer: used as it is) or `never`.
    def status(entry : Content::AssetDatabase::Entry) : JSON::Any
      key = database.artifact_key(entry.guid)
      return JSON::Any.new({"state" => JSON::Any.new("source")}) unless key
      found = database.import_status(entry.guid)
      state = if found.nil?
                database.cache.includes?(key) ? "imported" : "never"
              elsif found.failed?
                "failed"
              elsif found.key == key || database.cache.includes?(key)
                "imported"
              else
                "stale"
              end
      result = {"state" => JSON::Any.new(state)}
      if found && found.failed?
        found.message.try { |text| result["message"] = JSON::Any.new(text) }
        result["last_good"] = JSON::Any.new(!found.last_good.nil? && !database.last_good_artifact(entry.guid).nil?)
      end
      JSON::Any.new(result)
    end

    # *entry* as `{"id", "guid", "kind", "path"}`.
    def summary(entry : Content::AssetDatabase::Entry) : JSON::Any
      JSON::Any.new({"id" => JSON::Any.new(entry.reference), "guid" => JSON::Any.new(entry.guid),
                     "kind" => JSON::Any.new(entry.kind), "path" => JSON::Any.new(entry.path)})
    end

    private def database : Content::AssetDatabase
      @session.database
    end

    # Runs *operations*, returning their inverses (in order) and results;
    # reverts what ran when one fails.
    private def run(operations : Array(JSON::Any)) : {Array(JSON::Any), Array(JSON::Any)}
      operations.each_with_index { |operation, index| parse(operation, index) }
      check_idle if structural?(operations)
      inverses = [] of JSON::Any
      results = [] of JSON::Any
      operations.each_with_index do |operation, index|
        inverse, result = run(operation.as_h, index)
        inverses.concat(inverse)
        results << result
      rescue error
        inverses.reverse_each do |undo|
          run(undo.as_h, -1)
        rescue
          # Best effort: the error that stopped the batch matters more.
        end
        raise wrap(error, index)
      end
      {inverses, results}
    end

    private def run(object : Hash(String, JSON::Any), index : Int32) : {Array(JSON::Any), JSON::Any}
      case op = object["op"].as_s
      when "move", "rename"
        entry = asset(object, "asset", index)
        from = entry.path
        target = target_path(op, entry, object, index)
        check_free(entry, target, index)
        moved = database.move(entry.guid, target)
        {[operation("move", {"asset" => moved.guid, "to" => from})], summary(moved)}
      when "trash"
        entry = asset(object, "asset", index)
        users = dependents(entry)
        unless users.empty? || object["force"]?.try(&.as_bool?)
          raise error("#{entry.reference} is used by #{users.map(&.reference).join(", ")}", "asset_in_use", "#{index}.asset",
            code: "invalid")
        end
        trashed = database.trash(entry.guid, trash_directory)
        {[operation("restore", {"guid" => trashed.guid})], JSON.parse(trashed.to_json)}
      when "restore"
        guid = text(object, "guid", index)
        unless database.trashed(trash_directory).any?(&.guid.==(guid))
          raise error("#{guid} is not in the trash", "not_in_trash", "#{index}.guid")
        end
        restored = database.restore(guid, trash_directory)
        {[operation("trash", {"asset" => restored.guid, "force" => true})], summary(restored)}
      when "reimport"
        results = assets_of(object, index).map do |entry|
          begin
            database.reimport(entry.guid)
          rescue ex : Exception
            raise error("Could not import #{entry.reference}: #{ex.message}", "import_failed", "#{index}.assets", code: "invalid")
          end
          summary(entry)
        end
        {[] of JSON::Any, JSON::Any.new(results)}
      else
        settings(op, object, index)
      end
    end

    # Changes import settings of the operation's assets as one
    # transaction on their sidecar documents, then saves them.
    private def settings(op : String, object : Hash(String, JSON::Any), index : Int32) : {Array(JSON::Any), JSON::Any}
      entries = settings_targets(object, index)
      changes = settings_operations(op, object, index)
      inverses = entries.map do |entry|
        operation("replace_settings", {"asset" => entry.guid, "settings" => @session.import_settings(entry.guid).document.tree})
      end
      parts = entries.map { |entry| TransactionPart.new(@session.sidecar_reference(entry.guid), changes) }
      transaction = @session.transact(describe([JSON::Any.new(object)]), parts)
      @session.save_transaction(transaction)
      result = entries.to_h { |entry| {entry.reference, @session.import_settings(entry.guid).document.tree} }
      {inverses, JSON::Any.new({"settings" => JSON::Any.new(result)})}
    end

    private def settings_operations(op : String, object : Hash(String, JSON::Any), index : Int32) : Array(JSON::Any)
      case op
      when "replace_settings"
        [operation("replace", {"settings" => field(object, "settings", index)})]
      when "set_platform_override"
        platform = text(object, "platform", index)
        values(object, index).map do |key, value|
          if value.raw.nil?
            operation("unset_platform", {"platform" => platform, "key" => key})
          else
            operation("set_platform", {"platform" => platform, "key" => key, "value" => value})
          end
        end
      else
        values(object, index).map do |key, value|
          value.raw.nil? ? operation("unset", {"key" => key}) : operation("set", {"key" => key, "value" => value})
        end
      end
    end

    private def values(object : Hash(String, JSON::Any), index : Int32) : Hash(String, JSON::Any)
      field(object, "values", index).as_h? ||
        raise SceneData::Error.new("values must be an object", code: "invalid_value", path: "#{index}.values")
    end

    private def target_path(op : String, entry : Content::AssetDatabase::Entry, object : Hash(String, JSON::Any), index : Int32) : String
      return text(object, "to", index) if op == "move"
      name = text(object, "name", index)
      if name.empty? || name.includes?('/') || name.includes?('\\') || name.starts_with?('.')
        raise error("Invalid asset file name #{name.inspect}", "invalid_name", "#{index}.name", code: "invalid_value")
      end
      folder = File.dirname(entry.path)
      folder == "." ? name : "#{folder}/#{name}"
    end

    private def check_free(entry : Content::AssetDatabase::Entry, target : String, index : Int32) : Nil
      return if target == entry.path
      if File.exists?(File.join(database.root, target))
        raise error("#{target} already exists", "path_taken", "#{index}.to", code: "duplicate")
      end
    end

    private def check_idle : Nil
      if @session.refreshing?
        raise error("Project assets are importing; try again when the import finishes", "busy")
      end
      unless @session.saved?
        raise error("Save open scenes and documents before moving, trashing or restoring assets", "busy")
      end
    end

    # Starts a background refresh after moves, trash and restore, so open
    # documents rebuild against the changed library.
    private def finish(operations : Array(JSON::Any)) : Nil
      @session.refresh if structural?(operations) && !@session.refreshing?
    end

    # Whether *operations* move files (moves, renames, trash, restore).
    private def structural?(operations : Array(JSON::Any)) : Bool
      operations.any? { |operation| operation["op"]?.try(&.as_s?).in?("move", "rename", "trash", "restore") }
    end

    private def parse(operation : JSON::Any, index : Int32) : Hash(String, JSON::Any)
      object = operation.as_h? || raise SceneData::Error.new("Operation #{index} must be an object", code: "invalid_json", path: index.to_s)
      op = object["op"]?.try(&.as_s?) || raise SceneData::Error.new("Operation #{index} needs an op", code: "missing_property", path: "#{index}.op")
      unless OPERATIONS.includes?(op)
        raise SceneData::Error.new("Unknown asset operation #{op}", code: "invalid_value", path: "#{index}.op",
          expected: OPERATIONS.join(", "), actual: op)
      end
      object
    end

    private def asset(object : Hash(String, JSON::Any), key : String, index : Int32) : Content::AssetDatabase::Entry
      reference = text(object, key, index)
      database.entry?(reference) || raise error("Unknown asset #{reference}", "unknown_asset", "#{index}.#{key}", code: "invalid_value")
    end

    private def assets_of(object : Hash(String, JSON::Any), index : Int32) : Array(Content::AssetDatabase::Entry)
      list = field(object, "assets", index).as_a? ||
             raise SceneData::Error.new("assets must be an array", code: "invalid_value", path: "#{index}.assets")
      entries = list.flat_map do |item|
        pattern = item.as_s? || raise SceneData::Error.new("assets lists references", code: "invalid_value", path: "#{index}.assets")
        if pattern.includes?('*') || pattern.includes?('?')
          database.entries.select { |entry| File.match?(pattern, entry.path) }
        else
          [database.entry?(pattern) || raise error("Unknown asset #{pattern}", "unknown_asset", "#{index}.assets", code: "invalid_value")]
        end
      end.uniq!(&.guid)
      raise error("No asset matches #{list.map(&.to_s).join(", ")}", "unknown_asset", "#{index}.assets", code: "invalid_value") if entries.empty?
      entries
    end

    # The assets a settings operation changes: its `asset`, or its `assets`.
    private def settings_targets(object : Hash(String, JSON::Any), index : Int32) : Array(Content::AssetDatabase::Entry)
      object.has_key?("asset") ? [asset(object, "asset", index)] : assets_of(object, index)
    end

    private def text(object : Hash(String, JSON::Any), key : String, index : Int32) : String
      field(object, key, index).as_s? || raise SceneData::Error.new("#{key} must be text", code: "invalid_value", path: "#{index}.#{key}")
    end

    private def field(object : Hash(String, JSON::Any), key : String, index : Int32) : JSON::Any
      object[key]? || raise SceneData::Error.new("Operation #{index} needs #{key}", code: "missing_property", path: "#{index}.#{key}")
    end

    private def operation(op : String, fields : Hash(String, _)) : JSON::Any
      result = {"op" => JSON::Any.new(op)}
      fields.each do |key, value|
        result[key] = value.is_a?(JSON::Any) ? value : JSON::Any.new(value)
      end
      JSON::Any.new(result)
    end

    private def error(message : String, domain_code : String, path : String? = nil, *, code : String = "invalid") : SceneData::Error
      SceneData::Error.new(message, code: code, path: path, domain: DOMAIN, domain_code: domain_code)
    end

    private def wrap(failure : Exception, index : Int32) : Exception
      case failure
      when SceneData::Error    then failure
      when Content::AssetError then error(failure.message || "The asset database refused the change", "asset_error", index.to_s)
      when IO::Error           then error(failure.message || "The change could not be written", "busy", index.to_s)
      else                          failure
      end
    end

    private def describe(operations : Array(JSON::Any)) : String
      ops = operations.compact_map { |operation| operation["op"]?.try(&.as_s?) }.uniq!
      words = ops.map(&.gsub('_', ' '))
      "Assets: #{words.join(", ")}"
    end
  end
end

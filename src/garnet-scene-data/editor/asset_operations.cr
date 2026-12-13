require "json"
require "./session"
require "./jobs"
require "random/secure"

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
  #   {"op": "reimport", "assets": ["hero"]},
  #   {"op": "move_folder", "from": "art/old_props", "to": "art/props/legacy"},
  #   {"op": "rename_folder", "folder": "art/props/legacy", "name": "old"},
  #   {"op": "set_labels", "assets": ["meshes/coast/*"], "add": ["biome:coast"], "remove": ["wip"]},
  #   {"op": "replace_labels", "asset": "hero", "labels": ["keep"]},
  #   {"op": "apply_preset", "assets": ["textures/ui/*"], "preset": "ui_sprite"},
  #   {"op": "compact_settings", "assets": ["*"]},
  #   {"op": "add_files", "files": ["/Users/me/Desktop/crate.png"], "folder": "props"},
  #   {"op": "remove_files", "paths": ["props/crate.png"]}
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
  # * Folder moves and renames move every asset in the folder, keeping
  #   GUIDs and rewriting references by path into, out of and within it
  #   (`Content::AssetDatabase#plan_move_folder`).
  # * Labels live in the sidecars; `set_labels` adds and removes some on
  #   many assets, `replace_labels` sets one asset's list.
  # * `apply_preset` copies an import preset's settings (see
  #   `AssetLibraryDocument`) into each asset of the preset's kind;
  #   `compact_settings` rewrites sidecars without values that only repeat
  #   importer defaults. Both are settings transactions, like `set_settings`.
  # * `add_files` copies files from outside the project (dropped from the
  #   OS) into an asset folder and imports them in the background;
  #   `remove_files`, its inverse, deletes such copies again.
  #
  # Failures raise `SceneData::Error` with a domain code from
  # `ERROR_CODES` (domain `"assets"`). Moves, trash and restore need every
  # open document saved and no import running (`busy`), and start a
  # background refresh. Use from the editor thread.
  class AssetOperations
    DOMAIN = "assets"

    # The domain codes of `SceneData::Error`s these operations raise.
    ERROR_CODES = {
      "unknown_asset"  => "No asset has that logical ID, GUID or path",
      "path_taken"     => "Another file already has the target path",
      "invalid_name"   => "The new file name is empty, hidden or has a folder in it",
      "asset_in_use"   => "Other assets depend on the asset being trashed; pass force to trash it anyway",
      "not_in_trash"   => "The GUID to restore is not in the project's trash",
      "busy"           => "Assets are importing, or an open document has unsaved edits",
      "import_failed"  => "The asset's importer rejected it; its last good artifact stays in use",
      "asset_error"    => "The asset database refused the change",
      "unknown_folder" => "No folder has that asset path",
      "unknown_preset" => "No import preset has that name",
      "preset_kind"    => "The preset is for another kind of asset",
      "missing_file"   => "A file to add does not exist",
    }

    OPERATIONS = {"set_settings", "set_platform_override", "replace_settings", "move", "rename", "trash", "restore", "reimport",
                  "move_folder", "rename_folder", "set_labels", "replace_labels", "apply_preset", "compact_settings",
                  "add_files", "remove_files"}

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
        when "move_folder", "rename_folder"
          from, to = folder_paths(op, object, index)
          JSON.parse(database.plan_move_folder(from, to).to_json)
        when "set_labels", "replace_labels"
          changes = label_changes(op, object, index)
          JSON::Any.new({"labels" => JSON::Any.new(changes.to_h { |entry, labels| {entry.reference, labels_json(labels)} })})
        when "add_files"
          JSON::Any.new({"files"  => JSON::Any.new(source_files(object, index).map { |path| JSON::Any.new(path) }),
                         "folder" => JSON::Any.new(object["folder"]?.try(&.as_s?) || "")})
        when "compact_settings"
          previews = assets_of(object, index).to_h do |entry|
            {entry.reference, @session.import_settings(entry.guid).document.preview([] of JSON::Any)}
          end
          JSON::Any.new({"settings" => JSON::Any.new(previews)})
        when "set_settings", "set_platform_override", "replace_settings", "apply_preset"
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
        run_library(op, object, index)
      end
    end

    # Runs a folder, label, file or settings operation.
    private def run_library(op : String, object : Hash(String, JSON::Any), index : Int32) : {Array(JSON::Any), JSON::Any}
      case op
      when "move_folder", "rename_folder"
        from, to = folder_paths(op, object, index)
        moved = database.move_folder(from, to)
        {[operation("move_folder", {"from" => to, "to" => from})],
         JSON::Any.new({"from" => JSON::Any.new(from), "to" => JSON::Any.new(to),
                        "assets" => JSON::Any.new(moved.map { |entry| summary(entry) })})}
      when "set_labels", "replace_labels"
        changes = label_changes(op, object, index)
        inverses = changes.map { |entry, _| operation("replace_labels", {"asset" => entry.guid, "labels" => labels_json(entry.labels)}) }
        changes.each { |entry, labels| database.update(entry.guid, labels: labels) }
        {inverses, JSON::Any.new(changes.to_h { |entry, labels| {entry.reference, labels_json(labels)} })}
      when "add_files"
        folder = object["folder"]?.try(&.as_s?) || ""
        copied = database.copy_in(source_files(object, index), folder)
        paths = JSON::Any.new(copied.map { |path| JSON::Any.new(path) })
        {[operation("remove_files", {"paths" => paths})], JSON::Any.new({"paths" => paths})}
      when "remove_files"
        remove_files(object, index)
      when "compact_settings"
        compact(object, index)
      else
        settings(op, object, index)
      end
    end

    # The folder a folder move takes, and where to.
    private def folder_paths(op : String, object : Hash(String, JSON::Any), index : Int32) : {String, String}
      from = text(object, op == "move_folder" ? "from" : "folder", index).strip('/')
      if from.empty? || !Dir.exists?(File.join(database.root, from))
        raise error("No folder #{from}", "unknown_folder", "#{index}.from", code: "invalid_value")
      end
      to = if op == "move_folder"
             text(object, "to", index).strip('/')
           else
             name = text(object, "name", index)
             if name.empty? || name.includes?('/') || name.includes?('\\') || name.starts_with?('.')
               raise error("Invalid folder name #{name.inspect}", "invalid_name", "#{index}.name", code: "invalid_value")
             end
             parent = File.dirname(from)
             parent == "." ? name : "#{parent}/#{name}"
           end
      if File.exists?(File.join(database.root, to))
        raise error("#{to} already exists", "path_taken", "#{index}.to", code: "duplicate")
      end
      {from, to}
    end

    # An asset a label operation changes, with the labels it gets.
    alias LabelChange = {Content::AssetDatabase::Entry, Array(String)}

    # Each asset a label operation changes, with the labels it gets.
    private def label_changes(op : String, object : Hash(String, JSON::Any), index : Int32) : Array(LabelChange)
      changes = [] of LabelChange
      if op == "replace_labels"
        changes << {asset(object, "asset", index), clean_labels(strings(object, "labels", index))}
        return changes
      end
      add = object.has_key?("add") ? strings(object, "add", index) : [] of String
      remove = object.has_key?("remove") ? strings(object, "remove", index) : [] of String
      assets_of(object, index).each do |entry|
        changes << {entry, clean_labels(entry.labels.reject { |label| remove.includes?(label) } + add)}
      end
      changes
    end

    private def clean_labels(labels : Array(String)) : Array(String)
      labels.map(&.strip).reject!(&.empty?).uniq!
    end

    private def labels_json(labels : Array(String)) : JSON::Any
      JSON::Any.new(labels.map { |label| JSON::Any.new(label) })
    end

    private def strings(object : Hash(String, JSON::Any), key : String, index : Int32) : Array(String)
      list = field(object, key, index).as_a? || raise SceneData::Error.new("#{key} must be an array", code: "invalid_value", path: "#{index}.#{key}")
      list.map { |item| item.as_s? || raise SceneData::Error.new("#{key} lists text", code: "invalid_value", path: "#{index}.#{key}") }
    end

    # The files an `add_files` operation copies in; each must exist.
    private def source_files(object : Hash(String, JSON::Any), index : Int32) : Array(String)
      files = strings(object, "files", index)
      raise SceneData::Error.new("files can't be empty", code: "invalid_value", path: "#{index}.files") if files.empty?
      files.each do |path|
        raise error("#{path} does not exist", "missing_file", "#{index}.files", code: "invalid_value") unless File.exists?(path)
      end
      files
    end

    # Removes what `add_files` copied in (asset paths of files or folders;
    # a file's sidecar goes with it), keeping each in the trash folder so
    # the inverse can add it back, then rescans.
    private def remove_files(object : Hash(String, JSON::Any), index : Int32) : {Array(JSON::Any), JSON::Any}
      paths = strings(object, "paths", index)
      root = Path[database.root]
      targets = paths.map do |path|
        target = root.join(path).normalize
        unless target.parts.size > root.parts.size && target.parts[0, root.parts.size] == root.parts && File.exists?(target)
          raise SceneData::Error.new("#{path} is not a file or folder under the asset root", code: "invalid_value", path: "#{index}.paths")
        end
        target
      end
      held = File.join(trash_directory, "removed", Random::Secure.hex(8))
      Dir.mkdir_p(held)
      inverses = paths.zip(targets).map do |path, target|
        kept = File.join(held, target.basename)
        File.rename(target.to_s, kept)
        sidecar = target.to_s + Content::AssetDatabase::SIDECAR
        File.delete(sidecar) if File.exists?(sidecar)
        folder = File.dirname(path)
        operation("add_files", {"files" => JSON::Any.new([JSON::Any.new(kept)]), "folder" => JSON::Any.new(folder == "." ? "" : folder)})
      end
      database.scan
      {inverses, JSON::Any.new({"paths" => JSON::Any.new(paths.map { |path| JSON::Any.new(path) })})}
    end

    # Rewrites each asset's settings without values that repeat its
    # importer's defaults, as one transaction on their sidecar documents.
    private def compact(object : Hash(String, JSON::Any), index : Int32) : {Array(JSON::Any), JSON::Any}
      entries = assets_of(object, index).reject { |entry| database.pinned_defaults(entry.guid).empty? }
      return {[] of JSON::Any, JSON::Any.new({"settings" => JSON::Any.new({} of String => JSON::Any)})} if entries.empty?
      inverses = entries.map do |entry|
        operation("replace_settings", {"asset" => entry.guid, "settings" => @session.import_settings(entry.guid).document.tree})
      end
      parts = entries.map do |entry|
        tree = @session.import_settings(entry.guid).document.tree
        TransactionPart.new(@session.sidecar_reference(entry.guid), [operation("replace", {"settings" => tree})])
      end
      @session.save_transaction(@session.transact(describe([JSON::Any.new(object)]), parts))
      result = entries.to_h { |entry| {entry.reference, @session.import_settings(entry.guid).document.tree} }
      {inverses, JSON::Any.new({"settings" => JSON::Any.new(result)})}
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
      when "apply_preset"
        preset = preset(object, index)
        settings_targets(object, index).each do |entry|
          next if entry.kind == preset.kind
          raise error("Preset #{preset.name} is for #{preset.kind} assets, not #{entry.kind} (#{entry.reference})", "preset_kind",
            "#{index}.assets", code: "invalid_value")
        end
        [operation("replace", {"settings" => preset.settings})]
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

    private def preset(object : Hash(String, JSON::Any), index : Int32) : AssetLibraryDocument::Preset
      name = text(object, "preset", index)
      @session.asset_library.document.preset?(name) ||
        raise error("No import preset named #{name}", "unknown_preset", "#{index}.preset", code: "invalid_value")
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
      operations.any? do |operation|
        operation["op"]?.try(&.as_s?).in?("move", "rename", "trash", "restore", "move_folder", "rename_folder", "add_files", "remove_files")
      end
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

module Garnet::Editor
  # Each editor writes its own snapshot. A pending draft from another run
  # must never prevent this run from protecting newer edits.
  class UIRecovery
    record Edit, key : String, text : String, original : String, selected : String?, component : String?,
      multi : Array(String), device : String, local : Bool, state : String do
      include JSON::Serializable
    end

    record Snapshot, base : String, tree : JSON::Any, field : Edit? do
      include JSON::Serializable
    end

    getter pending : Snapshot?
    getter field : Edit?
    getter? damaged = false
    @saved : UInt64?
    @directory : String
    @prefix : String
    @path : String
    @source : String?
    @digest : String?

    def initialize(@project : Project, guid : String)
      @directory = @project.local_path(".garnet/recovery/ui")
      @prefix = "#{Content.sha256(guid)}-"
      @path = File.join(@directory, "#{@prefix}#{Random::Secure.hex(8)}.json")
      discover
    end

    private def discover
      return unless Dir.exists?(@directory)
      names = Dir.children(@directory).select { |name| name.starts_with?(@prefix) && name.ends_with?(".json") }
      paths = names.map { |name| @project.local_path(".garnet/recovery/ui/#{name}") }
      paths.reject!(&.==(@path)).sort_by! { |path| File.info(path).modification_time }
      paths.reverse_each do |path|
        contents = File.read(path)
        @pending = Snapshot.from_json(contents)
        @digest = Content.sha256(contents)
        @source = path
        return
      rescue JSON::ParseException
        @damaged = true
      end
    end

    def discard
      path = @source || return
      if File.file?(path)
        raise IO::Error.new("Recovery draft changed in another editor") unless Content.sha256(File.read(path)) == @digest
        File.delete(path)
      end
      @source = @digest = @pending = nil
      discover
    end

    def field=(value : Edit?)
      @field = value
      @saved = nil
    end

    def checkpoint(file : AssetFile, input : Edit?)
      input ||= @field
      stamp = {file.document.revision, file.disk_revision, file.dirty?, input}.hash
      return if @saved == stamp
      if file.dirty? || input
        Dir.mkdir_p(@directory)
        data = Snapshot.new(file.disk_revision, file.document.tree, input)
        Garnet::Editor.write_atomic(@path) { |io| data.to_json(io) }
      else
        File.delete?(@path)
      end
      @saved = stamp
    end
  end

  class UIBuilder
    @recoveries = {} of String => UIRecovery
    @recovery : UIRecovery?
    @copy_source : UIRecovery?
    @last_checkpoint = Time.instant
    @field_inputs = {} of U::Interaction => Tuple(String, String, U::TextField)
    @recovery_panel = H.row(wrap: true)

    private def open_recovery(session, entry, file)
      @recovery = nil
      recovery = @recoveries[entry.guid] ||= UIRecovery.new(session.project, entry.guid)
      @recovery = recovery
      # Save All can commit this asset while a different mode is active.
      # Only retire exact saved snapshots, never pending inspector text.
      unless file.dirty?
        while draft = recovery.pending
          break if draft.field || draft.tree != file.document.tree
          recovery.discard
        end
      end
      note("Skipped a damaged recovery draft", true) if recovery.damaged?
    rescue error
      problem(error)
    end

    # A buffer can contain a value that isn't valid yet. Record it separately
    # without firing blur, changing history, or writing the project asset.
    private def pending_input
      @field_inputs.each do |state, (key, original, input)|
        next unless state.focused? && input.buffer.text != original
        next if key.starts_with?("data:") || key.in?("sample", "motion-flag", "locale-search")
        return UIRecovery::Edit.new(key: key, text: input.buffer.text, original: original,
          selected: @selected, component: @component, multi: @multi.to_a,
          device: @device, local: @local_size, state: @state)
      end
      nil
    end

    private def checkpoint_if_due
      checkpoint if Time.instant - @last_checkpoint >= 1.second
    end

    def checkpoint : Nil
      @last_checkpoint = Time.instant
      recovery = @recovery || return
      file = current.as?(AssetFile) || return
      recovery.checkpoint(file, pending_input)
    rescue error
      problem(error)
    end

    private def restore_draft(file, source)
      data = source.pending || return
      recovery = @recovery || return
      field = data.field
      replace_screen(file, data.tree)
      if field
        @component = field.component
        @selected = field.selected
        @multi = field.multi.to_set
        @local_size = field.local
        @device = field.device
        @state = field.state
      end
      recovery.field = field
      recovery.checkpoint(file, field)
      source.discard
      note("Recovered unsaved edits")
    rescue error
      problem(error)
    end

    private def recover(file, source, copy)
      if copy
        @copy_source = source if create(file.kind, "recovered")
      else
        raise IO::Error.new("Save current changes first") if file.dirty?
        file.check_disk_revision!
        restore_draft(file, source)
      end
    rescue error
      problem(error)
    end

    private def recovery_controls(file, screen)
      row = @recovery_panel
      row.children.to_a.each(&.kill!)
      recovery = @recovery
      row << row[U::Style].with_display(false)
      return unless recovery && file.is_a?(AssetFile)
      return unless recovery.pending || recovery.field
      row << row[U::Style].with_display(true)
      if field = recovery.field
        recovery_input(row, recovery, field, screen)
      elsif draft = recovery.pending
        changed = draft.base != file.disk_revision
        copy = changed || file.dirty?
        label = changed ? "Draft available · source changed" : "Unsaved draft available"
        row << H.flex_label(context.font, label, color: H::ACCENT)
        row << button(copy ? "Recover copy" : "Restore", copy ? "recover-copy" : "recover", false, :default, !@pending) { recover(file, recovery, copy) }
        row << button("Discard", "discard-draft") { discard_draft(recovery) }
      end
    end

    private def discard_draft(recovery)
      recovery.discard
      note("Discarded draft")
    rescue error
      problem(error)
    end

    private def recovery_input(row, recovery, field, screen)
      key = field.key
      row << H.text_label(context.font, "Recovered · #{key}", color: H::ACCENT)
      match = @field_inputs.find { |_, (id, original, _)| id == key && original == field.original }
      input, editor = recovery_editor(field, screen, match)
      row << editor
      enabled = match && !key.in?("key-time", "key-value") && field.selected == @selected && field.component == @component &&
                field.state == @state && field.local == @local_size &&
                field.device == @device && field.multi.to_set == @multi
      row << button("Apply", "recover-field", false, :default, !!enabled) do
        if match
          state, binding = match
          target = binding[2]
          target.buffer.replace_all(input.buffer.text)
          @error = false
          @field_commits[state].call
          finish_input(recovery) unless @error
        end
      end
      row << button("Dismiss", "dismiss-field") { finish_input(recovery) }
    end

    private def recovery_editor(field, screen, match)
      multiline = field.text.includes?('\n') || match.try(&.[1][2].buffer.multiline?)
      node = UIDocument.find(screen, field.selected) if screen && multiline
      font = node ? caption_font(node) : context.font
      H.text_input(font, field.text, grow: 1_f32, name: "Recovered text", test_id: "ui-recovered-text",
        multiline_height: multiline ? 58_f32 : nil) { }
    end

    private def finish_input(recovery)
      recovery.field = nil
      checkpoint
      @seen = nil
    end
  end
end

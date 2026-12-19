module Garnet::Editor
  # Prepared on demand. Loading the panel does not open every clip for
  # editing. Only the files in an explicit rebind plan enter the session.
  class AnimationAudit
    alias D = SceneData
    alias A = Garnet::Animation
    getter targets = {} of String => Hash(String, Array(String))
    getter issues = [] of String

    def initialize(@session : ProjectSession)
      @session.database.entries(D::AnimClipDocument::KIND).each do |entry|
        clip = read(entry.reference)
        D::AnimationBinding.binding_paths(clip).each do |path|
          target, type, _ = D::AnimationBinding.resolve_track_path(path) || next
          next unless target && target.starts_with?('@')
          refs = @targets[target.lchop] ||= {} of String => Array(String)
          types = refs[entry.reference] ||= [] of String
          types << type unless types.includes?(type)
        end
      rescue error : Exception
        @issues << "#{entry.reference} · #{error.message}"
      end
    end

    def read(id)
      if file = @session.open_document?(id)
        return file.document.as(D::AnimClipDocument).clip
      end
      entry = @session.database.entry(id)
      A::PropertyClip.from_json(File.read(File.join(@session.database.root, entry.path)))
    end

    def plan(from : String, to : String, document : D::Document)
      raise ArgumentError.new("Resolve unreadable clips before bulk editing") unless issues.empty?
      raise ArgumentError.new("Choose a different node") if from == to
      available = document.component_types(to)
      op = JSON.parse({op: "rebind_target", from: from, to: to}.to_json)
      parts = @targets[from].map do |ref, types|
        missing = types - available
        raise ArgumentError.new("#{ref} needs #{missing.join(", ")}") unless missing.empty?
        file = @session.document(ref)
        TransactionPart.new(ref, [op], file.document.revision)
      end
      @session.check_transaction(parts)
      parts
    end

    private def self.track_diff(path, left, right)
      return "+ #{path}" unless left
      return "- #{path}" unless right
      original = left.keyframes.to_h { |key| {key.time, key.to_json_any} }
      edited = right.keyframes.to_h { |key| {key.time, key.to_json_any} }
      changed = (original.keys | edited.keys).select { |time| original[time]? != edited[time]? }
      "#{path} · #{changed.size} edits at #{changed.first(3).map(&.round(3)).join(", ")}s"
    end

    def self.differences(left : A::PropertyClip, right : A::PropertyClip)
      rows = [] of String
      rows << "Duration   #{left.duration}s to #{right.duration}s" unless left.duration == right.duration
      rows << "FPS   #{left.frame_rate} to #{right.frame_rate}" unless left.frame_rate == right.frame_rate
      rows << "Loop   #{left.looping?} to #{right.looping?}" unless left.looping? == right.looping?
      before = left.tracks.to_h { |track| {track.path, track} }
      after = right.tracks.to_h { |track| {track.path, track} }
      (before.keys | after.keys).sort!.each do |path|
        a, b = before[path]?, after[path]?
        next if a.try(&.to_json_any) == b.try(&.to_json_any)
        rows << track_diff(path, a, b)
      end
      rows << "Sprite sheet changed" if left.sprite.try(&.to_json) != right.sprite.try(&.to_json)
      rows << "Events changed" if left.events != right.events
      rows << "Markers changed" if left.markers != right.markers
      rows << "Drivers changed" if left.links != right.links
      rows
    end
  end

  class AnimationMode
    @audit : AnimationAudit?
    @audit_rows = [] of String
    @audit_from : String?
    @audit_to : String?
    @audit_parts = [] of TransactionPart
    @audit_saved : Transaction?
    @audit_query = ""

    private def reset_audit
      @audit = nil
      @audit_rows.clear
      @audit_parts.clear
      @audit_from = @audit_to = nil
      @ui_revision &+= 1
    end

    private def audit_panel(scroll, font, cb)
      session = context.session || return
      scroll << UIHelp.action_button(font, @audit ? "‹ Inspector" : "Project dependencies…", variant: :quiet, test_id: "anim-dependencies") do
        if @audit
          reset_audit
        else
          @preview.pause
          @audit = AnimationAudit.new(session)
          @ui_revision &+= 1
        end
      end
      audit = @audit || return
      scroll << UIHelp.section_card(font, "Dependencies", cb) do |card|
        dependency_rows(card, font, audit, session, cb)
      end
      scroll << UIHelp.section_card(font, "Rebind across clips", cb) do |card|
        UIHelp.inspector_page(card, font, "errors", audit.issues, cb, &.to_s).each { |error| card << UIHelp.text_label(font, error, color: REC_RED) }
        binding_review(card, font, audit, cb)
      end
    end

    private def dependency_rows(card, font, audit, session, cb)
      id = @active_reference || return
      db = session.database
      entries = animation_asset_entries
      clips = index_clips(entries.select { |entry| entry.kind == D::AnimClipDocument::KIND })
      owners = entries.select { |entry| entry.kind == D::AnimGraphDocument::KIND && controller_clips(entry, clips).any?(&.reference.==(id)) }
      refs = (db.dependents(id) + owners.map(&.reference)).uniq!
      card << UIHelp.text_label(font, "Used by · #{refs.size}", muted: true)
      UIHelp.inspector_page(card, font, "owners", refs, cb, &.to_s).each { |ref| dependency_link(card, font, ref) }
      dependencies = db.dependencies(id).map { |guid| db.entry?(guid).try(&.reference) || guid }
      if active_graph_doc
        dependencies.concat(controller_clips(db.entry(id), clips).map(&.reference))
      elsif clip = active_clip_doc.try(&.clip)
        clip.sprite.try { |sheet| dependencies << sheet.texture }
        card << UIHelp.action_button(font, "Compare with clip…", test_id: "anim-compare") do
          context.pick_asset("Compare clips", kinds: [D::AnimClipDocument::KIND]) do |ref|
            rows = AnimationAudit.differences(clip, audit.read(ref))
            @audit_rows = ["#{ref} · #{rows.size} changes"] + rows
            @preview.inspector_filters.delete("changes")
            @preview.inspector_pages.delete("changes")
            @ui_revision &+= 1
          rescue ex : Exception
            context.report(ex)
          end
        end
        UIHelp.inspector_page(card, font, "changes", @audit_rows, cb, &.to_s).each { |row| card << UIHelp.text_label(font, row, size: 11_f32) }
      end
      card << UIHelp.text_label(font, "Uses · #{dependencies.uniq!.size}", muted: true)
      UIHelp.inspector_page(card, font, "references", dependencies, cb, &.to_s).each { |ref| dependency_link(card, font, ref) }
    end

    private def dependency_link(card, font, ref)
      kind = context.session.try(&.database.entry?(ref)).try(&.kind)
      if kind.in?(D::AnimGraphDocument::KIND, D::AnimClipDocument::KIND)
        card << UIHelp.action_button(font, ref, variant: :quiet, tooltip: ref) { open_asset(ref) }
      else
        card << UIHelp.text_label(font, ref, muted: true)
      end
    end

    private def binding_review(card, font, audit, cb)
      if transaction = @audit_saved
        card << UIHelp.action_button(font, "Save repaired clips", test_id: "anim-repair-save") do
          if session = context.session
            raise ArgumentError.new("Review newer edits before saving") unless session.transactions.current?(transaction)
            session.save_transaction(transaction)
            @audit_saved = nil
            @ui_revision &+= 1
          end
        rescue ex : Exception
          context.report(ex)
        end
      end
      from = @audit_from
      unless from
        card << UIHelp.text_label(font, "Scene targets · #{audit.targets.size}", muted: true)
        UIHelp.inspector_page(card, font, "targets", audit.targets.keys, cb, &.to_s).each do |id|
          refs = audit.targets[id]
          status = context.document.preview[id]? ? "" : "Missing · "
          card << UIHelp.action_button(font, "#{status}#{id} · #{refs.size}", test_id: "anim-audit:#{id}") do
            @audit_from = id
            @audit_query = ""
            @ui_revision &+= 1
          end
        end
        return
      end
      card << UIHelp.action_button(font, "‹ #{from}", variant: :quiet) do
        @audit_from = @audit_to = nil
        @audit_parts.clear
        @ui_revision &+= 1
      end
      if to = @audit_to
        confirm_repair(card, font, from, to, cb)
      else
        repair_picker(card, font, audit, from)
      end
    end

    private def repair_picker(card, font, audit, from)
      card << UIHelp.input_field(font, @audit_query, placeholder: "Find replacement…", width: 170_f32) do |text|
        @audit_query = text.strip.downcase
        @ui_revision &+= 1
      end
      matches = context.document.nodes.select { |node| node.id != from && "#{node.id} #{node.name}".downcase.includes?(@audit_query) }
      matches.first(10).each do |node|
        card << UIHelp.action_button(font, node.id, variant: :quiet, test_id: "anim-replace:#{node.id}") do
          @audit_parts = audit.plan(from, node.id, context.document)
          @audit_to = node.id
          @ui_revision &+= 1
        rescue ex : Exception
          context.report(ex)
        end
      end
      card << UIHelp.text_label(font, "Search to narrow #{matches.size} nodes", muted: true) if matches.size > 10
    end

    private def confirm_repair(card, font, from, to, cb)
      card << UIHelp.text_label(font, "#{from} to #{to}", color: FADE_AMBER)
      UIHelp.inspector_page(card, font, "clips", @audit_parts, cb, &.document).each { |part| card << UIHelp.text_label(font, part.document, size: 11_f32) }
      card << UIHelp.text_label(font, "One undo step · save separately", muted: true)
      card << UIHelp.action_button(font, "Apply to #{@audit_parts.size} clips", test_id: "anim-bulk-rebind") do
        session = context.session || next
        fresh = AnimationAudit.new(session)
        raise ArgumentError.new("Bindings changed. Review again.") unless fresh.plan(from, to, context.document) == @audit_parts
        @audit_saved = context.workspace.transact("Rebind #{from} to #{to}", @audit_parts.dup)
        reset_audit
        @audit = AnimationAudit.new(session)
      rescue ex : Exception
        context.report(ex)
      end
    end
  end
end

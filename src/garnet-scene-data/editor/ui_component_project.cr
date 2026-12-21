require "./ui_screen_diff"
require "./ui_component_links"

module Garnet::Editor
  # A review owns only snapshots. Applying a review rechecks both the saved
  # source and every destination before starting one workspace transaction.
  class UIComponentReview
    getter changes = {} of String => Array(UIScreenDiff::Change)
    getter source : String
    @library : JSON::Any
    @parts = [] of TransactionPart
    @requests = {} of String => Array(String)
    @repairs = {} of String => UIComponentLinks::Repairs
    getter conflicts = {} of String => UIComponentLinks::MissingTarget
    @snapshots = {} of String => JSON::Any

    def initialize(@session : ProjectSession, @source : String)
      @library = saved_library
    end

    private def saved_library
      file = @session.document(@source)
      raise ArgumentError.new("Save #{@source} before linking components") if file.dirty?
      file.as(AssetFile).check_disk_revision!
      file.document.tree
    end

    def review(reference : String, names : Array(String))
      raise ArgumentError.new("Cannot link a screen to itself") if reference == @source
      file = @session.document(reference)
      file.as(AssetFile).check_disk_revision!
      before = file.document.tree
      draft = before.clone
      @requests[reference] = names
      repairs = @repairs[reference] ||= UIComponentLinks::Repairs.new
      links = UIComponentLinks.new(draft, repairs)
      links.pull(@source, @library, names)
      return if draft == before
      UIDocument.new("ui", draft).validate
      @snapshots[reference] = before
      title = file.dirty? ? "#{reference} · includes unsaved edits" : reference
      @changes[title] = UIScreenDiff.new(before, draft).changes
      operation = JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => draft})
      @parts << TransactionPart.new(reference, [operation], file.document.revision)
    rescue error : UIComponentLinks::MissingTarget
      @conflicts[reference] = error
    rescue error
      raise ArgumentError.new("#{reference} · #{error.message}")
    end

    def retarget(reference, target)
      conflict = @conflicts[reference]
      raise ArgumentError.new("Incompatible replacement") unless conflict.candidates.includes?(target)
      @repairs[reference][{conflict.component, conflict.layer}] = target
      @conflicts.delete(reference)
      review(reference, @requests[reference])
    rescue error
      @conflicts[reference] = conflict if conflict
      raise error
    end

    def apply(workspace)
      raise ArgumentError.new("Resolve component conflicts first") unless @conflicts.empty?
      raise ArgumentError.new("Review the changed source again") unless @library == saved_library
      @snapshots.each do |reference, snapshot|
        file = @session.document(reference)
        file.as(AssetFile).check_disk_revision!
        unless file.document.tree == snapshot
          raise ArgumentError.new("Review changes to #{reference} again")
        end
      end
      workspace.transact("Link components from #{@source}", @parts)
    end
  end

  # Scan only when the designer asks. Unopened files stay out of the session
  # and open files use their draft so unsaved links participate in updates.
  class UIComponentProject
    getter available = {} of String => Array(String)
    getter consumers = {} of String => Array(String)
    getter issues = [] of String

    def initialize(session : ProjectSession, current : String)
      session.database.entries("ui").each do |entry|
        next if entry.reference == current
        begin
          data = session.open_document?(entry.reference).try(&.document.tree) ||
                 JSON.parse(File.read(File.join(session.database.root, entry.path)))
          index(entry.reference, data, current)
        rescue error
          @issues << "#{entry.reference} · #{error.message}"
        end
      end
    end

    private def index(reference, data, current)
      links = data["component_links"]?.try(&.as_h) || {} of String => JSON::Any
      names = (data["components"]?.try(&.as_h.keys) || [] of String) - links.keys
      @available[reference] = names.sort unless names.empty?
      users = links.select { |_, link| link["source"] == current }.keys
      @consumers[reference] = users.sort unless users.empty?
    end
  end

  class UIBuilder
    @component_project : UIComponentProject?
    @link_review : UIComponentReview?
    @saved_changes : Array(UIScreenDiff::Change)?
    @change_page = 0
    @link_transaction : Transaction?

    private def close_component_project
      @component_project = nil
      @link_review = nil
      @saved_changes = nil
      @change_page = 0
      @seen = nil
    end

    private def browse_components
      flush_field
      session = context.session || return
      reference = @active_reference || return
      close_component_project
      @component_project = UIComponentProject.new(session, reference)
    rescue error
      problem(error)
    end

    private def project_components(project, data)
      line = H.row
      line << button("‹  Inspector", "close-components") { close_component_project }
      line << H.spacer
      line << button("Refresh", "scan-components") { browse_components }
      @properties << line
      if review = @link_review
        return show_component_review(review)
      elsif saved = @saved_changes
        heading(@properties, "Saved → Current")
        render_differences(saved)
        return
      end
      @properties << button("Compare with saved screen", "diff-screen", enabled: !!current.try(&.dirty?)) do
        file = current || next
        @saved_changes = UIScreenDiff.new(JSON.parse(File.read(file.path)), file.document.tree).changes
        @seen = nil
      rescue error
        problem(error)
      end
      project.issues.each { |issue| @properties << H.text_label(context.font, issue, muted: true) }
      show_consumers(project) unless project.consumers.empty?
      data["component_links"]?.try &.as_h.each do |name, link|
        source = link["source"].as_s
        heading(@properties, "#{name}  ·  #{source}")
        row = H.row
        row << button("Review update", "review:#{name}") { review_component(source, name) }
        row << button("Make local", "unlink:#{name}") { unlink_component(name) }
        @properties << row
      end
      heading(@properties, "Project components")
      if project.available.empty?
        @properties << H.text_label(context.font, "No components in other screens.", muted: true)
      end
      project.available.each do |source, names|
        @properties << H.text_label(context.font, source, muted: true)
        names.each do |name|
          next if data["component_links"]?.try(&.[name]?.try(&.["source"])) == source
          row = H.row
          row << H.flex_label(context.font, name)
          row << button("Link", "link:#{source}:#{name}", false, :default) { review_component(source, name) }
          @properties << row
        end
      end
    end

    private def show_consumers(project)
      heading(@properties, "Linked screens")
      project.consumers.each do |reference, names|
        @properties << H.text_label(context.font, "#{reference}  ·  #{names.join(", ")}")
      end
      @properties << button("Review linked screens", "update-consumers", enabled: project.issues.empty?) do
        review = UIComponentReview.new(context.session || next, @active_reference || next)
        project.consumers.each { |ref, names| review.review(ref, names) }
        @link_review = review
        @seen = nil
      rescue error
        problem(error)
      end
    end

    private def review_component(source, name)
      review = UIComponentReview.new(context.session || return, source)
      review.review(@active_reference || return, [name])
      @link_review = review
      @seen = nil
    rescue error
      problem(error)
    end

    private def render_differences(changes, groups = nil)
      pages = {(changes.size + 7) // 8, 1}.max
      @change_page = @change_page.clamp(0, pages - 1)
      if pages > 1
        row = H.row
        row << button("Previous", "diff-prev", enabled: @change_page > 0) { @change_page -= 1; @seen = nil }
        row << H.flex_label(context.font, "#{@change_page + 1} / #{pages}")
        row << button("Next", "diff-next", enabled: @change_page + 1 < pages) { @change_page += 1; @seen = nil }
        @properties << row
      end
      offset = 0
      (groups || {"Screen" => changes}).each do |reference, items|
        first = {@change_page * 8 - offset, 0}.max
        last = {(@change_page + 1) * 8 - offset, items.size}.min
        offset += items.size
        next if last <= first
        heading(@properties, reference)
        items[first...last].each { |change| display_difference(change) }
      end
    end

    private def display_difference(change)
      card = U::Widgets.panel(U::Style.new(layout: L::Style.new(min_width: 0, padding: 6, gap: 2, shrink: 0), clip: true))
      card << U::BoxStyle.new(fill: H::INPUT_BG, radius: 3_f32)
      card << FieldDoc.new([change.label, change.detail].compact.join("\n"))
      title = H.row
      title << H.flex_label(context.font, change.label, size: 12_f32)
      card << title
      if value = change.detail
        row = H.row
        row << H.flex_label(context.font, value.gsub(/\s+/, " "), size: 12_f32, color: H::ACCENT)
        card << row
      end
      @properties << card
    end

    private def show_component_review(review)
      heading(@properties, "Changes from #{review.source}")
      if reference = review.conflicts.keys.first?
        return show_replacements(review, reference, review.conflicts[reference])
      end
      render_differences(review.changes.values.flatten, review.changes) unless review.changes.empty?
      if review.changes.empty?
        @properties << H.text_label(context.font, "Already up to date.", muted: true)
      else
        @properties << button("Apply changes", "apply-links", false, :primary) do
          transaction = review.apply(context.workspace)
          close_component_project
          @link_transaction = transaction unless transaction.includes?(@active_reference)
          note("Updated #{transaction.steps.size} #{transaction.steps.size == 1 ? "screen" : "screens"} · unsaved")
        rescue error
          problem(error)
        end
      end
      @properties << button("Cancel", "cancel-links") { browse_components }
    end

    private def show_replacements(review, reference, conflict)
      heading(@properties, reference)
      @properties << H.text_label(context.font, "Missing target · #{conflict.component}.#{conflict.layer}", color: H::ACCENT)
      if conflict.candidates.empty?
        @properties << H.text_label(context.font, "Restore the source layer or make it local.", muted: true)
      else
        @properties << H.text_label(context.font, "Move its overrides to a compatible layer", muted: true)
        conflict.candidates.each do |target|
          key = "retarget:#{conflict.component}:#{conflict.layer}:#{target}"
          @properties << button(target, key, false, :default) do
            review.retarget(reference, target)
            note("")
          rescue error
            problem(error)
          end
        end
      end
      @properties << button("Cancel", "cancel-links") { browse_components }
    end

    private def unlink_component(name)
      file = current || return
      data = file.document.tree
      links = data["component_links"].as_h
      links.delete(name)
      data.as_h.delete("component_links") if links.empty?
      replace_screen(file, data)
      close_component_project
      note("#{name} is now local")
    rescue error
      problem(error)
    end

    private def linked_screen_actions
      transaction = @link_transaction || return
      session = context.session || return
      return unless session.transactions.last_undo == transaction && session.transactions.current?(transaction)
      row = H.row
      row << button("Save linked screens", "save-links", false, :default) do
        session.save_transaction(transaction)
        @link_transaction = nil
        note("Saved linked screens")
      rescue error
        problem(error)
      end
      row << button("Undo update", "undo-links") do
        context.workspace.undo_transaction if session.transactions.last_undo == transaction
        @link_transaction = nil
        note("")
      rescue error
        problem(error)
      end
      panel << row
    end
  end
end

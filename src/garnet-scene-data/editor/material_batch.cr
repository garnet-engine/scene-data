module Garnet::Editor
  class MaterialsMode
    private record BatchRow, id : String, before : Float64, after : Float64, origin : String, inherited_from : Array(String)

    private class BatchDraft
      getter base : String
      property key : String
      property operation = "set"
      property amount = "0.5"
      getter excluded = Set(String).new

      def initialize(@base, @key)
      end

      def rows(session, sources)
        value = amount.to_f64?
        raise ArgumentError.new("Enter a finite number") unless value && value.finite?
        resolver = D::MaterialAssets::Resolver.new(session.registry, sources)
        sources.keys.sort!.compact_map do |id|
          chain = resolver.inheritance_chain(id)
          next unless chain.includes?(base)
          schema, resolved, origins = resolver.resolve_with_origins(id)
          field = session.registry.data_schema(schema).field?(key)
          next unless field && field.kind.number?
          raw = resolved[key]? || field.default
          next unless raw
          before = raw.as_f? || raw.as_i64.to_f64
          after = edit_value(field, before, value)
          BatchRow.new(id, before, after, origins[key], ancestors(chain, origins[key]))
        end
      end

      # A local value interrupts inheritance. Include its owner, but never
      # cross the selected family root, even when that root is an instance.
      private def ancestors(chain, origin)
        return [] of String if origin == "override"
        owner = origin.lchop("inherited:")
        limit = chain.index(base) || 0
        limit = {limit, chain.index(owner) || limit}.min if origin.starts_with?("inherited:")
        chain[1, limit]
      end

      private def edit_value(field, before, value)
        after = case operation
                when "scale" then before * value
                when "add"   then before + value
                else              value
                end
        raise ArgumentError.new("Result exceeds numeric range") unless after.finite?
        after = after.round if field.step == 1
        after.clamp(field.minimum || -Float64::INFINITY, field.maximum || Float64::INFINITY)
      end

      def inherits_change?(row)
        row.inherited_from.any? { |id| !excluded.includes?(id) }
      end

      def changes(rows)
        rows.reject { |row| excluded.includes?(row.id) || row.before == row.after || inherits_change?(row) }
      end
    end

    @batch : BatchDraft?

    private def batch_edit_current : Nil
      unless @open_kind == D::MaterialAssets::KIND && (ref = @open_reference)
        context.log("Open a base material or instance to batch edit its family")
        return
      end
      @batch = BatchDraft.new(ref, "roughness")
      invalidate
    end

    private def build_batch(panel, session, schema, batch)
      panel << make_label("Batch edit", size: 15_f32)
      panel << make_label("#{batch.base} and descendants", muted: true)
      fields = schema.fields.select(&.kind.number?)
      unless fields.any? { |field| field.key == batch.key }
        batch.key = fields.first?.try(&.key) || ""
      end
      choices = make_row(wrap: true)
      fields.each do |field|
        choices << make_small_button(field.label || field.key, marked: field.key == batch.key, test_id: "materials-batch-property:#{field.key}") do
          batch.key = field.key
          invalidate
        end
      end
      panel << choices
      controls = make_row(wrap: true)
      {"set" => "Set", "scale" => "Multiply", "add" => "Add"}.each do |op, label|
        controls << make_small_button(label, marked: op == batch.operation, test_id: "materials-batch-op:#{op}") do
          batch.operation = op
          invalidate
        end
      end
      amount_field, input = AnimationInspector.text_input(context.font, batch.amount, width: 85_f32, name: "Batch value", test_id: "materials-batch-value") do |text|
        batch.amount = text
        invalidate
      end
      controls << input
      panel << controls
      actions = make_row
      actions << make_small_button("Cancel", test_id: "materials-batch-cancel") do
        @batch = nil
        invalidate
      end
      panel << actions
      rows = batch.rows(session, all_material_sources(session))
      if rows.empty?
        panel << make_label("No editable numeric values", muted: true)
        return
      end
      changes = batch.changes(rows)
      actions << make_small_button("Apply (#{changes.size})", marked: !changes.empty?, test_id: "materials-batch-apply") do
        if batch.amount != amount_field.buffer.text
          batch.amount = amount_field.buffer.text
          invalidate
        elsif !changes.empty?
          commit_batch(session, batch, rows)
        end
      end
      panel << make_label("Enter updates the preview. Save All writes it to disk.", muted: true)
      panel << make_label("Linked children follow changes to their parent.", muted: true)
      batch_targets(panel, batch, rows)
    rescue error : D::Error | ArgumentError
      panel << make_label(error.message || "Cannot preview these values")
    end

    private def batch_targets(panel, batch, rows)
      rows.each do |row|
        checked = !batch.excluded.includes?(row.id)
        panel << make_small_button(row.id, marked: checked, test_id: "materials-batch-target:#{row.id}") do
          batch.excluded.delete(row.id) unless batch.excluded.add?(row.id)
          invalidate
        end
        info = if batch.inherits_change?(row)
                 "#{row.before} to #{row.after} (inherited)"
               elsif checked
                 "#{row.before} to #{row.after}"
               else
                 "No change"
               end
        panel << make_label("#{info} · #{row.origin}", muted: true, test_id: "materials-batch-preview:#{row.id}")
      end
    end

    private def commit_batch(session, batch, preview)
      return unless @batch.same?(batch) && @open_reference == batch.base
      unless preview == batch.rows(session, all_material_sources(session))
        context.log("Materials changed. Review the updated batch before applying.")
        invalidate
        return
      end
      changes = batch.changes(preview)
      parts = changes.map do |row|
        op = D::DataOperation.set(nil, batch.key, JSON::Any.new(row.after))
        TransactionPart.new(row.id, [JSON.parse(op.to_json)])
      end
      context.workspace.transact("Batch edit #{batch.key} (#{parts.size} materials)", parts)
      @batch = nil
      # Undo follows the active document. Focus a changed child if the base was excluded.
      open_asset(changes.first.id) unless changes.any? { |row| row.id == batch.base }
      invalidate
    rescue error : D::Error | ArgumentError
      context.report(error)
      invalidate
    end
  end
end

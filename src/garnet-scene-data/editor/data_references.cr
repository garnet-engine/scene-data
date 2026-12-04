require "./session"

module Garnet::Editor
  # One reference pointing at a specific row of a data table, from either
  # a scene node's component or another data table's row.
  record RowReferenceUsage,
    document : String,
    kind : String,
    node_or_row : String,
    key : String,
    component : String? = nil,
    location : String = "" do
    def to_json_any : JSON::Any
      entry = {
        "document"    => JSON::Any.new(document),
        "kind"        => JSON::Any.new(kind),
        "node_or_row" => JSON::Any.new(node_or_row),
        "key"         => JSON::Any.new(key),
        "location"    => JSON::Any.new(location),
      }
      component.try { |comp| entry["component"] = JSON::Any.new(comp) }
      JSON::Any.new(entry)
    end
  end

  # Row-level reference indexing ("Used By") and atomic cross-document
  # `rename_row` fix-up across scenes and data tables in a `ProjectSession`.
  module DataReferences
    alias D = Garnet::SceneData

    # Finds every scene node component and data table row referencing
    # (*table_ref*, *row_id*) through `DataReference` or `enum_table` fields.
    def self.used_by(session : ProjectSession, table_ref : String, row_id : String) : Array(RowReferenceUsage)
      aliases = table_aliases(session, table_ref)
      usages = [] of RowReferenceUsage

      # 1. Scan every data asset in the project.
      session.database.entries("data").each do |entry|
        ref = entry.reference
        envelope = read_data_envelope(session, entry) || next
        schema = session.registry.data_schema?(envelope.schema) || next
        if rows = envelope.rows
          rows.each do |(src_row, values)|
            schema.fields.each do |field|
              if value_references_row?(field, values[field.key]?, aliases, row_id)
                loc = "#{ref} · #{src_row}.#{field.key}"
                usages << RowReferenceUsage.new(ref, "data", src_row, field.key, location: loc)
              end
            end
          end
        elsif rec = envelope.value
          schema.fields.each do |field|
            if value_references_row?(field, rec[field.key]?, aliases, row_id)
              loc = "#{ref} · #{field.key}"
              usages << RowReferenceUsage.new(ref, "data", "", field.key, location: loc)
            end
          end
        end
      end

      # 2. Scan every scene asset in the project.
      session.database.entries("scene").each do |entry|
        ref = entry.reference
        tree = read_scene_tree(session, entry) || next
        root = tree.as_h?.try(&.["root"]?) || next
        scan_scene_node(session.registry, ref, root, aliases, row_id, usages)
      end

      usages.sort_by! { |usage| {usage.kind, usage.document, usage.node_or_row, usage.component || "", usage.key} }
    end

    # Renames *old_row* to *new_row* in *table_ref* and rewrites every
    # referencing `DataReference` and `enum_table` cell across all scenes and
    # data tables in the project as one atomic `ProjectSession#transact` step.
    def self.rename_row(session : ProjectSession, table_ref : String, old_row : String, new_row : String) : Transaction
      entry = session.database.entry(table_ref)
      canonical = entry.reference
      aliases = table_aliases(session, canonical)
      file = session.data(canonical)

      # Pre-compute the post-rename scratch table to verify the rename itself is valid,
      # plus a transition overlay holding BOTH old_row and new_row so pre-edit scratch
      # opens (referencing old_row) and post-edit checks (referencing new_row) both pass.
      scratch = D::DataDocument.new(session.registry, file.document.tree)
      self_ops = [D::DataOperation.rename_row(old_row, new_row)]
      # Rewrite any self-references inside the same table in the same operation batch.
      rewrite_data_doc_ops(file.document, aliases, old_row, new_row, renamed_row: {old_row, new_row}).each do |edit_op|
        self_ops << edit_op
      end
      scratch.apply(self_ops)

      transition = D::DataDocument.new(session.registry, file.document.tree)
      unless transition.row_ids.includes?(new_row)
        transition.apply(D::DataOperation.add_row(new_row, file.document.values(old_row)))
      end

      parts = [] of TransactionPart
      parts << TransactionPart.new(canonical, self_ops.map { |op| JSON.parse(op.to_json) })

      # Fix up every other data asset referencing (canonical, old_row).
      session.database.entries("data").each do |other|
        ref = other.reference
        next if ref == canonical
        envelope = read_data_envelope(session, other) || next
        schema = session.registry.data_schema?(envelope.schema) || next
        next unless envelope_references_row?(schema, envelope, aliases, old_row)
        doc = session.data(ref).document
        ops = rewrite_data_doc_ops(doc, aliases, old_row, new_row)
        next if ops.empty?
        parts << TransactionPart.new(ref, ops.map { |op| JSON.parse(op.to_json) })
      end

      # Fix up every scene asset referencing (canonical, old_row).
      session.database.entries("scene").each do |scene_entry|
        ref = scene_entry.reference
        tree = read_scene_tree(session, scene_entry) || next
        root = tree.as_h?.try(&.["root"]?) || next
        scene_ops = [] of D::Operation
        collect_scene_rewrites(session.registry, root, aliases, old_row, new_row, scene_ops)
        next if scene_ops.empty?
        session.scene(ref) # ensure open
        parts << TransactionPart.new(ref, scene_ops.map { |op| JSON.parse(op.to_json) })
      end

      session.with_data_overlay({canonical => transition}) do
        session.transact("Rename #{canonical}.#{old_row} to #{new_row}", parts)
      end
    end

    # All identifiers that resolve to *table_ref* in *session* (reference, GUID, logical ID, path).
    def self.table_aliases(session : ProjectSession, table_ref : String) : Set(String)
      aliases = Set(String).new
      aliases << table_ref
      if entry = session.database.entry?(table_ref)
        aliases << entry.reference
        aliases << entry.guid
        entry.id.try { |id| aliases << id }
        aliases << entry.path
      end
      aliases
    end

    private def self.read_data_envelope(session : ProjectSession, entry : Content::AssetDatabase::Entry) : D::DataEnvelope?
      if open_file = session.open_document?(entry.reference)
        return D::DataEnvelope.parse(open_file.asset_document.tree)
      end
      path = File.join(session.database.root, entry.path)
      return nil unless File.file?(path)
      D::DataEnvelope.parse(File.read(path))
    rescue D::Error | IO::Error
      nil
    end

    private def self.read_scene_tree(session : ProjectSession, entry : Content::AssetDatabase::Entry) : JSON::Any?
      if session.scene_ids.includes?(entry.reference)
        return session[entry.reference].document.tree
      end
      path = File.join(session.database.root, entry.path)
      return nil unless File.file?(path)
      JSON.parse(File.read(path))
    rescue JSON::ParseException | IO::Error
      nil
    end

    private def self.envelope_references_row?(schema : D::Schema, envelope : D::DataEnvelope,
                                              aliases : Set(String), row_id : String) : Bool
      if rows = envelope.rows
        rows.any? do |(_, values)|
          schema.fields.any? { |field| value_references_row?(field, values[field.key]?, aliases, row_id) }
        end
      elsif rec = envelope.value
        schema.fields.any? { |field| value_references_row?(field, rec[field.key]?, aliases, row_id) }
      else
        false
      end
    end

    private def self.value_references_row?(field : D::Field, value : JSON::Any?,
                                           aliases : Set(String), row_id : String) : Bool
      return false if value.nil? || value.raw.nil?
      case field.kind
      when .data_reference? then data_ref_matches?(value, aliases, row_id)
      when .text?           then enum_table_matches?(field, value, aliases, row_id)
      when .array?          then array_references_row?(field, value, aliases, row_id)
      when .record?         then record_references_row?(field, value, aliases, row_id)
      else                       false
      end
    end

    private def self.data_ref_matches?(value : JSON::Any, aliases : Set(String), row_id : String) : Bool
      entry = value.as_h? || return false
      table = entry["table"]?.try(&.as_s?) || return false
      row = entry["row"]?.try(&.as_s?) || return false
      aliases.includes?(table) && row == row_id
    end

    private def self.enum_table_matches?(field : D::Field, value : JSON::Any, aliases : Set(String), row_id : String) : Bool
      enum_table = field.enum_table || return false
      aliases.includes?(enum_table) && value.as_s? == row_id
    end

    private def self.array_references_row?(field : D::Field, value : JSON::Any, aliases : Set(String), row_id : String) : Bool
      elem = field.element || return false
      items = value.as_a? || return false
      items.any? { |item| value_references_row?(elem, item, aliases, row_id) }
    end

    private def self.record_references_row?(field : D::Field, value : JSON::Any, aliases : Set(String), row_id : String) : Bool
      nested = value.as_h? || return false
      field.fields.any? { |child| value_references_row?(child, nested[child.key]?, aliases, row_id) }
    end

    private def self.rewrite_value(field : D::Field, value : JSON::Any?,
                                   aliases : Set(String), old_row : String, new_row : String) : Tuple(JSON::Any?, Bool)
      return {value, false} if value.nil? || value.raw.nil?
      case field.kind
      when .data_reference? then rewrite_data_ref(value, aliases, old_row, new_row)
      when .text?           then rewrite_enum_table(field, value, aliases, old_row, new_row)
      when .array?          then rewrite_array(field, value, aliases, old_row, new_row)
      when .record?         then rewrite_record(field, value, aliases, old_row, new_row)
      else                       {value, false}
      end
    end

    private def self.rewrite_data_ref(value : JSON::Any, aliases : Set(String), old_row : String, new_row : String) : Tuple(JSON::Any?, Bool)
      entry = value.as_h? || return {value, false}
      table = entry["table"]?.try(&.as_s?) || return {value, false}
      row = entry["row"]?.try(&.as_s?) || return {value, false}
      return {value, false} unless aliases.includes?(table) && row == old_row
      {JSON::Any.new({"table" => JSON::Any.new(table), "row" => JSON::Any.new(new_row)}), true}
    end

    private def self.rewrite_enum_table(field : D::Field, value : JSON::Any, aliases : Set(String), old_row : String, new_row : String) : Tuple(JSON::Any?, Bool)
      enum_table = field.enum_table || return {value, false}
      return {value, false} unless aliases.includes?(enum_table) && value.as_s? == old_row
      {JSON::Any.new(new_row), true}
    end

    private def self.rewrite_array(field : D::Field, value : JSON::Any, aliases : Set(String), old_row : String, new_row : String) : Tuple(JSON::Any?, Bool)
      elem = field.element || return {value, false}
      items = value.as_a? || return {value, false}
      changed = false
      updated = items.map do |item|
        next_item, did = rewrite_value(elem, item, aliases, old_row, new_row)
        changed ||= did
        next_item || item
      end
      {changed ? JSON::Any.new(updated) : value, changed}
    end

    private def self.rewrite_record(field : D::Field, value : JSON::Any, aliases : Set(String), old_row : String, new_row : String) : Tuple(JSON::Any?, Bool)
      nested = value.as_h? || return {value, false}
      changed = false
      copy = nested.dup
      field.fields.each do |child|
        next unless copy.has_key?(child.key)
        next_val, did = rewrite_value(child, copy[child.key]?, aliases, old_row, new_row)
        if did && next_val
          copy[child.key] = next_val
          changed = true
        end
      end
      {changed ? JSON::Any.new(copy) : value, changed}
    end

    private def self.rewrite_data_doc_ops(doc : D::DataDocument, aliases : Set(String),
                                          old_row : String, new_row : String,
                                          *, renamed_row : Tuple(String, String)? = nil) : Array(D::DataOperation)
      edits = [] of D::DataOperation::CellEdit
      schema = doc.schema
      if doc.table?
        doc.row_ids.each do |row_id|
          vals = doc.values(row_id)
          target_row = (renamed_row && row_id == renamed_row[0]) ? renamed_row[1] : row_id
          schema.fields.each do |field|
            next unless vals.has_key?(field.key)
            updated, changed = rewrite_value(field, vals[field.key]?, aliases, old_row, new_row)
            edits << D::DataOperation::CellEdit.new(field.key, updated, row: target_row) if changed && updated
          end
        end
      else
        vals = doc.values
        schema.fields.each do |field|
          next unless vals.has_key?(field.key)
          updated, changed = rewrite_value(field, vals[field.key]?, aliases, old_row, new_row)
          edits << D::DataOperation::CellEdit.new(field.key, updated) if changed && updated
        end
      end
      edits.empty? ? [] of D::DataOperation : [D::DataOperation.set_many(edits)]
    end

    private def self.scan_scene_node(registry : D::Registry, scene_ref : String, node : JSON::Any,
                                     aliases : Set(String), row_id : String, usages : Array(RowReferenceUsage)) : Nil
      h = node.as_h? || return
      node_id = h["id"]?.try(&.as_s?) || return
      if components = h["components"]?.try(&.as_a?)
        components.each do |comp|
          ch = comp.as_h? || next
          type = ch["type"]?.try(&.as_s?) || next
          schema = registry.schema?(type) || next
          vals = ch["values"]?.try(&.as_h?) || next
          schema.fields.each do |field|
            if value_references_row?(field, vals[field.key]?, aliases, row_id)
              loc = "#{scene_ref} · #{node_id} · #{type}.#{field.key}"
              usages << RowReferenceUsage.new(scene_ref, "scene", node_id, field.key, component: type, location: loc)
            end
          end
        end
      end
      if children = h["children"]?.try(&.as_a?)
        children.each { |child| scan_scene_node(registry, scene_ref, child, aliases, row_id, usages) }
      end
    end

    private def self.collect_scene_rewrites(registry : D::Registry, node : JSON::Any,
                                            aliases : Set(String), old_row : String, new_row : String,
                                            ops : Array(D::Operation)) : Nil
      entry = node.as_h? || return
      node_id = entry["id"]?.try(&.as_s?) || return
      entry["components"]?.try(&.as_a?).try &.each do |comp|
        collect_component_rewrites(registry, node_id, comp, aliases, old_row, new_row, ops)
      end
      entry["children"]?.try(&.as_a?).try &.each do |child|
        collect_scene_rewrites(registry, child, aliases, old_row, new_row, ops)
      end
    end

    private def self.collect_component_rewrites(registry : D::Registry, node_id : String, comp : JSON::Any,
                                                aliases : Set(String), old_row : String, new_row : String,
                                                ops : Array(D::Operation)) : Nil
      ch = comp.as_h? || return
      type = ch["type"]?.try(&.as_s?) || return
      schema = registry.schema?(type) || return
      vals = ch["values"]?.try(&.as_h?) || return
      schema.fields.each do |field|
        next unless vals.has_key?(field.key)
        updated, changed = rewrite_value(field, vals[field.key]?, aliases, old_row, new_row)
        ops << D::Operation.set(node_id, type, field.key, updated) if changed && updated
      end
    end
  end
end

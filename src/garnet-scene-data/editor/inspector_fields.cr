require "./workspace"

module Garnet::Editor
  # A field's documentation, on its inspector label; the inspector shows it
  # as a tooltip while the label is hovered.
  struct FieldDoc < Garnet::Component
    getter text : String

    def initialize(@text : String)
    end
  end
end

# The inspector's field layout: groups, conditions, read-only values,
# tooltips and structured editing of arrays and records.
class Garnet::Editor::Workspace
  # Arrays larger than this (such as terrain heightfields) show a compact
  # summary instead of per-element controls so the inspector stays fast and
  # within the UI tree node limit.
  MAX_INLINE_ARRAY_ITEMS = 32

  @field_tooltip : Entity?
  @tooltip_target : Entity?

  # Lays out a component's fields: ungrouped first, then each group under a
  # collapsible header, skipping fields whose `visible_if` doesn't hold.
  private def inspect_fields(section : Entity, id : String, schema : D::Schema, inherited : Bool) : Nil
    values = {} of String => JSON::Any
    schema.fields.each do |info|
      document.property?(id, schema.id, info.key, local_references: true).try { |value| values[info.key] = value }
    end
    ungrouped, grouped = schema.fields.partition(&.group.nil?)
    ungrouped.each { |info| inspect_field(section, id, schema, info, inherited) if info.visible?(values) }
    grouped.group_by { |info| info.group || "" }.each do |name, fields|
      key = {id, "#{schema.id}##{name}"}
      collapsed = @collapsed_components.includes?(key)
      header = button(name, variant: :quiet, test_id: "group:#{schema.id}:#{name}") do
        @collapsed_components.delete(key) unless @collapsed_components.add?(key)
        @inspector_dirty = true
      end
      button_icon(header, name, collapsed ? DISCLOSURE_RIGHT : DISCLOSURE_DOWN)
      section << header
      next if collapsed
      fields.each { |info| inspect_field(section, id, schema, info, inherited) if info.visible?(values) }
    end
  end

  # A field's name label, with its documentation as a tooltip.
  private def field_name(info : D::Field) : Entity
    name = label(field_label(info), muted: true, size: 12_f32)
    if doc = info.doc
      name << U::Interactive.new
      name << E::FieldDoc.new(doc)
    end
    name
  end

  # Shows the hovered field's documentation next to its label.
  private def refresh_field_tooltip : Nil
    target = nil.as(Entity?)
    @ui_world.query(E::FieldDoc, U::Hovered) { |entity, _, _| target = entity }
    return if target.same?(@tooltip_target)
    @tooltip_target = target
    tooltip = @field_tooltip ||= begin
      node = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(260_f32), padding: 6_f32, absolute: true)))
      node << Garnet::Scene::Components::Z.new(-2_f32)
      node << U::BoxStyle.new(fill: THEME.color(:popover), radius: 4_f32, border: U::Border.new(1_f32, :border))
      node << U::Semantics.new(:tooltip)
      view.entity << node
      node
    end
    tooltip.children.to_a.each &.kill!
    if found = target
      tooltip << U::Anchor.new(found, 4_f32, U::AnchorSide::Bottom, U::AnchorAlign::Start)
      tooltip << label(found[E::FieldDoc].text, size: 12_f32)
      tooltip << tooltip[U::Style].with_display(true)
    else
      tooltip << tooltip[U::Style].with_display(false)
    end
  end

  # Shows a read-only field's value.
  private def read_only_value(row : Entity, info : D::Field, current : JSON::Any?) : Nil
    row << field_name(info)
    row << spacer
    text = if (arr = current.try(&.as_a?)) && arr.size > MAX_INLINE_ARRAY_ITEMS
             "#{arr.size} items"
           else
             field_text(current)
           end
    row << label(info.units ? "#{text} #{info.units}" : text, size: 12_f32)
  end

  # Edits an array or record field with nested controls; every change
  # commits the whole value, so it undoes in one step.
  private def structured_control(row : Entity, info : D::Field, current : JSON::Any?, path : String,
                                 on_commit : Proc(JSON::Any, Nil), extra_rows : Array(Entity)?,
                                 hooks : FieldHooks?) : Proc(JSON::Any?)
    state = current || blank_value(info)
    box = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 4_f32, gap: 3_f32, shrink: 0_f32)))
    box << U::BoxStyle.new(left: U::Border.new(2_f32, :border))
    commit = ->(value : JSON::Any) { state = value; on_commit.call(value); nil }
    structure(box, info, state, path, commit)
    if rows = extra_rows
      rows << box
    else
      row << box
    end
    # Nested values show by rebuilding; the inspector rebuilds on any change.
    hooks.try &.show = ->(_value : JSON::Any?) { @inspector_dirty = true; nil }
    -> { state.as(JSON::Any?) }
  end

  private def structure(box : Entity, info : D::Field, value : JSON::Any, path : String, commit : Proc(JSON::Any, Nil)) : Nil
    case info.kind
    when .record?
      record_entries(box, info, value.as_h? || {} of String => JSON::Any, path, commit)
    when .map?
      map_entries(box, info, value.as_h? || {} of String => JSON::Any, path, commit)
    when .bit_flags?
      bit_flags_entries(box, info, value.as_a? || [] of JSON::Any, path, commit)
    when .tagged_union?
      tagged_union_entries(box, info, value.as_h? || {} of String => JSON::Any, path, commit)
    else
      array_items(box, info, value.as_a? || [] of JSON::Any, path, commit)
    end
  end

  private def map_entries(box : Entity, info : D::Field, entries : Hash(String, JSON::Any), path : String,
                          commit : Proc(JSON::Any, Nil)) : Nil
    element = info.element || raise D::Error.new("Map field #{info.key} has no value field")
    entries.keys.sort!.each do |entry_key|
      entry_row = inline
      set = ->(updated : JSON::Any) do
        copy = entries.dup
        copy[entry_key] = updated
        commit.call(JSON::Any.new(copy))
        nil
      end
      nested = [] of Entity
      value_control(entry_row, element.describe(label: entry_key), entries[entry_key], "#{path}.#{entry_key}",
        "#{path}.#{entry_key}", on_commit: set, extra_rows: nested)
      entry_row << button("×", variant: :danger, test_id: "map-remove:#{path}:#{entry_key}") do
        copy = entries.dup
        copy.delete(entry_key)
        commit.call(JSON::Any.new(copy))
      end
      box << entry_row
      nested.each { |extra| box << extra }
    end
    box << button("+ Add entry", variant: :quiet, test_id: "map-add:#{path}") do
      next_key = "key_#{entries.size + 1}"
      while entries.has_key?(next_key)
        next_key = "#{next_key}_"
      end
      copy = entries.dup
      copy[next_key] = blank_value(element)
      commit.call(JSON::Any.new(copy))
    end
  end

  private def bit_flags_entries(box : Entity, info : D::Field, items : Array(JSON::Any), path : String,
                                commit : Proc(JSON::Any, Nil)) : Nil
    active = items.compact_map(&.as_s?).to_set
    options = info.options || [] of String
    options.each do |flag_name|
      flag_row = inline
      checked = active.includes?(flag_name)
      toggle = U::Widgets.checkbox(nil, U::Style.new(layout: L::Style.new(
        width: L::Length.points(20_f32), height: L::Length.points(20_f32), padding: 2_f32, shrink: 0_f32)), checked: checked)
      toggle << U::Semantics.new(:checkbox, "#{path}.#{flag_name}", test_id: "flag:#{path}:#{flag_name}")
      toggle[U::Interactive].state.on(:click) do |event|
        event.defer do
          updated = active.dup
          if toggle[U::Checked].checked?
            updated << flag_name
          else
            updated.delete(flag_name)
          end
          ordered = options.select { |opt| updated.includes?(opt) }.map { |opt| JSON::Any.new(opt) }
          commit.call(JSON::Any.new(ordered))
        end
      end
      flag_row << toggle
      flag_row << label(flag_name.tr("_", " "), size: 12_f32)
      box << flag_row
    end
  end

  private def tagged_union_entries(box : Entity, info : D::Field, entries : Hash(String, JSON::Any), path : String,
                                   commit : Proc(JSON::Any, Nil)) : Nil
    variants = info.variants || return
    disc = info.tag_field || "type"
    current_tag = entries[disc]?.try(&.as_s?) || variants.first.tag
    tag_row = inline
    tag_field = D::Field.choice(disc, variants.map(&.tag), default: JSON::Any.new(current_tag), label: disc)
    set_tag = ->(updated : JSON::Any) do
      new_tag = updated.as_s
      if chosen = variants.find { |v| v.tag == new_tag }
        fresh = {disc => JSON::Any.new(new_tag)}
        chosen.fields.each { |child| fresh[child.key] = blank_value(child) }
        commit.call(JSON::Any.new(fresh))
      end
      nil
    end
    value_control(tag_row, tag_field, JSON::Any.new(current_tag), path, "#{path}.#{disc}", on_commit: set_tag)
    box << tag_row
    if active_variant = variants.find { |v| v.tag == current_tag }
      synthetic = D::Field.record(info.key, active_variant.fields)
      record_entries(box, synthetic, entries, path, ->(updated : JSON::Any) do
        copy = (updated.as_h? || {} of String => JSON::Any).dup
        copy[disc] = JSON::Any.new(current_tag)
        commit.call(JSON::Any.new(copy))
        nil
      end)
    end
  end

  private def record_entries(box : Entity, info : D::Field, entries : Hash(String, JSON::Any), path : String,
                             commit : Proc(JSON::Any, Nil)) : Nil
    info.fields.each do |child|
      next unless child.visible?(entries)
      child_row = inline
      if child.read_only?
        read_only_value(child_row, child, entries[child.key]?)
        box << child_row
        next
      end
      set = ->(updated : JSON::Any) do
        copy = entries.dup
        copy[child.key] = updated
        commit.call(JSON::Any.new(copy))
        nil
      end
      nested = [] of Entity
      value_control(child_row, child, entries[child.key]?, path, "#{path}.#{child.key}", on_commit: set, extra_rows: nested)
      box << child_row
      nested.each { |extra| box << extra }
    end
  end

  private def array_items(box : Entity, info : D::Field, items : Array(JSON::Any), path : String,
                          commit : Proc(JSON::Any, Nil)) : Nil
    element = info.element || raise D::Error.new("Array field #{info.key} has no element field")
    if items.size > MAX_INLINE_ARRAY_ITEMS
      large_array_summary(box, element, items, path)
      return
    end
    items.each_with_index do |item, index|
      item_row = inline
      set = ->(updated : JSON::Any) do
        copy = items.dup
        copy[index] = updated
        commit.call(JSON::Any.new(copy))
        nil
      end
      nested = [] of Entity
      value_control(item_row, element.describe(label: "#{index + 1}."), item, "#{path}[#{index}]", "#{path}[#{index}]",
        on_commit: set, extra_rows: nested)
      item_row << button("↑", variant: :quiet, enabled: index > 0, test_id: "array-up:#{path}:#{index}") do
        commit.call(JSON::Any.new(moved(items, index, -1)))
      end
      item_row << button("↓", variant: :quiet, enabled: index < items.size - 1, test_id: "array-down:#{path}:#{index}") do
        commit.call(JSON::Any.new(moved(items, index, 1)))
      end
      item_row << button("×", variant: :danger, test_id: "array-remove:#{path}:#{index}") do
        copy = items.dup
        copy.delete_at(index)
        commit.call(JSON::Any.new(copy))
      end
      box << item_row
      nested.each { |extra| box << extra }
    end
    box << button("+ Add #{field_label(element)}", variant: :quiet, test_id: "array-add:#{path}") do
      commit.call(JSON::Any.new(items + [blank_value(element)]))
    end
  end

  private def large_array_summary(box : Entity, element : D::Field, items : Array(JSON::Any), path : String) : Nil
    summary = large_array_label(element, items)
    row = inline
    text = label(summary, muted: true, size: 12_f32)
    text << U::Semantics.new(:text, summary, test_id: "array-summary:#{path}")
    row << text
    box << row
  end

  private def large_array_label(element : D::Field, items : Array(JSON::Any)) : String
    return "#{items.size} items" unless element.kind.number?
    lo = Float64::INFINITY
    hi = -Float64::INFINITY
    items.each do |item|
      number = D::Properties.number(item) || next
      lo = number if number < lo
      hi = number if number > hi
    end
    return "#{items.size} items" unless lo <= hi
    "#{items.size} values (#{lo.round(2)} .. #{hi.round(2)})"
  end

  private def moved(items : Array(JSON::Any), index : Int32, offset : Int32) : Array(JSON::Any)
    copy = items.dup
    target = (index + offset).clamp(0, copy.size - 1)
    copy.swap(index, target)
    copy
  end

  # A starting value for a new *field* value: its default, or an empty one
  # of its kind.
  private def blank_value(field : D::Field) : JSON::Any
    if value = field.default
      return value
    end
    blank_scalar(field) || blank_structured(field) || blank_components(field.kind) || JSON::Any.new("")
  end

  private def blank_scalar(field : D::Field) : JSON::Any?
    case field.kind
    when .boolean?             then JSON::Any.new(false)
    when .integer?             then JSON::Any.new((field.minimum || 0.0).round.to_i64)
    when .number?, .time_span? then JSON::Any.new(field.minimum || 0.0)
    when .enum?                then JSON::Any.new(field.options.try(&.first?) || "")
    when .action?              then JSON::Any.new(nil)
    end
  end

  private def blank_structured(field : D::Field) : JSON::Any?
    case field.kind
    when .array?, .set?, .bit_flags?, .tag_container?
      JSON::Any.new([] of JSON::Any)
    when .map?
      JSON::Any.new({} of String => JSON::Any)
    when .record?
      JSON::Any.new(field.fields.to_h { |child| {child.key, blank_value(child)} })
    when .tagged_union?
      blank_tagged_union(field)
    end
  end

  private def blank_tagged_union(field : D::Field) : JSON::Any
    first = field.variants.try(&.first?) || return JSON::Any.new({} of String => JSON::Any)
    disc = field.tag_field || "type"
    result = {disc => JSON::Any.new(first.tag)}
    first.fields.each { |child| result[child.key] = blank_value(child) }
    JSON::Any.new(result)
  end

  # An identity quaternion, opaque white, or zeros for other vectors.
  private def blank_components(kind : D::FieldKind) : JSON::Any?
    count = kind.components || return
    if kind.i_vec2?
      return JSON::Any.new(Array.new(count) { JSON::Any.new(0_i64) })
    end
    parts = if kind.quaternion?
              [0.0, 0.0, 0.0, 1.0]
            elsif kind.color?
              [1.0, 1.0, 1.0, 1.0]
            else
              Array.new(count, 0.0)
            end
    JSON::Any.new(parts.map { |part| JSON::Any.new(part) })
  end
end

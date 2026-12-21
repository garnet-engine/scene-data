module Garnet::Editor
  class UIBuilder
    private def geometry_picker(node, key)
      row = H.row(wrap: true)
      current = node[key]?.try(&.as_s) || (key == "mask" ? "none" : "rectangle")
      shapes = %w[rectangle circle diamond triangle]
      shapes.unshift("none") if key == "mask"
      shapes.each do |shape|
        row << button(shape.capitalize, "#{key}:#{shape}", shape == current) do
          update(node, key, shape == "none" ? nil : shape)
        end
      end
      panel << row
    end

    private def collection_content(node)
      data = @canvas.preview_data || return
      key = node["bind"]?.try(&.as_s)
      binding_choices(node, "bind", data.kinds.select { |_, type| type == "collection" }.keys)
      field("Min cell width", node["min_cell_width"]?, "min_cell_width") do |value|
        update(node, "min_cell_width", value.presence.try(&.to_f))
      end
      adaptive = node.as_h.has_key?("min_cell_width")
      field(adaptive ? "Max columns" : "Columns", node["columns"]?, "columns") do |value|
        update(node, "columns", value.presence.try(&.to_i))
      end
      if adaptive
        collection_sizes(node)
      else
        panel << H.text_label(context.font, "Set a minimum width to fit columns automatically.", size: 11_f32, muted: true)
      end
      %w[row_height draggable].each { |field| property_editor(node, field) }
      if source = data.model.collections[key || ""]?
        binding_choices(node, "sort_by", source.schema.fields.keys)
        property_editor(node, "descending")
      end
      %w[empty_text loading_text error_text].each { |field| property_editor(node, field) }
    end

    private def collection_sizes(node)
      spec = U::Declarative::NodeSpec.from_any(node)
      preview_views.each do |name, canvas|
        entry = canvas.frame.try(&.elements.find { |item| item[1] == spec.id }) || next
        list = entry[0].children.first? || next
        width = list[U::Box]?.try(&.rect.width) || next
        next unless width > 0
        columns = spec.collection_columns(width)
        line = H.row
        line << H.text_label(context.font, name, muted: true)
        line << H.spacer
        line << H.text_label(context.font, "#{columns} × #{(width / columns).round(1)} pt", color: H::ACCENT)
        panel << line
      end
    end

    private def collection_samples(key)
      row = H.row(wrap: true)
      {"Sample" => nil, "1,000" => "1000", "Empty" => "empty", "Loading" => "loading", "Error" => "error"}.each do |name, value|
        row << button(name, "collection:#{key}:#{name}", @samples[key]? == value) do
          value ? (@samples[key] = value) : @samples.delete(key)
        end
      end
      panel << row
    end

    private def sample_editor(key, test)
      schema = @canvas.preview_data.try(&.schema)
      if form = schema.try(&.form)
        return if U::Declarative::FormDefinition::STATUS.has_key?(key)
        if field = form.fields.find(&.key.==(key))
          form_sample(form, field, test, scenario_data(schema, @scenario)[key]?)
          return
        end
      end
      case @canvas.preview_data.try(&.kinds[key]?)
      when "collection"
        collection_samples(key) if test == "sample"
      when "boolean"
        initial = @samples[key]?
        row = H.row
        {"Default" => nil, "On" => "true", "Off" => "false"}.each do |label, value|
          row << button(label, "#{test}:#{label}", initial == value) do
            value ? (@samples[key] = value) : @samples.delete(key)
          end
        end
        panel << row
      when "texture"
        owner = @active_reference
        panel << button("Sample image", test) do
          context.pick_asset("Preview texture", kinds: ["texture"]) do |ref|
            @samples[key] = ref if owner == @active_reference
            nil
          end
        end
        panel << button("Clear sample", "clear:#{test}") { @samples.delete(key) } if @samples[key]?
      else
        field("Sample", @samples[key]?, test) do |value|
          value.empty? ? @samples.delete(key) : (@samples[key] = value)
        end
      end
    end

    private def form_sample(form, field, test, scenario)
      key = field.key
      sample = @samples[key]?.try { |text| form.sample(key, text) }
      baseline = scenario.try { |text| form.sample(key, text) } || field.default
      typed_field(field, sample, test, baseline) do |value|
        if value
          @samples[key] = field.kind.choice? ? field.choices.index!(value.as_s).to_s : value.to_s
        else
          @samples.delete(key)
        end
      end
    end

    private def choose_model(data)
      return if @component
      current = data["model"]?.try(&.as_s)
      choices = U::Declarative::ModelSchema.names
      return if !current && choices.empty?
      row = H.row(wrap: true)
      row << button("Inferred", "model-infer", !current) { select_model(nil) }
      choices.each do |name|
        row << button(name, "model:#{name}", current == name) { select_model(name) }
      end
      panel << row
    end

    @binding_filter = ""

    private def filter_bindings
      line = H.row
      line << H.text_label(context.font, "Filter", muted: true)
      _, search = H.text_input(context.font, @binding_filter, grow: 1_f32, name: "Filter fields and commands", test_id: "ui-filter-bindings") do |query|
        @binding_filter = query.strip.downcase
        @seen = nil
      end
      line << search
      line << H.icon_button(Icons::CLOSE_X, "Clear filter", size: 20_f32, variant: :quiet) { @binding_filter = ""; @seen = nil }
      panel << line
    end

    private def select_model(name)
      edit({op: "set_model", value: name})
    end

    private def bindings(node, kind)
      data = @canvas.preview_data || return
      filter_bindings if data.schema || !@binding_filter.empty? || data.kinds.size > 10
      fields = Catalog::ENTRIES[kind]?.try(&.fields) || [] of String
      keys = fields.select(&.starts_with?("bind")) + %w[bind_enabled bind_visible]
      keys << "drop_collection" if fields.includes?("drop_collection")
      if fields.includes?("action")
        binding_choices(node, "action", data.schema.try(&.commands) || data.actions.keys)
        command_arguments(node, data.schema)
      end
      keys.each { |key| binding_options(data, node, key, kind) }
      panel << button("Reset all samples", "reset-samples") { @samples.clear } unless @samples.empty?
    end

    private def command_arguments(node, schema)
      action = node["action"]?.try(&.as_s?)
      definition = action.try { |name| schema.try(&.definitions[name]?) }
      values = node["arguments"]?.try(&.as_h?)
      if definition
        panel << H.text_label(context.font, "Handler · #{definition.destination}", color: H::ACCENT)
        definition.arguments.each do |argument|
          typed_field(argument, values.try(&.[argument.key]?), "argument:#{argument.key}") do |value|
            change_argument(node, argument.key, value)
          end
        end
      end
      if node["arguments"]?
        panel << button("Reset arguments", "reset-arguments") { update(node, "arguments", nil) }
      end
    end

    private def change_argument(node, key, value)
      id = node["id"].as_s
      latest = current.try { |file| UIDocument.find(working_tree(file.document.tree)["root"], id) } || return
      return unless latest["action"]? == node["action"]?
      values = latest["arguments"]?.try(&.as_h?.try(&.dup)) || {} of String => JSON::Any
      value ? (values[key] = value) : values.delete(key)
      update(node, "arguments", values.empty? ? nil : values)
    end

    private def binding_options(data, node, key, kind)
      allowed = U::Declarative::ModelSchema.kinds_for(kind, key)
      sources = data.kinds
      if fields = data.item_fields[node["id"].as_s]?
        sources = sources.merge(fields)
      end
      names = sources.select { |_, type| allowed.includes?(type) }.keys
      if key == "bind" && data.schema.try(&.form) && kind.in?("text_field", "checkbox", "switch")
        names.reject! { |name| U::Declarative::FormDefinition::STATUS.has_key?(name) }
      end
      return if names.empty? && !node[key]?
      binding_choices(node, key, names)
      return unless current = node[key]?.try(&.as_s)
      sample_editor(current, "data:#{key}") unless current.starts_with?("item.")
      if ids = data.consumers[current]?
        row = H.row(wrap: true)
        ids.each do |id|
          next if id == node["id"].as_s
          row << button(id, "consumer:#{key}:#{id}") { select_node(id) }
        end
        panel << row unless row.children.empty?
      end
    end

    private def binding_choices(node, key, names)
      current = node[key]?.try(&.as_s)
      title = key.tr("_", " ").capitalize
      heading(panel, current ? "#{title} · #{current}" : title)
      row = H.row(wrap: true)
      row << button("Clear", "unbind:#{key}") { update(node, key, nil) } if current
      names.sort.each do |name|
        next unless @binding_filter.empty? || name.downcase.includes?(@binding_filter)
        row << button(name, "use:#{key}:#{name}", current == name) { update(node, key, name) }
      end
      if row.children.empty?
        panel << H.text_label(context.font, @binding_filter.empty? ? "No compatible sources yet" : "No matches", muted: true)
      else
        panel << row
      end
    end
  end
end

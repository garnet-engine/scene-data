module Garnet::Editor
  class MaterialsMode
    @adding_port : String?

    private def add_port_controls(panel, doc) : Nil
      row = make_row(wrap: true)
      {"function_input" => "+ Input", "function_output" => "+ Output"}.each do |kind, label|
        row << make_small_button(label, marked: @adding_port == kind, test_id: "materials-add:#{kind}") do
          @adding_port = @adding_port == kind ? nil : kind
          @inspected = nil
          invalidate
        end
      end
      panel << row
      direction = @adding_port || return
      types = make_row(wrap: true)
      %w[Float Vec2 Vec3 Vec4 Color Bool].each do |type|
        types << make_small_button(type, test_id: "materials-port:#{type}") do
          append_function_port(doc, direction, type)
        end
      end
      panel << types
    end

    private def append_function_port(doc, kind, type)
      direction = kind.lchop("function_")
      ports = direction == "input" ? doc.inputs : doc.outputs
      index = ports.size + 1
      while ports.any?(&.name.==("#{direction}_#{index}"))
        index += 1
      end
      port = D::MaterialFunctionPort.new("#{direction}_#{index}", type, D::MaterialFunctionPort.initial_value(type))
      op = JSON.parse({op: "add_#{direction}", name: port.name, type: type, default: port.default}.to_json)
      @adding_port = nil
      insert_port_node(kind, port, [op])
    end

    private def insert_port_node(kind, port, actions = [] of JSON::Any)
      editor = @graph_editor || return
      id = editor.graph.unique_id(kind)
      position = MaterialGraphLayout.insertion(editor, @node_registry.node(kind))
      actions << JSON.parse({op: "add_node", type: kind, id: id, position: position, title: port.name,
                             inputs: {name: port.name, data_type: port.data_type}}.to_json)
      apply_graph_ops(actions, "Add #{port.name}")
      reveal_new_node(editor, id)
    end

    private def function_fields(panel, doc, node) : Bool
      if node.type == "function_call"
        path = node.inputs["function"]?.try(&.as_s?) || return false
        fn = @preview_functions[path]? || return false
        panel << make_label(fn.name, size: 12_f32)
        function_field(panel, node, "function", "Function reference", JSON::Any.new(path))
        add_unused_arguments(panel, doc, node, fn)
        fn.inputs.each_with_index do |port, index|
          add_argument(panel, doc, node, port, "in_#{index}")
        end
        return true
      end
      return false unless doc.is_a?(D::MaterialFunctionDocument) && node.type.in?("function_input", "function_output")
      port = doc.declaration(node) || return false
      panel << make_label("Name · #{port.data_type}", size: 11_f32)
      function_field(panel, node, "name", "Port name", JSON::Any.new(port.name))
      if node.type == "function_input"
        panel << make_label("Default", size: 11_f32)
        function_field(panel, node, "default", port.name, port.default, port)
      end
      true
    end

    # Changing the referenced function may leave slots with no visible pin.
    # Let the author repair these explicitly, without deleting data on load.
    private def add_unused_arguments(panel, doc, node, fn)
      incoming = doc.edges.select(&.to_node.==(node.id)).map(&.to_port)
      keys = node.inputs.keys + incoming
      if doc.is_a?(D::MaterialGraphDocument)
        doc.parameters.each { |param| keys << param.port if param.node == node.id }
      end
      keys.uniq!
      fn.inputs.each_index { |index| keys.delete("in_#{index}") }
      keys.each do |key|
        next unless key.starts_with?("in_")
        panel << make_small_button("Clear missing input #{key}", test_id: "materials-clear-input:#{node.id}:#{key}") do
          actions = [JSON.parse({op: "set_input", node: node.id, port: key, value: nil}.to_json)]
          if doc.is_a?(D::MaterialGraphDocument)
            actions << JSON.parse({op: "unexpose_parameter", node: node.id, port: key}.to_json)
          end
          actions << JSON.parse({op: "disconnect", to: [node.id, key]}.to_json) if incoming.includes?(key)
          apply_graph_ops(actions, "Clear missing input #{key}")
        end
      end
    end

    private def add_argument(panel, doc, node, port, key) : Nil
      row = make_row(wrap: true)
      row << make_label("#{port.name} · #{port.data_type}", size: 11_f32)
      panel << row
      if edge = doc.edges.find { |item| item.to_node == node.id && item.to_port == key }
        row << make_small_button("From #{edge.from_node}.#{edge.from_port}", test_id: "materials-source:#{node.id}:#{key}") do
          focus_graph_node(edge.from_node)
        end
        return
      end
      if doc.is_a?(D::MaterialGraphDocument)
        if param = doc.parameters.find { |item| item.node == node.id && item.port == key }
          row << make_label("Default for #{param.name}", size: 11_f32, muted: true)
          function_field(panel, node, key, port.name, param.default, port)
          parameter_editor(panel, param)
          return
        end
        if port.data_type.in?("Float", "Vec2", "Vec3", "Vec4", "Color", "Bool")
          row << make_small_button("Expose", test_id: "materials-expose:#{node.id}:#{key}") do
            name = "#{node.id}_#{key}"
            op = JSON.parse({op: "expose_parameter", node: node.id, port: key, name: name, label: port.name,
                             type: port.data_type, default: node.inputs[key]? || port.default}.to_json)
            apply_graph_ops([op], "Expose #{port.name}")
          end
        end
      end
      if override = node.inputs[key]?
        row << make_small_button("Reset", test_id: "materials-reset:#{node.id}:#{key}") do
          op = JSON.parse({op: "set_input", node: node.id, port: key, value: nil}.to_json)
          apply_graph_ops([op], "Inherit #{port.name}")
        end
      else
        row << make_label("Inherited", size: 11_f32, muted: true, test_id: "materials-inherited:#{node.id}:#{key}")
      end
      function_field(panel, node, key, port.name, override || port.default, port)
    end

    private def function_field(panel, node, key, label, value, port : D::MaterialFunctionPort? = nil) : Nil
      initial = value.as_s? || value.to_json
      feedback = make_row(wrap: true)
      submit = ->(text : String) do
        clear_children(feedback)
        unless text == initial
          submit_function_field(node, key, label, text, port, feedback)
        end
        nil
      end
      field, input = AnimationInspector.text_input(context.font, initial, width: 260_f32,
        name: label, test_id: "materials-input:#{node.id}:#{key}", &submit)
      input << U::SubmitOnEnter.new { submit.call(field.buffer.text) }
      panel << input
      panel << feedback
    end

    private def submit_function_field(node, key, label, text, port, feedback) : Nil
      value = if port && !port.data_type.in?("Texture2D", "Sampler")
                JSON.parse(text)
              else
                JSON::Any.new(text.strip)
              end
      port.try(&.check_value(value))
      op = JSON.parse({op: "set_input", node: node.id, port: key, value: value}.to_json)
      transact_graph_ops([op], "Set #{label}")
    rescue error : JSON::ParseException | D::Error
      message = error.is_a?(JSON::ParseException) ? "Enter a valid #{port.try(&.data_type)} value" : error.message
      feedback << make_label(message || "Invalid value", size: 11_f32, test_id: "materials-field-error:#{node.id}:#{key}")
    end
  end
end

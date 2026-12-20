require "garnet-ui-graph"

module Garnet::Editor
  # A disposable projection of a single stack. Only widget edits are saved
  # or recorded in history. Graph IDs never escape to the document.
  class UIFlow
    private alias G = Garnet::UIGraph
    getter graph : G::Graph
    getter pages = {} of String => String
    getter sources = {} of G::PortRef => String
    getter id : String
    @dialogs = Set(String).new
    @positions = {} of String => JSON::Any

    def initialize(stack : JSON::Any)
      @id = stack["id"].as_s
      registry = G::Registry.new("flow", cycles: :allow, reroute: false)
      nodes = {} of String => JSON::Any
      links = {} of G::PortRef => String
      pages = stack["children"]?.try(&.as_a) || [] of JSON::Any
      initial = stack["start"]?.try(&.as_s) || pages.first?.try(&.["id"].as_s)
      y = [0, 0]
      pages.each_with_index do |page, index|
        key = "p#{index}"
        name = @pages[key] = page["id"].as_s
        @dialogs << key if page["modal"]? == true
        category = name == initial ? "Start" : @dialogs.includes?(key) ? "Dialog" : "Page"
        title = category == "Page" ? name : "#{category} · #{name}"
        ports = [input("Open")]
        buttons(page, key, ports, links)
        registry.register(G::NodeType.new(key, title, ports, width: 208.0, category: category))
        column = name == initial ? 0 : 1
        nodes[key] = box(key, page, column * 300, y[column])
        y[column] += 100 + 28 * ports.size
      end
      registry.register(G::NodeType.new("back", "Back", [input("Return")], category: "Back"))
      nodes["back"] = box("back", stack, 600, 0)
      targets = @pages.invert
      targets["back"] = "back"
      edges = links.compact_map do |source, name|
        if target = targets[name]?
          G::Edge.new(source, G::PortRef.new(target, "in"))
        end
      end
      @graph = G::Graph.parse(registry, JSON.parse({nodes: nodes, edges: edges}.to_json))
    end

    private def input(label)
      G::PortSpec.input("in", "flow", label: label, multiplicity: :multiple)
    end

    private def box(key, owner, x, y)
      @positions[key] = owner
      position = owner["flow_position"]? || [x, y]
      JSON.parse({type: key, position: position}.to_json)
    end

    private def buttons(node, key, ports, links) : Nil
      return if node["type"]? == "stack"
      if node["type"]? == "button"
        name = "b#{ports.size - 1}"
        ref = G::PortRef.new(key, name)
        id = @sources[ref] = node["id"].as_s
        ports << G::PortSpec.output(name, "flow", label: node["text"]?.try(&.as_s.presence) || id, multiplicity: :single)
        node["navigate"]?.try { |target| links[ref] = target.as_s }
      end
      node["children"]?.try(&.as_a.each { |child| buttons(child, key, ports, links) })
    end

    def startable?(key)
      @pages.has_key?(key) && !@dialogs.includes?(key)
    end

    def arrange
      @positions.values.compact_map do |node|
        change(node["id"].as_s, {flow_position: nil}) if node["flow_position"]?
      end
    end

    def edits(operations : Array(G::Operation))
      unless operations.all? { |op| op.is_a?(G::Connect) || op.is_a?(G::Disconnect) || op.is_a?(G::MoveNodes) }
        raise ArgumentError.new("Use the toolbar to add pages or the hierarchy to remove them")
      end
      draft = G::Graph.parse(graph.registry, graph.tree)
      draft.apply(operations)
      edits = [] of JSON::Any
      @sources.each do |ref, button|
        target = draft.edges_from(ref).first?.try(&.to.node)
        next if target == graph.edges_from(ref).first?.try(&.to.node)
        if target && (target == ref.node || (@dialogs.includes?(ref.node) && @dialogs.includes?(target)))
          raise ArgumentError.new("Choose another page or Back. Dialogs cannot open another dialog.")
        end
        edits << change(button, {navigate: target.try { |key| @pages.fetch(key, "back") }})
      end
      @positions.each do |key, node|
        before = graph.node(key)
        after = draft.node(key)
        next if before.x == after.x && before.y == after.y
        edits << change(node["id"].as_s, {flow_position: [after.x, after.y]})
      end
      edits
    end

    private def change(id, values)
      JSON.parse({op: "update_node", id: id, values: values}.to_json)
    end
  end
end

module Garnet::Editor
  class UIBuilder
    private alias FlowGraph = Garnet::UIGraph
    getter flow_editor : FlowGraph::GraphEditor?
    @canvas_pair : Entity?
    @flow_panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1, basis: 0, min_width: 0, min_height: 0, display: false), clip: true))
    @flow_open = false
    @flow_id : String?
    @flow : UIFlow?
    @flow_key : UInt64?
    @fit_flow = false
    @flow_selection = 0_u64

    private def toggle_flow
      return if @canvas.testing?
      @flow_open = !@flow_open
      @motion_open = false
      @flow_key = nil
      note("")
    end

    private def flow_tools(root, revision)
      @tools << button("‹ Canvas", "flow", true) { toggle_flow }
      stacks = [] of JSON::Any
      UIDocument.walk(root) { |node, _| stacks << node if node["type"]? == "stack" }
      stack = stacks.find { |node| node["id"] == @flow_id } || stacks.first?
      unless stack
        @flow = @flow_key = @flow_editor = nil
        @flow_panel.children.to_a.each &.kill!
        @tools << H.text_label(context.font, "Select a container to add a menu", muted: true)
        @tools << button("+ Menu", "flow-menu", false, :primary) { add(root, "stack") }
        return
      end
      @flow_id = id = stack["id"].as_s
      stacks.each do |item|
        name = item["id"].as_s
        @tools << button(name, "flow-stack:#{name}", name == id) { @flow_id = name; note("") }
      end
      key = {revision, id}.hash
      if key != @flow_key
        mount_flow(stack, @flow.try(&.id) != id || !@flow_key)
        @flow_key = key
      end
      flow = @flow || return
      @tools << H.divider
      @tools << button("+ Page", "flow-page") { add(root, "", id, menu_page("page", "Page")) }
      @tools << button("+ Dialog", "flow-dialog") { add(root, "", id, menu_page("dialog", "Confirm", true)) }
      selected = flow.pages.key_for?(@selected)
      @tools << button("Set Start", "flow-start", enabled: !!selected && flow.startable?(selected)) { update(stack, "start", @selected) }
      @tools << button("Arrange", "flow-arrange") { commit_flow(flow.arrange); @flow_key = nil }
      @tools << button("Fit", "flow-fit") { @flow_editor.try(&.frame_all) }
      @tools << button("Test", "test", false, :primary) { toggle_flow; @canvas.toggle_test }
    end

    private def flow_style
      style = FlowGraph::EditorStyle.new
      style.background = H::INPUT_BG
      style.grid = Color.hex(0x252a31)
      style.grid_major = Color.hex(0x313842)
      style.node_fill = Color.hex(0x282f38)
      style.node_border = Color.hex(0x505b68)
      style.category_colors = {"Start" => Color.hex(0x345d56), "Page" => Color.hex(0x3a5067),
                               "Dialog" => Color.hex(0x61496a), "Back" => Color.hex(0x414955)}
      style.selection = H::ACCENT
      style.type_colors["flow"] = H::ACCENT
      style.text = H::FG
      style.muted = Color.hex(0xd6dbe4)
      style.font_size = 14_f32
      style.header_height = 30.0
      style.row_height = 26.0
      style
    end

    private def mount_flow(stack, fit)
      previous = @flow
      flow = @flow = UIFlow.new(stack)
      fit ||= previous.try(&.pages.keys) != flow.pages.keys
      if editor = @flow_editor
        editor.graph = flow.graph
      else
        editor = @flow_editor = FlowGraph::GraphEditor.new(flow.graph, context.font, flow_style)
        editor.edge_caption = ->(_edge : FlowGraph::Edge) { "".as(String?) }
        editor.minimap = false
        editor.on_undo = -> { history(true); nil }
        editor.on_redo = -> { history(false); nil }
        editor.on_activate = ->(key : String) {
          if page = @flow.try(&.pages[key]?)
            select_node(page)
            toggle_flow
          end
          nil
        }
        editor.on_edit = ->(ops : Array(FlowGraph::Operation)) { edit_flow(ops) }
        @flow_panel << editor.entity
      end
      @flow_selection = editor.selection.revision
      @fit_flow = true if fit
      editor.frame_all if fit
    end

    private def sync_flow_selection
      return unless @flow_open && (editor = @flow_editor) && (flow = @flow)
      if @fit_flow && (box = editor.entity[U::Box]?) && box.rect.width > 0
        editor.sync
        editor.frame_all
        @fit_flow = false
      end
      selection = editor.selection
      return if @flow_selection == selection.revision
      @flow_selection = selection.revision
      if key = selection.nodes.first?
        select_node(flow.pages[key]? || flow.id)
      elsif edge = selection.edges.first?
        select_node(flow.sources[edge.from])
      end
    end

    private def edit_flow(ops) : Nil
      flow = @flow || return
      commit_flow(flow.edits(ops))
    rescue error
      problem(error)
    end

    private def commit_flow(edits)
      file = current || return
      apply_edits(file, edits) unless edits.empty?
      note("")
    rescue error
      problem(error)
    end

    private def menu_button(id, text, target)
      JSON.parse({type: "button", id: id, text: text, navigate: target, style: {height: 38, padding: 8,
                                                                                radius: 5, background: "primary", foreground: "primary_foreground", align: "center", justify: "center"}}.to_json)
    end

    private def menu_page(id, title, modal = false)
      page = JSON.parse({type: "column", id: id, modal: modal,
                         style: {width: "100%", padding: 16, gap: 10, background: "surface", radius: 8},
                         children: [{type: "label", id: "#{id}_title", text: title, style: {font_size: 20}}]}.to_json)
      page["children"].as_a << menu_button("#{id}_back", modal ? "Cancel" : "Back", "back")
      page
    end

    private def menu_template
      home = menu_page("home", "Menu")
      items = home["children"].as_a
      items.pop
      items << menu_button("open_settings", "Settings", "settings")
      items << menu_button("open_dialog", "Show dialog", "dialog")
      settings = menu_page("settings", "Settings")
      settings["children"].as_a.insert(1, JSON.parse({type: "checkbox", id: "sound", text: "Sound", style: {height: 36}}.to_json))
      JSON.parse({type: "stack", id: "menu", start: "home", style: {width: 260, height: 180},
                  children: [home, settings, menu_page("dialog", "Confirm", true)]}.to_json)
    end
  end
end

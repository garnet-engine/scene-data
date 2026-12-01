require "./workspace"

# Element ids for the editor's UI, and the attention outside changes get.
#
# Changes the user makes appear where they make them. Changes made from
# outside (an agent over MCP) are marked with `Garnet::UI::Attention`, so
# the elements they touched glow once the user next sees them. Hidden
# elements are flagged too: the tabs of the panels and modes they live in
# get a dot until those are shown.
class Garnet::Editor::Workspace
  # The hierarchy row of entity *id*.
  def self.node_element(id : String) : String
    "node:#{id}"
  end

  # The inspector heading of entity *id*.
  def self.entity_element(id : String) : String
    "entity:#{id}"
  end

  # The inspector section of component *type* on entity *id*.
  def self.component_element(id : String, type : String) : String
    "component:#{id}/#{type}"
  end

  # The inspector control of property *key* of component *type* on entity *id*.
  def self.field_element(id : String, type : String, key : String) : String
    "field:#{id}/#{type}/#{key}"
  end

  # The controls that run command *id*.
  def self.command_element(id : String) : String
    "command:#{id}"
  end

  # The top bar button that switches to mode *id*.
  def self.mode_tab_element(id : String) : String
    "mode-tab:#{id}"
  end

  # The area showing mode *id*.
  def self.mode_element(id : String) : String
    "mode:#{id}"
  end

  # Draws attention to *elements* the next time each is visible. The tabs
  # of *panels* and of *mode* get a dot until those are shown.
  def attend(elements : Enumerable(String), *, mode : String? = nil, panels : Enumerable(Symbol) = [] of Symbol) : Nil
    attention = view.attention
    elements.each { |element| attention.reveal(element) }
    panels.each { |panel| docks.request_attention(panel, attention) }
    if mode && @plugins.mode?(mode)
      attention.notify(Workspace.mode_tab_element(mode), until: Workspace.mode_element(mode))
    end
  end

  # Draws attention to what *operations* changed in the open scene.
  # *parents* maps entity ids to their parents from before the change, to
  # find where removed entities were.
  def attend(operations : Enumerable(SceneData::Operation), parents : Hash(String, String?) = {} of String => String?) : Nil
    elements = [] of String
    panels = Set(Symbol).new
    operations.each do |operation|
      changed = operation_elements(operation, parents)
      next if changed.empty?
      elements.concat(changed)
      panels << :hierarchy if changed.any?(&.starts_with?("node:"))
      panels << :inspector if changed.any? { |element| element.starts_with?("field:") || element.starts_with?("component:") }
    end
    attend(elements.uniq, mode: "scenes", panels: panels)
  end

  private def operation_elements(operation : SceneData::Operation, parents : Hash(String, String?)) : Array(String)
    node = operation.node || return inserted_elements(operation)
    case operation.op
    when .set?, .unset?                                       then property_elements(node, operation.component, operation.key)
    when .set_override?, .reset_override?                     then property_elements(operation.source.try { |source| "#{node}/#{source}" } || node, operation.component, operation.key, node)
    when .add_component?, .set_component?, .remove_component? then component_elements(node, operation.component)
    when .rename?                                             then [Workspace.node_element(node), Workspace.entity_element(node)]
    when .duplicate?                                          then operation.copy.try { |copy| [Workspace.node_element(copy)] } || [] of String
    when .remove_node?                                        then parents[node]?.try { |parent| [Workspace.node_element(parent)] } || [] of String
    else                                                           [Workspace.node_element(node)]
    end
  end

  # The field of property *key*, its component and *row*'s hierarchy row.
  private def property_elements(node : String, component : String?, key : String?, row : String = node) : Array(String)
    elements = [Workspace.node_element(row)]
    return elements unless component && key
    [Workspace.field_element(node, component, key), Workspace.component_element(node, component)] + elements
  end

  private def component_elements(node : String, component : String?) : Array(String)
    elements = [Workspace.node_element(node)]
    component.try { |type| elements << Workspace.component_element(node, type) }
    elements
  end

  # A node inserted whole, named by its serialized id.
  private def inserted_elements(operation : SceneData::Operation) : Array(String)
    return [] of String unless operation.op.insert_node?
    operation.value.try(&.["id"]?.try(&.as_s?)).try { |id| [Workspace.node_element(id)] } || [] of String
  end
end

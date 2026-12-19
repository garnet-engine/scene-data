module Garnet::Editor
  class UICanvas
    getter routes = [] of Tuple(String, String, String)

    private def audit_routes(spec)
      check_stack(spec) if spec.type == "stack"
      spec.children.each { |child| audit_routes(child) }
    end

    private def check_stack(stack)
      return if stack.children.empty?
      initial = stack.attributes["start"]?.try(&.as_s) || stack.children.first.id
      links = {} of String => Array(String)
      stack.children.each do |page|
        targets = links[page.id] = [] of String
        collect_routes(page, page.id, targets)
      end
      pending = [initial]
      seen = Set(String).new
      while page_id = pending.pop?
        pending.concat(links[page_id]) if links.has_key?(page_id) && seen.add?(page_id)
      end
      links.each_key { |id| @issues << {id, "No path from #{initial}"} unless seen.includes?(id) }
    end

    private def collect_routes(spec, page, targets)
      return if spec.type == "stack"
      if (destination = spec.attributes["navigate"]?.try(&.as_s)) && spec.type == "button"
        @routes << {page, spec.id, destination}
        targets << destination unless destination == "back"
      end
      spec.children.each { |child| collect_routes(child, page, targets) }
    end
  end

  class UIBuilder
    private def routes
      return if @canvas.routes.empty?
      section("Screen flow") do
        @canvas.routes.each do |source, button_id, destination|
          line = H.row(wrap: true)
          line << button(source, "from:#{button_id}") { select_node(source) }
          line << button(button_id, "route:#{button_id}", button_id == @selected, :default) { select_node(button_id) }
          line << H.text_label(context.font, "→", muted: true)
          line << button(destination, "to:#{button_id}", enabled: destination != "back") { select_node(destination) }
          panel << line
        end
      end
    end

    private def destinations(root, node)
      parent = parent_of(root, node["id"].as_s)
      while parent
        if parent["type"].as_s == "stack"
          line = H.row(wrap: true)
          (parent["children"].as_a.map(&.["id"].as_s) + ["back"]).each do |page|
            line << button(page, "navigate:#{page}", node["navigate"]?.try(&.as_s) == page) { update(node, "navigate", page) }
          end
          panel << line
          break
        end
        parent = parent_of(root, parent["id"].as_s)
      end
    end
  end
end

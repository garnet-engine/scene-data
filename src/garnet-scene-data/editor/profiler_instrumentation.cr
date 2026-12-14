require "compiler/crystal/syntax"

class Garnet::Editor::Profiler::SpanSources
  # Parse just candidate files with the compiler's syntax visitor. No project
  # code, requires or macros are evaluated. Keep the tree only for this query.
  private class Instrumentation < Crystal::Visitor
    private record Definition, node : Crystal::Def, symbol : String
    private record Match, node : Crystal::Call | Crystal::Def, symbol : String, evidence : String

    @owners = [] of String
    @symbol = ""
    @definitions = {} of String => Array(Definition)
    @matches = [] of Match
    @labels = Set(String).new
    @aliases = {} of String => String
    @bindings = {} of String => Hash(String, String)

    def initialize(@label : String, @phase : String, @instrument : Symbol, @origin : String, @path : String,
                   @lines : Array(String), @draft : Bool, @stack_lines : Array(Int32), @backend : String?)
    end

    def sites : Array(Site)
      @matches.map do |match|
        location = location(match.node, match.symbol, match.evidence)
        calls = Calls.new(receivers(match.symbol))
        node = match.node
        if node.is_a?(Crystal::Call)
          node.block.try &.body.accept(calls)
        elsif match.evidence == "phase_name_3d"
          # Metal encodes its two SSAO phases under one timer label.
          @definitions.each_key do |name|
            calls.names << {name, nil} if name.starts_with?("draw_#{@label}_") && name.ends_with?("_3d")
          end
        end
        implementations = [] of Location
        targets = [] of String
        calls.names.each do |name, owner|
          unless definition = unique_definition(match.symbol, owner, name)
            if owner && owner != "self" && name != "new"
              targets << owner + name
            end
            next
          end
          evidence = node.is_a?(Crystal::Call) ? "same_file_call" : "renderer_phase"
          implementations << location(definition.node, definition.symbol, evidence)
          break if implementations.size == 3
        end
        Site.new(location, implementations, targets.first(6))
      end
    end

    private def unique_definition(symbol, receiver, name)
      return unless definitions = @definitions[name]?
      if receiver == "self"
        owner = symbol.split(/[.#]/).first
        definitions = definitions.select { |item| item.symbol.split(/[.#]/).first == owner }
      elsif receiver
        qualified = "#{receiver}#{name}"
        definitions = definitions.select { |item| item.symbol == qualified || item.symbol.ends_with?("::#{qualified}") }
      end
      definitions.first if definitions.one?
    end

    def definitions_for(targets : Array(String)) : Array(Location)
      locations = [] of Location
      targets.each do |target|
        name = target.split(/[.#]/).last
        next unless definitions = @definitions[name]?
        definitions.each do |definition|
          next unless definition.symbol == target || definition.symbol.ends_with?("::#{target}")
          locations << location(definition.node, definition.symbol, "receiver_call")
        end
      end
      locations
    end

    def visit(node : Crystal::Alias) : Bool
      if path = node.value.as?(Crystal::Path)
        @aliases[node.name.names.last] = path.names.join("::")
      end
      false
    end

    # Follow only explicit constructor assignments, including resources
    # returned by World#add_resource. Avoid guessing a type from a name.
    private def bind_receiver(target, value)
      return unless target.is_a?(Crystal::Var) || target.is_a?(Crystal::InstanceVar)
      scope = target.is_a?(Crystal::InstanceVar) ? @owners.join("::") : @symbol
      key = target.name.lchop('@')
      bindings = @bindings[scope] ||= {} of String => String
      bindings.delete(key)
      return unless value.is_a?(Crystal::Call)
      value = value.args.first? if value.name == "add_resource"
      return unless value.is_a?(Crystal::Call) && value.name == "new"
      return unless path = value.obj.as?(Crystal::Path)
      names = path.names.dup
      names[0] = @aliases[names.first]? || names.first
      bindings[key] = names.join("::")
    end

    private def receivers(symbol)
      bindings = @bindings[symbol.partition('#').first]?.try(&.dup) || {} of String => String
      bindings.merge!(@bindings[symbol]) if @bindings.has_key?(symbol)
      bindings
    end

    def visit(node : Crystal::ModuleDef | Crystal::ClassDef) : Bool
      @owners << node.name.names.join("::")
      node.body.accept(self)
      @owners.pop
      false
    end

    def visit(node : Crystal::Def) : Bool
      previous, labels = @symbol, @labels
      @labels = Set(String).new
      @symbol = @owners.join("::") + (node.receiver ? "." : "#") + node.name
      (@definitions[node.name] ||= [] of Definition) << Definition.new(node, @symbol)
      if @instrument == :pass && node.name == "phase_name_3d" && (body = node.body).is_a?(Crystal::Case)
        if body.whens.any? { |branch| literal?(branch.body) }
          @matches << Match.new(node, @symbol, "phase_name_3d")
        end
      end
      node.body.accept(self)
      # The non-reuse path times the whole drawing (including nested 3D
      # views) and constructs a RenderPassDump directly. The texture reuse
      # path wraps just render_into in profile_2d_pass.
      if @instrument == :pass && node.name == "render_drawing_pass" && @labels.includes?("pass_name")
        @matches << Match.new(node, @symbol, "record_pass")
      end
      @symbol, @labels = previous, labels
      false
    end

    def related(names : Array(String)) : Array(Location)
      names.compact_map do |name|
        next unless defs = @definitions[name]?
        next unless defs.one?
        definition = defs.first
        location(definition.node, definition.symbol, "render_path")
      end
    end

    def visit(node : Crystal::Assign) : Bool
      bind_receiver(node.target, node.value) if @instrument.in?(:host, :system, :measure)
      if @instrument == :pass && (target = node.target).is_a?(Crystal::Var)
        # GL's opaque and translucent scopes choose a name just before timing.
        @labels.delete(target.name)
        @labels << target.name if literal?(node.value)
      end
      true
    end

    def visit(node : Crystal::Call) : Bool
      if evidence = evidence_for(node)
        @matches << Match.new(node, @symbol, evidence)
      end
      true
    end

    # The host's render paths are inside compile-time platform branches.
    # Inspect self-contained fragments as syntax without expanding macros.
    def visit(node : Crystal::MacroIf) : Bool
      return false unless @instrument == :pass && @origin == "engine"
      if @backend.in?("gl", "metal", "vulkan") && node.cond.to_s.includes?("garnet_backend_metal")
        parse_branch((@backend == "metal") != node.is_unless? ? node.then : node.else)
      else
        parse_branch(node.then)
        parse_branch(node.else)
      end
      false
    end

    private def parse_branch(branch) : Nil
      parts = branch.is_a?(Crystal::Expressions) ? branch.expressions : [branch]
      return unless parts.all?(Crystal::MacroLiteral)
      text = parts.join { |part| part.as(Crystal::MacroLiteral).value }
      return unless text.includes?(@label)
      offset = (branch.location.try(&.line_number) || 1) - 1
      Crystal::Parser.new("\n" * offset + text).parse.accept(self)
    rescue Crystal::SyntaxException
      # Fragments containing partial expressions do not stand alone.
    end

    def visit(node) : Bool
      true
    end

    private def evidence_for(node)
      case @instrument
      when :system
        "schedule.add" if registration?(node)
      when :host
        "measure_host_span" if node.name == "measure_host_span" && literal?(node.args.first?)
      when :measure, :mark
        profile_call(node)
      when :pass
        render_scope(node)
      end
    end

    private def profile_call(node)
      return unless node.name == @instrument.to_s
      owner = node.obj.as?(Crystal::Path)
      return unless owner && owner.names.last == "Profile"
      label = node.args[1]?
      return if label.is_a?(Crystal::StringLiteral) && label.value != @label
      return "recorded_stack" if @stack_lines.includes?(node.location.try(&.line_number))
      "Profile.#{node.name}" if literal?(label)
    end

    private def registration?(node : Crystal::Call) : Bool
      return false unless node.name == "add" && node.block
      receiver = node.obj
      return false unless (receiver.is_a?(Crystal::Call) || receiver.is_a?(Crystal::Var)) && receiver.name == "schedule"
      phase = node.args.first?.as?(Crystal::SymbolLiteral)
      return false if @phase != "editor" && phase && phase.value != @phase
      label = node.named_args.try &.find(&.name.==("name")).try(&.value)
      literal?(label)
    end

    private def render_scope(node)
      case node.name
      when "gpu_scope", "with_pass_hint", "timed_pass", "labelled", "profile_2d_pass"
        arg = node.args.first?
        node.name if literal?(arg) || (arg.is_a?(Crystal::Var) && @labels.includes?(arg.name))
      when "timed_3d"
        node.name if literal?(node.args[1]?)
      when "profile_3d_pass"
        node.name if @label.in?("scene", "depth", "mask") && @path.starts_with?("graphics/src/")
      end
    end

    private def literal?(node : Crystal::ASTNode?) : Bool
      case node
      when Crystal::StringLiteral then node.value == @label
      when Crystal::If            then literal?(node.then) || literal?(node.else)
      when Crystal::Or            then literal?(node.right)
      else                             false
      end
    end

    private def location(node, symbol, evidence) : Location
      line = node.location.try(&.line_number) || 1
      last = node.end_location.try(&.line_number) || line
      code = @lines[line - 1, (last - line + 1).clamp(1, 80)].join('\n')
      truncated = last - line >= 80 || code.bytesize > 4096
      Location.new(@origin, @path, line, last, symbol, evidence, @draft, code.byte_slice(0, 4096).scrub(""), truncated)
    end

    private class Calls < Crystal::Visitor
      getter names = Set(Tuple(String, String?)).new

      def initialize(@bindings : Hash(String, String))
      end

      def visit(node : Crystal::Call) : Bool
        receiver = node.obj
        owner = case receiver
                when Crystal::Path
                  receiver.names.join("::") + "."
                when Crystal::Var, Crystal::InstanceVar
                  @bindings[receiver.name.lchop('@')]?.try(&.+("#"))
                when Crystal::Call
                  @bindings[receiver.name]?.try(&.+("#")) unless receiver.obj
                when Nil
                  "self"
                end
        @names << {node.name, owner}
        true
      end

      def visit(node) : Bool
        true
      end
    end
  end
end

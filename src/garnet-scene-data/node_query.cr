require "./document"

module Garnet::SceneData
  # A search over a document's nodes, as hierarchy panels type it:
  #
  # * a bare word matches a node whose ID or name contains it;
  # * `t:word` (or `type:word`) matches a node with a component whose type
  #   ID or schema label contains it, such as `t:light` or `t:mesh`;
  # * `-` before a term negates it: `t:mesh -crate`.
  #
  # Every term must match, ignoring case.
  struct NodeQuery
    # One condition; *component* is true for a `t:` term.
    record Term, value : String, component : Bool = false, negated : Bool = false

    getter terms : Array(Term)

    def initialize(@terms : Array(Term) = [] of Term)
    end

    # Parses *text*. A field other than `t:` or `type:` is matched as a
    # plain word.
    def self.parse(text : String) : self
      new(text.split.compact_map { |word| term(word) })
    end

    private def self.term(word : String) : Term?
      negated = word.starts_with?('-') && word.size > 1
      word = word[1..] if negated
      word = word.downcase
      {"t:", "type:"}.each do |prefix|
        next unless word.starts_with?(prefix)
        value = word[prefix.size..]
        return value.empty? ? nil : Term.new(value, true, negated)
      end
      Term.new(word, false, negated)
    end

    def empty? : Bool
      @terms.empty?
    end

    # Whether node *node* of *document* matches.
    def matches?(document : Document, node : DocumentNode) : Bool
      types = nil.as(Array(String)?)
      @terms.all? do |term|
        found = if term.component
                  types ||= component_texts(document, node.id)
                  types.any?(&.includes?(term.value))
                else
                  node.id.downcase.includes?(term.value) || node.name.try(&.downcase.includes?(term.value)) || false
                end
        found != term.negated
      end
    end

    private def component_texts(document : Document, id : String) : Array(String)
      document.component_types(id).flat_map do |type|
        label = document.registry.schema?(type).try(&.label)
        label ? [type.downcase, label.downcase] : [type.downcase]
      end
    end
  end

  class Document
    # The IDs of the nodes matching *query* (see `NodeQuery`), in tree order.
    def find_nodes(query : String | NodeQuery) : Array(String)
      parsed = query.is_a?(String) ? NodeQuery.parse(query) : query
      nodes.select { |node| parsed.matches?(self, node) }.map(&.id)
    end
  end
end

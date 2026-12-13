require "garnet-ui"

module Garnet::Editor
  # One thing a `ReferencePicker` offers: what it stores (*id*), how it
  # reads (*label*) and an optional muted *detail*, such as a node's type.
  record ReferenceChoice, id : String, label : String, detail : String? = nil

  # A searchable list of references to choose from, such as the scene
  # nodes an entity field may point at or the assets an asset field may
  # name. Typing in the search field narrows the list to the choices whose
  # label, ID or detail contain every word typed; the list shows at most
  # *limit* of them. Choosing one calls the block with its ID, or with nil
  # for **None** when *none* is set.
  #
  # The list follows the query and *revision* (the choices' revision) by
  # pulling: `ListOf` keeps one retained button per choice ID.
  class ReferencePicker
    private alias U = Garnet::UI

    getter entity : Entity = Entity.new
    # The search field's text.
    getter query : U::TextField

    def initialize(choices : Proc(Array(ReferenceChoice)), current : Proc(String?), font : Garnet::Text::FontFamily, *,
                   test_id : String, none : Bool = false, limit : Int32 = 40, revision : Proc(UInt64) = -> { 0_u64 },
                   &choose : String? -> Nil)
      @query = query = U::TextField.new("", font, 13_f32)
      @entity = U.build(font, text_size: 12) do |gui|
        gui.column(gap: 2, shrink: 0) do
          gui.add(U::Widgets.text_field(query), U::Semantics.new(:text_field, "Search", test_id: "#{test_id}:search"),
            height: 30, padding: 6)
          if none
            gui.button("None", U::Semantics.new(:button, "None", test_id: "#{test_id}:none")) { |event| event.defer { choose.call(nil) } }
          end
          gui.list_of(-> { ReferencePicker.matches(choices.call, query.buffer.text, limit) },
            key: ->(choice : ReferenceChoice) { choice.id },
            revision: -> { {query.buffer.text, revision.call, current.call}.hash }, gap: 1) do |item, inner, _scope|
            id = item.value.id
            inner.button(item.value.label, U::CursorHint.new(:hand),
              U::Bind.apply(-> { {item.value, current.call == id} }, -> { item.revision &+ current.call.hash }) do |entity, (choice, chosen)|
                text = choice.detail ? "#{choice.label}  ·  #{choice.detail}" : choice.label
                entity << U::Semantics.new(:button, text, test_id: "#{test_id}:#{choice.id}")
                entity << U::BoxStyle.new(fill: chosen ? :accent : nil, radius: 3_f32)
              end) { |event| event.defer { choose.call(id) } }
          end
        end
      end
    end

    # The choices matching *query* (every word, ignoring case, in the
    # label, ID or detail), at most *limit* of them.
    def self.matches(choices : Array(ReferenceChoice), query : String, limit : Int32) : Array(ReferenceChoice)
      words = query.downcase.split
      found = [] of ReferenceChoice
      choices.each do |choice|
        break if found.size >= limit
        text = "#{choice.label} #{choice.id} #{choice.detail}".downcase
        found << choice if words.all? { |word| text.includes?(word) }
      end
      found
    end
  end
end

require "../garnet-scene-data"
require "garnet-ui"

module Garnet::SceneData
  # Connects UI input events to actions registered in a scene document.
  #
  # Require `garnet-scene-data/ui_actions` with `garnet-ui` available.
  struct UIActions < Garnet::Component
    alias Link = ActionLink(UI::Event)
    alias Links = Hash(UI::EventKind, Link)

    CLICK       = EventSlot(UI::Event).new("garnet.ui.click")
    HOVER_ENTER = EventSlot(UI::Event).new("garnet.ui.hover_enter")
    HOVER_LEAVE = EventSlot(UI::Event).new("garnet.ui.hover_leave")

    private SLOTS = {
      "on_click"       => {UI::EventKind::Click, CLICK},
      "on_hover_enter" => {UI::EventKind::HoverEnter, HOVER_ENTER},
      "on_hover_leave" => {UI::EventKind::HoverLeave, HOVER_LEAVE},
    }

    BINDING = Binding(Links).new(
      Schema.new("garnet.ui.actions", 1, SLOTS.map { |key, (_, slot)| Field.action(key, slot, required: false) },
        label: "UI Actions", category: "Scripting", description: "Bind UI clicks and hover events to Crystal actions"),
      read: ->(properties : Properties) {
        links = Links.new
        SLOTS.each do |key, (kind, slot)|
          if link = properties.action?(key, slot)
            links[kind] = link
          end
        end
        links
      },
      write: ->(links : Links) {
        values = Registry::Values.new
        SLOTS.each do |key, (kind, _)|
          if link = links[kind]?
            values[key] = link.to_value
          end
        end
        values
      },
    )

    def initialize(@links : Links)
      @links = @links.dup
    end

    def self.register(registry : Registry) : Nil
      registry.register(BINDING, UIActions) { |links| new(links) }
    end

    # Attach once in the entity's UI factory. The router owns the subscriptions.
    # Each dispatch reads the current link, including after an edit or undo.
    def self.connect(entity : Entity) : Array(UI::Subscription)
      interaction = entity[UI::Interactive].state
      SLOTS.values.map do |(kind, _)|
        interaction.on(kind) { |event| entity[UIActions]?.try(&.dispatch(event)) }
      end
    end

    protected def dispatch(event : UI::Event) : Nil
      @links[event.kind]?.try(&.call(event))
    end
  end
end

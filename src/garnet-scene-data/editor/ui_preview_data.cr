module Garnet::Editor
  # Recreate writable targets per Test session. The player never sees the
  # edited values and the preview never calls a gameplay handler.
  class UIPreviewData
    private alias U = Garnet::UI
    getter values = {} of String => U::Target(String)
    getter model = U::Declarative::Model.new
    getter textures = {} of String => Graphics::TextureRegion
    getter issues = [] of Tuple(String, String)

    getter schema : U::Declarative::ModelSchema?

    def initialize(@samples : Hash(String, String), @context : Context, @schema : U::Declarative::ModelSchema? = nil, @expanded = false,
                   @catalogs : SceneData::UIMessages? = nil, @locale : String? = nil)
    end

    property trace : UITrace?

    private def target(key, initial : T) : U::Target(T) forall T
      value = initial
      revision = 0_u64
      U::ProcTarget(T).new(revision: -> { revision.as(UInt64?) }, read: -> { value },
        write: ->(next_value : T) {
          if @trace && value != next_value
            if value.is_a?(String) || value.is_a?(Array)
              @trace.try(&.changed(key, "Changed"))
            else
              @trace.try(&.changed(key, "#{value} → #{next_value}"))
            end
          end
          value = next_value
          revision &+= 1
          nil
        })
    end

    @captions = [] of U::Declarative::NodeSpec
    getter kinds = {} of String => String
    getter consumers = {} of String => Set(String)
    getter collection_ids = {} of String => String
    getter item_fields = {} of String => Hash(String, String)
    getter actions = {} of String => Set(String)
    @meters = [] of Tuple(U::Declarative::NodeSpec, String)
    @maximums = [] of Tuple(U::Declarative::NodeSpec, String)
    @conditions = [] of Tuple(U::Declarative::NodeSpec, String, Bool)

    def collect(spec : U::Declarative::NodeSpec)
      @schema.try { |contract| @kinds.merge!(contract.fields) }
      collect_inputs(spec)
      # Controls define the initial value. A consumer can occur before
      # its source in the authored hierarchy.
      @conditions.each do |node, key, initial|
        register(node, key, "boolean")
        @model.flags[key] ||= target(key, sample_flag(key, initial))
      end
      @meters.each { |node, key| add_number(node, key) }
      @maximums.each { |node, key| add_number(node, key, node.number("divisor", 1_f32)) }
      # Resolve captions last so a label preceding its slider sees the
      # numeric source and formatter instead of creating a shadow string.
      @captions.each do |caption|
        next unless key = caption.bind
        if @model.numbers.has_key?(key) && caption.type != "rich_text"
          register(caption, key, "number")
          next
        elsif @schema.try(&.fields[key]?) == "number" || (caption.attributes["format"]? && !@kinds.has_key?(key))
          add_number(caption, key)
        else
          register(caption, key, "text")
          sample_text(caption, key, @samples[key]?)
        end
      end
    end

    # The preview owns its model. Use the normal dispatcher with local
    # trace receivers and never reach into the game's handler registry.
    def preview_document(root, ctx)
      if schema = @schema
        schema.form.try { |form| bind_form(form, ctx, root.id) }
        # A named screen still needs targets for authored fallback captions
        # when no scenario is selected. Resolve them after locale expansion.
        @captions.each do |caption|
          if (key = caption.bind) && schema.fields[key]? == "text"
            @values[key] ||= target(key, ctx.resolve_text(caption))
          end
        end
        @model.commands.concat(schema.commands)
        schema.definitions.values.map(&.destination).uniq!.each do |destination|
          next if @model.handler(destination)
          @model.handle(destination) do |event|
            item = event.item_id.try { |id| " [#{id}]" }
            ctx.on_action.try(&.call("#{event.action} → #{event.destination}#{item} #{event.arguments.to_json}"))
          end
        end
      end
      doc = U::Declarative::Document.new(root, model_name: @schema.try(&.name))
      return doc if doc.binding_issues(ctx).empty?

      # Invalid drafts must stay selectable. Do not let a broken typed
      # command fall through to an apparently successful string action.
      tree = JSON::Any.new(root.attributes).clone
      UIDocument.walk(tree) do |node, _|
        action = node["action"]?.try(&.as_s?)
        if node.as_h.delete("arguments") || (action && @schema.try(&.definitions.has_key?(action)))
          node.as_h.delete("action")
        end
      end
      U::Declarative::Document.new(U::Declarative::NodeSpec.from_any(tree))
    end

    # Each preview, including each comparison device, gets a separate
    # in-memory snapshot. Do not feed user-entered values into the trace.
    private def bind_form(form, ctx, id)
      initial = U::Declarative::FormDefinition::Values.new
      @samples.each do |key, sample|
        if value = form.sample(key, sample)
          initial[key] = value
        end
      rescue error : ArgumentError
        @issues << {id, error.message || "Invalid sample for #{key}"}
      end
      session = form.bind(ctx, initial) { nil }
      session.on_change = ->(key : String) { @trace.try(&.changed(key, "Changed")); nil }
      session.on_action = ctx.on_action
    end

    private def register(spec, key, kind)
      (@consumers[key] ||= Set(String).new) << spec.id
      return if @schema
      previous = @kinds[key] ||= kind
      @issues << {spec.id, "#{key} expects both #{previous} and #{kind}"} if previous != kind
    end

    private def sample_flag(key, initial)
      sample = @samples[key]? || return initial
      sample.in?("true", "1", "on")
    end

    private def add_number(spec, key, default = spec.number("value"))
      register(spec, key, "number")
      value = @samples[key]?.try(&.to_f32) || default
      raise ArgumentError.new("Invalid number") unless value.finite?
      @model.numbers[key] ||= target(key, value)
    rescue ArgumentError
      @issues << {spec.id, "Invalid sample for #{key}"}
    end

    private def collect_inputs(spec : U::Declarative::NodeSpec, fields : Hash(String, String)? = nil)
      @item_fields[spec.id] = fields if fields
      if spec.type == "collection"
        fields = sample_collection(spec)
      end
      collect_widget(spec)
      spec.children.each { |child| collect_inputs(child, fields) }
    end

    private def collect_widget(spec)
      if spec.type == "image"
        ref = spec.attributes["source"].as_s
        @textures[ref] ||= texture(ref)
      end
      if command = spec.action
        (@actions[command] ||= Set(String).new) << spec.id
      end
      collect_conditions(spec)
      if key = spec.bind
        add(spec, key) unless spec.type == "collection" || item_field?(spec, key)
      end
    end

    private def item_field?(spec, key)
      @item_fields.has_key?(spec.id) && key.starts_with?("item.")
    end

    private def collect_conditions(spec)
      if maximum = spec.attributes["bind_divisor"]?.try(&.as_s)
        @maximums << {spec, maximum} unless item_field?(spec, maximum)
      end
      %w[bind_visible bind_enabled bind_selected bind_motion].each do |attribute|
        if flag = spec.attributes[attribute]?.try(&.as_s)
          @conditions << {spec, flag, !attribute.in?("bind_selected", "bind_motion")} unless item_field?(spec, flag)
        end
      end
    end

    private def sample_collection(spec)
      @collection_ids[spec.test_id || spec.id] = spec.id
      key = spec.bind || ""
      register(spec, key, "collection") unless key.empty?
      if filter = spec.attributes["bind_filter"]?.try(&.as_s)
        register(spec, filter, "text")
        @values[filter] ||= target(filter, @samples[filter]? || "")
      end
      definition = @schema.try(&.collections[key]?) || example_collection
      @model.collections[key] ||= preview_collection(definition, @samples[key]?, key, spec.id)
      definition.bindings
    end

    private def example_collection
      rows = %w[Pearl Compass Lantern].map { |name| U::Declarative::Item.new(name.downcase, {"name" => name}) }
      U::Declarative::CollectionSchema.new({"name" => "text"}, rows)
    end

    private def preview_collection(definition, state, binding, widget_id)
      rows = definition.samples
      if state == "empty"
        rows = [] of U::Declarative::Item
      elsif (schema = @schema) && (locale = @locale) && (catalogs = @catalogs) && schema.collections.has_key?(binding)
        rows = catalogs.sample_rows(definition, "#{schema.name}.#{binding}", widget_id, locale, @issues)
      end
      if state == "1000" && !rows.empty?
        rows = Array.new(1000) do |i|
          row = rows[i % rows.size]
          values = row.values.dup
          values["name"] = "#{values["name"]} #{i + 1}" if definition.fields["name"]? == "text"
          U::Declarative::Item.new("sample-#{i}", values, row.height)
        end
      end
      source = definition.create(rows)
      source.state = :loading if state == "loading"
      source.state = :error if state == "error"
      prepare_items(source)
      source
    end

    private def prepare_items(source)
      source.items.each do |item|
        source.schema.fields.each do |key, kind|
          value = item.values[key]
          if kind == "texture"
            @textures[value] ||= texture(value)
          elsif kind == "text" && @expanded
            item.values[key] = Localization.pseudo(value)
          end
        end
      end
    end

    private def texture(ref)
      database = @context.assets || raise ArgumentError.new("Open a project to preview images")
      entry = database.entry?(ref)
      raise ArgumentError.new("Missing texture #{ref}") unless entry && entry.kind == "texture"
      path = File.join(database.root, entry.path)
      image = @context.load_image(path) || raise ArgumentError.new("Cannot decode #{ref}")
      Graphics::TextureRegion.new(image)
    end

    private def add(spec, key)
      sample = @samples[key]?
      case spec.type
      when "progress"
        @meters << {spec, key}
      when "slider"
        add_number(spec, key)
      when "checkbox", "switch"
        register(spec, key, "boolean")
        @model.flags[key] ||= target(key, sample_flag(key, spec.flag?("checked")))
      when "tabs", "select", "radio_group"
        register(spec, key, "choice")
        index = sample.try(&.to_i) || spec.number("selected").to_i
        raise ArgumentError.new("Invalid choice") unless index.in?(0...spec.strings("options").size)
        @model.choices[key] ||= choice(key, index)
      when "list"
        sample_list(spec, key, sample)
      when "image"
        sample_image(spec, key, sample)
      when "text_field"
        register(spec, key, "text")
        sample_text(spec, key, sample)
      else
        @captions << spec
      end
    rescue ArgumentError
      @issues << {spec.id, "Invalid sample for #{key}"}
    end

    private def sample_list(spec, key, sample)
      register(spec, key, "list")
      items = sample ? sample.split('|').map!(&.strip) : spec.strings("items")
      items.map! { |text| Localization.pseudo(text) } if sample && @expanded
      @model.lists[key] ||= target(key, items)
    end

    private def sample_image(spec, key, sample)
      register(spec, key, "texture")
      sample ||= spec.attributes["source"].as_s if @schema
      return unless sample
      @textures[sample] ||= texture(sample)
      @values[key] ||= target(key, sample)
    end

    private def sample_text(spec, key, sample)
      sample = Localization.pseudo(sample) if sample && @expanded
      @values[key] ||= target(key, sample || spec.text || spec.markup || "") if sample || spec.type == "text_field"
    end

    private def choice(key, index : Int32?) : U::Target(Int32?)
      value = index
      U::ProcTarget(Int32?).new(revision: -> { nil.as(UInt64?) }, read: -> { value },
        write: ->(next_value : Int32?) {
          @trace.try(&.changed(key, "#{value} → #{next_value}")) if value != next_value
          value = next_value
          nil
        })
    end
  end
end

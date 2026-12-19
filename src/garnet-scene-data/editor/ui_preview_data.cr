module Garnet::Editor
  # Recreate writable targets per Test session. The player never sees the
  # edited values and the preview never calls a gameplay handler.
  class UIPreviewData
    private alias U = Garnet::UI
    getter values = {} of String => U::Target(String)
    getter model = U::Declarative::Model.new
    getter textures = {} of String => Graphics::TextureRegion
    getter issues = [] of Tuple(String, String)

    def initialize(@samples : Hash(String, String), @context : Context)
    end

    private def target(initial : T) : U::Target(T) forall T
      value = initial
      revision = 0_u64
      U::ProcTarget(T).new(revision: -> { revision.as(UInt64?) }, read: -> { value },
        write: ->(next_value : T) { value = next_value; revision &+= 1; nil })
    end

    @captions = [] of U::Declarative::NodeSpec
    @kinds = {} of String => String

    def collect(spec : U::Declarative::NodeSpec)
      collect_inputs(spec)
      # Resolve captions last so a label preceding its slider sees the
      # numeric source and formatter instead of creating a shadow string.
      @captions.each do |caption|
        next unless key = caption.bind
        if @model.numbers.has_key?(key) && caption.type != "rich_text"
          next
        elsif caption.attributes["format"]? && !@kinds.has_key?(key)
          add_number(caption, key)
        else
          register(caption, key, "text")
          sample_text(caption, key, @samples[key]?)
        end
      end
    end

    private def register(spec, key, kind)
      previous = @kinds[key] ||= kind
      @issues << {spec.id, "#{key} expects both #{previous} and #{kind}"} if previous != kind
    end

    private def add_number(spec, key)
      register(spec, key, "number")
      @model.numbers[key] ||= target(@samples[key]?.try(&.to_f32) || spec.number("value"))
    rescue ArgumentError
      @issues << {spec.id, "Invalid sample for #{key}"}
    end

    private def collect_inputs(spec : U::Declarative::NodeSpec)
      if spec.type == "image"
        ref = spec.attributes["source"].as_s
        @textures[ref] ||= texture(ref)
      end
      %w[bind_visible bind_enabled].each do |attribute|
        if flag = spec.attributes[attribute]?.try(&.as_s)
          register(spec, flag, "boolean")
          @model.flags[flag] ||= target(!@samples[flag]?.in?("false", "0", "off"))
        end
      end
      if key = spec.bind
        add(spec, key)
      end
      spec.children.each { |child| collect_inputs(child) }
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
      when "slider", "progress"
        add_number(spec, key)
      when "checkbox", "switch"
        register(spec, key, "boolean")
        @model.flags[key] ||= target(sample ? sample.in?("true", "1", "on") : spec.flag?("checked"))
      when "tabs", "select", "radio_group"
        register(spec, key, "choice")
        index = sample.try(&.to_i) || spec.number("selected").to_i
        raise ArgumentError.new("Invalid choice") unless index.in?(0...spec.strings("options").size)
        @model.choices[key] ||= choice(index)
      when "list"
        register(spec, key, "list")
        @model.lists[key] ||= target(sample ? sample.split('|').map(&.strip) : spec.strings("items"))
      when "text_field"
        register(spec, key, "text")
        sample_text(spec, key, sample)
      else
        @captions << spec
      end
    rescue ArgumentError
      @issues << {spec.id, "Invalid sample for #{key}"}
    end

    private def sample_text(spec, key, sample)
      @values[key] ||= target(sample || spec.text || spec.markup || "") if sample || spec.type == "text_field"
    end

    private def choice(index : Int32?) : U::Target(Int32?)
      value = index
      U::ProcTarget(Int32?).new(revision: -> { nil.as(UInt64?) }, read: -> { value },
        write: ->(next_value : Int32?) { value = next_value; nil })
    end
  end
end

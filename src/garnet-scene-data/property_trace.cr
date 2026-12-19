module Garnet::SceneData
  # One watched field in the Preview world. Keep serialized snapshots so
  # an in-place mutation can't also change the previous observation.
  class PropertyTrace
    record Change, system : String, phase : String, before : String, after : String, file : String? = nil, line : Int32? = nil, origin : String? = nil do
      include JSON::Serializable
    end

    getter node : String, component : String, field : String
    getter changes = [] of Change
    getter value : String
    @world : Garnet::World

    def initialize(@registry : Registry, @entity : Garnet::Entity, @node, @component, @field)
      @world = entity.world || raise ArgumentError.new("Trace requires a live entity")
      raise ArgumentError.new("A debugger is already attached") if @world.schedule.system_probe || @world.schedule.boundary_probe || @world.write_probe
      @value = read_value
      @world.add_resource(self)
      @world.schedule.boundary_probe = ->boundary(Garnet::Schedule::Site?, Bool)
      @world.write_probe = World::WriteProbe.new(@entity, @registry.component_type(@component),
        ->write(Garnet::Component, Garnet::Schedule::Site?, String?, Int32?))
    end

    def close
      return unless @world.resource?(PropertyTrace).same?(self)
      @world.schedule.boundary_probe = nil
      @world.write_probe = nil
      @world.remove_resource(PropertyTrace)
    end

    def path
      "#{@node}/#{@component}.#{@field}"
    end

    private def read_value
      return "removed" if @entity.dead?
      @registry.live_values(@entity, @component).try(&.[@field]?).try(&.to_json) || "absent"
    end

    private def boundary(site : Schedule::Site?, before : Bool) : Nil
      name = before ? "Between systems" : site.try(&.name) || "Parallel group"
      capture(name, site.try(&.phase.to_s) || "Parallel", read_value, before ? nil : site)
    end

    # Conflicting component writers are ordered by the scheduler. Read the
    # supplied component rather than querying an active world on a worker.
    private def write(value : Garnet::Component, site : Schedule::Site?, file : String?, line : Int32?) : Nil
      return if site.try(&.name) == "garnet.animator.update"
      pair = @registry.encode?(value) || return
      current = pair[1][@field]?.try(&.to_json) || return
      capture(site.try(&.name) || "Between systems", site.try(&.phase.to_s) || "External", current, site, file, line)
    end

    private def capture(system, phase, current = read_value, site = nil, file = nil, line = nil)
      return if @value == current
      @changes.shift if @changes.size == 64
      origin = file ? "write" : (site ? "registration" : nil)
      @changes << Change.new(system, phase, @value, current, file || site.try(&.file), line || site.try(&.line), origin)
      @value = current
    end

    # Sample between animators as well, so multiple animators writing the
    # same target in one system don't appear as a single writer.
    def between_animators
      capture("Between animator samples", "Animation")
    end

    def animated(animator, library)
      return if @value == read_value
      source = if evaluator = animator.evaluator
                 layers = evaluator.evaluate.map do |layer|
                   samples = layer.from_samples.try { |group| group + layer.to_samples } || layer.to_samples
                   "#{layer.layer} · " + samples.map { |sample| driver(sample.clip, library) }.uniq!.join(" + ")
                 end
                 "#{animator.graph} / #{layers.join(" / ")}"
               else
                 driver(animator.clip, library)
               end
      capture(source, "Animation")
    end

    private def driver(ref, library)
      clip = library.clip?(ref) || return ref
      link = clip.links.find do |item|
        target, component, field = AnimationBinding.resolve_track_path(item.target) || next false
        next false if target.try(&.starts_with?('@')) && target != "@#{node}"
        component == @component && (field == @field || vector_field?(field))
      end
      return ref unless link
      "#{ref} · #{link.target} from #{([link.source] + link.inputs.values).uniq!.join(", ")}"
    end

    private def vector_field?(key)
      return false unless @component == Transform3D::TYPE
      case key
      when "position" then Transform3D::POSITION.includes?(@field)
      when "rotation" then Transform3D::ROTATION.includes?(@field)
      when "scale"    then Transform3D::SCALE.includes?(@field)
      else                 false
      end
    end
  end
end

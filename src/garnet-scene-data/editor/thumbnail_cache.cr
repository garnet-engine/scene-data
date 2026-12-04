require "garnet-graphics"
require "./jobs"

module Garnet::Editor
  # Asset thumbnails as textures, made on the job runner and shared by
  # every mode of an editor window (through `Context#thumbnails`), so the
  # Scenes project dock and the Assets mode never disagree.
  #
  # `#texture` answers at once: the texture when it is ready, nil while its
  # `Content::ThumbnailTask` runs as a background job (or when the asset's
  # importer makes none). Views compare `#revision` with what they last
  # showed and look again when it moves. Textures are kept by the task's
  # key, which changes with the source, its settings and its importer, so
  # an edited asset gets a new thumbnail; the oldest are dropped past
  # `#capacity`.
  class ThumbnailCache
    # What the cache knows about one thumbnail key.
    enum State
      # Never asked for.
      Unknown
      # A job is making it.
      Pending
      # Made: `#texture` has it, or it has none.
      Ready
    end

    # The job category thumbnails are made in. The editor treats these
    # jobs as routine: they stay out of the status bar and the console.
    CATEGORY = "thumbnail"

    # Advances whenever a thumbnail becomes ready.
    getter revision = 0_u64
    getter capacity : Int32
    @textures = {} of String => Graphics::Texture?
    @pending = Set(String).new

    def initialize(@jobs : JobRunner, *, @capacity : Int32 = 4096)
    end

    # The thumbnail of asset *reference* in *database*, or nil while it is
    # being made or when there is none.
    def texture(database : Content::AssetDatabase, reference : String) : Graphics::Texture?
      task = database.thumbnail_task(reference) || return
      key = task.key
      return @textures[key] if @textures.has_key?(key)
      request(task)
      nil
    end

    # Whether asset *reference*'s thumbnail is unknown, pending or ready.
    def state(database : Content::AssetDatabase, reference : String) : State
      task = database.thumbnail_task(reference) || return State::Ready
      return State::Ready if @textures.has_key?(task.key)
      @pending.includes?(task.key) ? State::Pending : State::Unknown
    end

    private def request(task : Content::ThumbnailTask) : Nil
      return unless @pending.add?(task.key)
      job = @jobs.submit("Thumbnail", category: CATEGORY) do |_progress|
        task.run.try { |bytes| Graphics::Thumbnail.decode(bytes) }
      end
      job.on_finish do |finished|
        @pending.delete(task.key)
        image = finished.as(TypedJob(Graphics::Image?)).result
        store(task.key, image.try { |decoded| Graphics::Texture.new(decoded) })
      end
    end

    private def store(key : String, texture : Graphics::Texture?) : Nil
      @textures.delete(@textures.first_key) if @textures.size >= @capacity
      @textures[key] = texture
      @revision &+= 1
    end
  end
end

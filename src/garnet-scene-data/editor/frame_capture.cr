module Garnet::Editor
  # Captures one frame of the running editor and then quits it, for smoke
  # tests of the real interactive path (a visible window and, on OpenGL, the
  # render thread). Configured from the same variables as game captures:
  #
  # - `GARNET_CAPTURE_FRAMES`: the frame to capture, counted from the first
  #   frame drawn;
  # - `GARNET_CAPTURE_DIR`: the directory the PNG goes to (default
  #   `garnet-captures`), as `editor-frame-NNNNN.png`.
  #
  # The editor requests a screenshot once *frames* frames are drawn, and
  # quits after it is written.
  class FrameCapture
    FRAMES_ENV = "GARNET_CAPTURE_FRAMES"
    DIR_ENV    = "GARNET_CAPTURE_DIR"
    # Directory used when `GARNET_CAPTURE_DIR` is unset.
    DEFAULT_DIR = "garnet-captures"

    getter frames : Int32
    getter dir : String
    getter drawn = 0
    @requested = false
    @saved : String?

    def initialize(@frames : Int32, @dir : String = DEFAULT_DIR)
      raise ArgumentError.new("#{FRAMES_ENV} must be positive, got #{@frames}") unless @frames > 0
    end

    # The capture *env* asks for, or `nil` when `GARNET_CAPTURE_FRAMES` is
    # unset, empty or not a positive integer.
    def self.from_env(env = ENV) : FrameCapture?
      frames = env[FRAMES_ENV]?.try(&.strip.to_i?)
      return unless frames && frames > 0
      new(frames, env[DIR_ENV]?.presence || DEFAULT_DIR)
    end

    # Where the captured frame is written.
    def path : String
      File.join(dir, "editor-frame-#{frames.to_s.rjust(5, '0')}.png")
    end

    # Even a static editor must render up to the requested frame. Once
    # queued, the screenshot callback keeps the render loop active.
    def needs_frame? : Bool
      !@requested && !done?
    end

    # Counts one drawn frame. Returns true exactly once, on the frame the
    # editor should request a screenshot of.
    def frame_drawn : Bool
      @drawn += 1
      return false if @requested || @drawn < frames
      @requested = true
    end

    # Writes the screenshot *png* to `#path`.
    def save(png : Bytes) : Nil
      Dir.mkdir_p(dir)
      File.write(path, png)
      @saved = path
    end

    # A screenshot callback that calls `#save`.
    def saver : Proc(Bytes, Nil)
      ->(png : Bytes) { save(png); nil }
    end

    # Whether the screenshot is written, so the editor can quit.
    def done? : Bool
      !@saved.nil?
    end
  end
end

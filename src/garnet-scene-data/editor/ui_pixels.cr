require "bit_array"
require "digest/sha256"
require "garnet-jobs/snapshot_cell"
require "./profiler_snapshots"

module Garnet::Editor
  # Only the drawing crosses to the renderer. Selection, zoom and the review
  # overlay are editor decorations and are never part of the captured image.
  class UIPixelCapture
    getter drawing : Graphics::Drawing
    getter width : Int32, height : Int32
    @result = SnapshotCell(Graphics::Image | String?).new(nil)

    def initialize(frame : UI::Frame)
      @drawing = frame.drawing
      @width, @height = frame.width.to_i, frame.height.to_i
    end

    def render(renderer)
      renderer.with_frame_targets do
        texture = renderer.render(@drawing, Graphics::RenderTarget.new(@width, @height), samples: 1)
        finish(renderer.readback(texture))
      end
    rescue error
      finish(error.message || "Preview readback failed")
    end

    def finish(value : Graphics::Image | String)
      @result.publish(value)
    end

    def result
      @result.load
    end

    def ready?
      !result.nil?
    end
  end

  class Workspace
    @ui_capture : UIPixelCapture?
    @capture_submitted = false

    def request_ui_capture(frame)
      if (job = @ui_capture) && !job.ready?
        raise ArgumentError.new("A preview capture is still in progress")
      end
      @capture_submitted = false
      @ui_capture = UIPixelCapture.new(frame)
    end

    def take_ui_capture
      return if @capture_submitted
      @capture_submitted = true
      @ui_capture
    end
  end

  class UIPixelDiff
    getter count = 0
    getter hits = {} of String => Int32
    getter overlay : Graphics::Texture?

    def initialize(saved : Graphics::Image, current : Graphics::Image, frame : UI::Frame, tolerance : Int32)
      unless saved.width == current.width && saved.height == current.height &&
             saved.color_space == current.color_space && saved.alpha_mode == current.alpha_mode
        raise ArgumentError.new("Pixel format or size changed")
      end
      width, height = current.width, current.height
      before, after = saved.bytes, current.bytes
      mask = Bytes.new(width * height * 4)
      height.times do |y|
        a = y * saved.row_stride
        b = y * current.row_stride
        next if before[a, width * 4] == after[b, width * 4]
        width.times do |x|
          next unless different?(before, a + x * 4, after, b + x * 4, tolerance)
          @count += 1
          offset = (y * width + x) * 4
          mask[offset] = 255_u8
          mask[offset + 1] = 46_u8
          mask[offset + 2] = 98_u8
          mask[offset + 3] = 205_u8
        end
      end
      return if @count.zero?
      @overlay = Graphics::Texture.new(Graphics::Image.new(width, height, mask))
      locate_changes(frame, width, height, mask)
    end

    private def different?(before, a, after, b, tolerance)
      4.times do |channel|
        return true if (before[a + channel].to_i - after[b + channel].to_i).abs > tolerance
      end
      false
    end

    # Group each pixel once by the frontmost visible named bounds covering
    # its center. This locates candidates even for a non-interactive image.
    private def locate_changes(frame, width, height, mask)
      claimed = BitArray.new(width * height)
      remaining = @count
      frame.elements.reverse_each do |_, id, _, rect|
        left = (rect.x - 0.5).ceil.to_i.clamp(0, width)
        right = (rect.x + rect.width - 0.5).ceil.to_i.clamp(0, width)
        top = (rect.y - 0.5).ceil.to_i.clamp(0, height)
        bottom = (rect.y + rect.height - 0.5).ceil.to_i.clamp(0, height)
        covered = 0
        (top...bottom).each do |y|
          (left...right).each do |x|
            index = y * width + x
            next if claimed[index] || mask[index * 4] == 0
            claimed[index] = true
            covered += 1
          end
        end
        @hits[id] = covered if covered > 0
        remaining -= covered
        break if remaining.zero?
      end
    end
  end

  class UIPixelReview
    private alias Raw = Profiler::RawFrameSnapshot
    getter frame : UI::Frame
    getter path : String
    getter diff : UIPixelDiff?
    getter error : String?
    getter? saved = false
    getter? pending = true
    property? overlay = true
    property? confirming = false
    getter tolerance = 0
    @reference : Graphics::Image?
    @current : Graphics::Image?
    @original : String?

    def initialize(@frame, @path, @capture : UIPixelCapture?, @create : Bool)
    end

    def ready?
      @capture.try(&.ready?) || false
    end

    def receive
      capture = @capture || return
      result = capture.result || return
      @capture = nil
      @pending = false
      raise ArgumentError.new(result) if result.is_a?(String)
      size = {capture.width, capture.height}
      raise ArgumentError.new("Unexpected preview size") unless size == {result.width, result.height}
      @current = result
      return save if @create
      @original = fingerprint
      @reference = Raw.read_image(@path, dimensions: size) || raise ArgumentError.new("Invalid pixel baseline")
      compare
    rescue error
      @error = error.message || "Pixel comparison failed"
    end

    def cycle_tolerance
      levels = {0, 2, 8, 16}
      @tolerance = levels[(levels.index(@tolerance) || 0) + 1]? || 0
      compare
    end

    private def compare
      reference = @reference || return
      current = @current || return
      @diff = UIPixelDiff.new(reference, current, @frame, @tolerance)
      @confirming = false
    end

    private def fingerprint
      Digest::SHA256.hexdigest(File.read(@path)) if File.exists?(@path)
    end

    def save
      current = @current || return
      raise ArgumentError.new("Pixel baseline changed on disk. Compare again.") if fingerprint != @original
      Dir.mkdir_p(File.dirname(@path))
      Editor.write_atomic(@path) { |io| Raw.write(io, current) }
      @saved = true
      @diff = @reference = @current = nil
    rescue error
      @error = error.message || "Cannot save pixel baseline"
      @diff = nil
    end
  end

  class UIBuilder
    @pixel_review : UIPixelReview?

    private def clear_pixel_review
      @pixel_review = nil
      @canvas.pixel_overlay = @comparison.pixel_overlay = nil
    end

    private def sync_pixel_review
      review = @pixel_review || return
      active = @baseline_other ? @comparison : @canvas
      if !@review || !@sections.includes?("Baselines") || @canvas.testing? || @motion_open || @flow_open ||
         !review.frame.same?(active.frame)
        clear_pixel_review
      elsif review.ready?
        @seen = nil
      end
    end

    private def start_pixel_review(frame, path, create)
      clear_pixel_review
      job = context.workspace.request_ui_capture(frame)
      @pixel_review = UIPixelReview.new(frame, path, job, create)
      @seen = nil
    rescue error
      problem(error)
    end

    private def pixel_controls(canvas, document_path)
      frame = canvas.frame || return
      path = document_path.rchop(".json") + Profiler::RawFrameSnapshot::EXT
      if (previous = @pixel_review) && (!previous.frame.same?(frame) || previous.path != path)
        clear_pixel_review
      end
      review = @pixel_review
      review.receive if review && review.ready?
      pixel_actions(review, frame, path)
      return unless review
      canvas.pixel_overlay = review.overlay? ? review.diff.try(&.overlay) : nil
      if message = review.error
        pixel_status(message, true)
      elsif review.saved?
        pixel_status("Pixel baseline saved")
      elsif diff = review.diff
        pixel_result(canvas, review, diff)
      end
    end

    private def pixel_actions(review, frame, path)
      line = H.row
      if review.try(&.pending?)
        line << H.text_label(context.font, "Capturing preview…", muted: true)
      elsif File.exists?(path)
        line << button("Compare pixels", "pixel-compare", false, :default) { start_pixel_review(frame, path, false) }
      else
        line << button("Save pixels", "pixel-save", false, :default) { start_pixel_review(frame, path, true) }
      end
      if review && review.diff
        line << button("Tolerance · #{review.tolerance}", "pixel-tolerance") { review.cycle_tolerance; @seen = nil }
      end
      panel << line
    end

    private def pixel_status(message, error = false)
      color = error ? Color.hex(0xf57c73) : H::MUTED
      group = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 6_f32, min_width: 0_f32, shrink: 0_f32)))
      group << U::BoxStyle.new(fill: H::INPUT_BG, left: U::Border.new(2_f32, color), radius: 3_f32)
      group << U::Semantics.new(:status, message, test_id: error ? "ui-pixel-error" : "ui-pixel-result")
      group << U::Widgets.label(U::Label.new(message, context.font, 12_f32, color))
      panel << group
    end

    private def pixel_result(canvas, review, diff)
      count = diff.count
      return pixel_status("Match · no pixels above tolerance") if count.zero?
      percent = (count * 100.0 / (review.frame.width * review.frame.height)).round(3)
      pixel_status("#{count} #{count == 1 ? "pixel" : "pixels"} changed · #{percent}%")
      line = H.row
      if review.confirming?
        line << button("Replace pixels", "pixel-confirm", false, :default) { review.save; @seen = nil }
        line << button("Cancel", "pixel-cancel") { review.confirming = false; @seen = nil }
      else
        line << button("Highlight", "pixel-overlay", review.overlay?) { review.overlay = !review.overlay?; @seen = nil }
        line << button("Update pixels", "pixel-update") { review.confirming = true; @seen = nil }
      end
      panel << line
      return if diff.hits.empty?
      heading(panel, "Most changed bounds")
      diff.hits.to_a.sort_by! { |_, hits| -hits }.first(5).each do |id, hits|
        row = H.icon_label_button(context.font, Icons::FIT_SEL, hits.to_s, variant: :quiet, height: 24_f32,
          icon_color: H::ACCENT, test_id: "ui-pixel-widget:#{id}") do
          select_node(id)
          canvas.selected = id
          canvas.frame_selection
        end
        row << H.flex_label(context.font, id, size: 12_f32)
        panel << row
      end
    end
  end
end

module Garnet::Editor
  # A stereo Float32 take keeps its last page resident. Completed pages go
  # to a private scratch file in 64 KiB writes on the editor's pump thread.
  # The native audio callback only consumes the device ring as usual.
  class TakeStorage
    PAGE = 8192
    @file : File?
    @pages = 0
    @tail = Slice(Float32).new(PAGE * 2)
    getter? closed = false

    def initialize(@directory : String = Dir.tempdir)
    end

    def writable_page(frame : Int32)
      if frame == (@pages + 1) * PAGE
        file = @file ||= File.tempfile("garnet-audio-", ".pcm", dir: @directory)
        file.write(@tail.to_unsafe_bytes)
        file.flush
        # Only recycle the tail after the whole page has reached the file.
        @pages += 1
      end
      @tail
    end

    def page(index : Int32, buffer : Slice(Float32))
      raise IO::Error.new("Take has been released") if @closed
      return @tail if index == @pages
      file = @file || raise IO::Error.new("Missing take data")
      bytes = buffer.to_unsafe_bytes
      file.read_at(index.to_i64 * bytes.size, bytes.size) { |io| io.read_fully(bytes) }
      buffer
    end

    def close
      return if @closed
      @closed = true
      @tail = Slice(Float32).empty
      if file = @file
        begin
          file.close
        ensure
          File.delete?(file.path)
        end
      end
    end

    # Preview, analysis and export have independent cursors. In particular,
    # a reverse preview can be in flight when the save job begins.
    class Reader
      @index = -1
      @buffer = Slice(Float32).new(PAGE * 2)
      @samples = Slice(Float32).empty

      def initialize(@storage : TakeStorage)
      end

      def frame(frame : Int32)
        index = frame // PAGE
        if @index != index
          @samples = @storage.page(index, @buffer)
          @index = index
        end
        offset = (frame % PAGE) * 2
        {@samples[offset], @samples[offset + 1]}
      end

      def release
        @index = -1
        @buffer = @samples = Slice(Float32).empty
      end
    end
  end
end

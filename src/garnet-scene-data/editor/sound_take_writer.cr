module Garnet::Editor
  # One owner thread per live recording, shared by all stems. A pending
  # page stays at the front until its write succeeds, so even a failed or
  # partial write leaves a complete stereo page available for recovery.
  class TakeWriter
    PAGES_PER_TRACK = 16
    private record Page, storage : TakeStorage, index : Int32, samples : Slice(Float32)
    @queue : Deque(Page)
    @free : Array(Slice(Float32))
    @lock = Thread::Mutex.new
    @wake = Thread::ConditionVariable.new
    @finishing = false
    @done = Atomic(Bool).new(false)
    @error : String?
    @thread : Garnet::OwnerThread?

    getter capacity : Int32
    getter high_water = 0

    def initialize(@capacity : Int32)
      @queue = Deque(Page).new(capacity)
      @free = Array.new(capacity) { Slice(Float32).new(TakeStorage::PAGE * 2) }
      @thread = Editor.owner_thread("garnet-take-writer") { run }
    end

    # Swap buffers, never wait for disk or recycle a page still in use.
    def exchange(storage, index, samples) : Slice(Float32)
      replacement = @lock.synchronize do
        if !@finishing && !@error && (buffer = @free.pop?)
          @queue << Page.new(storage, index, samples)
          @high_water = @queue.size if @queue.size > @high_water
          @wake.signal
          buffer
        end
      end
      replacement || raise IO::Error.new(error || "Temporary storage could not keep up")
    end

    def pending
      @lock.synchronize { done? ? 0 : @queue.size }
    end

    def error
      @lock.synchronize { @error }
    end

    def done?
      @done.get(:acquire)
    end

    def finish
      @lock.synchronize do
        @finishing = true
        @wake.signal
      end
    end

    def close
      return unless thread = @thread
      finish
      thread.join
      @thread = nil
    end

    def recovered_page(storage, index)
      raise IO::Error.new("Recording is still finishing") unless done?
      return unless @error
      @queue.find { |page| page.index == index && page.storage.same?(storage) }.try(&.samples)
    end

    private def next_page
      @lock.synchronize do
        while @queue.empty? && !@finishing
          @wake.wait(@lock)
        end
        @queue.first?
      end
    end

    private def run
      while page = next_page
        page.storage.write_page(page.samples)
        @lock.synchronize { @free << @queue.shift.samples }
      end
    rescue ex
      @lock.synchronize { @error = ex.message || "Could not store take" }
    ensure
      @lock.synchronize do
        @free.clear
        @done.set(true, :release)
      end
    end
  end
end

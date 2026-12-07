require "json"
require "file_utils"
require "./project"

module Garnet::Editor
  # Manages one active `garnet-component-loader` child process plus a pre-warmed
  # standby process for fast Tier 2 reloads without memory accumulation.
  #
  # Tier 1 reloads (new component types, added fields, changed annotations) run
  # in-place on the active `Crystal::Repl` (~10–20 ms in release builds).
  # Tier 2 reloads (removed/retyped fields, changed ivar defaults, changed enums/
  # helpers, deleted files) swap onto the pre-warmed standby process, terminate
  # the old process to reclaim 100% of its memory, and immediately pre-warm the
  # next standby process asynchronously on a background thread.
  class DynamicComponentClient
    record ErrorDiagnostic,
      path : String,
      line : Int32?,
      column : Int32?,
      message : String do
      def formatted : String
        loc = if l = line
                c = column
                c ? "#{path}:#{l}:#{c}" : "#{path}:#{l}"
              elsif !path.empty?
                path
              else
                ""
              end
        loc.empty? ? message : "#{loc}: #{message}"
      end
    end

    record Update,
      types : Array(Garnet::Reflect::TypeInfo),
      errors : Array(ErrorDiagnostic),
      tier : Int32,
      elapsed_ms : Float64,
      full_sync : Bool

    private class WorkerProcess
      getter process : Process
      getter boot_ms : Float64
      @closed = false

      def initialize(@process : Process, @boot_ms : Float64)
      end

      def alive? : Bool
        !@closed && !@process.terminated?
      end

      def rpc(payload : Hash(String, JSON::Any)) : JSON::Any?
        return nil unless alive?
        @process.input.puts(payload.to_json)
        @process.input.flush
        line = @process.output.gets
        return nil unless line
        JSON.parse(line)
      rescue IO::Error | JSON::ParseException
        nil
      end

      def close : Nil
        return if @closed
        @closed = true
        begin
          unless @process.terminated?
            @process.input.puts(%({"cmd":"quit"}))
            @process.input.flush
          end
        rescue IO::Error
        end
        begin
          @process.input.close
        rescue IO::Error
        end
        begin
          @process.output.close
        rescue IO::Error
        end
        unless @process.terminated?
          begin
            @process.terminate(graceful: false)
          rescue RuntimeError | IO::Error
          end
        end
        begin
          @process.wait
        rescue RuntimeError | IO::Error
        end
      end
    end

    getter loader_path : String
    getter crystal_path : String
    getter last_boot_ms : Float64 = 0.0

    @active : WorkerProcess? = nil
    @standby : WorkerProcess? = nil
    @standby_thread : Garnet::OwnerThread? = nil
    @standby_lock = Thread::Mutex.new
    @standby_warming = false
    @closed = Atomic(Bool).new(false)

    def initialize(@loader_path : String, @crystal_path : String)
    end

    # OS PID of the active loader child process, if running.
    def active_pid : Int64?
      @active.try { |w| w.alive? ? w.process.pid : nil }
    end

    def load_all(files : Array(String)) : Update
      t0 = Time.instant
      expanded = files.map { |f| File.expand_path(f) }.uniq.sort!
      if expanded.empty?
        reset_active
        return Update.new([] of Garnet::Reflect::TypeInfo, [] of ErrorDiagnostic, 2, 0.0, true)
      end

      worker = acquire_active
      resp = load_batch_on(worker, expanded)
      if resp.nil? || resp["event"]?.try(&.as_s?) == "need_fresh_repl"
        worker = swap_to_fresh_active
        resp = load_batch_on(worker, expanded)
      end

      if resp && resp["event"]?.try(&.as_s?) == "batch_error"
        return recover_partial_batch(expanded, resp, t0)
      end

      warm_standby_async
      parse_response(resp, default_tier: 2, elapsed_ms: (Time.instant - t0).total_milliseconds, full_sync: true)
    end

    def reload(path : String, all_files : Array(String)) : Update
      t0 = Time.instant
      expanded_path = File.expand_path(path)
      expanded_all = all_files.map { |f| File.expand_path(f) }.uniq.sort!

      unless File.file?(expanded_path)
        return remove(expanded_path, expanded_all.reject(&.==(expanded_path)))
      end

      existing = @active
      resp = if existing && existing.alive?
               existing.rpc({
                 "cmd"  => JSON::Any.new("reload"),
                 "path" => JSON::Any.new(expanded_path),
               })
             else
               existing.try &.close
               @active = nil
               nil
             end

      event = resp.try(&.["event"]?.try(&.as_s?))
      case event
      when "schemas"
        parse_response(resp, default_tier: 1, elapsed_ms: (Time.instant - t0).total_milliseconds, full_sync: true)
      when "error"
        err = parse_single_error(resp.not_nil!, expanded_path)
        Update.new([] of Garnet::Reflect::TypeInfo, [err], 1, (Time.instant - t0).total_milliseconds, false)
      else
        # Tier 2 (or crashed/uninitialized active worker): evaluate full set on a pre-warmed standby.
        candidate = take_or_spawn_worker
        cresp = load_batch_on(candidate, expanded_all)

        if cresp && cresp["event"]?.try(&.as_s?) == "batch_error"
          err = parse_single_error(cresp["error"], expanded_path)
          failed = cresp["failed_path"]?.try(&.as_s?) || err.path
          failed_is_edited = !failed.empty? && File.expand_path(failed) == expanded_path
          if failed_is_edited
            candidate.close
            warm_standby_async
            return Update.new([] of Garnet::Reflect::TypeInfo, [err], 2, (Time.instant - t0).total_milliseconds, false)
          end
          # Another sibling file is broken; still load the edited file + healthy siblings!
          old = @active
          @active = candidate
          old.try &.close
          return recover_partial_batch(expanded_all, cresp, t0)
        end

        update = parse_response(cresp, default_tier: 2, elapsed_ms: (Time.instant - t0).total_milliseconds, full_sync: true)
        # If the edited file itself failed to compile, preserve the previous
        # healthy active REPL and schemas while surfacing the diagnostics.
        if !update.errors.empty? && update.errors.any? { |e| !e.path.empty? && (File.expand_path(e.path) == expanded_path || e.path == "<extract>") }
          candidate.close
          warm_standby_async
          return Update.new([] of Garnet::Reflect::TypeInfo, update.errors, 2, update.elapsed_ms, false)
        end

        old = @active
        @active = candidate
        old.try &.close
        warm_standby_async
        update
      end
    end

    def remove(path : String, remaining_files : Array(String)) : Update
      t0 = Time.instant
      expanded_all = remaining_files.map { |f| File.expand_path(f) }.uniq.sort!
      if expanded_all.empty?
        reset_active
        warm_standby_async
        return Update.new([] of Garnet::Reflect::TypeInfo, [] of ErrorDiagnostic, 2, (Time.instant - t0).total_milliseconds, true)
      end

      candidate = take_or_spawn_worker
      resp = load_batch_on(candidate, expanded_all)
      if resp && resp["event"]?.try(&.as_s?) == "batch_error"
        old = @active
        @active = candidate
        old.try &.close
        return recover_partial_batch(expanded_all, resp, t0)
      end

      old = @active
      @active = candidate
      old.try &.close
      warm_standby_async
      parse_response(resp, default_tier: 2, elapsed_ms: (Time.instant - t0).total_milliseconds, full_sync: true)
    end

    def close : Nil
      return unless @closed.compare_and_set(false, true)
      @active.try &.close
      @active = nil

      thread = @standby_lock.synchronize { t = @standby_thread; @standby_thread = nil; t }
      thread.try &.join

      standby = @standby_lock.synchronize do
        s = @standby
        @standby = nil
        s
      end
      standby.try &.close
    end

    private def load_batch_on(worker : WorkerProcess, files : Array(String)) : JSON::Any?
      worker.rpc({
        "cmd"   => JSON::Any.new("load_all"),
        "files" => JSON::Any.new(files.map { |f| JSON::Any.new(f) }),
      })
    end

    # When a multi-file batch fails due to a compile error in one file, exclude
    # broken files iteratively on clean workers so every valid component file
    # still loads while preserving exact diagnostics for broken files.
    private def recover_partial_batch(files : Array(String), first_resp : JSON::Any, t0 : Time::Instant) : Update
      errors = [] of ErrorDiagnostic
      remaining = files.dup
      resp : JSON::Any? = first_resp

      while resp && resp["event"]?.try(&.as_s?) == "batch_error"
        err = parse_single_error(resp["error"], "")
        errors << err
        failed = resp["failed_path"]?.try(&.as_s?) || err.path
        expanded_failed = failed.empty? ? "" : File.expand_path(failed)
        removed_any = !expanded_failed.empty? && remaining.delete(expanded_failed) != nil
        break unless removed_any
        break if remaining.empty?

        worker = swap_to_fresh_active
        resp = load_batch_on(worker, remaining)
      end

      if remaining.empty?
        reset_active
        warm_standby_async
        return Update.new([] of Garnet::Reflect::TypeInfo, errors, 2, (Time.instant - t0).total_milliseconds, true)
      end

      warm_standby_async
      parsed = parse_response(resp, default_tier: 2, elapsed_ms: (Time.instant - t0).total_milliseconds, full_sync: true)
      Update.new(parsed.types, errors + parsed.errors, 2, (Time.instant - t0).total_milliseconds, true)
    end

    private def reset_active : Nil
      @active.try &.close
      @active = nil
    end

    private def acquire_active : WorkerProcess
      if existing = @active
        return existing if existing.alive?
        existing.close
        @active = nil
      end
      @active = take_or_spawn_worker
    end

    private def swap_to_fresh_active : WorkerProcess
      old = @active
      fresh = take_or_spawn_worker
      @active = fresh
      old.try &.close
      fresh
    end

    private def take_or_spawn_worker : WorkerProcess
      ready = @standby_lock.synchronize do
        s = @standby
        @standby = nil
        s
      end
      if ready && ready.alive?
        return ready
      end
      ready.try &.close
      spawn_worker
    end

    private def warm_standby_async : Nil
      return if @closed.get
      old_thread = nil.as(Garnet::OwnerThread?)
      should_spawn = @standby_lock.synchronize do
        if @standby || @standby_warming
          false
        else
          @standby_warming = true
          old_thread = @standby_thread
          @standby_thread = nil
          true
        end
      end
      return unless should_spawn
      old_thread.try &.join

      thread = Garnet::OwnerThread.new("garnet-component-standby") do
        begin
          worker = spawn_worker
          keep = @standby_lock.synchronize do
            @standby_warming = false
            if @closed.get || @standby
              false
            else
              @standby = worker
              true
            end
          end
          worker.close unless keep
        rescue
          @standby_lock.synchronize { @standby_warming = false }
        end
      end
      @standby_lock.synchronize { @standby_thread = thread }
    end

    private def spawn_worker : WorkerProcess
      proc = Process.new(
        @loader_path,
        env: {"CRYSTAL_PATH" => @crystal_path},
        input: Process::Redirect::Pipe,
        output: Process::Redirect::Pipe,
        error: Process::Redirect::Close,
      )
      line = proc.output.gets
      unless line
        proc.wait rescue nil
        raise IO::Error.new("garnet-component-loader exited before becoming ready")
      end
      msg = JSON.parse(line)
      boot_ms = msg["boot_ms"]?.try(&.as_f?) || 0.0
      @last_boot_ms = boot_ms
      WorkerProcess.new(proc, boot_ms)
    end

    private def parse_response(resp : JSON::Any?, *, default_tier : Int32, elapsed_ms : Float64, full_sync : Bool) : Update
      unless resp
        err = ErrorDiagnostic.new("", nil, nil, "Component loader stopped unexpectedly")
        return Update.new([] of Garnet::Reflect::TypeInfo, [err], default_tier, elapsed_ms, false)
      end

      event = resp["event"]?.try(&.as_s?)
      if event == "error"
        return Update.new([] of Garnet::Reflect::TypeInfo, [parse_single_error(resp, "")], default_tier, elapsed_ms, false)
      end

      tier = resp["tier"]?.try(&.as_i?) || default_tier
      reported_ms = resp["elapsed_ms"]?.try(&.as_f?) || elapsed_ms

      types = [] of Garnet::Reflect::TypeInfo
      if arr = resp["types"]?.try(&.as_a?)
        arr.each do |entry|
          begin
            types << Garnet::Reflect::TypeInfo.from_json_any(entry)
          rescue
          end
        end
      end

      errors = [] of ErrorDiagnostic
      if arr = resp["errors"]?.try(&.as_a?)
        arr.each do |entry|
          errors << parse_single_error(entry, "")
        end
      end

      Update.new(types, errors, tier, reported_ms, full_sync)
    end

    private def parse_single_error(node : JSON::Any, fallback_path : String) : ErrorDiagnostic
      ErrorDiagnostic.new(
        path: node["path"]?.try(&.as_s?) || fallback_path,
        line: node["line"]?.try(&.as_i?),
        column: node["column"]?.try(&.as_i?),
        message: node["message"]?.try(&.as_s?) || "Component loader error",
      )
    end
  end

  # Watches a project's component directories (`src/components`, `components`,
  # or configured `"components"` paths in `garnet.project.json`) on a background
  # thread using OS-native file watching (`Garnet::Content::NativeWatch`: FSEvents
  # on macOS, inotify on Linux, Win32 on Windows) with content hashing and fast
  # atomic-save coalescing, auto-compiles `garnet-component-loader` on first use
  # when needed, and queues parsed `Garnet::Reflect::TypeInfo` updates for the
  # editor UI thread to consume via `#poll`.
  class DynamicComponentWatcher
    IDLE_NATIVE_TICK       =  10.milliseconds
    ACTIVE_COALESCE_TICK   =   5.milliseconds
    FALLBACK_SCAN_INTERVAL = 500.milliseconds
    DEBOUNCE_SPAN          =  25.milliseconds
    EMPTY_FILE_DEBOUNCE    = 100.milliseconds

    private record FileStamp, mtime : Time, size : Int64, hash : UInt64

    # Optional hook invoked on the watcher thread whenever a schema update or
    # log message is enqueued, e.g. `-> { window.wake_events }` so an idle
    # editor window renders immediately without waiting for its event timeout.
    property on_wake : Proc(Nil)? = nil

    @project : Project
    @checkout_root : String?
    @loader_path : String?
    @crystal_path : String?
    @client : DynamicComponentClient? = nil
    @native_watches = {} of String => Content::NativeWatch
    @lock = Thread::Mutex.new
    @updates = Deque(DynamicComponentClient::Update).new
    @logs = Deque(Tuple(Bool, String)).new
    @stop = Atomic(Bool).new(false)
    @thread : Garnet::OwnerThread? = nil
    @known_stamps = {} of String => FileStamp
    @pending_changes = {} of String => {Time::Instant, Time::Span}
    @initial_loaded = false

    # Finds the Garnet monorepo checkout holding *project*, if any.
    def self.find_checkout_root(project : Project) : String?
      if env_root = ENV["GARNET_CHECKOUT"]?.presence
        return File.expand_path(env_root) if File.file?(File.join(env_root, "cli", "src", "component_loader.cr"))
      end
      if rel = project.definition.garnet
        cand = File.expand_path(rel, project.root)
        return cand if File.file?(File.join(cand, "cli", "src", "component_loader.cr"))
      end
      dir = project.root
      loop do
        return dir if File.file?(File.join(dir, "cli", "src", "component_loader.cr"))
        parent = File.dirname(dir)
        break if parent == dir
        dir = parent
      end
      nil
    end

    # Builds a pure-Crystal `CRYSTAL_PATH` for `garnet-component-loader` with
    # Crystal's stdlib FIRST (so shard files like `ecs/src/system.cr` never
    # shadow stdlib) followed by pure-Crystal Garnet shards and project `src/`.
    def self.build_crystal_path(project_root : String, checkout_root : String?) : String
      paths = [] of String

      stdlib_out = IO::Memory.new
      status = Process.run("crystal", ["env", "CRYSTAL_PATH"], output: stdlib_out, error: Process::Redirect::Close)
      if status.success?
        stdlib_out.to_s.strip.split(Process::PATH_DELIMITER).each do |entry|
          next if entry.empty? || entry == "lib"
          paths << entry if Dir.exists?(entry)
        end
      end

      if checkout = checkout_root
        %w[math color reflect jobs ecs].each do |shard|
          src = File.join(checkout, shard, "src")
          paths << src if Dir.exists?(src)
        end
        [
          File.join(checkout, "ecs", "lib", "bisect", "src"),
          File.join(checkout, "scene-data", "lib", "bisect", "src"),
        ].each do |bisect|
          if Dir.exists?(bisect)
            paths << bisect
            break
          end
        end
      end

      project_lib = File.join(project_root, "lib")
      if Dir.exists?(project_lib)
        %w[garnet-math garnet-color garnet-reflect garnet-jobs garnet-ecs bisect].each do |dep|
          src = File.join(project_lib, dep, "src")
          paths << src if Dir.exists?(src)
        end
      end

      project_src = File.join(project_root, "src")
      paths << project_src if Dir.exists?(project_src)

      paths.uniq.join(Process::PATH_DELIMITER)
    end

    # Locates an existing `garnet-component-loader` binary or compiles it once
    # (without `-Dpreview_mt`) into `<checkout>/.garnet/bin/garnet-component-loader`.
    def self.ensure_loader_binary(checkout_root : String?, *, release : Bool = true, &on_log : Bool, String ->) : String?
      if env_bin = ENV["GARNET_COMPONENT_LOADER"]?.presence
        return env_bin if File.file?(env_bin)
      end

      if checkout = checkout_root
        source = File.join(checkout, "cli", "src", "component_loader.cr")
        bin_name = {% if flag?(:win32) %} "garnet-component-loader.exe" {% else %} "garnet-component-loader" {% end %}
        target = File.join(checkout, ".garnet", "bin", bin_name)

        if File.file?(target) && File.file?(source) && File.info(target).modification_time >= File.info(source).modification_time
          return target
        end

        if File.file?(source)
          on_log.call(false, "Building dynamic component loader...")
          Dir.mkdir_p(File.dirname(target))
          staging = "#{target}.tmp.#{Process.pid}"
          args = ["build", source, "-o", staging, "--no-debug"]
          args << "--release" if release
          err_io = IO::Memory.new
          status = Process.run("crystal", args, output: Process::Redirect::Close, error: err_io)
          if status.success? && File.file?(staging)
            File.rename(staging, target)
            on_log.call(false, "Dynamic component loader built")
            return target
          else
            File.delete?(staging)
            first_err = err_io.to_s.lines.find { |l| l.includes?("Error:") } || err_io.to_s.strip
            on_log.call(true, "Failed to build dynamic component loader: #{first_err}")
            return nil
          end
        end
      end

      Process.find_executable("garnet-component-loader")
    end

    # Collects every `.cr` file under *roots* (files or directories), sorted.
    def self.discover_files(roots : Array(String)) : Array(String)
      files = [] of String
      roots.each do |root|
        if File.file?(root)
          files << File.expand_path(root) if root.ends_with?(".cr")
        elsif Dir.exists?(root)
          walk_cr(root, files)
        end
      end
      files.uniq.sort!
    end

    private def self.walk_cr(dir : String, files : Array(String)) : Nil
      Dir.each_child(dir) do |entry|
        next if entry.starts_with?('.')
        full = File.join(dir, entry)
        next if File.symlink?(full)
        if File.directory?(full)
          walk_cr(full, files)
        elsif File.file?(full) && entry.ends_with?(".cr")
          files << File.expand_path(full)
        end
      end
    rescue File::Error
    end

    # Fast 64-bit FNV-1a content digest for detecting same-second + same-size
    # edits (e.g. changing `max: 100` to `max: 200` within one mtime tick).
    protected def self.hash_file(path : String) : UInt64?
      h = 0xcbf29ce484222325_u64
      File.open(path, "rb") do |io|
        buf = uninitialized UInt8[4096]
        while (n = io.read(buf.to_slice)) > 0
          i = 0
          while i < n
            h = (h ^ buf[i].to_u64) &* 0x100000001b3_u64
            i += 1
          end
        end
      end
      h
    rescue File::Error
      nil
    end

    def initialize(@project : Project, *, @loader_path : String? = nil, @crystal_path : String? = nil, @release_build : Bool = true)
      @checkout_root = DynamicComponentWatcher.find_checkout_root(@project)
    end

    def start : Nil
      return if @thread
      @stop.set(false)
      @thread = Garnet::OwnerThread.new("garnet-dynamic-components") do
        run_loop
      end
    end

    # Drains any queued schema updates on the UI thread (non-blocking).
    def poll(& : DynamicComponentClient::Update ->) : Nil
      batch = @lock.synchronize do
        return if @updates.empty?
        items = [] of DynamicComponentClient::Update
        while item = @updates.shift?
          items << item
        end
        items
      end
      batch.each { |item| yield item }
    end

    # Drains any queued status/error log messages on the UI thread (non-blocking).
    def poll_logs(& : Bool, String ->) : Nil
      batch = @lock.synchronize do
        return if @logs.empty?
        items = [] of Tuple(Bool, String)
        while item = @logs.shift?
          items << item
        end
        items
      end
      batch.each { |is_err, msg| yield is_err, msg }
    end

    def close : Nil
      @stop.set(true)
      @thread.try &.join
      @thread = nil
      close_native_watches
      @client.try &.close
      @client = nil
    end

    private def push_log(is_error : Bool, message : String) : Nil
      @lock.synchronize { @logs << {is_error, message} }
      @on_wake.try &.call
    end

    private def push_update(update : DynamicComponentClient::Update) : Nil
      @lock.synchronize { @updates << update }
      @on_wake.try &.call
    end

    private def sync_native_watches : Bool
      roots = @project.definition.component_roots
      desired = Set(String).new
      roots.each do |root|
        dir = File.file?(root) ? File.dirname(root) : root
        desired << File.expand_path(dir) if Dir.exists?(dir)
      end

      # Close watches for removed roots
      @native_watches.keys.each do |dir|
        unless desired.includes?(dir)
          @native_watches.delete(dir).try &.close
        end
      end

      # Open watches for new roots
      desired.each do |dir|
        next if @native_watches.has_key?(dir)
        if watch = Content::NativeWatch.open(dir)
          @native_watches[dir] = watch
        end
      end

      !desired.empty? && desired.all? { |d| @native_watches[d]?.try(&.active?) || false }
    end

    private def native_changed? : Bool
      changed = false
      @native_watches.each_value do |watch|
        changed = true if watch.changed?
      end
      changed
    end

    private def close_native_watches : Nil
      @native_watches.each_value(&.close)
      @native_watches.clear
    end

    private def scan_stamps(*, force_hash : Bool = false) : Hash(String, FileStamp)
      roots = @project.definition.component_roots
      files = DynamicComponentWatcher.discover_files(roots)
      stamps = {} of String => FileStamp
      files.each do |path|
        info = File.info?(path)
        next unless info
        prev = @known_stamps[path]?
        hash = if !force_hash && prev && prev.mtime == info.modification_time && prev.size == info.size
                 prev.hash
               else
                 DynamicComponentWatcher.hash_file(path) || (prev ? prev.hash : 0_u64)
               end
        stamps[path] = FileStamp.new(info.modification_time, info.size, hash)
      end
      stamps
    end

    private def ensure_client : DynamicComponentClient?
      return @client if @client
      loader = @loader_path ||= DynamicComponentWatcher.ensure_loader_binary(@checkout_root, release: @release_build) do |is_err, msg|
        push_log(is_err, msg)
      end
      return nil unless loader
      cpath = @crystal_path ||= DynamicComponentWatcher.build_crystal_path(@project.root, @checkout_root)
      @client = DynamicComponentClient.new(loader, cpath)
    end

    private def run_loop : Nil
      last_full_scan = Time.instant - FALLBACK_SCAN_INTERVAL
      all_native = sync_native_watches

      until @stop.get
        now = Time.instant
        fs_event = native_changed?
        periodic_due = (now - last_full_scan) >= FALLBACK_SCAN_INTERVAL

        if !@initial_loaded
          if fs_event || periodic_due
            all_native = sync_native_watches
            last_full_scan = now
            current = scan_stamps(force_hash: true)
            if !current.empty?
              if client = ensure_client
                @known_stamps = current
                @initial_loaded = true
                @native_watches.each_value(&.refresh)
                update = client.load_all(current.keys.sort!)
                push_update(update)
              else
                @initial_loaded = true
              end
            end
          end
        else
          should_scan = fs_event || periodic_due || !@pending_changes.empty?
          if should_scan
            if periodic_due
              all_native = sync_native_watches
              last_full_scan = now
            end
            # Force content hashing when OS watcher reported a filesystem event
            # or on periodic fallback so same-second + same-size edits are never missed.
            current = scan_stamps(force_hash: fs_event || periodic_due)
            @native_watches.each_value(&.refresh) if fs_event

            # Detect added or content-modified files.
            current.each do |path, stamp|
              prev = @known_stamps[path]?
              if prev.nil? || prev.hash != stamp.hash || prev.size != stamp.size
                # If a previously non-empty file transiently became 0 bytes
                # (truncate-before-write save), wait slightly longer for the write.
                debounce = (prev && prev.size > 0 && stamp.size == 0) ? EMPTY_FILE_DEBOUNCE : DEBOUNCE_SPAN
                @known_stamps[path] = stamp
                @pending_changes[path] = {now, debounce}
              elsif prev.mtime != stamp.mtime
                # Metadata-only touch with identical content: update mtime without reloading.
                @known_stamps[path] = stamp
              end
            end

            # Detect removed files.
            removed = @known_stamps.keys.reject { |p| current.has_key?(p) }
            removed.each do |path|
              @known_stamps.delete(path)
              @pending_changes[path] = {now, DEBOUNCE_SPAN}
            end

            # Flush debounced changes whose coalesce window has elapsed.
            unless @pending_changes.empty?
              ready_paths = @pending_changes.select { |_, pair| (now - pair[0]) >= pair[1] }.keys.sort!
              unless ready_paths.empty?
                ready_paths.each { |p| @pending_changes.delete(p) }
                if client = ensure_client
                  all_files = @known_stamps.keys.sort!
                  if ready_paths.size == 1
                    changed = ready_paths.first
                    update = if current.has_key?(changed)
                               client.reload(changed, all_files)
                             else
                               client.remove(changed, all_files)
                             end
                    push_update(update)
                  else
                    update = client.load_all(all_files)
                    push_update(update)
                  end
                end
              end
            end
          end
        end

        tick = if !@pending_changes.empty?
                 ACTIVE_COALESCE_TICK
               elsif all_native
                 IDLE_NATIVE_TICK
               else
                 50.milliseconds
               end
        sleep tick
      end
    rescue ex
      push_log(true, "Dynamic component watcher stopped: #{ex.message}")
    ensure
      close_native_watches
      @client.try &.close
      @client = nil
    end
  end
end

require "json"
require "file_utils"
require "garnet-input/plugin"
require "./dynamic_component_watcher"

module Garnet::Editor
  # Manages one active `garnet-preview-runner` child process plus a pre-warmed
  # standby process for playable Editor Preview with live plugin hot-swapping.
  #
  # - Tier 1 plugin reload (method/system edits): detaches old plugin systems,
  #   re-evaluates the changed file in-place, and re-attaches without losing any
  #   live Preview world state.
  # - Tier 2 reload (new/removed plugins, ivar/struct changes, or component
  #   schema edits): snapshots all live entity state, swaps onto the pre-warmed
  #   standby process, restores live entities, and continues seamlessly.
  class DynamicPreviewClient
    record SystemInfo,
      name : String,
      phase : String,
      enabled : Bool,
      last_ms : Float64?

    record ReloadResult,
      tier : Int32,
      elapsed_ms : Float64,
      plugins : Array(String),
      systems : Array(SystemInfo),
      errors : Array(DynamicComponentClient::ErrorDiagnostic),
      applied : Bool = true

    private class WorkerProcess
      getter process : Process
      getter boot_ms : Float64
      @closed = false

      def initialize(@process : Process, @boot_ms : Float64)
      end

      def alive? : Bool
        !@closed && !@process.terminated?
      end

      def rpc_raw(line_json : String) : JSON::Any?
        return nil unless alive?
        @process.input.puts(line_json)
        @process.input.flush
        line = @process.output.gets
        return nil unless line
        JSON.parse(line)
      rescue IO::Error | JSON::ParseException
        nil
      end

      def rpc(payload : Hash(String, JSON::Any)) : JSON::Any?
        rpc_raw(payload.to_json)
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

    getter runner_path : String
    getter crystal_path : String
    getter last_boot_ms : Float64 = 0.0
    getter loaded_plugins = [] of String

    @active : WorkerProcess? = nil
    @standby : WorkerProcess? = nil
    @standby_thread : Garnet::OwnerThread? = nil
    @standby_lock = Mutex.new
    @standby_warming = false
    @closed = Atomic(Bool).new(false)

    def initialize(@runner_path : String, @crystal_path : String)
    end

    def active_pid : Int64?
      @active.try { |worker| worker.alive? ? worker.process.pid : nil }
    end

    def load_code(components : Array(String), plugins : Array(String)) : ReloadResult
      t0 = Time.instant
      comp_files = components.map { |path| File.expand_path(path) }.uniq!.sort!
      plug_files = plugins.map { |path| File.expand_path(path) }.uniq!.sort!
      if plug_files.empty?
        reset_active
        @loaded_plugins.clear
        return ReloadResult.new(2, 0.0, [] of String, [] of SystemInfo, [] of DynamicComponentClient::ErrorDiagnostic, true)
      end

      worker = acquire_active
      resp = load_batch_on(worker, comp_files, plug_files)
      snap_entities : JSON::Any? = nil
      if resp.nil? || resp["event"]?.try(&.as_s?) == "need_fresh_repl"
        snap_entities = resp.try(&.["snapshot"]?)
        worker = swap_to_fresh_active
        resp = load_batch_on(worker, comp_files, plug_files)
      end

      if resp && resp["event"]?.try(&.as_s?) == "batch_error"
        res = recover_partial_batch(comp_files, plug_files, resp, t0)
        restore_snapshot_if_present(snap_entities)
        return res
      end

      warm_standby_async
      res = parse_loaded(resp, tier: 2, elapsed_ms: (Time.instant - t0).total_milliseconds)
      @loaded_plugins = res.plugins if res.applied
      if snap = snap_entities
        start_res = start_session_any(snap)
        return ReloadResult.new(res.tier, (Time.instant - t0).total_milliseconds, start_res.plugins, start_res.systems, res.errors + start_res.errors, res.applied)
      end
      res
    end

    def start_session(entities_json : String) : ReloadResult
      t0 = Time.instant
      worker = acquire_active
      resp = worker.rpc_raw(%({"cmd":"start_session","entities":#{entities_json}}))
      parse_started(resp, (Time.instant - t0).total_milliseconds)
    end

    private def start_session_any(entities : JSON::Any) : ReloadResult
      start_session(entities.to_json)
    end

    def step(dt : Float32, input_json : String?, sync_json : String?, *, want_systems : Bool = false) : JSON::Any?
      worker = @active
      return nil unless worker && worker.alive?
      payload = String.build do |io|
        io << %({"cmd":"step","dt":) << dt.to_f64
        if inp = input_json
          io << %(,"input":) << inp
        end
        if syn = sync_json
          io << %(,"sync":) << syn
        end
        io << %(,"want_systems":true) if want_systems
        io << '}'
      end
      worker.rpc_raw(payload)
    end

    def reload_plugin(path : String, all_components : Array(String), all_plugins : Array(String)) : ReloadResult
      t0 = Time.instant
      expanded_path = File.expand_path(path)
      comp_files = all_components.map { |file| File.expand_path(file) }.uniq!.sort!
      plug_files = all_plugins.map { |file| File.expand_path(file) }.uniq!.sort!

      resp = request_tier1_reload(expanded_path)
      if resp
        case resp["event"]?.try(&.as_s?)
        when "reloaded"
          res = parse_reloaded(resp, (Time.instant - t0).total_milliseconds)
          @loaded_plugins = res.plugins unless res.plugins.empty?
          return res
        when "error"
          err = parse_single_error(resp, expanded_path)
          return ReloadResult.new(1, (Time.instant - t0).total_milliseconds, @loaded_plugins, [] of SystemInfo, [err], false)
        end
      end

      perform_tier2_reload(expanded_path, comp_files, plug_files, resp.try(&.["snapshot"]?), t0)
    end

    private def request_tier1_reload(expanded_path : String) : JSON::Any?
      existing = @active
      return nil unless existing && existing.alive?
      if File.file?(expanded_path)
        return existing.rpc({
          "cmd"  => JSON::Any.new("reload_plugin"),
          "path" => JSON::Any.new(expanded_path),
        })
      end
      snap = existing.rpc({"cmd" => JSON::Any.new("snapshot")})
      return nil unless snap && snap["running"]?.try(&.as_bool?) == true
      JSON::Any.new({"event" => JSON::Any.new("need_fresh_repl"), "snapshot" => snap["entities"]})
    end

    private def perform_tier2_reload(
      expanded_path : String,
      comp_files : Array(String),
      plug_files : Array(String),
      snap_entities : JSON::Any?,
      t0 : Time::Instant,
    ) : ReloadResult
      if plug_files.empty?
        reset_active
        @loaded_plugins.clear
        warm_standby_async
        return ReloadResult.new(2, (Time.instant - t0).total_milliseconds, [] of String, [] of SystemInfo, [] of DynamicComponentClient::ErrorDiagnostic, true)
      end

      candidate = take_or_spawn_worker
      cresp = load_batch_on(candidate, comp_files, plug_files)

      if cresp && cresp["event"]?.try(&.as_s?) == "batch_error"
        return handle_tier2_batch_error(candidate, expanded_path, comp_files, plug_files, cresp, snap_entities, t0)
      end

      loaded = parse_loaded(cresp, tier: 2, elapsed_ms: (Time.instant - t0).total_milliseconds)
      if loaded.errors.any? { |err| !err.path.empty? && File.expand_path(err.path) == expanded_path }
        candidate.close
        warm_standby_async
        return ReloadResult.new(2, loaded.elapsed_ms, @loaded_plugins, [] of SystemInfo, loaded.errors, false)
      end

      systems, start_errors = restore_candidate_session(candidate, snap_entities)
      old = @active
      @active = candidate
      old.try &.close
      @loaded_plugins = loaded.plugins
      warm_standby_async
      ReloadResult.new(2, (Time.instant - t0).total_milliseconds, loaded.plugins, systems, loaded.errors + start_errors, true)
    end

    private def restore_candidate_session(candidate : WorkerProcess, snap_entities : JSON::Any?) : Tuple(Array(SystemInfo), Array(DynamicComponentClient::ErrorDiagnostic))
      return {[] of SystemInfo, [] of DynamicComponentClient::ErrorDiagnostic} unless snap_entities
      sresp = candidate.rpc_raw(%({"cmd":"start_session","entities":#{snap_entities.to_json}}))
      sres = parse_started(sresp, 0.0)
      {sres.systems, sres.errors}
    end

    private def handle_tier2_batch_error(
      candidate : WorkerProcess,
      expanded_path : String,
      comp_files : Array(String),
      plug_files : Array(String),
      cresp : JSON::Any,
      snap_entities : JSON::Any?,
      t0 : Time::Instant,
    ) : ReloadResult
      err = parse_single_error(cresp["error"], expanded_path)
      failed = cresp["failed_path"]?.try(&.as_s?) || err.path
      if !failed.empty? && File.expand_path(failed) == expanded_path
        candidate.close
        warm_standby_async
        return ReloadResult.new(2, (Time.instant - t0).total_milliseconds, @loaded_plugins, [] of SystemInfo, [err], false)
      end
      old = @active
      @active = candidate
      old.try &.close
      res = recover_partial_batch(comp_files, plug_files, cresp, t0)
      if snap = snap_entities
        sres = start_session_any(snap)
        return ReloadResult.new(2, (Time.instant - t0).total_milliseconds, sres.plugins, sres.systems, res.errors + sres.errors, true)
      end
      res
    end

    def set_system(name : String, enabled : Bool) : {Bool, Array(SystemInfo)}
      worker = @active
      return {false, [] of SystemInfo} unless worker && worker.alive?
      resp = worker.rpc({
        "cmd"     => JSON::Any.new("set_system"),
        "name"    => JSON::Any.new(name),
        "enabled" => JSON::Any.new(enabled),
      })
      return {false, [] of SystemInfo} unless resp
      found = resp["found"]?.try(&.as_bool?) || false
      {found, parse_systems(resp["systems"]?)}
    end

    def stop_session : Nil
      if worker = @active
        if worker.alive?
          worker.rpc({"cmd" => JSON::Any.new("stop_session")})
        end
      end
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

    private def load_batch_on(worker : WorkerProcess, comps : Array(String), plugs : Array(String)) : JSON::Any?
      worker.rpc({
        "cmd"        => JSON::Any.new("load_code"),
        "components" => JSON::Any.new(comps.map { |path| JSON::Any.new(path) }),
        "plugins"    => JSON::Any.new(plugs.map { |path| JSON::Any.new(path) }),
      })
    end

    private def restore_snapshot_if_present(snap : JSON::Any?) : Nil
      return unless snap
      start_session_any(snap)
    end

    private def recover_partial_batch(comps : Array(String), plugs : Array(String), first_resp : JSON::Any, t0 : Time::Instant) : ReloadResult
      errors = [] of DynamicComponentClient::ErrorDiagnostic
      rem_comps = comps.dup
      rem_plugs = plugs.dup
      resp : JSON::Any? = first_resp

      while resp && resp["event"]?.try(&.as_s?) == "batch_error"
        err = parse_single_error(resp["error"], "")
        errors << err
        failed = resp["failed_path"]?.try(&.as_s?) || err.path
        expanded = failed.empty? ? "" : File.expand_path(failed)
        removed = !expanded.empty? && (rem_plugs.delete(expanded) != nil || rem_comps.delete(expanded) != nil)
        break unless removed
        break if rem_plugs.empty?

        worker = swap_to_fresh_active
        resp = load_batch_on(worker, rem_comps, rem_plugs)
      end

      if rem_plugs.empty?
        reset_active
        @loaded_plugins.clear
        warm_standby_async
        return ReloadResult.new(2, (Time.instant - t0).total_milliseconds, [] of String, [] of SystemInfo, errors, true)
      end

      warm_standby_async
      loaded = parse_loaded(resp, tier: 2, elapsed_ms: (Time.instant - t0).total_milliseconds)
      @loaded_plugins = loaded.plugins if loaded.applied
      ReloadResult.new(2, (Time.instant - t0).total_milliseconds, loaded.plugins, [] of SystemInfo, errors + loaded.errors, true)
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
      return ready if ready && ready.alive?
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

      thread = Garnet::OwnerThread.new("garnet-preview-standby") do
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
        @runner_path,
        env: {"CRYSTAL_PATH" => @crystal_path},
        input: Process::Redirect::Pipe,
        output: Process::Redirect::Pipe,
        error: Process::Redirect::Close,
      )
      line = proc.output.gets
      unless line
        proc.wait rescue nil
        raise IO::Error.new("garnet-preview-runner exited before becoming ready")
      end
      msg = JSON.parse(line)
      boot_ms = msg["boot_ms"]?.try(&.as_f?) || 0.0
      @last_boot_ms = boot_ms
      WorkerProcess.new(proc, boot_ms)
    end

    private def parse_loaded(resp : JSON::Any?, *, tier : Int32, elapsed_ms : Float64) : ReloadResult
      unless resp
        err = DynamicComponentClient::ErrorDiagnostic.new("", nil, nil, "Preview runner stopped unexpectedly")
        return ReloadResult.new(tier, elapsed_ms, [] of String, [] of SystemInfo, [err], false)
      end
      if resp["event"]?.try(&.as_s?) == "error"
        return ReloadResult.new(tier, elapsed_ms, [] of String, [] of SystemInfo, [parse_single_error(resp, "")], false)
      end
      plugins = resp["plugins"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      errors = parse_error_array(resp["errors"]?)
      reported_ms = resp["elapsed_ms"]?.try(&.as_f?) || elapsed_ms
      ReloadResult.new(tier, reported_ms, plugins, [] of SystemInfo, errors, true)
    end

    private def parse_reloaded(resp : JSON::Any, elapsed_ms : Float64) : ReloadResult
      tier = resp["tier"]?.try(&.as_i?) || 1
      reported_ms = resp["elapsed_ms"]?.try(&.as_f?) || elapsed_ms
      plugins = resp["plugins"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      systems = parse_systems(resp["systems"]?)
      errors = parse_error_array(resp["errors"]?)
      ReloadResult.new(tier, reported_ms, plugins, systems, errors, true)
    end

    private def parse_started(resp : JSON::Any?, elapsed_ms : Float64) : ReloadResult
      unless resp
        err = DynamicComponentClient::ErrorDiagnostic.new("", nil, nil, "Preview runner failed to start session")
        return ReloadResult.new(2, elapsed_ms, [] of String, [] of SystemInfo, [err], false)
      end
      if resp["event"]?.try(&.as_s?) == "error"
        return ReloadResult.new(2, elapsed_ms, [] of String, [] of SystemInfo, [parse_single_error(resp, "")], false)
      end
      plugins = resp["plugins"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      systems = parse_systems(resp["systems"]?)
      errors = [] of DynamicComponentClient::ErrorDiagnostic
      if arr = resp["errors"]?.try(&.as_a?)
        arr.each do |e|
          if s = e.as_s?
            errors << DynamicComponentClient::ErrorDiagnostic.new("", nil, nil, s)
          else
            errors << parse_single_error(e, "")
          end
        end
      end
      reported_ms = resp["elapsed_ms"]?.try(&.as_f?) || elapsed_ms
      ReloadResult.new(2, reported_ms, plugins, systems, errors, true)
    end

    private def parse_systems(node : JSON::Any?) : Array(SystemInfo)
      result = [] of SystemInfo
      return result unless node && (arr = node.as_a?)
      arr.each do |entry|
        next unless obj = entry.as_h?
        name = obj["name"]?.try(&.as_s?) || next
        next if name == "garnet.entity_updates"
        phase = obj["phase"]?.try(&.as_s?) || "update"
        enabled = obj["enabled"]?.try(&.as_bool?) != false
        last_ms = obj["last_ms"]?.try(&.as_f?)
        result << SystemInfo.new(name, phase, enabled, last_ms)
      end
      result
    end

    private def parse_error_array(node : JSON::Any?) : Array(DynamicComponentClient::ErrorDiagnostic)
      errors = [] of DynamicComponentClient::ErrorDiagnostic
      return errors unless node && (arr = node.as_a?)
      arr.each { |e| errors << parse_single_error(e, "") }
      errors
    end

    private def parse_single_error(node : JSON::Any, fallback_path : String) : DynamicComponentClient::ErrorDiagnostic
      DynamicComponentClient::ErrorDiagnostic.new(
        path: node["path"]?.try(&.as_s?) || fallback_path,
        line: node["line"]?.try(&.as_i?),
        column: node["column"]?.try(&.as_i?),
        message: node["message"]?.try(&.as_s?) || "Preview runner error",
      )
    end
  end

  # Coordinates watching a project's dynamic gameplay plugins (`src/plugins`,
  # `plugins`, or `"plugins"` in `garnet.project.json`), live hot-swapping them
  # into the running Editor Preview without restart, and synchronizing entities,
  # input, transforms, dynamic components, popups, and system timings between
  # the host Preview `Garnet::World` and `garnet-preview-runner`.
  class DynamicPreviewBridge
    alias X3D = {Float32, Float32, Float32, Float32, Float32, Float32, Float32, Float32, Float32, Float32}
    alias X2D = {Float32, Float32, Float32, Float32, Float32}

    IDLE_NATIVE_TICK       = 10.milliseconds
    ACTIVE_COALESCE_TICK   = 5.milliseconds
    FALLBACK_SCAN_INTERVAL = 500.milliseconds
    DEBOUNCE_SPAN          = 25.milliseconds
    EMPTY_FILE_DEBOUNCE    = 100.milliseconds

    private record FileStamp, mtime : Time, size : Int64, hash : UInt64

    property on_wake : Proc(Nil)? = nil

    @project : Project
    @checkout_root : String?
    @runner_path : String?
    @crystal_path : String?
    @client : DynamicPreviewClient? = nil
    @client_lock = Mutex.new
    @native_watches = {} of String => Content::NativeWatch
    @log_lock = Thread::Mutex.new
    @logs = Deque(Tuple(Bool, String)).new
    @stop = Atomic(Bool).new(false)
    @thread : Garnet::OwnerThread? = nil
    @known_plugin_stamps = {} of String => FileStamp
    @known_comp_stamps = {} of String => FileStamp
    @pending_changes = {} of String => {Time::Instant, Time::Span, Bool} # path => {at, debounce, is_plugin}
    @initial_loaded = false

    # Active Preview session state (owned by Preview world thread / synchronized with @client_lock)
    @session_active = Atomic(Bool).new(false)
    @host_world : Garnet::World? = nil
    @host_instance : SceneData::Instance? = nil
    @host_id_to_entity = {} of String => Garnet::Entity
    @last_host_x3d = {} of String => X3D
    @last_host_x2d = {} of String => X2D
    @last_host_vis = {} of String => Bool
    @last_host_dyn = {} of String => Hash(String, String)
    @systems = [] of DynamicPreviewClient::SystemInfo
    @systems_lock = Thread::Mutex.new
    @step_counter = 0_u64

    def self.build_crystal_path(project_root : String, checkout_root : String?) : String
      base = DynamicComponentWatcher.build_crystal_path(project_root, checkout_root)
      paths = base.split(Process::PATH_DELIMITER).reject(&.empty?)
      if checkout = checkout_root
        %w[input scene].each do |shard|
          src = File.join(checkout, shard, "src")
          paths << src if Dir.exists?(src)
        end
      end
      project_lib = File.join(project_root, "lib")
      if Dir.exists?(project_lib)
        %w[garnet-input garnet-scene].each do |dep|
          src = File.join(project_lib, dep, "src")
          paths << src if Dir.exists?(src)
        end
      end
      paths.uniq.join(Process::PATH_DELIMITER)
    end

    def self.ensure_runner_binary(checkout_root : String?, *, release : Bool = true, &on_log : Bool, String ->) : String?
      if env_bin = ENV["GARNET_PREVIEW_RUNNER"]?.presence
        return env_bin if File.file?(env_bin)
      end

      if checkout = checkout_root
        source = File.join(checkout, "cli", "src", "preview_runner.cr")
        bin_name = {% if flag?(:win32) %} "garnet-preview-runner.exe" {% else %} "garnet-preview-runner" {% end %}
        target = File.join(checkout, ".garnet", "bin", bin_name)

        if File.file?(target) && File.file?(source) && File.info(target).modification_time >= File.info(source).modification_time
          return target
        end

        if File.file?(source)
          on_log.call(false, "Building dynamic preview runtime...")
          Dir.mkdir_p(File.dirname(target))
          staging = "#{target}.tmp.#{Process.pid}"
          args = ["build", source, "-o", staging, "--no-debug"]
          args << "--release" if release
          err_io = IO::Memory.new
          status = Process.run("crystal", args, output: Process::Redirect::Close, error: err_io)
          if status.success? && File.file?(staging)
            File.rename(staging, target)
            on_log.call(false, "Dynamic preview runtime built")
            return target
          else
            File.delete?(staging)
            first_err = err_io.to_s.lines.find(&.includes?("Error:")) || err_io.to_s.strip
            on_log.call(true, "Failed to build dynamic preview runtime: #{first_err}")
            return nil
          end
        end
      end

      Process.find_executable("garnet-preview-runner")
    end

    def initialize(@project : Project, *, @runner_path : String? = nil, @crystal_path : String? = nil, @release_build : Bool = true)
      @checkout_root = DynamicComponentWatcher.find_checkout_root(@project)
    end

    def start : Nil
      return if @thread
      @stop.set(false)
      @thread = Garnet::OwnerThread.new("garnet-dynamic-preview") do
        run_loop
      end
    end

    def systems : Array(DynamicPreviewClient::SystemInfo)
      @systems_lock.synchronize { @systems.dup }
    end

    def has_plugins? : Bool
      !DynamicComponentWatcher.discover_files(@project.definition.plugin_roots).empty?
    end

    # Attaches the dynamic gameplay runtime to a freshly started Preview world.
    # No-op when the project has no dynamic plugin files.
    def attach_preview(world : Garnet::World, instance : SceneData::Instance) : Nil
      plug_files = DynamicComponentWatcher.discover_files(@project.definition.plugin_roots)
      return if plug_files.empty?

      comp_files = DynamicComponentWatcher.discover_files(@project.definition.component_roots)
      resolve_runner_and_cpath

      @client_lock.synchronize do
        client = ensure_client_unlocked
        return unless client

        if !@initial_loaded
          @known_plugin_stamps = scan_root_stamps(@project.definition.plugin_roots, @known_plugin_stamps, force_hash: true)
          @known_comp_stamps = scan_root_stamps(@project.definition.component_roots, @known_comp_stamps, force_hash: true)
          @initial_loaded = true
          lres = client.load_code(comp_files, plug_files)
          report_errors("Plugin load", lres.errors)
        end

        @host_world = world
        @host_instance = instance
        @host_id_to_entity.clear
        @last_host_x3d.clear
        @last_host_x2d.clear
        @last_host_vis.clear
        @last_host_dyn.clear
        @step_counter = 0_u64

        entities_json = serialize_initial_entities(instance)
        sres = client.start_session(entities_json)
        report_errors("Preview start", sres.errors)
        @systems_lock.synchronize { @systems = sres.systems }
        @session_active.set(true)
        unless sres.plugins.empty?
          push_log(false, "Preview dynamic plugins active (#{sres.elapsed_ms.round(1)} ms): #{sres.plugins.join(", ")}")
        end
      end

      world.schedule.add(:update, order: 25, name: "garnet.dynamic_plugins") do |preview_world, delta|
        step_preview(preview_world, delta)
      end
    end

    def detach_preview : Nil
      return unless @session_active.get
      @client_lock.synchronize do
        return unless @session_active.get
        @session_active.set(false)
        @client.try &.stop_session
        @host_world = nil
        @host_instance = nil
        @host_id_to_entity.clear
        @last_host_x3d.clear
        @last_host_x2d.clear
        @last_host_vis.clear
        @last_host_dyn.clear
      end
      @systems_lock.synchronize { @systems.clear }
    end

    def set_system(name : String, enabled : Bool) : Bool
      return false unless @session_active.get
      found, updated = @client_lock.synchronize do
        client = @client
        next {false, [] of DynamicPreviewClient::SystemInfo} unless client && @session_active.get
        client.set_system(name, enabled)
      end
      if found
        @systems_lock.synchronize { @systems = updated }
      end
      found
    end

    def poll_logs(& : Bool, String ->) : Nil
      batch = @log_lock.synchronize do
        return if @logs.empty?
        items = [] of Tuple(Bool, String)
        while item = @logs.shift?
          items << item
        end
        items
      end
      batch.each { |is_err, msg| yield is_err, msg }
    end

    def request_stop : Nil
      @stop.set(true)
    end

    def close : Nil
      @stop.set(true)
      @thread.try &.join
      @thread = nil
      close_native_watches
      @client_lock.synchronize do
        @session_active.set(false)
        @client.try &.close
        @client = nil
      end
    end

    private def step_preview(world : Garnet::World, dt : Float32) : Nil
      return unless @session_active.get
      @step_counter &+= 1
      want_systems = (@step_counter == 1_u64) || (@step_counter % 15_u64 == 0_u64)

      input_json = serialize_input_snapshot(world)
      sync_json = serialize_host_delta(world)

      resp = @client_lock.synchronize do
        client = @client
        next nil unless client && @session_active.get
        client.step(dt, input_json, sync_json, want_systems: want_systems)
      end
      return unless resp

      if resp["event"]?.try(&.as_s?) == "error"
        msg = resp["message"]?.try(&.as_s?) || "Dynamic preview step failed"
        push_log(true, "Preview plugin error: #{msg}")
        return
      end

      apply_step_response(world, resp)
    end

    private def serialize_initial_entities(instance : SceneData::Instance) : String
      entries = collect_initial_entities(instance)
      JSON.build do |j|
        j.array do
          entries.each { |(id, ent)| write_initial_entity(j, instance, id, ent) }
        end
      end
    end

    private def collect_initial_entities(instance : SceneData::Instance) : Array(Tuple(String, Garnet::Entity))
      queue = [instance.root]
      entries = [] of Tuple(String, Garnet::Entity)
      while ent = queue.shift?
        next if ent.dead?
        id = instance.node_id?(ent) || "host_#{ent.object_id}"
        @host_id_to_entity[id] = ent
        entries << {id, ent}
        ent.children.each { |child| queue << child }
      end
      entries
    end

    private def write_initial_entity(j : JSON::Builder, instance : SceneData::Instance, id : String, ent : Garnet::Entity) : Nil
      j.object do
        j.field("id", id)
        if nm = ent[Garnet::Name]?
          j.field("name", nm.value)
        end
        if (parent = ent.parent) && (pid = instance.node_id?(parent))
          j.field("parent", pid)
        end
        write_initial_entity_components(j, id, ent)
      end
    end

    private def write_initial_entity_components(j : JSON::Builder, id : String, ent : Garnet::Entity) : Nil
      if xf = ent[Garnet::Scene::Components::Transform3D]?
        p = pack_x3d(xf)
        @last_host_x3d[id] = p
        j.field("x3d", [p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], p[8], p[9]])
      end
      if xf2 = ent[Garnet::Scene::Components::Transform]?
        p2 = pack_x2d(xf2)
        @last_host_x2d[id] = p2
        j.field("x2d", [p2[0], p2[1], p2[2], p2[3], p2[4]])
      end
      if vis = ent[Garnet::Scene::Components::Visibility]?
        @last_host_vis[id] = vis.visible?
        j.field("vis", vis.visible?)
      end
      write_initial_dynamic_components(j, id, ent)
    end

    private def write_initial_dynamic_components(j : JSON::Builder, id : String, ent : Garnet::Entity) : Nil
      dyn = ent[SceneData::DynamicComponents]?
      return if dyn.nil? || dyn.empty?
      cache = {} of String => String
      j.field("dyn") do
        j.object do
          dyn.entries.each do |cid, vals|
            raw = vals.to_json
            cache[cid] = raw
            j.field(cid) { j.raw(raw) }
          end
        end
      end
      @last_host_dyn[id] = cache
    end

    private def serialize_input_snapshot(world : Garnet::World) : String?
      devices = world.resource?(Garnet::Input::Devices)
      return nil unless devices
      kb = devices.keyboard
      mouse = devices.mouse

      held_k, press_k, rel_k = collect_keyboard_state(world, kb)
      held_b, press_b, rel_b = collect_mouse_buttons(mouse)
      txt = devices.text
      mods = kb.modifiers.value.to_i32

      return nil if input_idle?(held_k, press_k, rel_k, held_b, press_b, rel_b, mouse, txt, mods)

      JSON.build do |j|
        j.object do
          write_input_keys(j, held_k, press_k, rel_k, mods)
          write_input_mouse(j, mouse, held_b, press_b, rel_b)
          j.field("txt", txt) unless txt.empty?
          j.field("foc", devices.focused?)
        end
      end
    end

    private def collect_keyboard_state(world : Garnet::World, kb : Garnet::Input::Keyboard) : Tuple(Array(Int32), Array(Int32), Array(Int32))
      held_k = [] of Int32
      kb.each_held { |k| held_k << k.value }
      press_k = [] of Int32
      rel_k = [] of Int32
      world.events(Garnet::Input::KeyEvent) do |event|
        if event.transition.press?
          press_k << event.key.value
        elsif event.transition.release?
          rel_k << event.key.value
        end
      end
      {held_k, press_k, rel_k}
    end

    private def collect_mouse_buttons(mouse : Garnet::Input::Mouse) : Tuple(Array(Int32), Array(Int32), Array(Int32))
      held_b = [] of Int32
      press_b = [] of Int32
      rel_b = [] of Int32
      Garnet::Input::MouseButton.each do |btn|
        held_b << btn.value if mouse.held?(btn)
        press_b << btn.value if mouse.pressed?(btn)
        rel_b << btn.value if mouse.released?(btn)
      end
      {held_b, press_b, rel_b}
    end

    private def input_idle?(
      held_k : Array(Int32), press_k : Array(Int32), rel_k : Array(Int32),
      held_b : Array(Int32), press_b : Array(Int32), rel_b : Array(Int32),
      mouse : Garnet::Input::Mouse, txt : String, mods : Int32,
    ) : Bool
      keys_idle?(held_k, press_k, rel_k, txt, mods) && mouse_idle?(held_b, press_b, rel_b, mouse)
    end

    private def keys_idle?(held_k : Array(Int32), press_k : Array(Int32), rel_k : Array(Int32), txt : String, mods : Int32) : Bool
      held_k.empty? && press_k.empty? && rel_k.empty? && mods == 0 && txt.empty?
    end

    private def mouse_idle?(held_b : Array(Int32), press_b : Array(Int32), rel_b : Array(Int32), mouse : Garnet::Input::Mouse) : Bool
      held_b.empty? && press_b.empty? && rel_b.empty? &&
        mouse.dx == 0_f32 && mouse.dy == 0_f32 &&
        mouse.wheel_x == 0_f32 && mouse.wheel_y == 0_f32
    end

    private def write_input_keys(j : JSON::Builder, held_k : Array(Int32), press_k : Array(Int32), rel_k : Array(Int32), mods : Int32) : Nil
      j.field("hk", held_k) unless held_k.empty?
      j.field("pk", press_k) unless press_k.empty?
      j.field("rk", rel_k) unless rel_k.empty?
      j.field("mod", mods) unless mods == 0
    end

    private def write_input_mouse(j : JSON::Builder, mouse : Garnet::Input::Mouse, held_b : Array(Int32), press_b : Array(Int32), rel_b : Array(Int32)) : Nil
      j.field("mx", mouse.x)
      j.field("my", mouse.y)
      j.field("dx", mouse.dx) unless mouse.dx == 0_f32
      j.field("dy", mouse.dy) unless mouse.dy == 0_f32
      j.field("wx", mouse.wheel_x) unless mouse.wheel_x == 0_f32
      j.field("wy", mouse.wheel_y) unless mouse.wheel_y == 0_f32
      j.field("hb", held_b) unless held_b.empty?
      j.field("pb", press_b) unless press_b.empty?
      j.field("rb", rel_b) unless rel_b.empty?
    end

    private def serialize_host_delta(world : Garnet::World) : String?
      discover_new_host_nodes
      changed = false
      result = JSON.build do |j|
        j.array do
          @host_id_to_entity.keys.each do |id|
            changed = true if write_host_entity_delta(j, id, @host_id_to_entity[id])
          end
        end
      end
      changed ? result : nil
    end

    private def discover_new_host_nodes : Nil
      inst = @host_instance
      return if inst.nil? || inst.root.dead?
      queue = [inst.root]
      while ent = queue.shift?
        next if ent.dead?
        if nid = inst.node_id?(ent)
          @host_id_to_entity[nid] ||= ent
        end
        ent.children.each { |child| queue << child }
      end
    end

    private def write_host_entity_delta(j : JSON::Builder, id : String, ent : Garnet::Entity) : Bool
      if ent.dead?
        drop_host_entity_cache(id)
        j.object do
          j.field("id", id)
          j.field("removed", true)
        end
        return true
      end

      x3d_ch = diff_host_x3d(id, ent)
      x2d_ch = diff_host_x2d(id, ent)
      vis_ch = diff_host_vis(id, ent)
      dyn_ch = diff_host_dyn(id, ent)
      return false if x3d_ch.nil? && x2d_ch.nil? && vis_ch.nil? && dyn_ch.nil?

      write_host_entity_delta_json(j, id, x3d_ch, x2d_ch, vis_ch, dyn_ch)
      true
    end

    private def drop_host_entity_cache(id : String) : Nil
      @host_id_to_entity.delete(id)
      @last_host_x3d.delete(id)
      @last_host_x2d.delete(id)
      @last_host_vis.delete(id)
      @last_host_dyn.delete(id)
    end

    private def diff_host_x3d(id : String, ent : Garnet::Entity) : X3D?
      xf = ent[Garnet::Scene::Components::Transform3D]? || return nil
      packed = pack_x3d(xf)
      return nil if @last_host_x3d[id]? == packed
      @last_host_x3d[id] = packed
      packed
    end

    private def diff_host_x2d(id : String, ent : Garnet::Entity) : X2D?
      xf2 = ent[Garnet::Scene::Components::Transform]? || return nil
      packed = pack_x2d(xf2)
      return nil if @last_host_x2d[id]? == packed
      @last_host_x2d[id] = packed
      packed
    end

    private def diff_host_vis(id : String, ent : Garnet::Entity) : Bool?
      vis = ent[Garnet::Scene::Components::Visibility]? || return nil
      return nil if @last_host_vis[id]? == vis.visible?
      @last_host_vis[id] = vis.visible?
      vis.visible?
    end

    private def diff_host_dyn(id : String, ent : Garnet::Entity) : Hash(String, String?)?
      dyn_ch : Hash(String, String?)? = nil
      prev_dyn = @last_host_dyn[id]?
      cur_dyn = ent[SceneData::DynamicComponents]?
      if cur_dyn
        cur_dyn.entries.each do |cid, vals|
          raw = vals.to_json
          if prev_dyn.try(&.[cid]?) != raw
            (@last_host_dyn[id] ||= {} of String => String)[cid] = raw
            (dyn_ch ||= {} of String => String?)[cid] = raw
          end
        end
      end
      if prev_dyn
        prev_dyn.keys.each do |cid|
          unless cur_dyn && cur_dyn.has?(cid)
            prev_dyn.delete(cid)
            (dyn_ch ||= {} of String => String?)[cid] = nil
          end
        end
      end
      dyn_ch
    end

    private def write_host_entity_delta_json(
      j : JSON::Builder,
      id : String,
      x3d_ch : X3D?,
      x2d_ch : X2D?,
      vis_ch : Bool?,
      dyn_ch : Hash(String, String?)?,
    ) : Nil
      j.object do
        j.field("id", id)
        if p = x3d_ch
          j.field("x3d", [p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], p[8], p[9]])
        end
        if p2 = x2d_ch
          j.field("x2d", [p2[0], p2[1], p2[2], p2[3], p2[4]])
        end
        j.field("vis", vis_ch) unless vis_ch.nil?
        if dc = dyn_ch
          j.field("dyn") do
            j.object do
              dc.each do |cid, raw|
                raw ? j.field(cid) { j.raw(raw) } : j.field(cid, nil)
              end
            end
          end
        end
      end
    end

    private def apply_step_response(world : Garnet::World, resp : JSON::Any) : Nil
      apply_step_errors(resp["errors"]?)
      apply_step_spawns(world, resp["spawns"]?)
      apply_step_kills(resp["kills"]?)
      apply_step_updates(resp["updates"]?)
      apply_step_popups(resp["popups"]?)
      apply_step_systems(resp["systems"]?)
      world.exit if resp["exited"]?.try(&.as_bool?) == true
    end

    private def apply_step_errors(node : JSON::Any?) : Nil
      return unless arr = node.try(&.as_a?)
      arr.each { |err| push_log(true, err.as_s? || err.to_json) }
    end

    private def apply_step_spawns(world : Garnet::World, node : JSON::Any?) : Nil
      return unless arr = node.try(&.as_a?)
      arr.each do |entry|
        obj = entry.as_h? || next
        id = obj["id"]?.try(&.as_s?) || next
        ent = world.spawn
        attach_spawned_parent(ent, obj["parent"]?.try(&.as_s?))
        @host_id_to_entity[id] = ent
        apply_host_entity_fields(ent, id, obj)
      end
    end

    private def attach_spawned_parent(ent : Garnet::Entity, parent_id : String?) : Nil
      if parent_id && (parent = @host_id_to_entity[parent_id]?) && !parent.dead?
        parent << ent
      elsif (inst = @host_instance) && !inst.root.dead?
        inst.root << ent
      end
    end

    private def apply_step_kills(node : JSON::Any?) : Nil
      return unless arr = node.try(&.as_a?)
      arr.each do |entry|
        id = entry.as_s? || next
        if ent = @host_id_to_entity.delete(id)
          ent.kill! unless ent.dead?
        end
        drop_host_entity_cache(id)
      end
    end

    private def apply_step_updates(node : JSON::Any?) : Nil
      return unless arr = node.try(&.as_a?)
      arr.each do |entry|
        obj = entry.as_h? || next
        id = obj["id"]?.try(&.as_s?) || next
        ent = @host_id_to_entity[id]? || next
        next if ent.dead?
        apply_host_entity_fields(ent, id, obj)
      end
    end

    private def apply_step_popups(node : JSON::Any?) : Nil
      return unless arr = node.try(&.as_a?)
      arr.each do |entry|
        obj = entry.as_h? || next
        id = obj["id"]?.try(&.as_s?) || next
        ent = @host_id_to_entity[id]? || next
        next if ent.dead?
        ent << build_host_popup(obj)
      end
    end

    private def build_host_popup(obj : Hash(String, JSON::Any)) : Garnet::Scene::Components::FloatingPopup
      text = obj["text"]?.try(&.as_s?) || ""
      col_a = obj["color"]?.try(&.as_a?)
      color = if col_a && col_a.size >= 4
                Garnet::Color.new(col_a[0].as_f.to_f32, col_a[1].as_f.to_f32, col_a[2].as_f.to_f32, col_a[3].as_f.to_f32)
              else
                Garnet::Color::WHITE
              end
      lifetime = (obj["lifetime"]?.try(&.as_f?) || 1.2).to_f32
      rise = (obj["rise_speed"]?.try(&.as_f?) || 1.4).to_f32
      off_a = obj["offset"]?.try(&.as_a?)
      offset = if off_a && off_a.size >= 3
                 Garnet::Math::Vec3.new(off_a[0].as_f.to_f32, off_a[1].as_f.to_f32, off_a[2].as_f.to_f32)
               else
                 Garnet::Math::Vec3.new(0_f32, 1.8_f32, 0_f32)
               end
      Garnet::Scene::Components::FloatingPopup.new(text: text, color: color, lifetime: lifetime, rise_speed: rise, offset: offset)
    end

    private def apply_step_systems(node : JSON::Any?) : Nil
      return unless node
      parsed = [] of DynamicPreviewClient::SystemInfo
      if arr = node.as_a?
        arr.each do |entry|
          next unless obj = entry.as_h?
          name = obj["name"]?.try(&.as_s?) || next
          next if name == "garnet.entity_updates"
          phase = obj["phase"]?.try(&.as_s?) || "update"
          enabled = obj["enabled"]?.try(&.as_bool?) != false
          last_ms = obj["last_ms"]?.try(&.as_f?)
          parsed << DynamicPreviewClient::SystemInfo.new(name, phase, enabled, last_ms)
        end
      end
      @systems_lock.synchronize { @systems = parsed }
    end

    private def apply_host_entity_fields(ent : Garnet::Entity, id : String, obj : Hash(String, JSON::Any)) : Nil
      if name = obj["name"]?.try(&.as_s?)
        ent << Garnet::Name.new(name) unless name.empty?
      end
      apply_host_x3d(ent, id, obj["x3d"]?.try(&.as_a?))
      apply_host_x2d(ent, id, obj["x2d"]?.try(&.as_a?))
      if !(vis = obj["vis"]?.try(&.as_bool?)).nil?
        ent << Garnet::Scene::Components::Visibility.new(vis)
        @last_host_vis[id] = vis
      end
      apply_host_dyn(ent, id, obj["dyn"]?.try(&.as_h?))
    end

    private def apply_host_x3d(ent : Garnet::Entity, id : String, arr : Array(JSON::Any)?) : Nil
      return unless arr && arr.size >= 10
      xf = Garnet::Scene::Components::Transform3D.new(
        position: Garnet::Math::Vec3.new(arr[0].as_f.to_f32, arr[1].as_f.to_f32, arr[2].as_f.to_f32),
        rotation: Garnet::Math::Quaternion.new(arr[3].as_f.to_f32, arr[4].as_f.to_f32, arr[5].as_f.to_f32, arr[6].as_f.to_f32),
        scale: Garnet::Math::Vec3.new(arr[7].as_f.to_f32, arr[8].as_f.to_f32, arr[9].as_f.to_f32),
      )
      ent << xf
      @last_host_x3d[id] = pack_x3d(xf)
    end

    private def apply_host_x2d(ent : Garnet::Entity, id : String, arr : Array(JSON::Any)?) : Nil
      return unless arr && arr.size >= 5
      xf2 = Garnet::Scene::Components::Transform.new(
        arr[0].as_f.to_f32, arr[1].as_f.to_f32, arr[2].as_f.to_f32, arr[3].as_f.to_f32, arr[4].as_f.to_f32
      )
      ent << xf2
      @last_host_x2d[id] = pack_x2d(xf2)
    end

    private def apply_host_dyn(ent : Garnet::Entity, id : String, dyn : Hash(String, JSON::Any)?) : Nil
      return unless dyn
      current = ent[SceneData::DynamicComponents]? || SceneData::DynamicComponents.new
      cache = (@last_host_dyn[id] ||= {} of String => String)
      dyn.each do |cid, val|
        if val.raw.nil?
          current = current.without_entry(cid)
          cache.delete(cid)
        elsif hash = val.as_h?
          current = current.with_entry(cid, hash)
          cache[cid] = hash.to_json
        end
      end
      current.empty? ? ent.delete(SceneData::DynamicComponents) : (ent << current)
    end

    private def pack_x3d(xf : Garnet::Scene::Components::Transform3D) : X3D
      {xf.position.x, xf.position.y, xf.position.z,
       xf.rotation.x, xf.rotation.y, xf.rotation.z, xf.rotation.w,
       xf.scale.x, xf.scale.y, xf.scale.z}
    end

    private def pack_x2d(xf : Garnet::Scene::Components::Transform) : X2D
      {xf.x, xf.y, xf.angle, xf.scale_x, xf.scale_y}
    end

    private def push_log(is_error : Bool, message : String) : Nil
      @log_lock.synchronize { @logs << {is_error, message} }
      @on_wake.try &.call
    end

    private def report_errors(context : String, errors : Array(DynamicComponentClient::ErrorDiagnostic)) : Nil
      errors.each do |err|
        push_log(true, "#{context} error: #{err.formatted}")
      end
    end

    private def resolve_runner_and_cpath : Nil
      @runner_path ||= DynamicPreviewBridge.ensure_runner_binary(@checkout_root, release: @release_build) do |is_err, msg|
        push_log(is_err, msg)
      end
      @crystal_path ||= DynamicPreviewBridge.build_crystal_path(@project.root, @checkout_root)
    end

    private def ensure_client_unlocked : DynamicPreviewClient?
      return @client if @client
      runner = @runner_path
      cpath = @crystal_path
      return nil unless runner && cpath
      @client = DynamicPreviewClient.new(runner, cpath)
    end

    private def sync_native_watches : Bool
      roots = @project.definition.plugin_roots + @project.definition.component_roots
      desired = Set(String).new
      roots.each do |root|
        dir = File.file?(root) ? File.dirname(root) : root
        desired << File.expand_path(dir) if Dir.exists?(dir)
      end

      @native_watches.keys.each do |dir|
        unless desired.includes?(dir)
          @native_watches.delete(dir).try &.close
        end
      end
      desired.each do |dir|
        next if @native_watches.has_key?(dir)
        if watch = Content::NativeWatch.open(dir)
          @native_watches[dir] = watch
        end
      end

      !desired.empty? && desired.all? { |dir| @native_watches[dir]?.try(&.active?) || false }
    end

    private def native_changed? : Bool
      changed = false
      @native_watches.each_value { |watch| changed = true if watch.changed? }
      changed
    end

    private def close_native_watches : Nil
      @native_watches.each_value(&.close)
      @native_watches.clear
    end

    private def scan_root_stamps(roots : Array(String), prev_map : Hash(String, FileStamp), *, force_hash : Bool) : Hash(String, FileStamp)
      files = DynamicComponentWatcher.discover_files(roots)
      stamps = {} of String => FileStamp
      files.each do |path|
        info = File.info?(path)
        next unless info
        prev = prev_map[path]?
        hash = if !force_hash && prev && prev.mtime == info.modification_time && prev.size == info.size
                 prev.hash
               else
                 DynamicComponentWatcher.hash_file(path) || (prev ? prev.hash : 0_u64)
               end
        stamps[path] = FileStamp.new(info.modification_time, info.size, hash)
      end
      stamps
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
            attempt_initial_load
          end
        elsif fs_event || periodic_due || !@pending_changes.empty?
          if periodic_due
            all_native = sync_native_watches
            last_full_scan = now
          end
          poll_active_changes(now, fs_event, periodic_due)
        end

        sleep next_loop_tick(all_native)
      end
    rescue ex
      push_log(true, "Dynamic preview watcher stopped: #{ex.message}")
    ensure
      close_native_watches
      @client_lock.synchronize do
        @session_active.set(false)
        @client.try &.close
        @client = nil
      end
    end

    private def next_loop_tick(all_native : Bool) : Time::Span
      return ACTIVE_COALESCE_TICK unless @pending_changes.empty?
      all_native ? IDLE_NATIVE_TICK : 50.milliseconds
    end

    private def attempt_initial_load : Nil
      plug_stamps = scan_root_stamps(@project.definition.plugin_roots, @known_plugin_stamps, force_hash: true)
      return if plug_stamps.empty?
      comp_stamps = scan_root_stamps(@project.definition.component_roots, @known_comp_stamps, force_hash: true)
      resolve_runner_and_cpath
      @client_lock.synchronize do
        client = ensure_client_unlocked
        unless client
          @initial_loaded = true
          next
        end
        next if @initial_loaded
        @known_plugin_stamps = plug_stamps
        @known_comp_stamps = comp_stamps
        @initial_loaded = true
        @native_watches.each_value(&.refresh)
        res = client.load_code(comp_stamps.keys.sort!, plug_stamps.keys.sort!)
        report_errors("Plugin load", res.errors)
        unless res.plugins.empty?
          push_log(false, "Dynamic plugins ready (#{res.elapsed_ms.round(1)} ms): #{res.plugins.join(", ")}")
        end
      end
    end

    private def poll_active_changes(now : Time::Instant, fs_event : Bool, periodic_due : Bool) : Nil
      force = fs_event || periodic_due
      plug_cur = scan_root_stamps(@project.definition.plugin_roots, @known_plugin_stamps, force_hash: force)
      comp_cur = scan_root_stamps(@project.definition.component_roots, @known_comp_stamps, force_hash: force)
      @native_watches.each_value(&.refresh) if fs_event

      record_stamp_diffs(plug_cur, @known_plugin_stamps, now, is_plugin: true)
      record_stamp_diffs(comp_cur, @known_comp_stamps, now, is_plugin: false)
      flush_ready_changes(now) unless @pending_changes.empty?
    end

    private def flush_ready_changes(now : Time::Instant) : Nil
      ready = @pending_changes.select { |_, triple| (now - triple[0]) >= triple[1] }
      return if ready.empty?

      ready_paths = ready.keys.sort!
      any_comp_changed = ready.values.any? { |triple| !triple[2] }
      ready_paths.each { |path| @pending_changes.delete(path) }

      all_comps = @known_comp_stamps.keys.sort!
      all_plugs = @known_plugin_stamps.keys.sort!
      resolve_runner_and_cpath

      res = @client_lock.synchronize do
        client = ensure_client_unlocked
        next nil unless client
        if !any_comp_changed && ready_paths.size == 1 && @known_plugin_stamps.has_key?(ready_paths.first)
          client.reload_plugin(ready_paths.first, all_comps, all_plugs)
        else
          client.load_code(all_comps, all_plugs)
        end
      end

      apply_reload_result(res) if res
    end

    private def apply_reload_result(res : DynamicPreviewClient::ReloadResult) : Nil
      report_errors("Plugin reload", res.errors)
      return unless res.applied
      @systems_lock.synchronize { @systems = res.systems } unless res.systems.empty?
      label = res.plugins.empty? ? "(none)" : res.plugins.join(", ")
      push_log(false, "Plugins hot-swapped (tier #{res.tier}, #{res.elapsed_ms.round(1)} ms): #{label}")
    end

    private def record_stamp_diffs(cur : Hash(String, FileStamp), known : Hash(String, FileStamp), now : Time::Instant, *, is_plugin : Bool) : Nil
      cur.each do |path, stamp|
        prev = known[path]?
        if prev.nil? || prev.hash != stamp.hash || prev.size != stamp.size
          debounce = (prev && prev.size > 0 && stamp.size == 0) ? EMPTY_FILE_DEBOUNCE : DEBOUNCE_SPAN
          known[path] = stamp
          @pending_changes[path] = {now, debounce, is_plugin}
        elsif prev.mtime != stamp.mtime
          known[path] = stamp
        end
      end
      removed = known.keys.reject { |path| cur.has_key?(path) }
      removed.each do |path|
        known.delete(path)
        @pending_changes[path] = {now, DEBOUNCE_SPAN, is_plugin}
      end
    end
  end
end

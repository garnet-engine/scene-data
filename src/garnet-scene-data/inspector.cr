require "socket"
require "../garnet-scene-data"

module Garnet
  # Serves a running `World` to an out-of-process editor over a local socket.
  #
  # Require `garnet-scene-data/inspector` and install the plugin:
  #
  # ```
  # inspector = world.add_plugin(Garnet::Inspector.new(registry: registry, document: document))
  # inspector.address # => "127.0.0.1:53817" (or pass unix: "/tmp/game.sock")
  # ```
  #
  # The protocol is JSON lines. Each request is one object with an optional
  # `id`, a `method` and optional `params`; each response echoes the `id`
  # with either `result` or `error`:
  #
  # ```text
  # > {"id":1,"method":"entity","params":{"node":"west/gate"}}
  # < {"id":1,"result":{"entity":"4:1","node":"west/gate","components":[...]}}
  # ```
  #
  # Methods: `hello`, `schemas`, `entities`, `hierarchy`, `entity`, `systems`,
  # `enable`, `disable`, `document`, `apply`, `undo`, `redo`, `set_component`,
  # `snapshot`, `restore`, `pause`, `resume` and `step`. See the scene-data README.
  #
  # Connections are read by fibers. Requests are queued and applied on the
  # world's owner thread after the last system of each frame, at a World
  # boundary, so document edits patch the live preview safely. While paused
  # the inspector keeps that frame open, servicing requests until `resume`
  # or `step`. The world must run its schedule (`World#frame`) for requests
  # to be answered; the owner fiber yields once per frame to let IO progress.
  #
  # The socket is local only: TCP binds a loopback address and a Unix socket
  # path is created with the process's permissions. Do not ship it enabled
  # in release builds.
  class Inspector
    include Plugin

    # The protocol version reported by `hello`.
    PROTOCOL = 1

    private record Request, client : IO, line : String

    # Returns the address clients connect to: `host:port` or the Unix socket path.
    getter address : String = ""
    # The active authored document served by edit/undo/redo methods.
    property document : SceneData::Document?
    # Reports whether frames are paused.
    getter? paused = false
    @server : TCPServer | UNIXServer | Nil
    @clients = [] of IO
    @pending = Deque(Request).new
    @steps = 0
    @world : World?
    @closed = false

    # Creates an inspector. Without *unix*, listens on *host* and *port* (0 picks a free port).
    #
    # *registry* adds typed component values and schemas. *document* enables
    # the edit methods, which apply to its preview.
    def initialize(*, @registry : SceneData::Registry? = nil, @document : SceneData::Document? = nil,
                   @unix : String? = nil, @host : String = "127.0.0.1", @port : Int32 = 0)
      unless @host == "127.0.0.1" || @host == "::1" || @host == "localhost"
        raise ArgumentError.new("The inspector only listens on loopback addresses")
      end
    end

    def build(world : World) : Nil
      @world = world
      if path = @unix
        File.delete?(path) if File.exists?(path) && File.info(path, follow_symlinks: false).type.socket?
        unix = UNIXServer.new(path)
        @address = path
        @server = unix
        spawn(name: "garnet-inspector") { accept(unix) }
      else
        tcp = TCPServer.new(@host, @port)
        @address = "#{@host}:#{tcp.local_address.port}"
        @server = tcp
        spawn(name: "garnet-inspector") { accept(tcp) }
      end
      world.schedule.add(:render, order: Int32::MAX, name: "garnet.inspector") do |owner, _|
        owner.defer { service(owner) }
      end
    end

    def close(world : World) : Nil
      return if @closed
      @closed = true
      @server.try &.close
      @clients.each { |client| client.close rescue nil }
      @clients.clear
      @unix.try { |path| File.delete?(path) }
    end

    # Applies queued requests now. Call at a World boundary when the schedule is not running.
    def poll(world : World) : Nil
      Fiber.yield
      drain(world)
    end

    private def accept(server : TCPServer | UNIXServer) : Nil
      while client = server.accept?
        @clients << client
        spawn(name: "garnet-inspector-client") { read(client) }
      end
    rescue IO::Error
    end

    private def read(client : IO) : Nil
      while line = client.gets
        @pending << Request.new(client, line) unless line.blank?
      end
    rescue IO::Error
    ensure
      @clients.delete(client)
      client.close rescue nil
    end

    private def service(world : World) : Nil
      Fiber.yield
      drain(world)
      if @steps > 0
        @steps -= 1
        @paused = true if @steps == 0
      end
      while @paused && @steps == 0 && !@closed && !world.exiting?
        sleep 1.millisecond
        drain(world)
      end
    end

    private def drain(world : World) : Nil
      until @closed || (request = @pending.shift?).nil?
        respond(world, request)
      end
    end

    private def respond(world : World, request : Request) : Nil
      id = nil
      response = begin
        message = JSON.parse(request.line)
        id = message["id"]?
        method = message["method"]?.try(&.as_s?) || raise SceneData::Error.new("Request requires a method")
        params = message["params"]? || JSON::Any.new({} of String => JSON::Any)
        result = dispatch(world, method, params)
        {"id" => id || JSON::Any.new(nil), "result" => result}
      rescue ex : JSON::ParseException
        {"id" => JSON::Any.new(nil), "error" => JSON::Any.new("Invalid JSON: #{ex.message}")}
      rescue ex
        {"id" => id || JSON::Any.new(nil), "error" => JSON::Any.new(ex.message || ex.class.name)}
      end
      request.client.puts(response.to_json)
      request.client.flush
    rescue IO::Error
    end

    private def dispatch(world : World, method : String, params : JSON::Any) : JSON::Any
      case method
      when "hello"
        object({"protocol" => JSON::Any.new(PROTOCOL.to_i64), "frame" => JSON::Any.new(world.schedule.frame_count.to_i64),
                "paused" => JSON::Any.new(paused?), "steps" => JSON::Any.new(@steps.to_i64), "revision" => @document.try { |doc| JSON::Any.new(doc.revision.to_i64) } || JSON::Any.new(nil)})
      when "schemas"
        registry = need_registry
        object({"components" => JSON.parse(registry.schemas.to_json), "states" => JSON.parse(registry.state_schemas.to_json),
                "factories" => JSON::Any.new(registry.factories.map { |factory| JSON::Any.new(factory) }),
                "scene_assets" => JSON::Any.new(registry.scene_assets.map { |asset| JSON::Any.new(asset) })})
      when "entities"
        entities = [] of JSON::Any
        world.each_entity { |entity| entities << summary(world, entity) }
        JSON::Any.new(entities)
      when "hierarchy"
        JSON::Any.new(world.roots.map { |root| tree(world, root, 0) })
      when "entity"
        details(world, target(world, params))
      when "systems"
        JSON::Any.new(world.schedule.systems.map do |system|
          object({"name" => JSON::Any.new(system.name), "phase" => JSON::Any.new(system.phase.to_s.underscore),
                  "order" => JSON::Any.new(system.order.to_i64), "enabled" => JSON::Any.new(system.enabled),
                  "last_ms" => system.last_duration.try { |span| JSON::Any.new(span.total_milliseconds) } || JSON::Any.new(nil)})
        end)
      when "enable", "disable"
        name = text(params, "name")
        raise SceneData::Error.new("The inspector cannot disable itself") if name == "garnet.inspector"
        found = method == "enable" ? world.schedule.enable(name) : world.schedule.disable(name)
        raise SceneData::Error.new("Unknown system #{name}") unless found
        object({"name" => JSON::Any.new(name), "enabled" => JSON::Any.new(method == "enable")})
      when "document"
        document = need_document
        object({"revision" => JSON::Any.new(document.revision.to_i64), "document" => document.tree,
                "nodes" => JSON::Any.new(document.nodes.map do |node|
                  object({"id" => JSON::Any.new(node.id), "parent" => JSON::Any.new(node.parent), "name" => JSON::Any.new(node.name),
                          "components" => JSON::Any.new(document.component_types(node.id).map { |type| JSON::Any.new(type) })})
                end),
                "can_undo" => JSON::Any.new(document.can_undo?), "can_redo" => JSON::Any.new(document.can_redo?)})
      when "apply"
        document = need_document
        if expected = params["revision"]?.try(&.as_i64?)
          raise SceneData::Error.new("Scene document revision has changed") unless expected == document.revision
        end
        items = params["operations"]?.try(&.as_a?) || [params]
        document.apply(items.map { |item| SceneData::Operation.parse(item) })
        object({"revision" => JSON::Any.new(document.revision.to_i64)})
      when "undo", "redo"
        document = need_document
        done = method == "undo" ? document.undo : document.redo
        object({"done" => JSON::Any.new(done), "revision" => JSON::Any.new(document.revision.to_i64)})
      when "set_component"
        entity = target(world, params)
        component = need_registry.make(text(params, "component"), params["values"]?.try(&.as_h?) || {} of String => JSON::Any)
        entity << component
        details(world, entity)
      when "snapshot"
        need_registry.snapshot(world)
      when "restore"
        skipped = need_registry.restore(world, params["snapshot"]? || raise SceneData::Error.new("restore requires snapshot"))
        object({"skipped" => JSON::Any.new(skipped.map { |item| JSON::Any.new(item) })})
      when "pause"
        @paused = true
        @steps = 0
        object({"paused" => JSON::Any.new(true)})
      when "resume"
        @paused = false
        @steps = 0
        object({"paused" => JSON::Any.new(false)})
      when "step"
        frames = params["frames"]?.try(&.as_i?) || 1
        raise SceneData::Error.new("step requires a positive frame count") unless frames > 0
        @paused = true
        @steps = frames
        object({"frames" => JSON::Any.new(frames.to_i64)})
      else
        raise SceneData::Error.new("Unknown method #{method}")
      end
    end

    private def summary(world : World, entity : Entity) : JSON::Any
      types = [] of JSON::Any
      world.each_component(entity) { |name, _| types << JSON::Any.new(name) }
      object({"entity" => JSON::Any.new(Inspector.key(entity)), "name" => JSON::Any.new(entity.name?),
              "node" => JSON::Any.new(entity[SceneData::SceneNode]?.try(&.id)),
              "parent" => JSON::Any.new(entity.parent.try { |parent| Inspector.key(parent) }),
              "children" => JSON::Any.new(entity.children.map { |child| JSON::Any.new(Inspector.key(child)) }),
              "components" => JSON::Any.new(types)})
    end

    private def tree(world : World, entity : Entity, depth : Int32) : JSON::Any
      children = depth < 64 ? entity.children.map { |child| tree(world, child, depth + 1) } : [] of JSON::Any
      object({"entity" => JSON::Any.new(Inspector.key(entity)), "name" => JSON::Any.new(entity.name?),
              "node" => JSON::Any.new(entity[SceneData::SceneNode]?.try(&.id)), "children" => JSON::Any.new(children)})
    end

    private def details(world : World, entity : Entity) : JSON::Any
      components = [] of JSON::Any
      world.each_component(entity) do |name, component|
        data = {"type" => JSON::Any.new(name)}
        if (registry = @registry) && (encoded = registry.encode?(component))
          data["schema"] = JSON::Any.new(encoded[0])
          data["values"] = JSON::Any.new(encoded[1])
        else
          data["schema"] = JSON::Any.new(@registry.try(&.schema_id?(component)))
          data["text"] = JSON::Any.new(component.inspect)
        end
        components << JSON::Any.new(data)
      end
      result = summary(world, entity).as_h
      result["components"] = JSON::Any.new(components)
      JSON::Any.new(result)
    end

    private def target(world : World, params : JSON::Any) : Entity
      if key = params["entity"]?.try(&.as_s?)
        slot, _, generation = key.partition(':')
        handle = EntityHandle.new(world.id, slot.to_i? || -1, generation.to_u64? || 0_u64)
        world.resolve?(handle) || raise SceneData::Error.new("Unknown entity #{key}")
      elsif node = params["node"]?.try(&.as_s?)
        if (document = @document) && (entity = document.preview[node]?) && !entity.dead?
          return entity
        end
        found = nil
        world.query(SceneData::SceneNode) { |entity, link| found = entity if link.id == node }
        found || raise SceneData::Error.new("Unknown node #{node}")
      elsif name = params["name"]?.try(&.as_s?)
        world.find?(name) || raise SceneData::Error.new("Unknown entity name #{name}")
      else
        raise SceneData::Error.new("Request requires entity, node or name")
      end
    end

    private def text(params : JSON::Any, key : String) : String
      params[key]?.try(&.as_s?) || raise SceneData::Error.new("Request requires #{key}")
    end

    private def need_registry : SceneData::Registry
      @registry || raise SceneData::Error.new("The inspector has no scene registry")
    end

    private def need_document : SceneData::Document
      @document || raise SceneData::Error.new("The inspector has no scene document")
    end

    private def object(values : Hash(String, JSON::Any)) : JSON::Any
      JSON::Any.new(values)
    end

    # Returns the protocol key of *entity*: `"slot:generation"`.
    def self.key(entity : Entity) : String
      handle = entity.handle
      "#{handle.slot}:#{handle.generation}"
    end

    # A minimal blocking client for tools, tests and the editor process.
    #
    # ```
    # client = Garnet::Inspector::Client.new("127.0.0.1:53817")
    # client.call("entities")
    # client.call("apply", {"operations" => [...]})
    # ```
    class Client
      @socket : IO
      @next = 0_i64

      # Connects to a `host:port` address or a Unix socket path.
      #
      # With *timeout*, a call that gets no response in time raises `IO::TimeoutError`.
      def initialize(address : String, *, timeout : Time::Span? = nil)
        host, separator, port = address.rpartition(':')
        socket = if !separator.empty? && port.to_i?
                   TCPSocket.new(host, port.to_i)
                 else
                   UNIXSocket.new(address)
                 end
        if timeout
          socket.read_timeout = timeout
          socket.write_timeout = timeout
        end
        @socket = socket
      end

      # Sends one request and returns its `result`, raising `SceneData::Error` with the remote error.
      def call(method : String, params = {} of String => JSON::Any) : JSON::Any
        @next += 1
        @socket.puts({"id" => @next, "method" => method, "params" => params}.to_json)
        @socket.flush
        line = @socket.gets || raise IO::EOFError.new("Inspector closed the connection")
        response = JSON.parse(line)
        if error = response["error"]?
          raise SceneData::Error.new(error.as_s)
        end
        response["result"]
      end

      # Sends a raw JSON line and returns the raw response line.
      def send(line : String) : String
        @socket.puts(line)
        @socket.flush
        @socket.gets || raise IO::EOFError.new("Inspector closed the connection")
      end

      def close : Nil
        @socket.close
      end
    end
  end
end

require "http/server"
require "json"
require "base64"
require "random/secure"

module Garnet::Editor
  # A Model Context Protocol server hosted by the editor, so agents work
  # through the editor exactly as a user does: they run its commands (the
  # command palette), read and edit the open scene through `Operation`s that
  # land in the same undo history, and read its log, schemas, UI and screen.
  #
  # It speaks MCP's Streamable HTTP transport (JSON responses, no streaming)
  # on one endpoint, `POST /mcp`, bound to `127.0.0.1`. Every request needs
  # `Authorization: Bearer TOKEN`, and browser requests are refused unless
  # their `Origin` is local, which blocks DNS-rebinding attacks.
  #
  # HTTP is served by fibers; calls are queued and run on the editor's owner
  # thread by `#process`, which the workspace calls every frame.
  module MCP
    # MCP protocol revisions this server speaks, newest first.
    PROTOCOL_VERSIONS = {"2025-06-18", "2025-03-26"}
    PATH              = "/mcp"

    # A tool's reply: content items, structured content and whether it failed.
    record Reply, content : Array(JSON::Any), structured : JSON::Any? = nil, error : Bool = false do
      def self.json(value : JSON::Any) : self
        new([JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(value.to_pretty_json)})], value)
      end

      def self.failure(message : String, detail : JSON::Any? = nil) : self
        text = detail ? detail.to_pretty_json : message
        new([JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(text)})], detail, error: true)
      end

      def self.png(bytes : Bytes, note : String) : self
        new([
          JSON::Any.new({"type" => JSON::Any.new("image"), "data" => JSON::Any.new(Base64.strict_encode(bytes)), "mimeType" => JSON::Any.new("image/png")}),
          JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(note)}),
        ])
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "content", content
          structured.try { |value| json.field "structuredContent", value.as_h? ? value : JSON::Any.new({"result" => value}) }
          json.field "isError", error
        end
      end
    end

    # One tool: its name, description, JSON Schema of its arguments and how
    # it runs. *run* gets the arguments and a callback to answer with, so a
    # tool can answer on a later frame (a screenshot).
    record Tool, name : String, description : String, input_schema : JSON::Any,
      run : Proc(Hash(String, JSON::Any), Proc(Reply, Nil), Nil)

    # A JSON-RPC request waiting for the editor thread.
    private record Call, method : String, params : Hash(String, JSON::Any), reply : Channel(JSON::Any)

    class Server
      getter token : String
      @tools = {} of String => Tool
      @queue = Deque(Call).new
      @server : HTTP::Server?
      @address : Socket::IPAddress?
      @session = Random::Secure.hex(16)

      # *tools* are served under their names. *token* defaults to a fresh
      # random one.
      def initialize(tools : Enumerable(Tool), @token : String = Random::Secure.hex(24), @server_name = "garnet-editor",
                     @instructions : String? = nil)
        tools.each do |tool|
          raise ArgumentError.new("Duplicate MCP tool #{tool.name}") if @tools.has_key?(tool.name)
          @tools[tool.name] = tool
        end
      end

      # Starts listening on `127.0.0.1:port` (0 picks a free port) and returns the endpoint URL.
      def start(port : Int32 = 0) : String
        raise "The MCP server is already running" if @server
        server = HTTP::Server.new { |context| handle(context) }
        @address = server.bind_tcp("127.0.0.1", port)
        @server = server
        spawn(name: "garnet.editor.mcp") { server.listen unless server.closed? }
        url
      end

      # The endpoint URL, once started.
      def url : String
        address = @address || raise "The MCP server is not running"
        "http://127.0.0.1:#{address.port}#{PATH}"
      end

      def running? : Bool
        !@server.nil?
      end

      def tool_names : Array(String)
        @tools.keys
      end

      def close : Nil
        @server.try &.close
        @server = nil
        @queue.each { |call| call.reply.send(error_response(nil, -32000, "The editor is closing")) }
        @queue.clear
      end

      # Runs the queued calls. Call on the editor's owner thread every frame.
      def process : Nil
        while call = @queue.shift?
          dispatch(call)
        end
      end

      # Handles one JSON-RPC message on the editor thread and returns the
      # response, or nil for a notification. Used by `#process` and tests.
      def handle_message(message : JSON::Any) : JSON::Any?
        id = message["id"]?
        method = message["method"]?.try(&.as_s?)
        return error_response(id, -32600, "Expected a JSON-RPC request with a method") unless method && message["jsonrpc"]? == "2.0"
        params = message["params"]?.try(&.as_h?) || {} of String => JSON::Any
        return if id.nil? # notifications (notifications/initialized, cancellations) need no answer
        channel = Channel(JSON::Any).new(1)
        dispatch(Call.new(method, params, channel))
        respond(id, channel)
      end

      private def dispatch(call : Call) : Nil
        case call.method
        when "initialize" then call.reply.send(initialize_result(call.params))
        when "ping"       then call.reply.send(JSON::Any.new({} of String => JSON::Any))
        when "tools/list" then call.reply.send(tool_list)
        when "tools/call" then call_tool(call)
        else                   call.reply.send(error_reply(-32601, "Unknown method #{call.method}"))
        end
      end

      private def initialize_result(params : Hash(String, JSON::Any)) : JSON::Any
        requested = params["protocolVersion"]?.try(&.as_s?)
        version = requested && PROTOCOL_VERSIONS.includes?(requested) ? requested : PROTOCOL_VERSIONS.first
        result = {
          "protocolVersion" => JSON::Any.new(version),
          "capabilities"    => JSON::Any.new({"tools" => JSON::Any.new({"listChanged" => JSON::Any.new(false)})}),
          "serverInfo"      => JSON::Any.new({"name" => JSON::Any.new(@server_name), "version" => JSON::Any.new("1")}),
        }
        @instructions.try { |text| result["instructions"] = JSON::Any.new(text) }
        JSON::Any.new(result)
      end

      private def tool_list : JSON::Any
        tools = @tools.values.map do |tool|
          JSON::Any.new({"name" => JSON::Any.new(tool.name), "description" => JSON::Any.new(tool.description),
                         "inputSchema" => tool.input_schema})
        end
        JSON::Any.new({"tools" => JSON::Any.new(tools)})
      end

      private def call_tool(call : Call) : Nil
        name = call.params["name"]?.try(&.as_s?)
        unless name && (tool = @tools[name]?)
          return call.reply.send(error_reply(-32602, "Unknown tool #{name.inspect}"))
        end
        arguments = call.params["arguments"]?.try(&.as_h?) || {} of String => JSON::Any
        answered = false
        answer = ->(reply : Reply) do
          unless answered
            answered = true
            call.reply.send(JSON.parse(reply.to_json))
          end
          nil
        end
        begin
          tool.run.call(arguments, answer)
        rescue ex : SceneData::Error
          answer.call(Reply.failure(ex.message || "Scene error", JSON.parse(ex.to_json)))
        rescue ex : Garnet::Error | ArgumentError | KeyError | TypeCastError | JSON::ParseException | IO::Error
          answer.call(Reply.failure(ex.message || ex.class.name))
        end
      end

      private def handle(context : HTTP::Server::Context) : Nil
        request, response = context.request, context.response
        return unless admitted?(request, response)
        message = begin
          JSON.parse(request.body.try(&.gets_to_end) || "")
        rescue JSON::ParseException
          return write(response, error_response(nil, -32700, "Invalid JSON"))
        end
        id = message["id"]?
        method = message["method"]?.try(&.as_s?)
        unless method && message["jsonrpc"]? == "2.0"
          return write(response, error_response(id, -32600, "Expected a JSON-RPC request"))
        end
        if id.nil?
          response.status_code = 202
          return
        end
        channel = Channel(JSON::Any).new(1)
        params = message["params"]?.try(&.as_h?) || {} of String => JSON::Any
        @queue << Call.new(method, params, channel)
        response.headers["Mcp-Session-Id"] = @session if method == "initialize"
        write(response, respond(id, channel))
      end

      # Checks the path, origin, token and method, rejecting the request otherwise.
      private def admitted?(request : HTTP::Request, response : HTTP::Server::Response) : Bool
        if request.path != PATH
          reject(response, 404, "Not found")
        elsif (origin = request.headers["Origin"]?) && !local_origin?(origin)
          reject(response, 403, "Origin #{origin} is not allowed")
        elsif request.headers["Authorization"]? != "Bearer #{@token}"
          reject(response, 401, "Missing or wrong bearer token")
        elsif request.method != "POST"
          reject(response, 405, "Use POST")
        else
          return true
        end
        false
      end

      private def local_origin?(origin : String) : Bool
        host = URI.parse(origin).host rescue nil
        host.in?("127.0.0.1", "localhost", "::1", "[::1]")
      end

      # The JSON-RPC response once the editor thread answers *channel*.
      private def respond(id : JSON::Any, channel : Channel(JSON::Any)) : JSON::Any
        value = channel.receive
        if value.as_h?.try(&.has_key?("__error"))
          error_response(id, value["__error"]["code"].as_i, value["__error"]["message"].as_s)
        else
          JSON::Any.new({"jsonrpc" => JSON::Any.new("2.0"), "id" => id, "result" => value})
        end
      end

      private def error_reply(code : Int32, message : String) : JSON::Any
        JSON::Any.new({"__error" => JSON::Any.new({"code" => JSON::Any.new(code.to_i64), "message" => JSON::Any.new(message)})})
      end

      private def error_response(id : JSON::Any?, code : Int32, message : String) : JSON::Any
        JSON::Any.new({"jsonrpc" => JSON::Any.new("2.0"), "id" => id || JSON::Any.new(nil),
                       "error" => JSON::Any.new({"code" => JSON::Any.new(code.to_i64), "message" => JSON::Any.new(message)})})
      end

      private def write(response : HTTP::Server::Response, body : JSON::Any) : Nil
        response.content_type = "application/json"
        response.print(body.to_json)
      end

      private def reject(response : HTTP::Server::Response, status : Int32, message : String) : Nil
        response.status_code = status
        response.content_type = "text/plain"
        response.print(message)
      end
    end
  end
end

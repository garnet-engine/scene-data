require "spec"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module MCPFixture
  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  # Sends *body* from another fiber and pumps editor frames until it answers,
  # as the editor's own loop does.
  def self.post(editor : Garnet::Editor::Workspace, url : String, body : String, *,
                token : String? = editor.mcp.try(&.token), headers = HTTP::Headers.new) : HTTP::Client::Response
    headers["Content-Type"] = "application/json"
    headers["Authorization"] = "Bearer #{token}" if token
    done = Channel(HTTP::Client::Response).new(1)
    spawn { done.send(HTTP::Client.post(url, headers: headers, body: body)) }
    deadline = Time.instant + 5.seconds
    loop do
      select
      when response = done.receive
        return response
      else
        raise "The MCP server did not answer" if Time.instant > deadline
        editor.frame(1260_f32, 820_f32)
        Fiber.yield
      end
    end
  end

  def self.rpc(editor, url, method : String, params = {} of String => JSON::Any, id = 1) : JSON::Any
    response = post(editor, url, {"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}.to_json)
    response.status_code.should eq(200)
    JSON.parse(response.body)
  end

  def self.call(editor, url, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
    rpc(editor, url, "tools/call", {"name" => JSON::Any.new(tool), "arguments" => JSON::Any.new(arguments)})["result"]
  end
end

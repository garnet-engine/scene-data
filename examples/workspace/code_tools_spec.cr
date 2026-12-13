require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

# In-process stand-ins for crystalline and lldb-dap: framed JSON over pipes.
module CodeToolsFixture
  alias RPC = Garnet::CodeEditor::RPC

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.connect(name : String, &handler : JSON::Any, Proc(String, Nil) -> Nil) : RPC::Connection
    client_in, server_out = IO.pipe
    server_in, client_out = IO.pipe
    write = ->(body : String) do
      RPC::Framing.write(server_out, body)
  rescue IO::Error
    end
    spawn(name: name) do
      while body = RPC::Framing.read(server_in)
        handler.call(JSON.parse(body), write)
      end
    rescue IO::Error
    end
    RPC::Connection.new(client_in, client_out, name: name)
  end

  # Answers initialize and reports every line containing `oops` as an error.
  def self.language_server : RPC::Connection
    connect("fake-crystalline") do |message, write|
      id = message["id"]?
      case message["method"]?.try(&.as_s)
      when "initialize"
        capabilities = {"textDocumentSync" => 1, "definitionProvider" => true}
        write.call({jsonrpc: "2.0", id: id, result: {capabilities: capabilities}}.to_json)
      when "textDocument/didOpen", "textDocument/didChange"
        document = message["params"]["textDocument"]
        text = message["params"]["textDocument"]["text"]?.try(&.as_s) || message["params"]["contentChanges"][0]["text"].as_s
        diagnostics = text.lines.each_with_index.compact_map do |(line, row)|
          next unless column = line.index("oops")
          {range: {start: {line: row, character: column}, end: {line: row, character: column + 4}}, severity: 1,
           message: "undefined method 'oops'"}
        end.to_a
        write.call({jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
                    params: {uri: document["uri"].as_s, diagnostics: diagnostics}}.to_json)
      else
        write.call({jsonrpc: "2.0", id: id, result: nil}.to_json) if id
      end
    end
  end

  # Follows lldb-dap's attach handshake and stops at the first breakpoint.
  class Adapter
    getter commands = [] of String
    getter connection : RPC::Connection
    @seq = 0
    @attach : Int64? = nil
    @line = 1

    def initialize(@path : String)
      @connection = CodeToolsFixture.connect("fake-lldb-dap") { |message, write| handle(message, write) }
    end

    private def handle(message : JSON::Any, write : Proc(String, Nil)) : Nil
      command = message["command"].as_s
      @commands << command
      seq = message["seq"].as_i64
      case command
      when "attach"
        @attach = seq
        send(write, {type: "event", event: "initialized"})
      when "setBreakpoints"
        lines = message["arguments"]["breakpoints"].as_a.map(&.["line"].as_i)
        @line = lines.first? || @line
        reply(write, seq, command, {breakpoints: lines.map { |line| {verified: true, line: line} }})
      when "configurationDone"
        reply(write, seq, command, nil)
        @attach.try { |attach| reply(write, attach, "attach", nil) }
        send(write, {type: "event", event: "stopped", body: {reason: "breakpoint", threadId: 1}})
      when "stackTrace"
        reply(write, seq, command, {stackFrames: [{id: 1, name: "Spin#update", line: @line, column: 1, source: {path: @path}}], totalFrames: 1})
      when "threads"
        reply(write, seq, command, {threads: [{id: 1, name: "main"}]})
      when "scopes"
        reply(write, seq, command, {scopes: [] of String})
      when "next"
        @line += 1
        reply(write, seq, command, nil)
        send(write, {type: "event", event: "stopped", body: {reason: "step", threadId: 1}})
      when "disconnect"
        reply(write, seq, command, nil)
        @connection.close
      else
        reply(write, seq, command, nil)
      end
    end

    private def reply(write : Proc(String, Nil), request : Int64, command : String, body) : Nil
      send(write, {type: "response", request_seq: request, command: command, success: true, body: body})
    end

    private def send(write : Proc(String, Nil), message) : Nil
      @seq += 1
      data = JSON.parse(message.to_json).as_h
      data["seq"] = JSON::Any.new(@seq.to_i64)
      write.call(data.to_json)
    end
  end

  def self.wait(editor : Garnet::Editor::Workspace, &done : -> Bool) : Nil
    deadline = Time.instant + 5.seconds
    until done.call
      raise "Timed out" if Time.instant > deadline
      editor.frame(1260_f32, 820_f32)
      sleep 2.milliseconds
    end
  end
end

describe "the Code mode's language server and debugger" do
  it "starts the language server when the Code mode opens and shows its diagnostics" do
    root = File.join(Dir.tempdir, "garnet-code-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    source = File.join(root, "spin.cr")
    File.write(source, "def spin\n  oops\nend\n")
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, CodeToolsFixture.font, File.join(root, "workshop.json"))
    begin
      editor.frame(1260_f32, 820_f32)
      editor.code_pane.linter.workspace_root.should be_nil
      editor.code_pane.linter.running?.should be_false
      started = [] of String
      editor.language_server_factory = ->(path : String, _env : Hash(String, String)) do
        started << path
        Garnet::CodeEditor::LSP::Client.new(CodeToolsFixture.language_server, root_path: path)
      end
      editor.open_code_file(source).should be_true
      editor.code_pane.linter.workspace_root.should eq(root)
      CodeToolsFixture.wait(editor) { !editor.code_pane.diagnostics_for(source).empty? }
      started.should eq([root])
      editor.log_buffer.entries.any?(&.message.includes?("shard.yml")).should be_true
      editor.language_client.should_not be_nil
      editor.code_pane.diagnostics_for(source).first.message.should eq("undefined method 'oops'")
      editor.jobs_pending?.should be_true
      editor.run_command("code.stop_language_server").should be_true
      editor.language_client.should be_nil
    ensure
      editor.close
      FileUtils.rm_rf(root)
    end
  end

  it "attaches the debugger with the gutter breakpoints, steps and detaches" do
    root = File.join(Dir.tempdir, "garnet-debug-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    source = File.join(root, "spin.cr")
    File.write(source, "class Spin\n  def update\n    @angle += 1\n  end\nend\n")
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, CodeToolsFixture.font, File.join(root, "workshop.json"))
    begin
      adapter = CodeToolsFixture::Adapter.new(source)
      attached = [] of Int64
      editor.debugger_factory = ->(pid : Int64, breakpoints : Garnet::CodeEditor::BreakpointStore) do
        attached << pid
        session = Garnet::CodeEditor::DAP::Session.new(adapter.connection, breakpoints: breakpoints)
        session.attach(pid)
        session
      end
      editor.run_command("debug.attach").should be_false
      editor.code_pane.breakpoints.toggle(source, 3)
      editor.attach_debugger(4242_i64)
      attached.should eq([4242_i64])
      CodeToolsFixture.wait(editor) { editor.code_pane.debug_session.try(&.stopped?) || false }
      CodeToolsFixture.wait(editor) { editor.code_pane.debug_session.try { |session| !session.frames.empty? } || false }
      editor.code_pane.debug_session.try(&.frames.first.line).should eq(3)
      editor.debug_panel.entity[Garnet::UI::Style].layout.display?.should be_true

      editor.run_command("debug.step_over").should be_true
      CodeToolsFixture.wait(editor) { editor.code_pane.debug_session.try(&.frames.first?.try(&.line)) == 4 }
      editor.run_command("debug.detach").should be_true
      editor.code_pane.debug_session.should be_nil
      editor.debug_panel.entity[Garnet::UI::Style].layout.display?.should be_false
      adapter.commands.should contain("setBreakpoints")
      CodeToolsFixture.wait(editor) { adapter.commands.includes?("disconnect") }
    ensure
      editor.close
      FileUtils.rm_rf(root)
    end
  end

  it "reads the CRYSTAL_PATH that garnet env exports" do
    env = Garnet::Editor::Workspace.parse_env(<<-SH)
      export CRYSTAL_PATH=lib:/opt/crystal/src
      export GARNET_NATIVES="/tmp/natives dir"
      echo ignored
      SH
    env.should eq({"CRYSTAL_PATH" => "lib:/opt/crystal/src", "GARNET_NATIVES" => "/tmp/natives dir"})
  end
end

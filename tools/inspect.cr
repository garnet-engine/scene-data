# Sends inspector requests to a running game and prints each JSON response line.
#
# ```sh
# crystal run scene-data/tools/inspect.cr -- 127.0.0.1:53817 hello entities
# crystal run scene-data/tools/inspect.cr -- /tmp/game.sock 'entity {"node":"west/gate"}'
# echo '{"id":1,"method":"systems"}' | crystal run scene-data/tools/inspect.cr -- 127.0.0.1:53817
# ```
#
# Each argument after the address is a method name optionally followed by a
# space and its JSON params. Without arguments, raw request lines are read
# from standard input.
require "../src/garnet-scene-data/inspector"

address = ARGV.shift? || abort "Usage: inspect ADDRESS [METHOD [PARAMS_JSON]]..."
client = Garnet::Inspector::Client.new(address)
begin
  if ARGV.empty?
    while line = STDIN.gets
      puts client.send(line) unless line.blank?
    end
  else
    ARGV.each_with_index do |argument, index|
      method, _, params = argument.partition(' ')
      request = {"id" => index + 1, "method" => method, "params" => params.blank? ? JSON::Any.new({} of String => JSON::Any) : JSON.parse(params)}
      puts client.send(request.to_json)
    end
  end
ensure
  client.close
end

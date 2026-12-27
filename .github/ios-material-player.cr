# Cross-compile the player path separately. The desktop spec runner has
# editor dependencies, including OpenSSL, that an iOS player doesn't ship.
require "../src/garnet-scene-data/standard_3d"

alias SD = Garnet::SceneData

registry = SD::Registry.new
schema = SD::MaterialProgram.load(File.read(ARGV.first), registry)
puts registry.material_tiers[schema].select(registry.material_quality).key

require "json"
require "set"
require "garnet-ecs"
require "garnet-content"

module Garnet::SceneData
  # Reports invalid scene data, edits or protocol requests.
  class Error < Garnet::Error
  end
end

require "./garnet-scene-data/schema"
require "./garnet-scene-data/codec"
require "./garnet-scene-data/registry"
require "./garnet-scene-data/actions"
require "./garnet-scene-data/scene_assets"
require "./garnet-scene-data/snapshot"
require "./garnet-scene-data/operation"
require "./garnet-scene-data/document"
require "./garnet-scene-data/scene_importer"

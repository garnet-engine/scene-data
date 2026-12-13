#!/usr/bin/env bash
# Run in a fresh CI workspace with the tested shard in scene-data/. Use
# exactly the versions Shards installed, including Garnet's two CLI helpers.
set -euo pipefail

for shard in cli math color reflect jobs ecs input scene; do
  mkdir "$shard"
  cp -R "scene-data/lib/garnet-$shard/src" "$shard/src"
done

# The compiler interpreter in each helper needs a single-threaded runtime.
# Building up front keeps its diagnostics visible in the CI log.
suffix=""
if [[ "${RUNNER_OS:-}" = Windows ]]; then suffix=".exe"; fi
mkdir -p .garnet/bin
crystal build cli/src/component_loader.cr -O1 --no-debug -o ".garnet/bin/garnet-component-loader$suffix"
crystal build cli/src/preview_runner.cr -O1 --no-debug -o ".garnet/bin/garnet-preview-runner$suffix"

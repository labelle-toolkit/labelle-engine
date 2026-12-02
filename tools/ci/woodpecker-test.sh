#!/usr/bin/env bash
# Woodpecker (.woodpecker/test.yaml): the Linux checks of
# .github/workflows/ci.yml, with Zig's caches on the agent's persistent volume.
set -euo pipefail

mountpoint -q /persistent-cache || { echo 'Persistent cache volume is missing' >&2; exit 1; }

# One cache per PR/branch, so concurrent runs never share a local cache dir;
# the global cache (fetched packages, std builds) is shared and lock-safe.
if [ -n "${CI_COMMIT_PULL_REQUEST:-}" ]; then ref="pr-${CI_COMMIT_PULL_REQUEST}"; else ref="branch-${CI_COMMIT_BRANCH:-main}"; fi
root=/persistent-cache/labelle-engine
export ZIG_GLOBAL_CACHE_DIR="$root/zig-global"
export ZIG_LOCAL_CACHE_DIR="$root/local/$ref"
mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
exec {lock}>"$root/local/$ref.lock"
flock "$lock"

zig version
jobs=$(nproc)

# labelle-core is a sibling path dependency (../labelle-core): same branch
# name when it exists there, else main.
branch=${CI_COMMIT_SOURCE_BRANCH:-${CI_COMMIT_BRANCH:-main}}
rm -rf ../labelle-core
git clone -q --depth 1 --branch "$branch" https://github.com/labelle-toolkit/labelle-core.git ../labelle-core 2>/dev/null \
  || git clone -q --depth 1 --branch main https://github.com/labelle-toolkit/labelle-core.git ../labelle-core

zig build -j"$jobs"
zig build test-settings -j"$jobs" --summary all
for target in wasm32-emscripten aarch64-linux-android; do
  zig build-obj -target "$target" --dep settings -Mroot=test/settings_compile.zig \
    -target "$target" -Msettings=src/settings.zig -fno-emit-bin
done
(cd animation && zig build test -j"$jobs" --summary all)
zig build test-animation-legacy -j"$jobs" --summary all
zig build check-socket-targets -j"$jobs" --summary all
zig build snapshot-worker-check -j"$jobs" --summary all
zig build test -j"$jobs" --summary all

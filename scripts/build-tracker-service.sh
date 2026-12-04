#!/bin/bash
# Builds the Lighthouse tracker service (modified libsurvive) as a Release binary:
#   build/lighthouse/vrconmac-tracker-service
# HIDAPI is taken from $HIDAPI_PREFIX, else the bundled static build in
# work/tracker-research/deps, else Homebrew (brew install hidapi).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

prefix=${HIDAPI_PREFIX:-}
if [ -z "$prefix" ] && [ -f work/tracker-research/deps/lib/cmake/hidapi/hidapi-config.cmake ]; then
  prefix="$ROOT/work/tracker-research/deps"
fi
if [ -z "$prefix" ] && command -v brew >/dev/null && [ -d "$(brew --prefix hidapi 2>/dev/null)/lib/cmake/hidapi" ]; then
  prefix="$(brew --prefix hidapi)"
fi
if [ -z "$prefix" ]; then
  echo "HIDAPI not found. Install it with: brew install hidapi  (or set HIDAPI_PREFIX)" >&2
  exit 1
fi
echo "Using HIDAPI from $prefix"

# --fresh: the cache stores absolute paths, and a Release build is required so the
# library's debug asserts (which abort the service) are compiled out.
cmake --fresh -S tracking/lighthouse/libsurvive -B build/lighthouse \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_STATIC=ON -DUSE_HIDAPI=ON \
  -DCMAKE_PREFIX_PATH="$prefix"
cmake --build build/lighthouse --target vrconmac-tracker-service -j "$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
test -x build/lighthouse/vrconmac-tracker-service
echo "Built $ROOT/build/lighthouse/vrconmac-tracker-service"

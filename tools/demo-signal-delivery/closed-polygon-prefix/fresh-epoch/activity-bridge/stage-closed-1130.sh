#!/bin/sh
# Stage the bridge in a fresh source-only directory. This script starts nothing.
set -eu
[ "$#" -eq 1 ] || { printf '%s\n' 'Usage: stage-closed-1130.sh <isolated-stage-directory>' >&2; exit 2; }
package=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
stage=$(CDPATH= cd -- "$1" && pwd -P)
[ -f "$stage/apps/api/src/runtime.ts" ] && [ -f "$stage/gateway_serve.py" ] && [ -f "$stage/gateway_core.py" ] ||
  { printf '%s\n' 'Expected exact closed 1130 API and gateway source layout.' >&2; exit 2; }
[ ! -e "$stage/apps/api/src/activity-live/dedicated-sidecar.ts" ] ||
  { printf '%s\n' 'This stage already contains the sidecar.' >&2; exit 2; }
patch --dry-run --fuzz=0 -s -d "$stage" -p1 < "$package/bff-activity-1130.patch"
patch --fuzz=0 -s -d "$stage" -p1 < "$package/bff-activity-1130.patch"
cp "$package/dedicated-sidecar.ts" "$stage/apps/api/src/activity-live/dedicated-sidecar.ts"
patch --dry-run --fuzz=0 -s -d "$stage" -p1 < "$package/certified-archive.patch"
patch --fuzz=0 -s -d "$stage" -p1 < "$package/certified-archive.patch"
cp "$package/archive-read.sql" "$stage/archive-read.sql"
cp "$package/http-fixture.mjs" "$stage/http-fixture.mjs"
python3 "$package/build-install.py" > "$stage/bridge-install.sql"
cp "$package/activate.sql" "$stage/bridge-activate.sql"

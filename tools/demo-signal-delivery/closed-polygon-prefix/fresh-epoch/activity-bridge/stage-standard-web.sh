#!/bin/sh
# Stage normal screens in a fresh copy of the retained closed web source.
set -eu
[ "$#" -eq 1 ] || { printf '%s\n' 'Usage: stage-standard-web.sh <isolated-web-source>' >&2; exit 2; }
package=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
stage=$(CDPATH= cd -- "$1" && pwd -P)
[ -f "$stage/src/PaperActivity.tsx" ] && [ -f "$stage/src/BuyFinancialSummary.tsx" ] &&
  [ ! -e "$stage/src/ClosedPairAccount.tsx" ] ||
  { printf '%s\n' 'Expected a fresh retained closed web source tree.' >&2; exit 2; }
patch --dry-run --fuzz=0 -s -d "$stage" -p1 < "$package/standard-web.patch"
patch --fuzz=0 -s -d "$stage" -p1 < "$package/standard-web.patch"
cp "$package/closedPairRecent.ts" "$stage/src/closedPairRecent.ts"
cp "$package/web-activity-fixture.mjs" "$stage/web-activity-fixture.mjs"

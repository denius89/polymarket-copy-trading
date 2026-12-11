#!/bin/sh
# Stage the V3 readers without changing the shared collector runtime.
set -eu
[ "$#" -eq 3 ] || { printf '%s\n' 'Usage: stage-runtime.sh <stock-runtime> <closed-overlay> <empty-stage>' >&2; exit 2; }
package=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
stage=$(CDPATH= cd -- "$3" && pwd -P)
[ -z "$(ls -A "$stage")" ] || { printf '%s\n' 'Expected a new empty stage.' >&2; exit 2; }
for file in hybrid_book.py market_policy.py personal_range.py personal_source.py resolver.py source.py closed_polygon_ingress.py; do
    cp "$1/$file" "$stage/$file"
done
cp "$2/direct_polygon_buy.py" "$stage/direct_polygon_buy.py"
(cd "$stage" && sha256sum -c "$package/baseline.sha256")
patch --dry-run --fuzz=0 -s -d "$stage" -p1 < "$package/runtime.patch"
patch --fuzz=0 -s -d "$stage" -p1 < "$package/runtime.patch"
cp "$package/exchange_v3.py" "$stage/exchange_v3.py"

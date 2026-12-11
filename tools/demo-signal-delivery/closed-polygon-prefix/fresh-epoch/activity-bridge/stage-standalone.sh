#!/bin/sh
# Stage the standalone fallback in an already patched, separate closed gateway.
set -eu
[ "$#" -eq 2 ] || { printf '%s\n' 'Usage: stage-standalone.sh <closed-gateway-stage> <typescript/lib/typescript.js>' >&2; exit 2; }
package=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
stage=$(CDPATH= cd -- "$1" && pwd -P)
target="$stage/pair_activity_preview"
[ ! -e "$target" ] || { printf '%s\n' 'Fallback already staged.' >&2; exit 2; }
patch --dry-run --fuzz=0 -s -d "$stage" -p1 < "$package/standalone-preview-gateway.patch"
mkdir "$target"
cp "$package/standalone/"* "$target/"
node - "$2" "$package/closedPairRecent.ts" "$target/closedPairRecent.js" <<'JS'
const ts=require(process.argv[2]);
const fs=require('node:fs');
const source=fs.readFileSync(process.argv[3],'utf8');
const compiled=ts.transpileModule(source,{compilerOptions:{target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.ES2022}});
fs.writeFileSync(process.argv[4],compiled.outputText,'utf8');
JS
patch --fuzz=0 -s -d "$stage" -p1 < "$package/standalone-preview-gateway.patch"

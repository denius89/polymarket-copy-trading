# Closed preview Activity

## Standard screens on a separate closed origin

Stage a fresh copy of the retained closed React source and its matching UI
package. Run `sh stage-standard-web.sh "$WEB_STAGE"` and build with the
closed profile flags, `VITE_PUBLIC_BASE=/app/`, and
`VITE_SHADOW_CLOSED_PAIR_ACTIVITY=1`. Serve that bundle from the existing
closed gateway configuration in a separate process. Keep the primary
deployment and its assets outside this stage.

The two pinned sessions use their verified current login. Home and Positions
reuse the ordinary financial components with a versioned snapshot of cash,
fees, positions, cost, and reserves. Known market labels come from a
confirmed Activity record for the same condition and token. Sale estimates
require an independent fresh quote and are optional. A different login,
session, or failed lookup clears the financial panel.

Activity first requests the last 50 rows and exposes the earlier archive via
the numeric cursor. A closed reader that only supports numeric cursors can
return an input error, after which the same browser session uses a numeric
tail read. Archive sequence and the existing numbered pages, filters, and
confirmed purchase deduplication are preserved.

Use the signed sidecar and the v2 projection together. For a sealed instance
that already has the v1 bridge, `build-account-upgrade.py` generates a
function-only migration. Run it with the dedicated system ID and
`apply=false` before applying. It requires the exact installed definition,
closed temporary roles and unchanged reader privileges. Apply only after
the paired financial window has sealed its cursor. Keep the source-owned
authentication and the staff access boundary separate.

## Certified archive for the two pinned sessions

After upgrading the reader and before opening the temporary browser preview,
run `archive-read.sql` on the same sealed dedicated database. Use the exact
`dedicated_system_id`, first with `apply=false` and then with `apply=true`.
The install grants the existing peer-only role one additional read function.
It revalidates both histories under the pinned replay rules after DDL, before
the transaction commits. It requires the pair to have valid certificates
before the migration starts and all reader or writer roles to be closed.

The preview routes the two exact Activity paths to the same signed sidecar as
the confirmed purchases. The sidecar verifies source Auth and the dedicated
database authorizes the owner and session pair. A single serializable,
read-only snapshot checks the current certified archive revision and reads
the bounded page, without replaying the full history or increasing the API
deadline. If the certificate is unavailable or changes incompatibly, the
request fails closed. The stock screen retains its ordinary API contract,
numeric cursors and execution ID deduplication.

## Earlier Activity-only React overlay

`web-activity.patch` applies to the retained
`local-data/closed-financial-browser-20261123-private/web` source. Place
`closedPairRecent.ts` at `src/closedPairRecent.ts` and stage the build in a
separate directory. Keep the existing closed preview's build settings and
add `VITE_SHADOW_CLOSED_PAIR_ACTIVITY=1`. Only the two exact personal
Polymarket sessions request this feed. The request uses the normal selected
login and same-origin cookies. The viewer discards recent entries when the
account or session changes or the read fails.

The feed joins the existing Activity filter, sort, and page pipeline.
Confirmed archive entries retain their original sequence and take precedence
over matching recent entries by `executionId`. The bridge does not add
synthetic observations or pagination cursors.

A read-only check on Oracle found that the retained
`index-LlPucYgZ.js` and `index-DCM9ALoG.css` artifacts exist in the active
gateway and match the retained build by SHA-256. The active HTML references
`index-d93436a0.js` instead of that retained JavaScript. The earlier overlay
does not supply the balance, positions, or tail pagination of the standard
screens stage.

## Standalone page for the active closed bundle

Run this after staging the exact 1130 BFF package, solely in the new preview
gateway stage

```sh
sh stage-standalone.sh "$BRIDGE_STAGE" "$TYPESCRIPT_LIB/typescript.js"
```

Open `/closed-pair-activity` on the separate preview origin after signing in
normally on the same origin and in the same tab. The four exact static
routes are enabled only by `polygon-gateway-pair-activity-v1`. The page uses
the existing selected login to resolve the current session, then requests
the authenticated recent API for that session. Balance, positions and
confirmed purchases come from that one dedicated response. The stock
response supplies only the active session ID. It displays no data outside
the allowed pair. It leaves the active bundle, normal Activity and its
pagination unchanged. The standalone page links back to ordinary Activity.

Verified locally with a closed frontend Vite build, TypeScript, the typed
response and archive deduplication fixture, and Python/JavaScript
compilation of the standalone assets. A live browser acceptance requires
the bridge, preview gateway and a normal closed login.

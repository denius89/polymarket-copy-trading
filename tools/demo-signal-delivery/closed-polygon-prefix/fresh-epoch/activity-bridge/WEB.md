# Closed preview Activity

## Retained React source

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
`index-d93436a0.js` instead of that retained JavaScript. Keep the active
bundle until its exact source or overlays are available. The retained patch
builds locally, but does not establish parity with the active JS.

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

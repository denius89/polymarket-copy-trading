# Closed Polymarket Activity bridge

The existing closed Auth database verifies the browser's regular login with
`polygon.current_identity`. The isolated BFF sends only the authenticated
owner UUID and requested session UUID through the dedicated database's Unix
socket. That database is authoritative for the owner and session pair.
The browser never supplies the owner UUID. The dedicated function checks the
authenticated peer role, read-only serializable transaction, exact
owner/session pair, Polymarket venue and physical database scope before using
the pinned canonical projection. Cookies, digests and Auth credentials never
cross into the dedicated database.

The preview route is
`GET /api/sessions/<one-of-two-pair-UUIDs>/activity/recent-confirmed?requestSchemaVersion=v1`.
It returns the `paper-closed-pair-activity-v1` contract. The same dedicated transaction returns the verified cash, available amount,
reserve and open position quantities for that owner. The normal Activity
route and its pagination remain upstream. The recent record stays
available after the dedicated archive confirms the same execution because the
browser's ordinary Activity may use a different archive replica. Display it
only once by matching `executionId` when combining the feeds. An observed
archive or ledger conflict returns `503`. The current pin and immutable
retired receipts are read together. A scope with confirmed executions and no
valid pin returns `503`. A rearm with only skipped or pending signals
returns an empty list. The response is bounded at 50 confirmed executions.

Use [the exact 1130 staging and launch entrypoints](STAGE-1130.md) for the
retained closed gateway and API assets.

## Closed deploy ingredients

1. Build the SQL with `python3 build-install.py > bridge-install.sql`. The
   builder pins the native projection source and fails if it changes. Apply
   `bridge-install.sql` as `postgres` only on the dedicated socket database
   with `psql -X -v dedicated_system_id=<approved-system-id> -f bridge-install.sql`.
   It installs a NOLOGIN role without memberships or table privileges.
2. Run the new BFF process as its own OS identity and mount only the
   `/run/shadow-pm-pair-1208-b-activity` second socket directory for the dedicated database.
   On that database configure the following peer rule before any general rule
   that could match this principal. The database server resolves the process
   UID to its local OS name, which must be unique to this BFF. This file must
   retain the existing TCP rejects and its dedicated socket configuration.

   ```text
   local shadow_v00 polygon_pair_activity_reader peer map=polygon_pair_activity
   ```

   Add a single exact `pg_ident.conf` mapping from that OS name to
   `polygon_pair_activity_reader`. Reload the dedicated configuration and
   apply `activate.sql` with the same system ID and `-v peer_system_user=<exact-os-name>`. The role has no password and
   should remain NOLOGIN until the peer rule is in force. A login expiry does
   not revoke a peer session.
3. Build from the retained closed financial browser sources, applying
   `bff.patch` and placing `dedicated-sidecar.ts` at
   `apps/api/src/activity-live/dedicated-sidecar.ts`. If the gateway already
   contains closed Activity routes, apply the package over that baseline.
   Use API profile `polygon-paper-pair-activity-v1`, `startEnabled=false`,
   signed ingress, the original **closed** Auth/paper database for
   `databaseUrl` and its regular credential verifier file. Configure a new
   private ingress key for the sidecar. The hardcoded second PG pool targets
   only the dedicated Unix socket and uses the scoped reader role without a
   password.
4. In a separate closed preview gateway, use format
   `polygon-gateway-pair-activity-v1`. Its existing upstream settings point
   at the closed stock API. Add a `pairActivity` object with the distinct
   private sidecar `upstreamHost`, `upstreamPort` and `ingressKeyFile`. Only
   the two scoped GETs go to the sidecar. Leave the existing gateways and
   main app untouched. Preserve the regular closed sign-in flow and configure
   the preview origin to match its Auth arrangement. Start with a fresh
   browser session, using ordinary login rather than imported browser state.
5. Check own-session GET for both owners, and confirm the cross-session
   request returns `404`. Finish browser acceptance only after observing the
   ordinary Activity, position, and balance for the confirmed purchase.
   Close this temporary path by stopping the preview/sidecar, disabling the
   role via `ALTER ROLE polygon_pair_activity_reader NOLOGIN`, verifying no
   active reader connections, and removing its dedicated peer mapping.

The package check uses the real signed HTTP handler and PaperService against
fixture responses for two separate connections. Place `http-fixture.mjs` at
the root of the patched build and run it with Node. The SQL fixture runs the
generated migration on an isolated PGlite instance with synthetic schema
rows. Run `node sql-fixture.mjs <PGlite dist/index.js URL> <generated SQL>`.
The SQL check covers effective ACLs, owner filters, an empty rearmed
window, both active and archived confirmed rows and failure on orphan writes. Canonical purchase, remote peer authentication and browser sign-in are
separate live acceptance checks.

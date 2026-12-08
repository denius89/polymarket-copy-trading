# Closed 1130 preview launch

These steps apply only to a new closed preview stage. Prepare a source-only
stage from the retained closed API and gateway images. Keep the existing
archive runtime, 18106 route and current closed Auth services running.

With the API source in `apps/api` and gateway modules at the stage root, run

```sh
sh stage-closed-1130.sh "$BRIDGE_STAGE"
node "$BRIDGE_STAGE/http-fixture.mjs"
```

The staging script activates no service. The exact patch preserves the
existing gateway's restrictions on writes. It keeps both stock archive GETs
on port 18106 and routes only the two exact recent GETs to the distinct
`pairActivity` upstream. Include the README's database installation and
activation steps before trying a browser read.

Run the new sidecar from its own restricted process with the closed source
BFF deployment's regular owner verification config. Mount that configuration
through the existing private mechanism. Its profile must be
`polygon-paper-pair-activity-v1` with `startEnabled=false`, signed ingress,
the source closed paper/Auth DB URL, a distinct private port (for example
18116), and the sidecar ingress key file. The sidecar only listens for the
two recent GETs. In that process use

```sh
POLYGON_API_CONFIG="$BRIDGE_PRIVATE_API_CONFIG" node "$BRIDGE_STAGE/apps/api/src/runtime.ts"
```

Run a new closed gateway process with its own local preview listener and
its existing closed Auth/TLS settings. Preserve the stock paper upstream.
Use format `polygon-gateway-pair-activity-v1` and set `pairActivity`
with the sidecar's private address, same port as above, and matching
dedicated ingress key. Point the launcher at the new private config

```sh
V00_POLYGON_PAPER_ENABLED=1 POLYGON_API_GATEWAY_CONFIG="$BRIDGE_PRIVATE_GATEWAY_CONFIG" \
  python3 "$BRIDGE_STAGE/gateway_serve.py"
```

Prepare a **second** PostgreSQL socket after the financial trial has stopped
and its cursor is recorded. Preserve the existing `dedicated_socket` directory,
socket inode permissions and ownership at UID/GID 999, mode 0700. The financial
worker validates both paths. The current effective settings are:

| Setting | Effective value | Source |
|---|---|---|
| `listen_addresses` | Empty | PostgreSQL process argument |
| `unix_socket_permissions` | `0700` | PostgreSQL process argument |
| `unix_socket_directories` | `/var/run/postgresql, /var/lib/postgresql/data/dedicated_socket` | `postgresql.auto.conf` |

Create the dedicated container's third socket directory
`/var/lib/postgresql/data/activity_socket`. While preserving the two existing
entries, add this directory to `unix_socket_directories`. This is a postmaster
setting, so the change takes effect after a scoped restart of the same
network-none database container. Preserve the process arguments
`listen_addresses=` and `unix_socket_permissions=0700` during that restart.
The base config contains a non-effective wildcard listener, so check the
effective blank listener and container network after restart.

Adjust permissions on **only the new socket** after PostgreSQL creates it.
Use directory 0710 and socket 0770 with an exclusive sidecar group, or the
equivalent per-UID permission available locally. Do not change the global
socket mode. Mount only the new directory as
`/run/shadow-pm-pair-1208-b-activity` in the sidecar. The runtime UID must
resolve to the exact OS name in the PostgreSQL container's NSS lookup.
Confirm the sidecar can connect through the new peer mapping, a different
UID cannot connect as the reader, and the financial socket stays 0700.
A restart recreates the new socket with mode 0700. Recheck and restore access
on that new socket before reopening the preview.

The current postmaster cannot add another Unix bind address on reload.
The shared mode-0700 socket stays private throughout. A standalone proxy
would require a privileged broker that can reach the financial socket and
would replace the direct peer identity. This package uses the second
native socket.

After a confirmed trial, use each owner's normal closed login and compare
the recent response's execution ID to the matched position and its one
cash posting. If the stock Activity also displays that execution, the UI
matches by execution ID. Rereading the independent and archived views must
neither alter balances nor create a second row. An expired trial with no
purchases still permits owner, cross-owner, load and pagination verification
with an empty recent list.

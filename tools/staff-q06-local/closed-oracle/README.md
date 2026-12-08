# Q06 on a closed Oracle recovery copy

Use the staff runtime and SQL kit from the same Git candidate. Apply
`q06-unix-socket.patch` to the staged staff API source and
`q06-existing-snapshot-compat.patch` to the copied SQL kit. The second overlay
expects the source's standard `polygon.pilot_staff_snapshot(uuid)` and keeps
its validation. This combination is for an exact, disposable two-session
restore with the existing financial projection and no `pilot_staff` schema.
The default staff runtime and production migration path are separate.

Restore the two sessions inside Oracle from the same verified read-only
snapshot. Keep the restored PostgreSQL container on Docker network
`none`, with blank `listen_addresses` and cluster name
`cct_q06_closed_pair`. Expose the clone's dedicated socket to the two
staff runtimes as `/run/q06-db` and restrict it to the distinct staff service
group. Supply separate, temporary SCRAM credentials for the auth and read
roles. Use the existing staff mTLS gateway on an internal network without
published ports. Run the staff SQL installation and operator activation
only on the verified copy. Dates and credentials belong to the temporary
configuration.

Open the two sessions once after normal staff login. Compare their
session, settings and snapshot IDs and their exact cash, reserves, fees,
position quantities and cost to the source. Confirm that each successful
read produced one linked `session_read` audit event and an ordinary user
credential received `401 AUTH_REQUIRED`. Close the pilot through its
ordinary action, check there are no staff connections or enabled login
roles and remove the temporary copy and credentials.

See [the 8 December closed Oracle verification](../../../docs/sprints/2026-12-08-paper-production-release-result.md#архив-активности-и-q06).

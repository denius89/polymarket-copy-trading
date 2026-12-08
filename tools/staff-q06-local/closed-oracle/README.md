# Q06 on a closed Oracle recovery copy

Assemble a new package from the candidate Git commit.

```sh
python3 tools/staff-q06-release/assemble.py HEAD /tmp/staff-q06-closed-oracle --closed-oracle-recovery
```

The assembly applies the two recovery overlays and records the result in
`release-lock.json`. The snapshot adapter expects the source's standard
`polygon.pilot_staff_snapshot(uuid)` and keeps its validation. This profile
is for an exact, disposable two-session restore with the existing financial
projection and no `pilot_staff` schema. The optional profile leaves the
default package unchanged.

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

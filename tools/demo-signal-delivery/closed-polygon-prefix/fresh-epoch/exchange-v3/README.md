# ExchangeV3 on the closed Polymarket pair

This package extends the sealed two-session validation runtime. It does not configure the public application or an order submission client.

- The reader records confirmed ExchangeV3 fills alongside the existing CTF exchanges. Both lanes retain their last confirmed block and chain to it on restart.
- Protocol V2 market binding verifies the condition, position module and both outcome identifiers against Gamma and the versioned CLOB market. The shared book broker requires matching V2 order books.
- The initial execution scope is a paid taker BUY with a verified 0.05 fee profile and a simulated fill at a single price. Fee evidence comes from the matching taker fill log in the receipt. The estimate uses the verified round-down rule at five decimal places. Multiple prices require aggregate effective-price fee support before they can be enabled.
- Books use the public CLOB HTTPS client with the existing JSON headers and timeouts. On the closed Oracle host the old token returned a structured 404. Two open Protocol V2 markets returned 200 for book, market and fee-rate reads.

Stage with `stage-runtime.sh` using the pinned baseline and a new empty directory. Review `install-log-shape.sql` on the dedicated database with `-v apply=false` before applying. The SQL checks the database scope, inactive write window, current certificates and original validator definitions. Existing settlement, idempotency and freshness controls are retained.

Sources: [Official Polymarket TypeScript client](https://github.com/Polymarket/ts-sdk), [ExchangeV3 on Polygon](https://polygonscan.com/address/0xe3333700ca9d93003f00f0f71f8515005f6c00aa).

## Closed Oracle observation on December 8, 2026

On two open Protocol V2 markets, the default urllib request received HTTP 403 while the existing JSON client received HTTP 200 on the same book URLs. The older token returned the venue's structured 404. The open sports market returned the V2 book, fee rate 0.05, floor-to-five precision and a 1,000 ms venue delay in the staged runtime.

Signal 52127 was pinned but never claimed. A marker from an earlier window blocked the runner before requesting its book. The two jobs and original balances were verified, the expired pin was recorded with its cursors, and the previous marker was retained outside the active path.

Signal 52358 reached both sessions from Polygon block 98701648. The publisher took 4,481 ms from the block timestamp. The readers started at 5,574 and 5,575 ms and verified the taker event in 626 and 589 ms respectively. The first lease was acquired at 29,431 ms. The second session expired before a lease. Neither produced a verified execution book, financial intent, buy event or debit. The balances remained 100.050344 and 140.000187 virtual USD. The independently stored source checkpoints are 98701648 and 98446190. All temporary database logins were disabled.

Shared-book purchase acceptance remains open. Time the certified account lookup and pre-book lease separately, then repeat against a new signal. Keep the 30-second source deadline and the book freshness and idempotency checks in force.

## Admission and recording checks

The closed pin permits one signal only. An earlier unleased event from the same
verified epoch stays in the archive queue without holding the pinned signal to
its expiry. An earlier lease, issued admission, command or financial intent
still follows the original blocking rules. The two workers time account lookup
and claim separately. The canonical block reader uses the full block key. The
quote issuer can retry once with the same quote and lease after a confirmed
PostgreSQL serialization rollback inside the original book deadline.

| Signal | Shared book after block | Closed Oracle result |
| --- | ---: | --- |
| 52600 | 16.87 s | Both received one snapshot. A newer book update arrived before either financial check opened. |
| 52747 | 9.82 s | Both received one snapshot. The issuer rolled back for one session and the canonical check timed out for the other. |
| 53267 | 6.32 s | Both received and durably recorded the same quote snapshot. Neither committed a purchase. One writer rolled back on serialization in `live_buy_core.reserve`. The other reached apply after book expiry. |

For 53267, account lookup took 82–101 ms and 63 ms. The successful claims took
511 ms and 702 ms. A confirmed issuer retry completed with the original snapshot.
Both virtual balances and prior positions were unchanged, with zero purchases or
debits from the three signals. Temporary services and logins were closed. The
shared-book settlement acceptance remains open pending the financial writer's
cross-session serialization fix.

## Closed post-book writer turn

The closed pair uses an exclusive writer turn from immediately before opening
the issuer transaction through the financial commit or confirmed rollback. The
turn starts after the shared-book rendezvous and preserves separate database
identities. Waiting consumes the original two-second book validity period.
Issuer and writer statements also receive its remaining time as a deadline.
A server-confirmed issuer timeout is rolled back without a retry.

The epoch admission check uses indexed immutable event rows after comparing them
against all corresponding retained blocks, including the source namespace.
The state-plan variant keeps the stock financial calculation and compares its
result with every persisted snapshot in the two demo histories.

| Signal | Shared book after block | Observed outcome |
| --- | ---: | --- |
| 53665 | 9.52 s | First writer reached its final check after 1,552 ms. The book had changed. The other writer waited 1,574 ms and did not finish issuance. |
| 54268 | 6.63 s | Both saw one snapshot. A newer book update arrived before either issuer opened. |
| 54615 | 8.63 s | Both persisted quotes using one book. The first writer took 1,268 ms to its final check and rolled back after a newer book update. The other waited 1,270 ms and its apply timed out in the original book window. No post-book serialization failure was observed for either writer. |

The latest run retained two quotes with the same book, zero purchase
executions, zero new purchase events and zero cash postings. Demo balances
remained 100.050344 and 140.000187 virtual USD. They retained 14 and 7 open
positions. The confirmed and archive SQL cursors remained at 98704141 and
98462702, respectively. All temporary financial roles, readers and the
browser tunnel were closed. Paired settlement within two seconds is still
open. A serialized writer needs a shorter financial path before both accounts
can reliably commit on a single snapshot.

## Pre-book history and version check

Install the four scoped SQL patches in order: `receipt-history-tail.sql`,
`receipt-command-prefix.sql`, `receipt-reserve-snapshot.sql`, then
`receipt-reserve-day.sql`. Check each with `apply=false` on the closed
database before applying. This package depends on the pinned dedicated
writer, original compose definitions and scoped certificates.

Before requesting the book, the claim certifies the original financial and
command history, current account version and snapshot, and current quota-day
reserve calculation. The writer checks those prior records again by digest and
runs the existing validations on the two new commands, their receipts and new
financial records. A changed history or account version invalidates the
attempt. A quota-day change falls back to the original calculation. The
original book check, 2 s book deadline and 30 s signal deadline remain in force.

| Signal | Shared book after block | Observed outcome |
| --- | ---: | --- |
| 55381 | About 6.5 s | Both prepared history. A newer book update blocked one writer and original command validation timed out in the other. |
| 55749 | 7.97 s | A newer book update blocked the first final check. The second exhausted its remaining write time. |
| 55928 | 8.53 s | The first final check refused the changed book. The second timed out in reserve state calculation. |
| 56086 | 6.16 s | The first reached the final check in 1.06 s, after a book update. The second reached its write deadline. |
| 56457 | 6.70 s | Both received one snapshot. The first reached the final check in 1.17 s, after a newer delta. The second waited 1.22 s for the writer and rolled back within the remaining 0.77 s. |

The last signal produced zero financial intents, executions or cash postings.
The accounts stayed at versions 29 and 19 with 100.050344 and 140.000187
virtual USD and 14 and 7 open positions, respectively. No new purchase could
appear in Activity. The live and archive checkpoints were retained at
98705511 and 98474430. The trial and ingress services were stopped and no
temporary database login remained enabled. Paired acceptance remains open.
The remaining bottleneck is the serial writer after receiving the shared book.

## Parallel account writers on closed Oracle

Apply `stage-parallel-post-book.py` to the pinned serialized quote adapter
to remove its pair-wide post-book lock. Each worker retains the pre-book
account lock through commit, the original SERIALIZABLE PostgreSQL
transactions, the verified issuer rollback policy, and the final check of
the same book. The two-second book and 30-second signal limits remain in
effect.

On December 8 the first eligible ExchangeV3 signal, 56643, delivered one
book to both sessions 7,860 ms after the Polygon event. Both writers started
with a measured wait of 0 ms and 1,993 ms remaining. PostgreSQL reported
serialization conflicts during insertion of a reserve admission for the
second account and insertion of a financial intent for the first. The second
account retried its issuer and timed out during apply within the original
deadline. Both persisted quotes refer to the same snapshot. Neither
committed a purchase.

The ordinary Activity read returned both accounts at their prior balances of
100.050344 and 140.000187 virtual USD and with 14 and 7 open positions.
There were zero new Activity purchases, matching positions or debits for
this signal. The financial account versions stayed at 29 and 19. The
isolated cursors remained at 98706091 and 98477742. The temporary collectors
were stopped and no temporary database login remained enabled. The
cross-account conflict inside PostgreSQL still blocks paired acceptance.

## PostgreSQL account partitions on closed Oracle

`partition-account-storage.sql` moves quote, purchase, posting, snapshot and
delivery rows into account-specific LIST partitions on the closed two-demo
database. It runs in a single transaction with `apply=false` as a rollback
preflight. Keep an owner-only backup before committing. The migration
validates equality of all moved rows, reconstructs the original key timing
and row guards, and revalidates both accounts against the prior financial
digest. Global immutable IDs remain unique via registry constraints in the
same transaction as the account write. The quote-to-admission foreign key
also verifies the account. Logical foreign keys receive new names.

On December 8 the closed database had 23 partitioned tables and 46
account-specific leaves. None of the leaves had non-owner grants, and all
copied row triggers and rebuilt foreign keys passed the catalog check.
The query planner pruned the other account's partition for quote admissions
and financial intents. A pre-migration archive stayed on the closed host
and was read through PostgreSQL's restore utility without restoring it.

For fresh ExchangeV3 signal 56746, both workers got the same book 7.69 s
after the Polygon event and started with 0 ms of writer wait. Exactly one
quote was persisted in each account's physical partition. PostgreSQL did
not report a serialization conflict for either worker on this signal.
Both accounting statements timed out within the 2 s book window. One
expired in the command-history digest inside the purchase flush. The other
expired while building the settlement snapshot. Neither reached the final
book check or a purchase commit.

The user-facing Activity read confirmed zero new purchases for the signal.
The accounts kept 14 and 7 open positions, zero new debits and available
balances of 100.050344 and 140.000187 virtual USD. The saved live and archive
cursors were 98706885 and 98480014. The temporary workers were stopped and
all temporary database logins were disabled. Paired purchase acceptance
remains open. Measure and shorten the per-account accounting and flush
work inside the original book deadline.

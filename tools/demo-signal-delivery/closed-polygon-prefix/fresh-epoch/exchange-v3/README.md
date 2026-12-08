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

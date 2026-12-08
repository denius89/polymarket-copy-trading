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

# ExchangeV3 on the closed Polymarket pair

This package extends the sealed two-session validation runtime. It does not configure the public application or an order submission client.

- The reader records confirmed ExchangeV3 fills alongside the existing CTF exchanges. Both lanes retain their last confirmed block and chain to it on restart.
- Protocol V2 market binding verifies the condition, position module and both outcome identifiers against Gamma and the versioned CLOB market. The shared book broker requires matching V2 order books.
- The initial execution scope is a paid taker BUY with a verified 0.05 fee profile and a simulated fill at a single price. Fee evidence comes from the matching taker fill log in the receipt. The estimate uses the verified round-down rule at five decimal places. Multiple prices require aggregate effective-price fee support before they can be enabled.
- Books use the public CLOB HTTPS client with the existing JSON headers and timeouts. On the closed Oracle host the old token returned a structured 404. Two open Protocol V2 markets returned 200 for book, market and fee-rate reads.

Stage with `stage-runtime.sh` using the pinned baseline and a new empty directory. Review `install-log-shape.sql` on the dedicated database with `-v apply=false` before applying. The SQL checks the database scope, inactive write window, current certificates and original validator definitions. Existing settlement, idempotency and freshness controls are retained.

Sources: [Official Polymarket TypeScript client](https://github.com/Polymarket/ts-sdk), [ExchangeV3 on Polygon](https://polygonscan.com/address/0xe3333700ca9d93003f00f0f71f8515005f6c00aa).

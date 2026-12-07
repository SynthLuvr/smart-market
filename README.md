# sm.sh — smart market orders for Kraken

Place a "smart market" order by walking a short-lived GTD limit order across
the spread until it fills:

1. Quote a limit at the order-book midpoint (50% of the way bid → ask).
2. Poll `ClosedOrders`; if the order expired or only partially filled, re-quote
   one step more aggressively and repeat with the remaining amount, until the
   remaining value drops below the dust floor.

## Usage

```bash
sm.sh AMOUNT|all [-p PAIR] [-c CURRENCY] [-s] [-v]

sm.sh 50                    # buy 50 EUR worth of ETH (default pair XETHZEUR)
sm.sh all                   # buy with the entire EUR balance
sm.sh all -s                # sell the entire ETH balance
sm.sh all -p XBTUSD         # trade the entire USD balance (buy side)
sm.sh 25 -c USD             # buy 25 USD worth (converted to EUR at the ECB rate)
sm.sh all -v                # dry run: resolve + validate, submit nothing
```

Requires: `kraken` CLI (>= 0.4), `jq`, `bc`, `curl`, bash 4+. `PAIR` defaults
to `$CLIKRAKEN_DEFAULT_PAIR` or `XETHZEUR`.

## Trading your entire balance (`all`)

`AMOUNT=all` trades the entire balance of the side being traded — the quote
currency (e.g. EUR) for buys, the base currency (e.g. ETH) for sells. The
order size is computed exactly, without a hand-picked safety buffer:

- **Buys** spend `balance / (1 + taker_fee)`. Kraken refuses a buy whose cost
  plus fee exceeds the quote balance, and fees are charged in the quote
  currency (`oflags fciq`), so `cost + fee` then exhausts the balance almost
  exactly. `taker_fee` is the account's real tier rate from the TradeVolume
  API (`kraken volume --pair`); if that cannot be read, a conservative
  fallback (`TAKER_FEE_FALLBACK = 0.004`) is used.
- **Sells** offer the full base balance, floored to the pair's volume
  precision. Sell fees are charged in the quote currency, so nothing needs to
  be reserved.
- The size is **re-derived from the live balance before every placement**, so
  fees, partial fills and price drift are absorbed automatically. The walk
  ends when the remaining balance can no longer meet the pair's `ordermin` /
  `costmin`, or drops below `MINIMUM_PURCHASE` (2 EUR by default).
- Note: Kraken's `AddOrder --validate` does **not** check funds (an order
  costing far more than the balance "validates" cleanly — only parameter
  errors are caught), which is why the exact size is computed rather than
  probed.

`-c`/`--currency` does not apply with `all` (the currency is determined by the
pair's quote or base side); passing a mismatching `-c` is a hard error.

## Tuning

| Constant | Default | Meaning |
|---|---|---|
| `MID_POSITION_INCREMENT` | 10 | mid-position step per re-quote (0 = bid, 100 = ask) |
| `STARTING_MID_POSITION` | 50 | where in the spread the first quote sits |
| `MINIMUM_PURCHASE` | 2 | dust floor: stop when the remaining value is below this |
| `ORDER_EXPIRATION_SECONDS` | 30 | GTD lifetime per quote |
| `SECONDS_BETWEEN_STATUS_CHECKS` | 5 | ClosedOrders polling interval |
| `TAKER_FEE_FALLBACK` | 0.004 | fee assumption when the tier lookup fails |

Per-pair precision (`pair_decimals`/`lot_decimals`), minimums (`ordermin`/
`costmin`) and base/quote currencies are read from the API at runtime.

## Testing

```bash
./test
```

Runs the scenario suite in `tests/` against a **stub `kraken` CLI**
(`tests/bin/kraken`) that emulates the venue rules the script depends on:
funds checks including fees, `ordermin`/`costmin` rejections, and scripted
fill plans (`full`, `partial:0.5`, `none`, `reject` — one line per order in a
`plan.txt` consumed by the stub). Every scenario drives the real `sm.sh` end
to end and asserts on placed orders, balances, and log output. Nothing in the
suite touches the network or a real account.

Covered scenarios include: buy-all single-shot and multi-step walks, sell-all
volume flooring, dust-floor and ordermin graceful stops on both sides, venue
rejections with re-resolve-and-retry, `--validate` dry runs, fee-tier
fallback behavior, `-c` guards, usage errors, and a golden test pinning the
explicit-amount order sizing.

To add a scenario: append a block to `tests/run-tests.sh` — `setup` a fixture
dir (balances, fill plan), `run` the script with arguments, assert on
`placed`/`rejects`/`bal`/output. Per-scenario state lands in `tests/runs/`
(gitignored) for debugging.

## Provenance

Extracted from the clikraken repository, where it lived as a companion
script, into this standalone project.

## License

Apache License 2.0 — see [LICENSE](LICENSE).

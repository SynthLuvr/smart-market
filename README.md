# sm.sh — smart market orders for Kraken

A small, dependency-light shell script that places a market-quality order on
[Kraken](https://kraken.com) without paying the market-order spread premium.
It does this by walking a short-lived GTD limit order across the spread until
it fills:

1. Quote a limit at the order-book midpoint (50% of the way bid → ask).
2. Poll `ClosedOrders`; if the order expired or only partially filled, re-quote
   one step more aggressively and repeat with the remaining amount, until the
   remaining value drops below the dust floor.

> ⚠️ **Warning — this script trades real funds.** It places live orders on
> your Kraken account and, with `AMOUNT=all`, will happily spend or offer your
> *entire* balance of the traded side. There is no warranty of any kind
> (see [LICENSE](LICENSE)). Start with `sm.sh 1 -v` (dry run), then small
> explicit amounts, and read [How it works](#how-it-works) before going
> anywhere near `all`.

## Features

- **Spread-aware market entry** — fills near the mid rather than sweeping the
  book like a naive market order.
- **Exact `all` sizing** — trades the entire quote or base balance with no
  hand-picked safety buffer, using the account's *real* fee tier.
- **Venue rules respected at runtime** — pair precision, `ordermin`/`costmin`
  and base/quote currencies are read from the API, so orders are never
  rejected for excess precision.
- **Fail-safe defaults** — unknown fee tiers fall back to a conservative
  assumption; rejected orders stop the walk and leave the remaining balance
  untouched rather than retrying blindly.
- **Dry-run mode** (`-v`) resolves and validates everything without
  submitting an order.
- **Fully offline test suite** — every scenario runs against a stub Kraken
  CLI; no network, no real account.

## Requirements

- bash 4+
- The `kraken` CLI (≥ 0.4) from the
  [clikraken](https://github.com/zertrin/clikraken) project — `pip install
  clikraken` — with your API key configured
- [`jq`](https://jqlang.github.io/jq/)
- [`bc`](https://www.gnu.org/software/bc/)
- `curl`

`PAIR` defaults to `$CLIKRAKEN_DEFAULT_PAIR` or `XETHZEUR`.

## Installation

```bash
git clone https://github.com/SynthLuvr/smart-market.git
cd smart-market
./sm.sh 1 -v          # dry run against the default pair
```

Nothing else to install — `sm.sh` is a single self-contained script. Copy or
symlink it somewhere on your `PATH` if you like:

```bash
ln -s "$PWD/sm.sh" ~/.local/bin/sm
sm 50
```

## Usage

```
sm.sh AMOUNT|all [-p PAIR] [-c CURRENCY] [-s] [-v]
```

```bash
sm.sh 50                    # buy 50 EUR worth of ETH (default pair XETHZEUR)
sm.sh all                   # buy with the entire EUR balance
sm.sh all -s                # sell the entire ETH balance
sm.sh all -p XBTUSD         # trade the entire USD balance (buy side)
sm.sh 25 -c USD             # buy 25 USD worth (converted to EUR at the ECB rate)
sm.sh all -v                # dry run: resolve + validate, submit nothing
```

| Option | Meaning |
|---|---|
| `AMOUNT` | Amount to trade, in `-c CURRENCY` (default EUR), or the literal `all` |
| `-p, --pair PAIR` | Currency pair (default: `$CLIKRAKEN_DEFAULT_PAIR` or `XETHZEUR`) |
| `-c, --currency CURRENCY` | Currency of `AMOUNT` (default EUR; not valid with `all`) |
| `-s, --sell` | Sell instead of buy |
| `-v, --validate` | Validate inputs only; submit nothing |
| `-h, --help` | Show help |

## How it works

### The walk

Each cycle quotes a GTD limit (`--expire-time +30`), polls `ClosedOrders`,
and then — for any unfilled remainder — steps one `MID_POSITION_INCREMENT`
(10 points, 0 = bid, 100 = ask) closer to the aggressive side and repeats.
The walk ends when the remaining value drops to/below `MINIMUM_PURCHASE`
(2 EUR), or the remaining volume/cost falls below the pair's `ordermin` /
`costmin`. Buys step toward the ask, sells toward the bid.

### Trading your entire balance (`all`)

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
  fees, partial fills and price drift are absorbed automatically.
- Note: Kraken's `AddOrder --validate` does **not** check funds (an order
  costing far more than the balance "validates" cleanly — only parameter
  errors are caught), which is why the exact size is computed rather than
  probed.
- `-c`/`--currency` does not apply with `all` (the currency is determined by
  the pair's quote or base side); passing a mismatching `-c` is a hard error.

## Tuning

All constants live at the top of `sm.sh`:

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

CI runs the same suite plus `shellcheck` on every push (see
`.github/workflows/ci.yml`).

## Project layout

```
sm.sh               the script
test                entry point: runs the suite
tests/run-tests.sh  the scenario suite
tests/bin/kraken    stub Kraken CLI used by the suite
```

## Provenance

`sm.sh` originates from a companion script that lived in the
[clikraken](https://github.com/zertrin/clikraken) repository and has since
been extracted into this standalone project and developed independently.

## Contributing

Issues and pull requests are welcome. Please make sure `./test` and
`shellcheck -S warning sm.sh tests/run-tests.sh tests/bin/kraken test` pass
before submitting.

## License

Licensed under the [Apache License, Version 2.0](LICENSE). This project
includes code derived from clikraken (Apache License 2.0, © 2016 Marc
Gallet); see [NOTICE](NOTICE) for attribution details.

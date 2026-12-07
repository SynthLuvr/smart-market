#!/usr/bin/env bash
#
# sm.sh — place a "smart market" order by walking a short-lived limit order
# across the spread until it fills.
#
# Algorithm:
#   1. Quote a limit at the order-book midpoint (50% of the way bid -> ask).
#   2. Poll ClosedOrders; if it expired or only partially filled, re-quote one
#      MID_POSITION_INCREMENT step more aggressively and repeat with the
#      remaining amount, until <= MINIMUM_PURCHASE is left.
#
# Kraken rejects prices/volumes that exceed a pair's allowed decimal places, so
# each pair's real pair_decimals/lot_decimals are read from the API, falling
# back to 6/12 if the lookup fails.
#
# AMOUNT is given in --currency (default EUR); non-EUR amounts are converted at
# the ECB reference rate (frankfurter.app). AMOUNT may also be "all": trade the
# entire balance of the side being traded — the quote currency (e.g. EUR) for
# buys, the base currency (e.g. ETH) for sells.
#
# "all" sizing, without a hand-picked buffer:
#   - Buys: Kraken refuses a buy whose cost + fee exceeds the quote balance,
#     and fees are charged in the quote currency (oflags fciq). The largest
#     buyable cost is therefore balance / (1 + taker_fee), with taker_fee read
#     from the account's real tier via the TradeVolume API.
#   - Sells: offer the full base balance floored to the pair's volume
#     precision; sell fees are charged in the quote currency, so no volume
#     needs reserving.
#   - The size is re-derived from the live balance before every placement, so
#     fees, partial fills and price drift are absorbed automatically. The walk
#     ends when the remaining balance can no longer meet ordermin/costmin, or
#     drops below MINIMUM_PURCHASE.
#   - AddOrder --validate does NOT check funds (verified empirically), so the
#     exact size must be computed, not probed.
#
# Usage: sm.sh AMOUNT|all [-p PAIR] [-c CURRENCY] [-s] [-v]
# Requires: kraken, jq, bc, curl.
#
# Copyright 2026 SynthLuvr
# Derived from a companion script that lived in the clikraken project
# (https://github.com/zertrin/clikraken), Apache License 2.0.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

MID_POSITION_INCREMENT=10
MINIMUM_PURCHASE=2
ORDER_EXPIRATION_SECONDS=30
SECONDS_BETWEEN_STATUS_CHECKS=5
STARTING_MID_POSITION=50

# Conservative taker-fee assumption (decimal, 0.004 = 0.4%), used only when the
# account's real tier rate cannot be read. Buy-"all" reserves cost + fee
# against the balance, so overestimating merely leaves a little extra unspent,
# while underestimating risks an EOrder:Insufficient funds rejection.
TAKER_FEE_FALLBACK=0.004

# Fallbacks for when the pair lookup fails.
PRICE_DECIMALS=6
VOLUME_DECIMALS=12

FX_URL="https://api.frankfurter.app/latest"

# Per-pair values resolved by load_pair_details(). Empty minimums mean unknown,
# and the checks that depend on them are skipped.
PRICE_DP="$PRICE_DECIMALS"
VOL_DP="$VOLUME_DECIMALS"
ORDERMIN=""
COSTMIN=""
PAIR_BASE=""
PAIR_QUOTE=""
TAKER_FEE="$TAKER_FEE_FALLBACK"

log_info() { printf '%-8s - %s\n' "INFO"    "$*"; }
log_warn() { printf '%-8s - %s\n' "WARNING" "$*" >&2; }
die()      { printf '%-8s - %s\n' "CRITICAL" "$*" >&2; exit 2; }

# Bash arithmetic cannot compare fractional values.
dec_gt() { (( $(bc <<< "$1 > $2") )); }
dec_le() { (( $(bc <<< "$1 <= $2") )); }
dec_lt() { (( $(bc <<< "$1 < $2") )); }

# bc drops the leading zero on fractions (".5"); restore it.
leading_zero() { sed 's/^\./0./; s/^-\./-0./'; }

format_eur() { bc -l <<< "scale = 2; ($1) / 1" | leading_zero; }

# jq may print tiny balances in exponent notation (1.5e-07), which bc cannot
# parse, so normalize through awk.
to_bc() {
  local val="$1"
  if [[ "$val" == *[eE]* ]]; then
    printf '%s' "$val" | awk '{ printf "%.12f", $1 }' | sed 's/0*$//; s/\.$//'
  else
    printf '%s' "$val"
  fi
}

# Round VALUE to DECIMALS places (arbitrary precision via bc).
round_to() {
  local val="$1" dp="$2" out
  out=$(bc -l <<EOF
define r(v, d) {
  auto m, f, i;
  scale = d + 12;
  m = 10 ^ d;
  f = v * m;
  scale = 0;
  i = f / 1;            /* truncate toward zero */
  scale = d + 12;
  if (f >= 0) {
    if (f - i >= 0.5) i = i + 1;
  } else {
    if (i - f > 0.5) i = i - 1;
  }
  return (i / m);
}
r($val, $dp)
EOF
)
  printf '%s' "$out" | leading_zero
}

# Truncate VALUE to DECIMALS places. Balances must never be rounded up past
# what the account actually holds.
floor_to() {
  local val="$1" dp="$2" out
  out=$(bc -l <<EOF
scale = 12
m = 10 ^ $dp
f = $val * m
scale = 0
i = f / 1
scale = $dp
i / m
EOF
)
  printf '%s' "$out" | leading_zero
}

# Read a pair's price/volume precision, minimum order size and cost, and
# base/quote currencies, so orders aren't rejected for excess precision and
# "all" sizing can respect the venue minimums.
load_pair_details() {
  local pair="$1" info key
  if info=$(kraken pairs --pair "$pair" -o json 2>/dev/null); then
    PRICE_DP=$(printf '%s' "$info" | jq -r 'to_entries[0].value.pair_decimals // empty')
    VOL_DP=$(printf '%s'  "$info" | jq -r 'to_entries[0].value.lot_decimals // empty')
    ORDERMIN=$(to_bc "$(printf '%s' "$info" | jq -r 'to_entries[0].value.ordermin // empty')")
    COSTMIN=$(to_bc "$(printf '%s' "$info" | jq -r 'to_entries[0].value.costmin // empty')")
    key=$(printf '%s' "$info" | jq -r 'to_entries[0].key // empty')
    if [[ "$key" == */* ]]; then
      PAIR_BASE="${key%%/*}"
      PAIR_QUOTE="${key##*/}"
    fi
  fi
  PRICE_DP=${PRICE_DP:-$PRICE_DECIMALS}
  VOL_DP=${VOL_DP:-$VOLUME_DECIMALS}
  if [[ -z "$PAIR_BASE" || -z "$PAIR_QUOTE" ]]; then
    # API lookup failed: guess from a legacy pair name such as XETHZEUR.
    local p="${pair^^}"
    p="${p#X}"; p="${p#Z}"
    PAIR_BASE="${p:0:$(( ${#p} / 2 ))}"
    PAIR_QUOTE="${p:$(( ${#p} / 2 ))}"
    PAIR_QUOTE="${PAIR_QUOTE#Z}"
    PAIR_QUOTE="${PAIR_QUOTE#X}"
    log_warn "Could not resolve ${pair} currencies from the API; guessing ${PAIR_BASE}/${PAIR_QUOTE}"
  fi
  log_info "Pair ${pair}: price precision ${PRICE_DP}, volume precision ${VOL_DP}"
}

# Return AMOUNT expressed in EUR; other currencies are converted at the live
# ECB reference rate.
convert_to_eur() {
  local amount="$1" currency="${2^^}" rate
  if [[ "$currency" == "EUR" ]]; then
    printf '%s' "$amount"
    return
  fi
  rate=$(curl -fsL "${FX_URL}?from=${currency}&to=EUR" \
    | jq -r '.rates.EUR // empty' 2>/dev/null) || rate=""
  [[ -n "$rate" ]] || die "Could not fetch FX rate for ${currency}->EUR"
  round_to "$amount * $rate" 2
}

# Print the current balance of a currency in bc-safe form (0 if never held).
# Tolerates envelope shapes and legacy Kraken asset keys (ZEUR, XETH, ...)
# as well as the CLI's normalized ones (EUR, ETH).
get_balance() {
  local cur="${1^^}" response balance
  if ! response=$(kraken balance -o json 2>/dev/null); then
    die "Failed to fetch account balance"
  fi
  balance=$(printf '%s' "$response" | jq -r --arg c "$cur" '
    (.venue.balance? // .result.balance? // .balance? // .) as $m
    | ($m[$c] // $m[("X" + $c)] // $m[("Z" + $c)]
       // $m[("XX" + $c)] // $m[("XZ" + $c)] // empty)
    | (if type == "number" then tostring else . end)' 2>/dev/null)
  [[ -n "$balance" ]] || balance=0
  to_bc "$balance"
}

# Set TAKER_FEE to the account's real taker rate (decimal) for PAIR. Falls back
# to a conservative default because underestimating the fee risks an
# Insufficient funds rejection.
load_taker_fee() {
  local pair="$1" response pct
  TAKER_FEE="$TAKER_FEE_FALLBACK"
  if response=$(kraken volume --pair "$pair" -o json 2>/dev/null); then
    pct=$(printf '%s' "$response" | jq -r '.fees | to_entries[0].value.fee // empty' 2>/dev/null)
    if [[ -n "$pct" ]]; then
      TAKER_FEE=$(round_to "$(to_bc "$pct") / 100" 4)
      log_info "Taker fee for ${pair} at this account's tier: ${pct}%"
      return
    fi
  fi
  log_warn "Could not read the account's fee tier; assuming taker fee ${TAKER_FEE_FALLBACK}"
}

# Print the best price on one side (asks/bids) of an order book, tolerating
# both the current flat shape and legacy nested/result-wrapped ones.
book_best_price() {
  jq -r --arg side "$1" '
    [ .. | objects | select(has($side)) | .[$side][] ]
    | map(if type == "object" then (.price? // .[0]?) else .[0] end)
    | .[0] // empty'
}

# Return a limit price at the given mid position (0 = bid, 100 = ask).
get_mid_price() {
  local pair="$1" mid_position="$2" orderbook ask bid
  if ! orderbook=$(kraken orderbook "$pair" --count 1 -o json 2>/dev/null); then
    die "Failed to fetch order book for ${pair}"
  fi
  ask=$(printf '%s' "$orderbook" | book_best_price asks)
  bid=$(printf '%s' "$orderbook" | book_best_price bids)
  [[ -n "$ask" && -n "$bid" ]] || die "Order book for ${pair} had no ask/bid"
  round_to "${bid} + (${ask} - ${bid}) * (${mid_position} / 100)" "$PRICE_DP"
}

# Buys step toward the ask (+), sells toward the bid (-).
next_mid_position() {
  printf '%s\n' $(( $1 + ($2 ? -MID_POSITION_INCREMENT : MID_POSITION_INCREMENT) ))
}

# Place a GTD limit order for VOLUME (already at the pair's volume precision).
# Sets PLACED_TXID when an order was submitted. Returns 2 when the CLI call
# itself failed (network/API) and 1 when no order was submitted; the caller
# decides which is fatal.
place_order() {
  local pair="$1" price="$2" volume="$3" validate="$4" sell="$5"
  local side response description txid extra=()

  if (( sell )); then side=sell; else side=buy; fi
  extra=(--type limit --price "$price" --timeinforce GTD
         --expire-time "+${ORDER_EXPIRATION_SECONDS}")
  (( validate )) && extra+=(--validate)

  PLACED_TXID=""
  if ! response=$(kraken order "$side" "$pair" "$volume" "${extra[@]}" --yes -o json 2>/dev/null); then
    return 2
  fi

  description=$(printf '%s' "$response" | jq -r '.venue.descr.order // .descr.order // "No description available!"')
  log_info "$description"

  # kraken-cli >=0.4 exposes the venue receipt as order_id / venue.txid;
  # older builds returned the raw AddOrder payload with a top-level txid.
  txid=$(printf '%s' "$response" | jq -r '.order_id // .venue.txid[0] // .txid[0] // empty')
  if [[ -z "$txid" ]]; then
    if (( validate )); then
      log_info "Validating inputs only. Order not submitted!"
    else
      log_warn "Order was NOT successfully added!"
    fi
    return 1
  fi

  log_info "Placed order ${txid}"
  PLACED_TXID="$txid"
}

# Poll ClosedOrders until txid appears, then print its filled cost (which may
# be 0 if it expired unfilled).
await_fill() {
  local txid="$1" response closed
  while true; do
    sleep "$SECONDS_BETWEEN_STATUS_CHECKS"
    if ! response=$(kraken closed-orders -o json 2>/dev/null); then
      log_warn "Could not query closed orders; will retry"
      continue
    fi
    closed=$(printf '%s' "$response" | jq -r --arg t "$txid" '.closed[$t].cost // empty' || true)
    [[ -n "$closed" ]] && { printf '%s' "$closed"; return; }
  done
}

# Drive the place -> poll -> re-quote loop until the amount is filled or the
# remaining value drops to/below MINIMUM_PURCHASE. With AMOUNT=all, the order
# size is re-derived from the live balance before every placement.
smart_market() {
  local amount="$1" pair="$2" currency="$3" currency_given="$4" sell="$5" validate="$6"
  local mode_all=0
  [[ "$amount" == "all" ]] && mode_all=1

  local mid_position price place_rc filled_cost total_filled_cost=0 retry_used=0
  local trade_currency start_balance final_balance remaining_eur order_volume
  local balance remaining_value spendable order_cost

  load_pair_details "$pair"
  mid_position=$STARTING_MID_POSITION

  if (( mode_all )); then
    if (( sell )); then trade_currency="$PAIR_BASE"; else trade_currency="$PAIR_QUOTE"; fi
    if (( currency_given )) && [[ "${currency^^}" != "$trade_currency" ]]; then
      die "AMOUNT=all trades the pair's ${trade_currency} balance; drop -c ${currency}"
    fi
    (( sell )) || load_taker_fee "$pair"
    start_balance=$(get_balance "$trade_currency")
    log_info "Trading the entire balance: ${start_balance} ${trade_currency}"
  else
    remaining_eur=$(convert_to_eur "$amount" "$currency")
  fi

  while true; do
    price=$(get_mid_price "$pair" "$mid_position")

    if (( mode_all )); then
      balance=$(get_balance "$trade_currency")
      if (( sell )); then
        order_volume=$(floor_to "$balance" "$VOL_DP")
        remaining_value=$(round_to "${order_volume} * ${price}" 2)
      else
        spendable=$(round_to "${balance} / (1 + ${TAKER_FEE})" "$PRICE_DP")
        order_volume=$(floor_to "${spendable} / ${price}" "$VOL_DP")
        remaining_value="$balance"
      fi

      if dec_le "$remaining_value" "$MINIMUM_PURCHASE"; then
        log_info "Remaining $(format_eur "$remaining_value") EUR is at or below the ${MINIMUM_PURCHASE} dust floor; done"
        break
      fi
      if [[ -n "$ORDERMIN" ]] && dec_lt "$order_volume" "$ORDERMIN"; then
        log_info "Remaining $(format_eur "$remaining_value") EUR is below the pair's minimum order volume (${ORDERMIN}); done"
        break
      fi
      if (( ! sell )) && [[ -n "$COSTMIN" ]]; then
        order_cost=$(round_to "${order_volume} * ${price}" 2)
        if dec_lt "$order_cost" "$COSTMIN"; then
          log_info "Remaining $(format_eur "$remaining_value") EUR is below the pair's minimum order cost (${COSTMIN}); done"
          break
        fi
      fi
    else
      order_volume=$(round_to "${remaining_eur} / ${price}" "$VOL_DP")
    fi

    place_rc=0
    place_order "$pair" "$price" "$order_volume" "$validate" "$sell" || place_rc=$?
    if (( place_rc )); then
      if (( place_rc == 2 && ! mode_all )); then
        die "Failed to place order"
      fi
      if (( place_rc == 1 && (validate || ! mode_all) )); then
        return 0
      fi
      # all-mode: the order was refused — the price may have moved or funds
      # may be reserved. Re-resolve from the live balance and try once more.
      if (( retry_used )); then
        log_warn "Order rejected again; stopping and leaving the remaining balance untouched"
        break
      fi
      retry_used=1
      log_warn "Order rejected; re-resolving from the live balance and retrying once"
      continue
    fi
    retry_used=0

    filled_cost=$(await_fill "$PLACED_TXID")

    if dec_gt "$filled_cost" 0; then
      log_info "Purchased ${filled_cost} of ${pair}"
    else
      log_info "Trade was closed without purchase"
    fi
    total_filled_cost=$(round_to "${total_filled_cost} + ${filled_cost}" 2)

    if (( ! mode_all )); then
      remaining_eur=$(round_to "${remaining_eur} - ${filled_cost}" "$VOL_DP")
      dec_le "$remaining_eur" "$MINIMUM_PURCHASE" && return 0
    fi

    mid_position=$(next_mid_position "$mid_position" "$sell")
  done

  if (( mode_all )); then
    final_balance=$(get_balance "$trade_currency")
    log_info "Filled $(format_eur "$total_filled_cost") EUR of the ${start_balance} ${trade_currency} balance; ${final_balance} ${trade_currency} remaining"
  fi
}

usage() {
  cat <<EOF
Usage: $(basename "$0") AMOUNT|all [-p PAIR] [-c CURRENCY] [-s] [-v]

Place a smart market order by walking a limit order across the spread.

Arguments:
  AMOUNT                 Amount to buy/sell, in CURRENCY — or "all" to trade
                         the entire balance of the traded side: the quote
                         currency (e.g. EUR) for buys, the base currency
                         (e.g. ETH) for sells. Sized exactly from the live
                         balance minus the account's real taker fee.

Options:
  -p, --pair PAIR        Currency pair (default: \$CLIKRAKEN_DEFAULT_PAIR or XETHZEUR)
  -c, --currency CURRENCY
                         Currency of AMOUNT (default: EUR; ignored with "all")
  -s, --sell             Sell instead of buy
  -v, --validate         Validate inputs only; do not submit any order
  -h, --help             Show this help
EOF
}

main() {
  for dep in kraken jq bc curl; do
    command -v "$dep" >/dev/null 2>&1 || die "missing required dependency: $dep"
  done

  local amount="" pair="${CLIKRAKEN_DEFAULT_PAIR:-XETHZEUR}" currency="EUR"
  local sell=0 validate=0 currency_given=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--pair)     pair="$2"; shift 2 ;;
      -c|--currency) currency="$2"; currency_given=1; shift 2 ;;
      -s|--sell)     sell=1; shift ;;
      -v|--validate) validate=1; shift ;;
      -h|--help)     usage; exit 0 ;;
      -*)            die "unknown option: $1" ;;
      *)
        [[ -z "$amount" ]] || die "unexpected extra argument: $1"
        amount="$1"; shift ;;
    esac
  done

  [[ -n "$amount" ]] || { usage; exit 2; }
  if [[ "${amount,,}" == "all" ]]; then
    amount="all"
  else
    [[ "$amount" =~ ^[0-9]*\.?[0-9]+$ ]] || die "AMOUNT must be a positive number or 'all'"
  fi

  smart_market "$amount" "$pair" "$currency" "$currency_given" "$sell" "$validate"
}

main "$@"

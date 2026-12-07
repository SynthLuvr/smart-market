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
# Precision: Kraken rejects prices/volumes that exceed a pair's allowed decimal
# places (EOrder:Invalid price). Each pair's real pair_decimals/lot_decimals are
# read from the API and rounded to, falling back to 6/12 if the lookup fails.
#
# AMOUNT is given in --currency (default EUR); non-EUR amounts are converted to
# EUR at the ECB reference rate (frankfurter.app). As a special case, AMOUNT
# may be "all": trade the entire balance of the side being traded — the quote
# currency (e.g. EUR) for buys, the base currency (e.g. ETH) for sells.
#
# How "all" sizes the order exactly (no hand-picked buffer):
#   - Kraken refuses a buy whose cost + fee exceeds the quote balance, and fees
#     are charged in the quote currency (oflags fciq). So the largest buyable
#     cost is balance / (1 + taker_fee), with taker_fee taken from the
#     account's real tier via the TradeVolume API — cost + fee then exhausts
#     the balance almost exactly, no matter what tier the account is on.
#   - Sells offer the full base balance floored to the pair's volume
#     precision: sell fees are charged in the quote currency, so no volume
#     needs to be reserved.
#   - The size is re-derived from the live balance before every placement, so
#     fees, partial fills and price drift are absorbed automatically. The walk
#     ends when the remaining balance can no longer meet the pair's ordermin /
#     costmin, or drops below MINIMUM_PURCHASE (dust floor).
#   - AddOrder --validate does NOT check funds (verified empirically: an order
#     costing far more than the balance "validates" cleanly — only parameter
#     errors like volume minimums are caught), so the exact size has to be
#     computed, not probed.
#
# Usage: sm.sh AMOUNT|all [-p PAIR] [-c CURRENCY] [-s] [-v]
# Requires: kraken, jq, bc, curl.
#
# Licensed under the Apache License, Version 2.0.

set -euo pipefail

# Tuning parameters for the spread-walking strategy.
MID_POSITION_INCREMENT=10
MINIMUM_PURCHASE=2
ORDER_EXPIRATION_SECONDS=30
SECONDS_BETWEEN_STATUS_CHECKS=5
STARTING_MID_POSITION=50

# Conservative taker-fee assumption (decimal, 0.004 = 0.4%), used only when
# the account's real tier rate cannot be read from the TradeVolume API. Buy-
# "all" reserves cost + fee against the balance, so overestimating merely
# leaves a little extra unspent, while underestimating risks an
# EOrder:Insufficient funds rejection.
TAKER_FEE_FALLBACK=0.004

# Fallback precision used when the API lookup fails.
PRICE_DECIMALS=6
VOLUME_DECIMALS=12

FX_URL="https://api.frankfurter.app/latest"

# Per-pair precision, resolved by resolve_pair_precision().
PRICE_DP="$PRICE_DECIMALS"
VOL_DP="$VOLUME_DECIMALS"
# Per-pair minimums and currencies, resolved the same way. Empty means
# unknown, and any check that depends on them is skipped.
ORDERMIN=""
COSTMIN=""
PAIR_BASE=""
PAIR_QUOTE=""
# Account's taker fee for the pair (decimal), set by get_taker_fee().
TAKER_FEE="$TAKER_FEE_FALLBACK"

# INFO goes to stdout; warnings and fatal errors go to stderr.
log_info() { printf '%-8s - %s\n' "INFO"    "$*"; }
log_warn() { printf '%-8s - %s\n' "WARNING" "$*" >&2; }
die()      { printf '%-8s - %s\n' "CRITICAL" "$*" >&2; exit 2; }

# Decimal comparison via bc: bash (( )) cannot handle fractional values.
dec_gt() { bc <<< "$1 > $2"  | grep -q 1; }
dec_le() { bc <<< "$1 <= $2" | grep -q 1; }
dec_lt() { bc <<< "$1 < $2"  | grep -q 1; }

# Format a value for human-readable log lines (2 decimal places).
show_eur() { bc -l <<< "scale = 2; ($1) / 1" | sed 's/^\./0./; s/^-\./-0./'; }

# Make a numeric string safe for bc, which has no exponent notation: jq may
# print tiny balances as 1.5e-07, so normalize through awk when needed.
to_bc() {
  local val="$1"
  if printf '%s' "$val" | grep -qi 'e'; then
    printf '%s' "$val" | awk '{ printf "%.12f", $1 }' | sed 's/0*$//; s/\.$//'
  else
    printf '%s' "$val"
  fi
}

# Round VALUE to DECIMALS places (arbitrary precision via bc).
round_n() {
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
  # bc drops the leading zero on fractions (".5"); restore it.
  printf '%s' "$out" | sed 's/^\./0./; s/^-\./-0./'
}

# Floor VALUE to DECIMALS places (truncate toward zero). Balances must never
# be rounded up past what the account actually holds.
floor_n() {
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
  printf '%s' "$out" | sed 's/^\./0./; s/^-\./-0./'
}

# Read a pair's price (pair_decimals) and volume (lot_decimals) precision from
# the API so orders aren't rejected for excess precision. Also captures the
# base/quote currencies (from the normalized "BASE/QUOTE" key) and the pair's
# ordermin/costmin minimums for the balance-driven "all" sizing.
resolve_pair_precision() {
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
    # API lookup failed: guess from the pair name (legacy XETHZEUR style).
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

# Return AMOUNT expressed in EUR: EUR passes through; other currencies are
# converted at the live ECB reference rate.
convert_to_eur() {
  local amount="$1" currency="${2^^}"
  if [[ "$currency" == "EUR" ]]; then
    printf '%s' "$amount"
    return
  fi
  local rate
  if ! rate=$(curl -fsL "${FX_URL}?from=${currency}&to=EUR" \
        | jq -r '.rates.EUR // empty' 2>/dev/null) || [[ -z "$rate" ]]; then
    die "Could not fetch FX rate for ${currency}->EUR"
  fi
  round_n "$amount * $rate" 2
}

# Print the current balance of a currency in bc-safe form (0 if the asset has
# never been held). Tolerant of envelope shapes and legacy Kraken asset keys
# (ZEUR, XETH, XXBT, ...) as well as the CLI's normalized ones (EUR, ETH).
get_balance() {
  local cur="${1^^}" res b
  if ! res=$(kraken balance -o json 2>/dev/null); then
    die "Failed to fetch account balance"
  fi
  b=$(printf '%s' "$res" | jq -r --arg c "$cur" '
    (.venue.balance? // .result.balance? // .balance? // .) as $m
    | ($m[$c] // $m[("X" + $c)] // $m[("Z" + $c)]
       // $m[("XX" + $c)] // $m[("XZ" + $c)] // empty)
    | (if type == "number" then tostring else . end)' 2>/dev/null)
  [[ -n "$b" ]] || b=0
  to_bc "$b"
}

# Set TAKER_FEE to the account's real taker rate (decimal) for PAIR from the
# TradeVolume API. Falls back to a conservative default when the rate cannot
# be read, since underestimating it risks an Insufficient funds rejection.
get_taker_fee() {
  local pair="$1" res pct
  TAKER_FEE="$TAKER_FEE_FALLBACK"
  if res=$(kraken volume --pair "$pair" -o json 2>/dev/null); then
    pct=$(printf '%s' "$res" | jq -r '.fees | to_entries[0].value.fee // empty' 2>/dev/null)
    if [[ -n "$pct" ]]; then
      TAKER_FEE=$(round_n "$(to_bc "$pct") / 100" 4)
      log_info "Taker fee for ${pair} at this account's tier: ${pct}%"
      return
    fi
  fi
  log_warn "Could not read the account's fee tier; assuming taker fee ${TAKER_FEE_FALLBACK}"
}

# Return a limit price at the given mid position (0 = bid, 100 = ask). Buys
# start at 50 (the midpoint) and step toward the ask to chase fills.
get_mid_price() {
  local pair="$1" mid_position="$2" ob ask bid
  if ! ob=$(kraken orderbook "$pair" --count 1 -o json 2>/dev/null); then
    die "Failed to fetch order book for ${pair}"
  fi
  # Best ask/bid price, tolerant of envelope shapes: the current flat
  # orderbook ({"asks":[{"price":..},..],"bids":[..]}) and legacy nested
  # ones ({"PAIR":{"asks":[["price","vol",ts],..]}} or result-wrapped).
  ask=$(printf '%s' "$ob" | jq -r '
    [ .. | objects | select(has("asks")) | .asks[] ]
    | map(if type == "object" then (.price? // .[0]?) else .[0] end)
    | .[0] // empty')
  bid=$(printf '%s' "$ob" | jq -r '
    [ .. | objects | select(has("bids")) | .bids[] ]
    | map(if type == "object" then (.price? // .[0]?) else .[0] end)
    | .[0] // empty')
  [[ -n "$ask" && -n "$bid" ]] || die "Order book for ${pair} had no ask/bid"
  round_n "${bid} + (${ask} - ${bid}) * (${mid_position} / 100)" "$PRICE_DP"
}

# Advance the mid position one step more aggressively: buys move toward the
# ask (+), sells toward the bid (-).
next_mid_position() {
  local pos="$1" sell="$2"
  if [[ "$sell" == "1" ]]; then
    echo $((pos - MID_POSITION_INCREMENT))
  else
    echo $((pos + MID_POSITION_INCREMENT))
  fi
}

# Place a GTD limit order for VOLUME (already at the pair's volume precision).
# Sets PLACE_TXID to the order id when one was submitted, and PLACE_ERR=1 when
# the CLI call itself failed (network/API); returns non-zero when no order was
# submitted. The caller decides which of those is fatal.
place_order() {
  local pair="$1" price="$2" volume="$3" validate="$4" sell="$5"
  local side res descr txid extra=()
  PLACE_TXID=""
  PLACE_ERR=""
  if [[ "$sell" == "1" ]]; then side=sell; else side=buy; fi

  extra=(--type limit --price "$price" --timeinforce GTD
         --expire-time "+${ORDER_EXPIRATION_SECONDS}")
  [[ "$validate" == "1" ]] && extra+=(--validate)

  if ! res=$(kraken order "$side" "$pair" "$volume" "${extra[@]}" --yes -o json 2>/dev/null); then
    PLACE_ERR=1
    return 1
  fi

  descr=$(printf '%s' "$res" | jq -r '.venue.descr.order // .descr.order // "No description available!"')
  log_info "$descr"

  # kraken-cli >=0.4 exposes the venue receipt as order_id / venue.txid;
  # older builds returned the raw AddOrder payload with a top-level txid.
  txid=$(printf '%s' "$res" | jq -r '.order_id // .venue.txid[0] // .txid[0] // empty')
  if [[ -z "$txid" ]]; then
    if [[ "$validate" == "1" ]]; then
      log_info "Validating inputs only. Order not submitted!"
    else
      log_warn "Order was NOT successfully added!"
    fi
    return 1
  fi

  log_info "Placed order ${txid}"
  PLACE_TXID="$txid"
}

# Poll ClosedOrders every SECONDS_BETWEEN_STATUS_CHECKS until txid appears, then
# print its filled cost (which may be 0 if it expired unfilled).
await_fill() {
  local txid="$1" res closed
  while true; do
    sleep "$SECONDS_BETWEEN_STATUS_CHECKS"
    if ! res=$(kraken closed-orders -o json 2>/dev/null); then
      log_warn "Could not query closed orders; will retry"
      continue
    fi
    closed=$(printf '%s' "$res" | jq -r --arg t "$txid" '.closed[$t].cost // empty' || true)
    [[ -n "$closed" ]] && { printf '%s' "$closed"; return; }
  done
}

# Drive the place -> poll -> re-quote loop until the amount is filled or the
# remaining value drops to/below MINIMUM_PURCHASE.
#
# With AMOUNT=all, the order size is re-derived from the live balance before
# every placement (see the header for the exact sizing), and exhausting the
# balance ends the walk gracefully instead of erroring out.
smart_market() {
  local amount="$1" pair="$2" currency="$3" currency_given="$4" sell="$5" validate="$6"
  local mode_all=0
  [[ "$amount" == "all" ]] && mode_all=1

  local mid_position amount_to_buy mid txid purchased volume
  local trade_currency start_bal filled_total=0 all_retried=0

  resolve_pair_precision "$pair"

  mid_position=$STARTING_MID_POSITION

  if [[ "$mode_all" == 1 ]]; then
    if [[ "$sell" == "1" ]]; then trade_currency="$PAIR_BASE"; else trade_currency="$PAIR_QUOTE"; fi
    if [[ "$currency_given" == 1 && "${currency^^}" != "$trade_currency" ]]; then
      die "AMOUNT=all trades the pair's ${trade_currency} balance; drop -c ${currency}"
    fi
    [[ "$sell" == "1" ]] || get_taker_fee "$pair"
    start_bal=$(get_balance "$trade_currency")
    log_info "Trading the entire balance: ${start_bal} ${trade_currency}"
  else
    amount_to_buy=$(convert_to_eur "$amount" "$currency")
  fi

  while true; do
    mid=$(get_mid_price "$pair" "$mid_position")

    if [[ "$mode_all" == 1 ]]; then
      local bal remaining_value order_cost spendable
      bal=$(get_balance "$trade_currency")
      if [[ "$sell" == "1" ]]; then
        volume=$(floor_n "$bal" "$VOL_DP")
        remaining_value=$(round_n "${volume} * ${mid}" 2)
      else
        spendable=$(round_n "${bal} / (1 + ${TAKER_FEE})" "$PRICE_DP")
        volume=$(floor_n "${spendable} / ${mid}" "$VOL_DP")
        remaining_value="$bal"
      fi

      if dec_le "$remaining_value" "$MINIMUM_PURCHASE"; then
        log_info "Remaining $(show_eur "$remaining_value") EUR is at or below the ${MINIMUM_PURCHASE} dust floor; done"
        break
      fi
      if [[ -n "$ORDERMIN" ]] && dec_lt "$volume" "$ORDERMIN"; then
        log_info "Remaining $(show_eur "$remaining_value") EUR is below the pair's minimum order volume (${ORDERMIN}); done"
        break
      fi
      if [[ "$sell" != "1" && -n "$COSTMIN" ]]; then
        order_cost=$(round_n "${volume} * ${mid}" 2)
        if dec_lt "$order_cost" "$COSTMIN"; then
          log_info "Remaining $(show_eur "$remaining_value") EUR is below the pair's minimum order cost (${COSTMIN}); done"
          break
        fi
      fi
    else
      volume=$(round_n "${amount_to_buy} / ${mid}" "$VOL_DP")
    fi

    if ! place_order "$pair" "$mid" "$volume" "$validate" "$sell"; then
      if [[ -n "$PLACE_ERR" && "$mode_all" != 1 ]]; then
        die "Failed to place order"
      fi
      if [[ -z "$PLACE_ERR" && "$validate" == "1" ]]; then
        return 0
      fi
      if [[ -z "$PLACE_ERR" && "$mode_all" != 1 ]]; then
        return 0
      fi
      # all-mode: the order was refused — the price may have moved or funds
      # may be reserved. Re-resolve from the live balance and try once more.
      if [[ "$all_retried" == 1 ]]; then
        log_warn "Order rejected again; stopping and leaving the remaining balance untouched"
        break
      fi
      all_retried=1
      log_warn "Order rejected; re-resolving from the live balance and retrying once"
      continue
    fi
    all_retried=0

    txid="$PLACE_TXID"
    [[ -n "$txid" ]] || return 0

    purchased=$(await_fill "$txid")

    if dec_gt "$purchased" 0; then
      log_info "Purchased ${purchased} of ${pair}"
    else
      log_info "Trade was closed without purchase"
    fi
    filled_total=$(round_n "${filled_total} + ${purchased}" 2)

    if [[ "$mode_all" != 1 ]]; then
      amount_to_buy=$(round_n "${amount_to_buy} - ${purchased}" "$VOL_DP")
      dec_le "$amount_to_buy" "$MINIMUM_PURCHASE" && return 0
    fi

    mid_position=$(next_mid_position "$mid_position" "$sell")
  done

  if [[ "$mode_all" == 1 ]]; then
    local final_bal
    final_bal=$(get_balance "$trade_currency")
    log_info "Filled $(show_eur "$filled_total") EUR of the ${start_bal} ${trade_currency} balance; ${final_bal} ${trade_currency} remaining"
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

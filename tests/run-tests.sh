#!/usr/bin/env bash
# Scenario tests for sm.sh, driven through a stub kraken CLI that emulates
# the venue's real rules (funds checks including fees, ordermin/costmin,
# scripted fills). See tests/bin/kraken and the README.
#
# Copyright 2026 SynthLuvr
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
#
# Usage: tests/run-tests.sh   (or ./test at the repo root)
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SM="$ROOT/sm.sh"
BIN="$ROOT/tests/bin"
RUNS="$ROOT/tests/runs"
rm -rf "$RUNS"; mkdir -p "$RUNS"
FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }

# JSON fixtures copied from real CLI output shapes
PAIRS='{"ETH/EUR":{"aclass_base":"currency","aclass_quote":"currency","cost_decimals":5,"costmin":0.45,"execution_venue":"international","lot_decimals":8,"ordermin":0.002,"pair_decimals":2,"status":"online","tick_size":0.01}}'
BOOK='{"asks":[{"price":1330.5,"timestamp":1796598871,"volume":0.084}],"bids":[{"price":1327.5,"timestamp":1796598871,"volume":0.125}]}'
VOLUME='{"fees":{"XETHZEUR":{"fee":"0.8000","maxfee":"0.8000","minfee":"0.0500","nextfee":"0.6000"}},"fees_maker":{"XETHZEUR":{"fee":"0.4000"}},"volume":0.0}'
VOLUME_EMPTY='{"fees":{},"fees_maker":{},"volume":0.0}'

setup() {
  D="$RUNS/$1"; rm -rf "$D"; mkdir -p "$D"
  export SMTEST_DIR="$D"
  printf '%s' "$PAIRS"    > "$D/pairs.json"
  printf '%s' "$BOOK"     > "$D/book.json"
  printf '%s' "${VOLJSON:-$VOLUME}" > "$D/volume.json"
  printf '{"ETH":%s,"EUR":%s}\n' "${ETH_BAL:-0}" "${EUR_BAL:-0}" > "$D/balance.json"
  : > "$D/plan.txt"; printf '%s\n' "${PLAN:-full}" >> "$D/plan.txt"
}

run() { PATH="$BIN:$PATH" bash "$SM" "$@" >"$D/out" 2>"$D/err"; echo $? > "$D/rc"; }

placed()    { [[ -s "$D/receipts.jsonl" ]] && wc -l < "$D/receipts.jsonl" || echo 0; }
placed_vol(){ jq -r ".volume" "$D/receipts.jsonl" 2>/dev/null | sed -n "${1:-1}p"; }
rejects()   { [[ -s "$D/rejects.log" ]] && wc -l < "$D/rejects.log" || echo 0; }
bal()       { jq -r ".$1 // 0" "$D/balance.json"; }

show() { echo "--- rc=$(cat "$D/rc") stdout:"; cat "$D/out"; echo "--- stderr:"; cat "$D/err"
         echo "--- placed=$(placed) rejects=$(rejects) EUR=$(bal EUR) ETH=$(bal ETH)"; }

### S1: buy-all, first order fills fully -> dust stop, exactly one order
EUR_BAL=1000 setup s1
run all
v=$(placed_vol 1)
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 1 ]] \
   && grep -q 'dust floor; done' "$D/out" \
   && grep -q "Taker fee for XETHZEUR at this account's tier: 0.8000%" "$D/out" \
   && grep -q 'Filled .* of the 1000 EUR balance' "$D/out" \
   && (( $(bc <<< "$v * 1329 * 1.008 <= 1000.0001") )) \
   && (( $(bc <<< "$(bal EUR) >= 0") )) && (( $(bc <<< "$(bal EUR) < 2") )); then
  pass "S1 buy-all: one order vol=$v, cost+fee<=balance, dust stop, summary"
else
  fail "S1 buy-all"; show
fi

### S2: buy-all, partial fill then full fill -> two orders, second smaller
EUR_BAL=1000 PLAN=$'partial:0.5\nfull' setup s2
run all
v1=$(placed_vol 1); v2=$(placed_vol 2)
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 2 ]] \
   && grep -q 'Purchased 496.0' "$D/out" \
   && (( $(bc <<< "$v2 < $v1") )) \
   && (( $(bc <<< "$(bal EUR) < 2") )) \
   && (( $(bc <<< "$(bal ETH) > 0.7") )); then
  pass "S2 buy-all partial: $v1 then $v2, ends in dust, holds ETH"
else
  fail "S2 buy-all partial"; show
fi

### S2b: explicit amount, first order expires unfilled -> re-quote fills
EUR_BAL=1000 PLAN=$'none\nfull' setup s2b
run 50
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 2 ]] \
   && grep -q 'Trade was closed without purchase' "$D/out" \
   && grep -q 'Purchased 49.99' "$D/out"; then
  pass "S2b explicit expire+re-quote: closed without purchase, then filled"
else
  fail "S2b explicit expire+re-quote"; show
fi

### S3: sell-all: full base balance, floored not rounded up
ETH_BAL=0.5 PLAN=full setup s3
run all -s
v=$(placed_vol 1)
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 1 ]] \
   && [[ "$v" == "0.50000000" ]] \
   && (( $(bc <<< "$(bal ETH) == 0") )) \
   && grep -q 'dust floor; done' "$D/out"; then
  pass "S3 sell-all: sold exactly 0.50000000 ETH"
else
  fail "S3 sell-all"; show
fi

### S4: sell dust under the 2 EUR floor -> graceful, no order
ETH_BAL=0.0015 setup s4
run all -s
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 0 ]] \
   && grep -q 'Remaining 1.99 EUR is at or below the 2 dust floor; done' "$D/out"; then
  pass "S4 sell dust: dust floor fires with EUR-labelled value"
else
  fail "S4 sell dust"; show
fi

### S5: sell above dust floor but below ordermin -> graceful, no order
ETH_BAL=0.0019 setup s5
run all -s
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 0 ]] \
   && grep -q "below the pair's minimum order volume (0.002); done" "$D/out"; then
  pass "S5 sell below ordermin: graceful stop"
else
  fail "S5 sell below ordermin"; show
fi

### S6: buy above dust floor but below ordermin -> graceful, no order
EUR_BAL=2.5 setup s6
run all
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 0 ]] \
   && grep -q "below the pair's minimum order volume" "$D/out"; then
  pass "S6 buy below ordermin: graceful stop"
else
  fail "S6 buy below ordermin"; show
fi

### S7: venue rejects every placement -> one retry, graceful exit 0
EUR_BAL=1000 PLAN=$'reject\nreject' setup s7
run all
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(rejects) == 2 ]] \
   && grep -q 'Order rejected; re-resolving from the live balance and retrying once' "$D/err" \
   && grep -q 'Order rejected again; stopping' "$D/err" \
   && grep -q 'Filled 0 EUR' "$D/out"; then
  pass "S7 rejection: retried once then stopped gracefully, balance untouched"
else
  fail "S7 rejection"; show
fi

### S8: all + --validate -> dry run, nothing placed, no state change
EUR_BAL=1000 setup s8
run all -v
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 0 ]] \
   && grep -q 'Validating inputs only. Order not submitted!' "$D/out" \
   && grep -q 'Trading the entire balance: 1000 EUR' "$D/out"; then
  pass "S8 all -v: resolution ran, nothing submitted"
else
  fail "S8 all -v"; show
fi

### S9: explicit-amount golden regression — pins the order the pre-"all"
# implementation placed for `sm.sh 50` at mid 1329 with 8 lot decimals
# (round_n(50 / 1329, 8)), so refactors of the explicit path fail loudly.
EUR_BAL=1000 setup s9
run 50
v=$(placed_vol 1)
if [[ $(cat "$D/rc") == 0 ]] \
   && [[ $(placed) == 1 ]] \
   && [[ "$v" == "0.03762227000000000000" ]] \
   && grep -q 'Purchased 49.99' "$D/out"; then
  pass "S9 explicit 50: golden volume pinned from the pre-all implementation"
else
  fail "S9 explicit golden regression (vol=$v)"; show
fi

### S10: fee-tier lookup fails -> conservative fallback; venue's real 0.8%
# fee then rejects the order, and the script stops gracefully without
# touching the balance (fallback underestimated on purpose)
EUR_BAL=1000 VOLJSON="$VOLUME_EMPTY" setup s10
run all
if [[ $(cat "$D/rc") == 0 ]] \
   && grep -q 'Could not read the account.s fee tier; assuming taker fee 0.004' "$D/err" \
   && [[ $(rejects) == 2 ]] \
   && (( $(bc <<< "$(bal EUR) == 1000") )); then
  pass "S10 fee fallback underestimates: rejected safely, balance intact"
else
  fail "S10 fee fallback"; show
fi

### S11: all + mismatched -c -> clear fatal error
EUR_BAL=1000 setup s11
run all -c USD
if [[ $(cat "$D/rc") == 2 ]] \
   && grep -q "AMOUNT=all trades the pair's EUR balance; drop -c USD" "$D/err"; then
  pass "S11 -c USD with all: clear fatal error"
else
  fail "S11 -c guard"; show
fi

### S12: all + matching -c EUR is accepted
EUR_BAL=1000 setup s12
run all -c EUR
if [[ $(cat "$D/rc") == 0 ]] && [[ $(placed) == 1 ]]; then
  pass "S12 -c EUR with all: accepted"
else
  fail "S12 -c EUR accepted"; show
fi

### S13: usage errors
setup s13
run;               r1=$(cat "$D/rc"); u1=$(cat "$D/out")
run abc;           r2=$(cat "$D/rc"); e2=$(cat "$D/err")
run 5 abc;         r3=$(cat "$D/rc"); e3=$(cat "$D/err")
run ALL;           r4=$(cat "$D/rc"); o4=$(cat "$D/out")
if [[ "$r1" == 2 ]] && [[ "$r2 $r3" == "2 2" ]] \
   && [[ "$e2" == *"AMOUNT must be a positive number or 'all'"* ]] \
   && [[ "$e3" == *'unexpected extra argument: abc'* ]] \
   && [[ "$u1" == *'Usage: sm.sh AMOUNT|all'* ]] \
   && [[ "$r4" == 0 ]] && [[ "$o4" == *'dust floor; done'* ]]; then
  pass "S13 usage errors: rc=2, message updated, uppercase ALL accepted"
else
  fail "S13 usage errors (rcs: $r1 $r2 $r3 $r4)"; show
fi

echo
if (( FAIL )); then echo "SOME SCENARIOS FAILED"; exit 1; fi
echo "ALL SCENARIOS PASSED"

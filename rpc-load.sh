#!/usr/bin/env bash
#
# rpc-load.sh — representative JSON-RPC workload to stress the leak-prone surfaces
# that the clean baseline never exercised: getLogs, filter lifecycle (incl. leaky
# clients that never uninstall), and debug/trace machinery.
#
# Run this AFTER reth is back at the tip with ENABLE_RPC=true. It loops forever;
# Ctrl-C to stop. Tune the request rate with RATE_SLEEP (seconds between rounds).
#
#   RATE_SLEEP=0.5 ./rpc-load.sh          # heavier
#
set -uo pipefail

RPC="http://127.0.0.1:8545"
RATE_SLEEP="${RATE_SLEEP:-1}"
LOG="${LOG:-$HOME/reth-watch/rpc-load.log}"
# ERC-20 Transfer(address,address,uint256) topic0 — extremely common, lots of logs.
TRANSFER="0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
# USDC — a single very-busy contract. Filtering to it keeps getLogs under reth's
# 20k-results cap while still returning thousands of logs (real allocation work).
USDC="0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"

mkdir -p "$(dirname "$LOG")"

rpc() { # method  params-json
  curl -s --max-time 30 -H 'content-type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}" "$RPC"
}
result_hex() { grep -o '"result":"0x[0-9a-fA-F]*"' | grep -o '0x[0-9a-fA-F]*' | head -1; }

echo "$(date '+%F %T') rpc-load starting against $RPC (rate_sleep=${RATE_SLEEP}s)" | tee -a "$LOG"

i=0
while true; do
  i=$((i + 1))

  # current head
  cur_hex="$(rpc eth_blockNumber '[]' | result_hex)"
  if [[ -z "${cur_hex:-}" ]]; then echo "$(date '+%F %T') no head yet, waiting" | tee -a "$LOG"; sleep 5; continue; fi
  cur=$(( cur_hex ))
  from_hex="$(printf '0x%x' $((cur - 25)))"    # 25-block window keeps USDC logs < 20k cap
  to_hex="$(printf '0x%x' "$cur")"

  # 1. full block with all txs (decodes every tx — allocation heavy)
  rpc eth_getBlockByNumber "[\"$to_hex\", true]" >/dev/null

  # 2. getLogs over ~25 blocks, USDC Transfers (~thousands of logs, under the cap)
  rpc eth_getLogs "[{\"fromBlock\":\"$from_hex\",\"toBlock\":\"$to_hex\",\"address\":\"$USDC\",\"topics\":[\"$TRANSFER\"]}]" >/dev/null

  # 3. FILTER LIFECYCLE — the prime suspect.
  #    Create a filter (tracking new USDC Transfers from the tip), poll it once,
  #    then ABANDON it (simulate a leaky client that never uninstalls). Every 10th
  #    round we DO uninstall, to mix behaviours.
  fid="$(rpc eth_newFilter "[{\"fromBlock\":\"latest\",\"address\":\"$USDC\",\"topics\":[\"$TRANSFER\"]}]" | result_hex)"
  if [[ -n "${fid:-}" ]]; then
    rpc eth_getFilterChanges "[\"$fid\"]" >/dev/null
    if (( i % 10 == 0 )); then rpc eth_uninstallFilter "[\"$fid\"]" >/dev/null; fi
  fi
  # a pending-tx filter too (different registry path)
  pend="$(rpc eth_newPendingTransactionFilter '[]' | result_hex)"
  [[ -n "${pend:-}" ]] && rpc eth_getFilterChanges "[\"$pend\"]" >/dev/null

  # 4. tracing — trace caches are a classic growth source
  rpc trace_block "[\"$to_hex\"]" >/dev/null
  rpc debug_traceBlockByNumber "[\"$to_hex\", {\"tracer\":\"callTracer\"}]" >/dev/null

  if (( i % 60 == 0 )); then
    echo "$(date '+%F %T') round=$i head=$cur (filters created≈$i, uninstalled≈$((i/10)))" | tee -a "$LOG"
  fi
  sleep "$RATE_SLEEP"
done

#!/usr/bin/env bash
#
# rpc-load.sh v2 — representative JSON-RPC workload for the reth leak experiment.
#
# v2 changes (after independent review):
#   * SELF-VERIFYING: every response is checked for "error"; per-method failure
#     counts are tracked and logged. A silently-broken query can no longer
#     invalidate days of data.
#   * LIVE-FILTER ACCUMULATION: reth evicts filters idle > 5 min
#     (DEFAULT_STALE_FILTER_TTL), so abandoned filters are bounded and can NOT
#     leak. Instead we maintain a GROWING set of live filters and poll every one
#     each round (well under the TTL) so the registry genuinely accumulates —
#     up to LIVE_FILTER_CAP. Polling uses JSON-RPC BATCHES, which also exercises
#     batch handling. Some abandonment traffic is kept to test eviction residue.
#
# Run AFTER reth is at the tip with ENABLE_RPC=true. Ctrl-C to stop.
#   RATE_SLEEP=0.5 LIVE_FILTER_CAP=1000 ./rpc-load.sh
#
set -uo pipefail

RPC="http://127.0.0.1:8545"
RATE_SLEEP="${RATE_SLEEP:-1}"
LIVE_FILTER_CAP="${LIVE_FILTER_CAP:-500}"
BATCH_SIZE=100
LOG="${LOG:-$HOME/reth-watch/rpc-load.log}"
TRANSFER="0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
# USDC — single very-busy contract; keeps getLogs under reth's 20k-results cap.
USDC="0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"

mkdir -p "$(dirname "$LOG")"

declare -A FAILS  # per-method failure counters
declare -a LIVE_FILTERS=()

rpc() { # method params-json -> response on stdout; bumps FAILS[method] on error
  # NOTE: a JSON-RPC protocol error is `"error":{"code":...}` with NO "result".
  # Trace results legitimately contain "error" fields for reverted internal
  # calls, so a naive `"error"` substring check false-positives on them.
  local resp
  resp="$(curl -s --max-time 30 -H 'content-type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}" "$RPC")"
  if [[ -z "$resp" || "$resp" != *'"result"'* ]]; then
    FAILS[$1]=$(( ${FAILS[$1]:-0} + 1 ))
    return 1
  fi
  printf '%s' "$resp"
}
result_hex() { grep -o '"result":"0x[0-9a-fA-F]*"' | grep -o '0x[0-9a-fA-F]*' | head -1; }

# Poll every live filter via JSON-RPC batches of $BATCH_SIZE.
poll_live_filters() {
  local total=${#LIVE_FILTERS[@]} i=0
  while (( i < total )); do
    local batch="[" j=0
    while (( j < BATCH_SIZE && i < total )); do
      (( j > 0 )) && batch+=","
      batch+="{\"jsonrpc\":\"2.0\",\"id\":$i,\"method\":\"eth_getFilterChanges\",\"params\":[\"${LIVE_FILTERS[$i]}\"]}"
      i=$((i+1)); j=$((j+1))
    done
    batch+="]"
    local resp; resp="$(curl -s --max-time 60 -H 'content-type: application/json' --data "$batch" "$RPC")"
    # count protocol errors inside the batch response ("error":{"code":...})
    local errs; errs="$(printf '%s' "$resp" | grep -o '"error":{"code"' | wc -l)"
    (( errs > 0 )) && FAILS[batch_getFilterChanges]=$(( ${FAILS[batch_getFilterChanges]:-0} + errs ))
  done
}

fails_summary() {
  local out="" k
  for k in "${!FAILS[@]}"; do out+="$k=${FAILS[$k]} "; done
  [[ -n "$out" ]] && printf 'FAILS: %s' "$out" || printf 'FAILS: none'
}

echo "$(date '+%F %T') rpc-load v2 starting against $RPC (rate_sleep=${RATE_SLEEP}s live_filter_cap=${LIVE_FILTER_CAP} batch=${BATCH_SIZE})" | tee -a "$LOG"

i=0
while true; do
  i=$((i + 1))

  cur_hex="$(rpc eth_blockNumber '[]' | result_hex)"
  if [[ -z "${cur_hex:-}" ]]; then echo "$(date '+%F %T') no head, waiting" | tee -a "$LOG"; sleep 5; continue; fi
  cur=$(( cur_hex ))
  from_hex="$(printf '0x%x' $((cur - 25)))"
  to_hex="$(printf '0x%x' "$cur")"

  # 1. full block decode
  rpc eth_getBlockByNumber "[\"$to_hex\", true]" >/dev/null || true

  # 2. getLogs, USDC Transfers over 25 blocks (thousands of logs, under the cap)
  rpc eth_getLogs "[{\"fromBlock\":\"$from_hex\",\"toBlock\":\"$to_hex\",\"address\":\"$USDC\",\"topics\":[\"$TRANSFER\"]}]" >/dev/null || true

  # 3a. LIVE-FILTER ACCUMULATION (the real registry-growth test)
  if (( ${#LIVE_FILTERS[@]} < LIVE_FILTER_CAP )); then
    fid="$(rpc eth_newFilter "[{\"fromBlock\":\"latest\",\"address\":\"$USDC\",\"topics\":[\"$TRANSFER\"]}]" | result_hex || true)"
    [[ -n "${fid:-}" ]] && LIVE_FILTERS+=("$fid")
  fi
  poll_live_filters   # keeps every filter alive (idle < 5 min TTL) and accumulating

  # 3b. eviction-residue traffic: create + poll once + abandon (TTL will evict)
  aband="$(rpc eth_newFilter "[{\"fromBlock\":\"latest\",\"address\":\"$USDC\",\"topics\":[\"$TRANSFER\"]}]" | result_hex || true)"
  [[ -n "${aband:-}" ]] && rpc eth_getFilterChanges "[\"$aband\"]" >/dev/null || true

  # 3c. pending-tx filter (different registry path), also abandoned
  pend="$(rpc eth_newPendingTransactionFilter '[]' | result_hex || true)"
  [[ -n "${pend:-}" ]] && rpc eth_getFilterChanges "[\"$pend\"]" >/dev/null || true

  # 4. tracing
  rpc trace_block "[\"$to_hex\"]" >/dev/null || true
  rpc debug_traceBlockByNumber "[\"$to_hex\", {\"tracer\":\"callTracer\"}]" >/dev/null || true

  if (( i % 60 == 0 )); then
    echo "$(date '+%F %T') round=$i head=$cur live_filters=${#LIVE_FILTERS[@]} $(fails_summary)" | tee -a "$LOG"
  fi
  sleep "$RATE_SLEEP"
done

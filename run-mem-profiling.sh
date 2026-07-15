#!/usr/bin/env bash
#
# run-mem-profiling.sh — launch a jemalloc-profiled reth mainnet node that
# FOLLOWS THE LIVE CHAIN TIP, to reproduce a steady-state memory leak that only
# appears after days of live operation.
#
# A live-tip (steady-state) leak lives in the Engine API / payload validation /
# txpool / canonical-update code paths, which only run while the node is at the
# tip taking forkchoice updates from a consensus client. Post-merge there is NO
# way to follow the tip without a CL, so this script enables auth-RPC and expects
# a beacon node (e.g. Lighthouse, checkpoint-synced) pointed at it. See the
# bottom of this file for the matching CL command.
#
# Strategy:
#   * --minimal      : maximum pruning, ~380 GB on mainnet (mostly history in
#                      static_files; MDBX state stays tiny). Fits the ~915 GB
#                      host disk comfortably alongside a consensus client.
#                      NOTE: if the reported leak is specific to a full/archive
#                      node, --minimal may not reproduce it.
#   * auth-RPC + JWT : Engine API endpoint for the consensus client.
#   * jemalloc prof  : binary already compiled with --enable-prof; heap snapshots
#                      are pulled from the /debug/pprof/heap metrics endpoint
#                      instead of dumping prof files to disk (keeps disk use tiny).
#   * disk guard     : stops the node if the datadir approaches the disk budget.
#
# Built by: cargo build --features jemalloc-prof --profile profiling
# See memory-leak-setup.md for the build environment.

set -euo pipefail

# --------------------------------------------------------------------------- #
# Configuration — edit these.
# --------------------------------------------------------------------------- #
RETH="/home/oasis/projects/reth/target/profiling/reth"

# Testnet to follow. Hoodi is the smallest/newest Ethereum testnet — fastest to
# a live tip and tiny on disk. A full mainnet sync transiently needs ~750+ GB
# (the Bodies stage stores ALL historical tx bodies before pruning), which does
# not fit this host; a testnet exercises the same live-tip leak code paths in a
# fraction of the space. Switch to sepolia by changing CHAIN here and
# NETWORK + CHECKPOINT_URL in run-beacon.sh.
CHAIN="mainnet"

# Datadir on the freed NVMe (/data, ~1.8 TB). eth-mainnet to avoid any confusion
# with the disabled PulseChain node data.
DATADIR="/data/eth-mainnet/reth"

# Node storage mode: "--minimal" (max pruning), "--full" (typical operator
# config), or "" (archive, full history). On mainnet, --full is most
# representative of a real live node; see MAINNET-SYNC.md for disk sizing.
NODE_MODE="--full"

# Hard disk budget in GB for RETH's datadir. A Hoodi node is only tens of GB
# even mid-sync, so this is a generous safety cap rather than a real limit.
# For a mainnet --full sync, plan for ~1.2 TB and set this to e.g. 1200.
DISK_CAP_GB=1500

# P2P peer limits — BANDWIDTH control. reth defaults to 100 outbound + 30
# inbound (~hundreds of GB/day of tx gossip + block propagation on mainnet; the
# Jun–Jul 2026 campaign moved ~800 GB/day host-wide at defaults). A tip-following
# profiling node is driven by the CL over the engine API and only needs a handful
# of EL peers for txpool gossip and fallback bodies. 8/4 cuts EL bandwidth ~90%
# without affecting the leak-relevant code paths. Raise if txpool realism matters.
MAX_OUTBOUND_PEERS=8
MAX_INBOUND_PEERS=4

# Engine API (auth-RPC) — the consensus client connects here. The JWT secret is
# shared with the CL; it is generated automatically if missing.
AUTHRPC_ADDR="127.0.0.1"
AUTHRPC_PORT="8551"
JWT_SECRET="$DATADIR/jwt.hex"

# Metrics server (exposes Prometheus metrics + /debug/pprof/heap).
METRICS_ADDR="127.0.0.1"
METRICS_PORT="9001"

# JSON-RPC surface. The CLEAN BASELINE ran with this OFF (engine API only) and
# showed no leak over 4+ days. For the RPC-load leak experiment set ENABLE_RPC=true
# and drive it with rpc-load.sh. Namespaces: eth/net/web3 = normal; txpool =
# mempool; debug/trace = heavy trace machinery (prime leak suspects). WS adds
# eth_subscribe (subscription-registry leak surface).
ENABLE_RPC="true"
HTTP_ADDR="127.0.0.1"
HTTP_PORT="8545"
WS_PORT="8546"
RPC_API="eth,net,web3,txpool,debug,trace"
WS_API="eth,net,web3"

# Where to store heap snapshots (small, sampled jeprof profiles).
SNAPSHOT_DIR="/home/oasis/jeprof"
SNAPSHOT_INTERVAL_SEC=900   # one heap snapshot every 15 minutes

# jemalloc profiling config. The binary already defaults to this at compile
# time; we set it explicitly so it's visible/tunable. No prof_prefix => jemalloc
# does NOT write prof files to disk (we snapshot via the HTTP endpoint instead).
export MALLOC_CONF="prof:true,prof_active:true,lg_prof_sample:19"

# --------------------------------------------------------------------------- #
# Sanity checks.
# --------------------------------------------------------------------------- #
[[ -x "$RETH" ]] || { echo "error: reth binary not found at $RETH" >&2; exit 1; }
command -v curl >/dev/null || { echo "error: curl is required" >&2; exit 1; }
mkdir -p "$DATADIR" "$SNAPSHOT_DIR"

# Confirm this binary actually has jemalloc profiling compiled in.
if ! "$RETH" --version 2>/dev/null | grep -q "jemalloc"; then
  echo "error: this reth was not built with jemalloc; rebuild with --features jemalloc-prof" >&2
  exit 1
fi

# --------------------------------------------------------------------------- #
# JWT secret shared between reth and the consensus client.
# --------------------------------------------------------------------------- #
if [[ ! -f "$JWT_SECRET" ]]; then
  echo "Generating JWT secret at $JWT_SECRET"
  if command -v openssl >/dev/null; then
    openssl rand -hex 32 > "$JWT_SECRET"
  else
    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$JWT_SECRET"
  fi
  chmod 600 "$JWT_SECRET"
fi
echo "JWT secret: $JWT_SECRET (point your consensus client at this same file)"

# --------------------------------------------------------------------------- #
# Background: heap snapshot collector.
# Pulls a jeprof-compatible heap profile from the metrics endpoint on an
# interval. Files are small (sampled). Analyze later by diffing two snapshots.
# --------------------------------------------------------------------------- #
HEAP_URL="http://${METRICS_ADDR}:${METRICS_PORT}/debug/pprof/heap"
snapshot_loop() {
  local n=0
  while true; do
    sleep "$SNAPSHOT_INTERVAL_SEC"
    n=$((n + 1))
    local ts; ts="$(date +%Y%m%d-%H%M%S)"
    local out="${SNAPSHOT_DIR}/heap-${ts}.prof"
    if curl -s --max-time 30 "$HEAP_URL" -o "$out" && [[ -s "$out" ]]; then
      echo "[snapshot] #${n} -> ${out} ($(du -h "$out" | cut -f1))"
    else
      rm -f "$out"
      echo "[snapshot] #${n} failed (metrics endpoint not ready yet?)"
    fi
  done
}

# --------------------------------------------------------------------------- #
# Background: disk guard. Stops the node if the datadir crosses the budget.
# --------------------------------------------------------------------------- #
disk_guard() {
  local cap_kb=$((DISK_CAP_GB * 1024 * 1024))
  while true; do
    sleep 60
    local used_kb; used_kb="$(du -sk "$DATADIR" 2>/dev/null | cut -f1)" || continue
    if (( used_kb > cap_kb )); then
      echo "[disk-guard] datadir ${DATADIR} hit $((used_kb / 1024 / 1024)) GB > ${DISK_CAP_GB} GB cap — stopping node." >&2
      kill -TERM "$RETH_PID" 2>/dev/null || true
      return
    fi
  done
}

# --------------------------------------------------------------------------- #
# Launch.
# --------------------------------------------------------------------------- #
cleanup() {
  echo "Shutting down..."
  kill "${SNAP_PID:-}" "${GUARD_PID:-}" 2>/dev/null || true
  kill -TERM "${RETH_PID:-}" 2>/dev/null || true
  wait "${RETH_PID:-}" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

echo "Starting reth ($CHAIN, minimal, live-tip, CL-driven) with jemalloc profiling..."
echo "  chain   : $CHAIN"
echo "  datadir : $DATADIR"
echo "  engine  : http://${AUTHRPC_ADDR}:${AUTHRPC_PORT}  (jwt: $JWT_SECRET)"
echo "  metrics : http://${METRICS_ADDR}:${METRICS_PORT}  (heap: ${HEAP_URL})"
echo "  MALLOC_CONF=$MALLOC_CONF"
echo "  >> Start your consensus client now (see command at the bottom of this script)."
echo

# Assemble optional JSON-RPC flags (empty in clean-baseline mode).
RPC_FLAGS=()
if [[ "$ENABLE_RPC" == "true" ]]; then
  RPC_FLAGS=(
    --http --http.addr "$HTTP_ADDR" --http.port "$HTTP_PORT" --http.api "$RPC_API"
    --ws   --ws.addr   "$HTTP_ADDR" --ws.port   "$WS_PORT"  --ws.api  "$WS_API"
  )
  echo "  rpc     : http://${HTTP_ADDR}:${HTTP_PORT} (api: ${RPC_API})  ws:${WS_PORT} (api: ${WS_API})"
fi

"$RETH" node \
  --chain "$CHAIN" \
  $NODE_MODE \
  --jit \
  --datadir "$DATADIR" \
  --max-outbound-peers "$MAX_OUTBOUND_PEERS" \
  --max-inbound-peers "$MAX_INBOUND_PEERS" \
  --authrpc.addr "$AUTHRPC_ADDR" \
  --authrpc.port "$AUTHRPC_PORT" \
  --authrpc.jwtsecret "$JWT_SECRET" \
  --metrics "${METRICS_ADDR}:${METRICS_PORT}" \
  "${RPC_FLAGS[@]}" \
  &
RETH_PID=$!

snapshot_loop & SNAP_PID=$!
disk_guard   & GUARD_PID=$!

# Wait on reth; if it exits, the trap cleans up the helpers.
wait "$RETH_PID"

# --------------------------------------------------------------------------- #
# CONSENSUS CLIENT (run in a SEPARATE terminal).
#
# Run ~/projects/lighthouse/run-beacon.sh — it is preconfigured for the same
# testnet (CHAIN/NETWORK), the same JWT this script generates, and checkpoint
# sync. Start it in a second terminal after this script is up.
#
# The CL drives reth to the tip; reth then follows the live chain. The leak (if
# steady-state) should appear in the heap snapshots over the following days.
# The /debug/pprof/heap endpoint returns Google pprof protobuf — analyze with
# pprof (NOT jeprof):
#   pprof -top -diff_base=~/jeprof/heap-<earlier>.prof \
#     /home/oasis/projects/reth/target/profiling/reth ~/jeprof/heap-<later>.prof
# --------------------------------------------------------------------------- #

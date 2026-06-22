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

# Datadir for the (pruned, minimal) mainnet node. ~350 GB expected.
DATADIR="/home/oasis/.local/share/reth/mainnet-prof"

# Hard disk budget in GB for RETH's datadir. The host disk is ~915 GB; with
# ~150 GB of non-reth usage and a small (blob-pruned, checkpoint-synced) CL,
# reth can safely use ~700 GB while leaving headroom. The previous 380 GB cap
# was based on a stale 500 GB-disk assumption and tripped during initial sync
# while the datadir was at its normal ~382 GB --minimal size.
DISK_CAP_GB=700

# Engine API (auth-RPC) — the consensus client connects here. The JWT secret is
# shared with the CL; it is generated automatically if missing.
AUTHRPC_ADDR="127.0.0.1"
AUTHRPC_PORT="8551"
JWT_SECRET="$DATADIR/jwt.hex"

# Metrics server (exposes Prometheus metrics + /debug/pprof/heap).
METRICS_ADDR="127.0.0.1"
METRICS_PORT="9001"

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

echo "Starting reth (minimal, live-tip, CL-driven) with jemalloc profiling..."
echo "  datadir : $DATADIR"
echo "  engine  : http://${AUTHRPC_ADDR}:${AUTHRPC_PORT}  (jwt: $JWT_SECRET)"
echo "  metrics : http://${METRICS_ADDR}:${METRICS_PORT}  (heap: ${HEAP_URL})"
echo "  MALLOC_CONF=$MALLOC_CONF"
echo "  >> Start your consensus client now (see command at the bottom of this script)."
echo

"$RETH" node \
  --minimal \
  --datadir "$DATADIR" \
  --authrpc.addr "$AUTHRPC_ADDR" \
  --authrpc.port "$AUTHRPC_PORT" \
  --authrpc.jwtsecret "$JWT_SECRET" \
  --metrics "${METRICS_ADDR}:${METRICS_PORT}" \
  &
RETH_PID=$!

snapshot_loop & SNAP_PID=$!
disk_guard   & GUARD_PID=$!

# Wait on reth; if it exits, the trap cleans up the helpers.
wait "$RETH_PID"

# --------------------------------------------------------------------------- #
# CONSENSUS CLIENT (run in a SEPARATE terminal).
#
# Lighthouse with checkpoint sync reaches the tip in minutes and keeps disk
# small. Point it at the SAME JWT secret this script generated.
# Install: https://lighthouse-book.sigmaprime.io/installation.html
#
#   lighthouse bn \
#     --network mainnet \
#     --datadir /home/oasis/.local/share/lighthouse \
#     --execution-endpoint http://127.0.0.1:8551 \
#     --execution-jwt /home/oasis/.local/share/reth/mainnet-prof/jwt.hex \
#     --checkpoint-sync-url https://mainnet.checkpoint.sigp.io \
#     --prune-blobs true
#
# The CL drives reth to the tip; reth then follows the live chain. The leak (if
# steady-state) should appear in the heap snapshots over the following days.
# Compare snapshots with:
#   jeprof --text --base=~/jeprof/heap-<earlier>.prof \
#     /home/oasis/projects/reth/target/profiling/reth ~/jeprof/heap-<later>.prof
# --------------------------------------------------------------------------- #

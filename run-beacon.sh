#!/usr/bin/env bash
#
# run-beacon.sh — Lighthouse beacon node that drives the jemalloc-profiled reth
# node (run-mem-profiling.sh) to the chain tip and keeps it there.
#
# Checkpoint sync reaches the tip in minutes; --prune-blobs keeps the CL's disk
# footprint small. On a testnet (Hoodi) the whole stack is tens of GB.
#
# Run this in a SEPARATE terminal AFTER starting run-mem-profiling.sh, so the
# JWT secret already exists. Both must reference the SAME JWT file.

set -euo pipefail

# --------------------------------------------------------------------------- #
# Configuration — edit these.
# --------------------------------------------------------------------------- #
# Official sigp Lighthouse, installed for Ethereum mainnet. Distinct from the
# disabled PulseChain Lighthouse at /opt/lighthouse/.../lh.
LIGHTHOUSE="/home/oasis/.local/bin/lighthouse-eth-mainnet"

# Network to follow. MUST match CHAIN in run-mem-profiling.sh.
NETWORK="mainnet"

DATADIR="/data/eth-mainnet/lighthouse"

# Engine API endpoint of the reth node (matches run-mem-profiling.sh).
EXECUTION_ENDPOINT="http://127.0.0.1:8551"

# Shared JWT secret — MUST match the one reth generated (its DATADIR).
JWT_SECRET="/data/eth-mainnet/reth/jwt.hex"

# Public mainnet checkpoint-sync provider. See community list:
# https://eth-clients.github.io/checkpoint-sync-endpoints/
CHECKPOINT_URL="https://mainnet.checkpoint.sigp.io"

# BANDWIDTH: Lighthouse defaults to ~100 target peers; beacon gossip (attestations,
# blocks, blobs) at that level is a large share of host bandwidth. A non-staking
# node that only drives an EL follows the chain fine on far fewer. 15 keeps gossip
# healthy; don't go below ~10 or block arrival can get spotty.
TARGET_PEERS=15

# --------------------------------------------------------------------------- #
# Sanity checks.
# --------------------------------------------------------------------------- #
[[ -x "$LIGHTHOUSE" ]] || { echo "error: lighthouse not found ($LIGHTHOUSE)" >&2; exit 1; }
if [[ ! -f "$JWT_SECRET" ]]; then
  echo "error: JWT secret not found at $JWT_SECRET" >&2
  echo "Start run-mem-profiling.sh first — it generates the shared JWT." >&2
  exit 1
fi
mkdir -p "$DATADIR"

echo "Starting Lighthouse beacon node ($NETWORK)..."
echo "  datadir   : $DATADIR"
echo "  execution : $EXECUTION_ENDPOINT  (jwt: $JWT_SECRET)"
echo "  checkpoint: $CHECKPOINT_URL"
echo

exec "$LIGHTHOUSE" bn \
  --network "$NETWORK" \
  --datadir "$DATADIR" \
  --execution-endpoint "$EXECUTION_ENDPOINT" \
  --execution-jwt "$JWT_SECRET" \
  --checkpoint-sync-url "$CHECKPOINT_URL" \
  --target-peers "$TARGET_PEERS" \
  --prune-blobs true

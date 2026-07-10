#!/usr/bin/env bash
#
# reth-watch.sh v2 — hands-off monitor for the mainnet memory-profiling node.
#
# PRIMARY LEAK SIGNAL: reth_jemalloc_allocated (byte-resolution heap, immune to
# mmdx-mmap/page-cache/swap noise). ps-RSS is logged for context only.
# Diagnostic split: RSS↑ with jal flat => mmap/worker/threads; jal↑ => heap leak.
#
# Logs a status line every $INTERVAL and edge-triggered ALERTs for:
#   * reth / lighthouse / rpc-load process dying
#   * reaching the live tip (first time only)
#   * datadir approaching the disk cap; mount low on space
#   * peer collapse
#   * RPC failure counter climbing fast (load generator silently broken)
#   * VmSwap growth (leak hiding in swap)
#
# Logs:   ~/reth-watch/watch.log    (every cycle)
#         ~/reth-watch/alerts.log   (important events only)
# Launch: setsid bash ~/reth-watch.sh >/dev/null 2>&1 &
# Stop:   pkill -f reth-watch.sh
#
set -uo pipefail

M="http://127.0.0.1:9001/metrics"
DATADIR="/data/eth-mainnet/reth"
MOUNT="/data"
INTERVAL=600
DISK_CAP_GB=1500
WARN_DATADIR_GB=1400
WARN_FREE_GB=120
MIN_PEERS=5
WARN_SWAP_MB=500
WARN_RPCFAIL_DELTA=100      # new RPC failures per cycle => load gen broken

DIR="$HOME/reth-watch"; mkdir -p "$DIR"
LOG="$DIR/watch.log"; ALOG="$DIR/alerts.log"

log(){   echo "$(date '+%F %T') $*" >> "$LOG"; }
alert(){ echo "$(date '+%F %T') ALERT: $*" >> "$ALOG"; echo "$(date '+%F %T') ALERT: $*" >> "$LOG"; }
num(){ printf '%s' "${1:-0}" | tr -dc '0-9'; }

tip_flagged=0; reth_down=0; lh_down=0; load_down=0
disk_warned=0; free_warned=0; peers_warned=0; swap_warned=0
prev_rpcfail=""

log "watcher v2 started (interval=${INTERVAL}s cap=${DISK_CAP_GB}G; primary signal=jemalloc_allocated)"

first=1
while true; do
  metrics="$(curl -s --max-time 10 "$M" 2>/dev/null || true)"

  reth_pid="$(pgrep -f 'target/profiling/reth node' | head -1)"
  lh_pid="$(pgrep -f 'lighthouse-eth-mainnet bn' | head -1)"
  load_pid="$(pgrep -f 'rpc-load.sh|ws-load.py' | head -1)"

  exec_blk="$(num "$(printf '%s' "$metrics" | awk -F' ' '/^reth_sync_checkpoint\{stage="Execution"\}/{print $2}')")"
  npv="$(num "$(printf '%s' "$metrics" | awk '/^reth_consensus_engine_beacon_new_payload_valid /{print $2}')")"
  peers="$(num "$(printf '%s' "$metrics" | awk '/^reth_network_connected_peers /{print $2}')")"

  # --- jemalloc (bytes -> MB, primary signal) ---
  jal_mb=$(( $(num "$(printf '%s' "$metrics" | awk '/^reth_jemalloc_allocated /{printf "%d",$2}')") / 1048576 ))
  jres_mb=$(( $(num "$(printf '%s' "$metrics" | awk '/^reth_jemalloc_resident /{printf "%d",$2}')") / 1048576 ))
  jmap_mb=$(( $(num "$(printf '%s' "$metrics" | awk '/^reth_jemalloc_mapped /{printf "%d",$2}')") / 1048576 ))

  # --- RPC failure counter (sum across methods) ---
  rpcfail="$(printf '%s' "$metrics" | awk '/^reth_rpc_server_calls_failed_total/{s+=$2} END{printf "%d",s+0}')"

  # --- process-level ---
  rss_kb="$(num "$(ps -o rss= -p "${reth_pid:-0}" 2>/dev/null)")"; rss_gb=$(( rss_kb/1024/1024 ))
  swap_mb=0; thr=0; fds=0; wrk_mb=0
  if [ -n "$reth_pid" ] && [ -r "/proc/$reth_pid/status" ]; then
    swap_mb=$(( $(num "$(awk '/^VmSwap/{print $2}' /proc/$reth_pid/status)") / 1024 ))
    thr="$(num "$(awk '/^Threads/{print $2}' /proc/$reth_pid/status)")"
    fds="$(ls "/proc/$reth_pid/fd" 2>/dev/null | wc -l)"
    # OutOfProcess revmc JIT worker = child of reth (re-exec'd reth, no args)
    wrk_kb="$(num "$(ps --ppid "$reth_pid" -o rss= 2>/dev/null | awk '{s+=$1} END{print s}')")"
    wrk_mb=$(( wrk_kb / 1024 ))
  fi

  dd_gb="$(num "$(du -sBG "$DATADIR" 2>/dev/null | awk '{print $1}')")"
  free_gb="$(num "$(df -BG --output=avail "$MOUNT" 2>/dev/null | tail -1)")"

  up_r=$([ -n "$reth_pid" ] && echo 1 || echo 0)
  up_l=$([ -n "$lh_pid" ] && echo 1 || echo 0)
  up_load=$([ -n "$load_pid" ] && echo 1 || echo 0)

  log "jal_mb=$jal_mb jres_mb=$jres_mb jmap_mb=$jmap_mb rss_gb=$rss_gb swap_mb=$swap_mb thr=$thr fds=$fds jitworker_mb=$wrk_mb rpcfail=$rpcfail npv=$npv peers=$peers datadir_gb=$dd_gb free_gb=$free_gb reth_up=$up_r lh_up=$up_l load_up=$up_load"

  # --- initialize edge states on first sample (avoid stale re-alerts) ---
  if [ "$first" = 1 ]; then
    [ "$npv" -gt 0 ] && tip_flagged=1
    prev_rpcfail="$rpcfail"
    first=0
  fi

  # --- liveness ---
  if [ "$up_r" = 0 ]; then [ "$reth_down" = 0 ] && { alert "reth process is DOWN"; reth_down=1; }; else reth_down=0; fi
  if [ "$up_l" = 0 ]; then [ "$lh_down" = 0 ] && { alert "lighthouse process is DOWN"; lh_down=1; }; else lh_down=0; fi
  if [ "$up_load" = 0 ]; then [ "$load_down" = 0 ] && { alert "load generator (rpc-load.sh / ws-load.py) is NOT RUNNING — loaded-run data is meaningless without it"; load_down=1; }; else load_down=0; fi

  # --- reached tip (once) ---
  if [ "$tip_flagged" = 0 ] && [ "$npv" -gt 0 ]; then
    alert "REACHED TIP — executing live blocks (npv=$npv). Steady-state leak clock starts NOW."
    tip_flagged=1
  fi

  # --- RPC failures climbing => load gen silently broken ---
  if [ -n "$prev_rpcfail" ] && [ $(( rpcfail - prev_rpcfail )) -ge "$WARN_RPCFAIL_DELTA" ]; then
    alert "RPC failures climbing fast (+$((rpcfail-prev_rpcfail)) this cycle, total $rpcfail) — check rpc-load queries"
  fi
  prev_rpcfail="$rpcfail"

  # --- swap growth (leak can hide there) ---
  if [ "$swap_mb" -ge "$WARN_SWAP_MB" ]; then
    [ "$swap_warned" = 0 ] && { alert "reth VmSwap=${swap_mb}MB — leaked pages may be migrating to swap; RSS/jal trends unreliable"; swap_warned=1; }
  else swap_warned=0; fi

  # --- disk ---
  if [ "$dd_gb" -ge "$WARN_DATADIR_GB" ]; then
    [ "$disk_warned" = 0 ] && { alert "datadir ${dd_gb}G approaching cap ${DISK_CAP_GB}G"; disk_warned=1; }
  else disk_warned=0; fi
  if [ "$free_gb" -le "$WARN_FREE_GB" ] && [ "$free_gb" -gt 0 ]; then
    [ "$free_warned" = 0 ] && { alert "mount $MOUNT free ${free_gb}G is low"; free_warned=1; }
  else free_warned=0; fi

  # --- peers ---
  if [ "$up_r" = 1 ] && [ "$peers" -lt "$MIN_PEERS" ]; then
    [ "$peers_warned" = 0 ] && { alert "peers=$peers (<$MIN_PEERS)"; peers_warned=1; }
  else peers_warned=0; fi

  sleep "$INTERVAL"
done

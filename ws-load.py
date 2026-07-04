#!/usr/bin/env python3
"""
ws-load.py — WebSocket / eth_subscribe workload for the reth leak experiment.

Exercises the subscription registry, the historically leakiest RPC surface,
which the HTTP phase (rpc-load.sh) cannot touch. Three client populations:

  HEALTHY  - persistent connections, subscribe newHeads + logs(USDC), read
             continuously. Long-lived-connection accumulation test.
  SLOW     - subscribe to logs(all Transfers, high volume), then STOP reading.
             websockets' bounded recv queue closes the TCP window, so reth's
             per-connection send buffer takes real backpressure. Classic
             slow-consumer leak test.
  CHURN    - connect, subscribe, then DIRTY-DISCONNECT (abort TCP, no
             eth_unsubscribe, no close frame), in a loop. Tests cleanup of
             dead subscriptions/connections.

Self-verifying: subscription confirmations are checked; failures are counted
and logged. Stats every 60s to ~/reth-watch/ws-load.log.

Run:  python3 ws-load.py            (Ctrl-C to stop)
Tune: WS_URL, N_HEALTHY, N_SLOW, CHURN_PERIOD below or via env.
"""
import asyncio, json, os, signal, socket, sys, time

try:
    import websockets
except ImportError:
    sys.exit("pip3 install --user websockets")

WS_URL       = os.environ.get("WS_URL", "ws://127.0.0.1:8546")
N_HEALTHY    = int(os.environ.get("N_HEALTHY", "10"))
N_SLOW       = int(os.environ.get("N_SLOW", "5"))
CHURN_PERIOD = float(os.environ.get("CHURN_PERIOD", "5"))   # seconds per churn cycle
LOG_PATH     = os.environ.get("LOG", os.path.expanduser("~/reth-watch/ws-load.log"))

USDC     = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"

stats = {"healthy_msgs": 0, "healthy_reconnects": 0, "slow_conns": 0,
         "churn_cycles": 0, "sub_fails": 0, "errors": 0}

def log(msg: str):
    line = f"{time.strftime('%F %T')} {msg}"
    print(line, flush=True)
    with open(LOG_PATH, "a") as f:
        f.write(line + "\n")

async def subscribe(ws, params, req_id):
    await ws.send(json.dumps({"jsonrpc": "2.0", "id": req_id,
                              "method": "eth_subscribe", "params": params}))
    resp = json.loads(await ws.recv())
    if "result" not in resp:
        stats["sub_fails"] += 1
        return None
    return resp["result"]

async def healthy_client(idx: int):
    """Persistent connection; subscribes and reads forever. Reconnects on drop."""
    while True:
        try:
            async with websockets.connect(WS_URL, ping_interval=20) as ws:
                ok1 = await subscribe(ws, ["newHeads"], 1)
                ok2 = await subscribe(ws, ["logs", {"address": USDC,
                                                    "topics": [TRANSFER]}], 2)
                if not (ok1 and ok2):
                    await asyncio.sleep(5); continue
                async for _ in ws:
                    stats["healthy_msgs"] += 1
        except Exception:
            stats["errors"] += 1
            stats["healthy_reconnects"] += 1
            await asyncio.sleep(3)

async def slow_client(idx: int):
    """Subscribes to a high-volume stream then never reads another frame.
    max_queue backpressure closes the TCP window -> reth's send side buffers."""
    while True:
        try:
            async with websockets.connect(WS_URL, ping_interval=None,
                                          max_queue=4) as ws:
                # all ERC-20 Transfers = high volume
                sub = await subscribe(ws, ["logs", {"topics": [TRANSFER]}], 1)
                if not sub:
                    await asyncio.sleep(5); continue
                stats["slow_conns"] += 1
                # stop reading entirely; hold the connection open for a long time
                await asyncio.sleep(1800)          # 30 min, then cycle
        except Exception:
            stats["errors"] += 1
            await asyncio.sleep(5)

async def churn_client():
    """Connect, subscribe, dirty-disconnect (TCP abort, no unsubscribe/close)."""
    while True:
        try:
            ws = await websockets.connect(WS_URL, ping_interval=None)
            await subscribe(ws, ["newHeads"], 1)
            await subscribe(ws, ["logs", {"address": USDC, "topics": [TRANSFER]}], 2)
            await subscribe(ws, ["newPendingTransactions"], 3)
            # dirty disconnect: abort the underlying transport, no close frame
            transport = ws.transport
            sock = transport.get_extra_info("socket")
            if sock is not None:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                                b"\x01\x00\x00\x00\x00\x00\x00\x00")  # linger=on,0 -> RST
            transport.abort()
            stats["churn_cycles"] += 1
        except Exception:
            stats["errors"] += 1
        await asyncio.sleep(CHURN_PERIOD)

async def reporter():
    while True:
        await asyncio.sleep(60)
        log(f"healthy_msgs={stats['healthy_msgs']} reconnects={stats['healthy_reconnects']} "
            f"slow_conns={stats['slow_conns']} churn_cycles={stats['churn_cycles']} "
            f"sub_fails={stats['sub_fails']} errors={stats['errors']}")

async def main():
    log(f"ws-load starting against {WS_URL} "
        f"(healthy={N_HEALTHY} slow={N_SLOW} churn_period={CHURN_PERIOD}s)")
    tasks = [asyncio.create_task(healthy_client(i)) for i in range(N_HEALTHY)]
    tasks += [asyncio.create_task(slow_client(i)) for i in range(N_SLOW)]
    tasks += [asyncio.create_task(churn_client()), asyncio.create_task(reporter())]
    await asyncio.gather(*tasks)

if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass

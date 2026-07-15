# Mainnet Live-Tip Memory Profiling — Full Runbook

Complete, self-contained instructions to reproduce the steady-state memory-leak
profiling setup on a **mainnet** node, from scratch on a new machine with ample
disk. This mirrors exactly the setup used on the original host; the only reason
for a new machine is disk (mainnet does not fit ~725 GB — see [Disk
sizing](#0-disk-sizing)).

The leak surfaces only after days of following the live chain tip, so this runs
a full execution client (reth, jemalloc-profiled) + a consensus client
(Lighthouse) and snapshots the heap over time for `pprof` diffing.

Two helper scripts in this repo do the running: `run-mem-profiling.sh`
(execution client) and `run-beacon.sh` (consensus client). Both are
parameterized — you edit a few variables for mainnet.

---

## 0. Disk sizing

reth's staged sync runs the **Bodies stage to the full tip first** — it
downloads and stores *every historical transaction body from genesis* before
later stages or the pruner run. So the **transient peak during sync is much
larger than the final pruned size**:

| Mode | Final size | Transient sync peak | Notes |
| --- | --- | --- | --- |
| `--minimal` | ~350 GB | ~750+ GB | Does NOT fit a 725 GB disk. |
| `--full` | ~920 GB | ~1+ TB | **Recommended** — representative of a real live node. |
| archive (no flag) | ~1.77 TB | ~1.8 TB+ | Only if you need full historical state. |

For `--full` mainnet, provision **≥1.5 TB free**, preferably NVMe. Initial sync
executes every block from genesis (reth has no snap-sync), so expect it to take
a while even on fast hardware. The steady-state leak clock only starts once the
node is at the tip and following live.

## 0b. Bandwidth sizing

At defaults (reth 100 outbound + 30 inbound peers, Lighthouse ~100 target peers)
a mainnet EL+CL pair moves on the order of **hundreds of GB per day** — the
Jun–Jul 2026 campaign measured ~800 GB/day host-wide, dominated by EL tx gossip
and CL beacon gossip. On metered hosts this blows through caps in days.

Both run scripts therefore default to lean peering (`MAX_OUTBOUND_PEERS=8` /
`MAX_INBOUND_PEERS=4` in `run-mem-profiling.sh`, `TARGET_PEERS=15` in
`run-beacon.sh`), roughly a **~90% bandwidth cut**. A CL-driven tip-follower is
unaffected for leak-profiling purposes: the CL delivers blocks via the engine
API. Raise the limits only if txpool gossip realism is part of the experiment
(the txpool sees proportionally fewer pending transactions with fewer peers).
Initial sync is also faster with more peers — for the from-genesis sync phase you
can temporarily raise EL peers, then restart lean once at the tip.

---

## 1. Clone

```bash
git clone -b memory-leak-profiling-setup https://github.com/augchan42/reth.git
cd reth
```

---

## 2. Rust toolchain

reth requires `edition = "2024"` (MSRV 1.95). Install/upgrade:

```bash
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh   # if rustup absent
rustup update stable
rustc --version    # expect >= 1.96
```

---

## 3. LLVM 22 (only if building WITH the `jit` feature)

The reth binary's **default features include `jit`**, which pulls in
`revmc → llvm-sys` (crate `llvm-sys` v221) and needs **LLVM 22.x** headers and
libs. You have two choices:

### Option A — Skip JIT (simplest; recommended unless you specifically need it)

Most node operators don't need the EVM JIT. Building without it removes the
entire LLVM dependency. Jump to [section 4, no-jit build](#4-build-the-profiling-binary).

### Option B — Install LLVM 22 and build with JIT

If you have `sudo` and your distro packages LLVM 22:

```bash
sudo apt-get install -y llvm-22-dev libzstd-dev clang-22   # Debian/Ubuntu if available
export LLVM_SYS_221_PREFIX=$(llvm-config-22 --prefix)
```

If no LLVM 22 package exists (e.g. Ubuntu 22.04 maxes at LLVM 15) **and/or you
have no sudo**, use the prebuilt release as on the original host:

```bash
# Download the official prebuilt LLVM 22.x for Linux x64
curl -fLO https://github.com/llvm/llvm-project/releases/download/llvmorg-22.1.8/LLVM-22.1.8-Linux-X64.tar.xz
mkdir -p ~/llvm-22 && tar -xf LLVM-22.1.8-Linux-X64.tar.xz -C ~/llvm-22 --strip-components=1
export LLVM_SYS_221_PREFIX=~/llvm-22
export PATH=~/llvm-22/bin:$PATH
```

**zstd workaround (only if `libzstd.a` is missing and you can't install
`libzstd-dev`):** the prebuilt LLVM's `llvm-config --system-libs` references
`/usr/lib/x86_64-linux-gnu/libzstd.a`, and `llvm-sys` panics if that file
doesn't exist. Wrap `llvm-config` to rewrite the path, and provide a `.so`:

```bash
cd ~/llvm-22/bin
mv llvm-config llvm-config.real
cat > llvm-config <<'EOF'
#!/bin/bash
args=("$@")
if [[ " ${args[@]} " =~ " --system-libs " ]]; then
  exec ~/llvm-22/bin/llvm-config.real "$@" | sed 's|/usr/lib/x86_64-linux-gnu/libzstd\.a|-lzstd|g'
else
  exec ~/llvm-22/bin/llvm-config.real "$@"
fi
EOF
chmod +x llvm-config
cd -
mkdir -p ~/local-lib
ln -sf /usr/lib/x86_64-linux-gnu/libzstd.so.1 ~/local-lib/libzstd.so
export LIBRARY_PATH=~/local-lib:$LIBRARY_PATH
```

> **Link error `undefined symbol: llvm::isCurrentDebugType`** means an LLVM
> build/version *mismatch* (an assertions-enabled `llvm-config` on PATH while a
> release LLVM is linked, or two LLVMs). LLVM isn't missing — it's mismatched.
> Easiest fix: use Option A (no JIT).

---

## 4. Build the profiling binary

**With JIT** (after section 3, Option B):

```bash
cargo build --features jemalloc-prof --profile profiling
```

**Without JIT** (Option A — no LLVM needed):

```bash
cargo build --profile profiling --bin reth --no-default-features \
  --features jemalloc-prof,otlp,otlp-logs,reth-revm/portable,js-tracer,keccak-cache-global,asm-keccak,min-trace-logs
```

Output: `target/profiling/reth` (optimized + debuginfo, ~2.2 GB).

Verify jemalloc profiling is compiled in:

```bash
./target/profiling/reth --version | grep -i jemalloc
nm target/profiling/reth | grep -q opt_prof_active_ctl && echo "jemalloc prof: OK"
```

---

## 5. Analysis tools

### pprof (required — analyzes the heap snapshots)

reth's `/debug/pprof/heap` endpoint returns **Google pprof protobuf** (not
jemalloc text), so you analyze with `pprof`. It's a Go program:

```bash
# Install Go (no sudo) — grab the current linux-amd64 tarball
curl -fLO https://go.dev/dl/go1.26.4.linux-amd64.tar.gz
tar -C ~/.local -xzf go1.26.4.linux-amd64.tar.gz
export PATH=~/.local/go/bin:~/go/bin:$PATH

go install github.com/google/pprof@latest    # -> ~/go/bin/pprof
pprof --help >/dev/null && echo "pprof: OK"
```

### jeprof (optional — only for on-disk jemalloc dumps, not used here)

The build produces a matching `jeprof`; install it if you ever capture on-disk
`MALLOC_CONF prof_prefix` dumps:

```bash
install -m755 target/profiling/build/tikv-jemalloc-sys-*/out/build/bin/jeprof ~/.local/bin/jeprof
```

---

## 6. Install Lighthouse (consensus client)

No sudo needed — use the prebuilt release:

```bash
curl -fLO https://github.com/sigp/lighthouse/releases/download/v8.1.3/lighthouse-v8.1.3-x86_64-unknown-linux-gnu.tar.gz
tar -xzf lighthouse-v8.1.3-x86_64-unknown-linux-gnu.tar.gz
install -m755 lighthouse ~/.local/bin/lighthouse
lighthouse --version
```

(Use the current release if newer; v8.x is fine.)

---

## 7. Configure the scripts for mainnet

Both scripts are parameterized. Edit the variables at the top:

**`run-mem-profiling.sh`** (execution client):

| Variable | Set to |
| --- | --- |
| `RETH` | absolute path to `target/profiling/reth` |
| `CHAIN` | `"mainnet"` |
| `NODE_MODE` | `"--full"` (or `"--minimal"` / `""` for archive) |
| `DATADIR` | a path on the big disk, e.g. `/data/reth/${CHAIN}-prof` |
| `DISK_CAP_GB` | below your free space, e.g. `1200` |

It enables the Engine API (`:8551`, JWT auth — generated automatically), the
metrics/heap endpoint (`:9001`), a 15-minute heap-snapshot collector into
`~/jeprof/`, and a disk guard.

**`run-beacon.sh`** (consensus client):

| Variable | Set to |
| --- | --- |
| `NETWORK` | `"mainnet"` |
| `CHECKPOINT_URL` | `"https://mainnet.checkpoint.sigp.io"` |
| `JWT_SECRET` | must equal reth's `${DATADIR}/jwt.hex` |
| `DATADIR` | a path on the big disk |

> If you set a custom reth `DATADIR`, update `JWT_SECRET` in `run-beacon.sh` to
> match (it defaults to `~/.local/share/reth/${NETWORK}-prof/jwt.hex`).

---

## 8. Run (two terminals)

```bash
./run-mem-profiling.sh      # terminal 1 — start FIRST (generates the shared JWT)
./run-beacon.sh             # terminal 2
```

Lighthouse checkpoint-syncs to the tip in minutes and drives reth via forkchoice;
reth then execute-syncs to the tip and begins following live. For a multi-day
run, launch each under `tmux`, `nohup`, or a `systemd` unit so it survives
terminal disconnects.

Sanity checks while running:

```bash
curl -s -o /dev/null -w "authrpc %{http_code}\n" http://127.0.0.1:8551/     # 401 = up + auth-protected (correct)
curl -s -o /dev/null -w "heap %{http_code}\n"   http://127.0.0.1:9001/debug/pprof/heap   # 200 = profiling live
ls -lh ~/jeprof/heap-*.prof                                                 # snapshots accumulating
```

---

## 9. Analyze — catch the leak

Diff a later snapshot against an earlier one to isolate what is *growing*:

```bash
RETH=./target/profiling/reth

# Top growth between two snapshots
pprof -top -diff_base=~/jeprof/heap-<early>.prof "$RETH" ~/jeprof/heap-<late>.prof

# Interactive web UI (flame graph + call tree) — best for exploring
pprof -http=127.0.0.1:8088 -diff_base=~/jeprof/heap-<early>.prof \
  "$RETH" ~/jeprof/heap-<late>.prof
```

- Pick snapshots **far apart** in time (hours/days); sampling noise dominates
  over short intervals.
- A steady, monotonic climb in one call path across several snapshots is the
  leak. Ignore `prof_backtrace_impl` at the leaf — that's jemalloc's own
  sampling frame.
- Only diff snapshots from a **single continuous run** — restarting reth resets
  the heap.
- First symbolization is slow (~2.2 GB debuginfo binary); the `-http` UI
  symbolizes once and is then responsive.

---

## 10. Notes

- Match the reporter's node config if known (mode, RPC surface, etc.) — the leak
  may be specific to it. `--full` is the default assumption here.
- All persistent env (LLVM build vars, Go/pprof PATH) should go in `~/.bashrc`
  so fresh shells can build and analyze.
- See [memory-leak-setup.md](memory-leak-setup.md) for the original build-env
  notes and the pprof-vs-jeprof format details.

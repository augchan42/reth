# Memory Leak Investigation Setup

## Goal

Building `reth` with `--features jemalloc-prof --profile profiling` to enable
jemalloc profiling for tracking down a memory leak.

## Build Environment

**OS:** Ubuntu 22.04.5 LTS (Jammy)

### Rust Toolchain

The project requires `edition = "2024"` (MSRV 1.95). The system had Rust
1.72.1, which only supports editions 2015/2018/2021.

**Fix:** Updated Rust to 1.96.0 via `rustup update stable`.

### LLVM 22 (JIT Dependency)

The default features of the `reth` binary include `jit`, which pulls in
`revmc` → `inkwell` → `llvm-sys`. The `llvm-sys` crate (v221) needs
**LLVM 22.x** headers and libraries.

No apt package for LLVM 22 exists on Ubuntu 22.04 (max available: LLVM 15).
No `sudo` access to install dev packages.

**Fix:** Downloaded a pre-built LLVM 22.1.8 from GitHub releases:

```
LLVM-22.1.8-Linux-X64.tar.xz
```

Extracted to `/home/oasis/llvm-22`.

#### Wrapper script for llvm-config

The pre-built LLVM's `llvm-config --system-libs` references
`/usr/lib/x86_64-linux-gnu/libzstd.a`, which does not exist on this system
(only `libzstd.so.1` is installed, no dev package). The `llvm-sys` build
script panics when the referenced file doesn't exist.

**Fix:** Replaced `/home/oasis/llvm-22/bin/llvm-config` with a wrapper that
rewrites the `--system-libs` output, replacing the `.a` path with `-lzstd`.
A `libzstd.so` symlink was created at `/home/oasis/local-lib/libzstd.so`
pointing to the system's `libzstd.so.1`, and `LIBRARY_PATH` is set so the
linker resolves `-lzstd`.

## Build Command

```bash
LLVM_SYS_221_PREFIX=/home/oasis/llvm-22 \
PATH=/home/oasis/llvm-22/bin:$PATH \
LIBRARY_PATH=/home/oasis/local-lib:$LIBRARY_PATH \
cargo build --features jemalloc-prof --profile profiling
```

## Persistent Environment (add to `~/.bashrc`)

```bash
export LLVM_SYS_221_PREFIX=/home/oasis/llvm-22
export PATH=/home/oasis/llvm-22/bin:$PATH
export LIBRARY_PATH=/home/oasis/local-lib:$LIBRARY_PATH
```

These are now present in `~/.bashrc`.

## Build Output

```
target/profiling/reth   (optimized + debuginfo)
```

Verified the binary was compiled with jemalloc's `--enable-prof`: the
`opt_prof_*` mallctl symbols and the default `prof:true,prof_active:true,
lg_prof_sample:19` config string are present in the binary.

## Running with Profiling

The binary ships with a built-in default `MALLOC_CONF` of
`prof:true,prof_active:true,lg_prof_sample:19`. To also write periodic heap
dumps to disk, set `prof_prefix` (and optionally enable gdump/periodic dumps):

```bash
mkdir -p /home/oasis/jeprof

MALLOC_CONF=prof:true,prof_active:true,lg_prof_sample:19,prof_prefix:/home/oasis/jeprof/jeprof \
  /home/oasis/projects/reth/target/profiling/reth node <flags>
```

Useful `MALLOC_CONF` knobs:

- `lg_prof_sample:N` — sample one allocation per `2^N` bytes. Default `19`
  (≈512 KiB). Lower = more detail + more overhead.
- `prof_gdump:true` — dump automatically whenever heap usage hits a new high
  water mark.
- `lg_prof_interval:N` — dump every `2^N` bytes allocated.

To force a dump on demand from a running process, send it via the jemalloc
mallctl (e.g. an admin RPC if exposed) or rely on `prof_gdump`/interval dumps.

## Two Snapshot Formats — Pick the Right Tool

There are two ways to capture a heap profile, and they are **not**
interchangeable in their analysis tooling:

| Source | Format | Analyze with |
| --- | --- | --- |
| HTTP `/debug/pprof/heap` (metrics server) | gzip'd **Google pprof protobuf** | `pprof` |
| On-disk jemalloc dumps (`MALLOC_CONF` `prof_prefix`) | jemalloc **text heap** | `jeprof` |

reth's endpoint converts the dump to pprof protobuf
(`crates/node/metrics/src/server.rs`, `profile.to_pprof(...)`), so `jeprof`
**cannot** read it (`header size >= 2**16`). The scripts below use the HTTP
endpoint, so the workflow is pprof-based.

### Installing pprof (no sudo)

`pprof` is a Go program; build it once:

```bash
# Go to ~/.local/go (download the current linux-amd64 tarball from go.dev/dl)
export PATH=/home/oasis/.local/go/bin:/home/oasis/go/bin:$PATH
go install github.com/google/pprof@latest   # -> ~/go/bin/pprof
```

The Go + pprof PATH is persisted in `~/.bashrc`.

`jeprof` is also installed (`~/.local/bin/jeprof`, copied from the jemalloc the
build produced under `target/profiling/build/tikv-jemalloc-sys-*/out/build/bin/`)
for the rare case of analyzing on-disk jemalloc dumps.

## Reproducing the Leak — Live-Tip Setup

The reported leak is **steady-state** (surfaces after ~a week on a live node),
so it lives in the live-tip code paths (Engine API, payload validation, txpool,
canonical updates). Reproducing it requires the node *following the chain tip*,
which post-merge needs a consensus client driving forkchoice. Historical
(`--debug.tip`) sync will NOT exercise it.

Two scripts drive this:

- `~/projects/reth/run-mem-profiling.sh` — reth in `--minimal` mode (~380 GB,
  almost all history in `static_files`; MDBX state stays tiny), auth-RPC +
  shared JWT, metrics/heap endpoint, a 15-minute heap-snapshot collector into
  `~/jeprof/`, and a disk guard that stops the node if its datadir exceeds
  700 GB. NOTE: the host disk is ~915 GB, not the 500 GB originally assumed —
  the first run was killed by a too-tight 380 GB guard while the datadir sat at
  its normal ~382 GB size, ~hours before reaching steady state.
- `~/projects/lighthouse/run-beacon.sh` — Lighthouse v8.x beacon node,
  checkpoint sync, `--prune-blobs true`, same JWT.

Run reth first (it generates the JWT), then Lighthouse in a second terminal.
Lighthouse checkpoint-syncs in minutes; reth then execute-syncs to the tip and
follows live. The steady-state clock only starts once reth is at the tip.

Caveat: we don't know the reporter's node mode. `--minimal` is the only mode
that fits the disk budget alongside a CL; if the leak is config-specific
(full/archive), it may not reproduce.

## Planned: Swap to Testnet

We will still swap this setup to a testnet (smaller state/disk footprint, faster
to reach tip). That migration is being managed in a separate window — do not
re-launch the mainnet nodes here assuming they are the active target.

## Analyzing Snapshots with pprof

Diff a later snapshot against an earlier one to isolate what is *growing* (the
leak), rather than total live heap. The `-diff_base` flag does exactly this:

```bash
RETH=/home/oasis/projects/reth/target/profiling/reth

# Top growth between two snapshots
pprof -top -diff_base=~/jeprof/heap-<earlier>.prof "$RETH" ~/jeprof/heap-<later>.prof

# Interactive web UI (flame graph + call tree) — best for exploring
pprof -http=127.0.0.1:8088 -diff_base=~/jeprof/heap-<earlier>.prof \
  "$RETH" ~/jeprof/heap-<later>.prof
```

Grab a snapshot on demand any time:

```bash
curl -s http://127.0.0.1:9001/debug/pprof/heap -o now.prof
```

Notes:

- A steady, monotonic climb in one call path across several spaced-out
  snapshots is the leak. Ignore `prof_backtrace_impl` at the leaf — that is
  jemalloc's own sampling frame.
- Pick snapshots far apart in time; sampling noise dominates over short
  intervals.
- First symbolization is slow (the profiling binary is ~2.2 GB with debuginfo);
  the `-http` UI symbolizes once and is then responsive.

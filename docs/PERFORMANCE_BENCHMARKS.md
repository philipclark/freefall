# Freefall Empirical Performance Benchmarks & Milestones

## Methodology

Every latency-critical path in Freefall is benchmarked empirically via `npm run bench` (`src/bench.ts`) against the compiled **release** `freefall-engine` binary (`swift build -c release`) and compiled TypeScript runtime (`dist/`).

- Timers use high-resolution monotonic clocks: `perf_hooks.performance.now()` on the Node.js side and `DispatchTime.now().uptimeNanoseconds` inside the Swift engine.
- Every milestone validates **correctness alongside latency** (uncapped AX transformation reduction + expected diff entries, synchronous CoreAnimation `CATransaction.flush()` AppKit draw passes verified via `renderedGeneration`, valid JPEG headers & strictly advancing `frameSequence` for fresh captures, real `dist/cli.js mcp` child process stdio round-trips, and guaranteed daemon/SQLite cleanup in `finally`).
- `npm run bench` exits non-zero if any milestone fails (including if Screen Recording TCC permission is unavailable for live capture), acting as a deterministic **Definition of Done** gate.

## Performance Milestones (Definition of Done)

| ID | Milestone | Measurement | Target (Done) |
|---|---|---|---|
| **M1** | Warm Unix-Socket IPC Round-Trip | 200 sequential `ping` RPCs over persistent Unix socket | **p50 ≤ 1.0 ms & p95 ≤ 2.5 ms** |
| **M2** | Engine Cold-Start to Ready | 5 fresh cold spawns until first `ping` succeeds | **p50 ≤ 300 ms** |
| **M3** | 100-Command Skydive-DSL Parse & Validate (IPC) | 100 iterations of a 100-command multi-action/overlay script (`dryRun: true`) | **p95 ≤ 2.0 ms** |
| **M4** | AX 2,000-Node Uncapped Transform + Render + Diff | 50 iterations on a 2,009-node deep Electron-style AX tree (`maxElements: nil`, verified diff entries) | **transform p95 ≤ 15 ms, diff p95 ≤ 3 ms, uncapped reduction ≥ 50%** |
| **M5** | Overlay Batch Draw (6 shapes, verified AppKit render) + Clear | 30 iterations with `syncRender: true` (`CATransaction.flush()` + `renderedGeneration` check + 6-item list check) | **p50 ≤ 8.0 ms & p95 ≤ 18.0 ms** |
| **M6a** | Live ScreenCaptureKit Warm Frame Encode (1440w JPEG) | 15 captures from warm persistent `SCStream` + GPU `CIContext` JPEG encode (valid `FF D8` JPEG verified) | **p50 ≤ 25 ms & p95 ≤ 45 ms** |
| **M6b** | Live ScreenCaptureKit Fresh Frame Acquisition | 10 captures with `requireFresh: true` after real display pixel updates, verifying strictly advancing `frameSequence` & valid JPEG | **p50 ≤ 80 ms & p95 ≤ 120 ms** |
| **M7** | SQLite Task/VFS Write + Read + Patch + Search Cycle | 200 mixed transactional cycles on disk-backed WAL SQLite DB (`node:sqlite`, cached prepared statements) | **p95 ≤ 1.5 ms** |
| **M8** | MCP Stdio End-to-End Tool Call Overhead | 50 sequential JSON-RPC `tools/call` round-trips over real `dist/cli.js mcp` stdio pipes (non-error content verified) | **p50 ≤ 2.5 ms & p95 ≤ 6.0 ms** |

---

## Iteration Log

### Iteration 0 — Baseline (3 Milestones Failed: M3, M5, M6)
- **M3** DSL 100-cmd IPC: `p95=5.426 ms` (FAIL — `Task`+semaphore per RPC + uncached `CGDisplayCopyDisplayMode` + per-char tokenizer)
- **M5** Overlay draw + clear: `p50=498.28 ms, p95=504.49 ms` (FAIL — WindowServer 500 ms `orderOut`/`orderFrontRegardless` throttle)
- **M6** Live ScreenCaptureKit 1440w JPEG: `p50=101.59 ms, p95=114.06 ms` (FAIL — per-frame `SCShareableContent` + `SCScreenshotManager` teardown)

### Iteration 1 & 2 — Runtime Optimizations
- Warm persistent `SCStream` frame hub (`StreamCoordinator` actor + GPU `CIContext` encoding + idle reaper)
- Lock-backed overlay state + `alphaValue` hiding + `wantsLayer` + synchronous `CATransaction.flush()` when `syncRender: true`
- Synchronous RPC fast-path + cached display geometry + fast UTF-8 DSL tokenization
- Cached SQLite prepared statements + atomic SQL append upsert + `BEGIN IMMEDIATE` patch

### Iteration 3 — Hardened Benchmarks & Adversarial Security/Correctness Fixes (All 9 Milestones Passed)

| ID | Milestone | Target | Verified Observed | Status |
|---|---|---|---|---|
| **M1** | Warm Unix-Socket IPC Round-Trip | p50 ≤ 1.0 ms & p95 ≤ 2.5 ms | **p50=0.034 ms, p95=0.064 ms** | **PASS** |
| **M2** | Engine Cold-Start to Ready | p50 ≤ 300 ms | **p50=52.930 ms** | **PASS** |
| **M3** | 100-Command DSL Parse & Validate (IPC) | p95 ≤ 2.0 ms | **p50=0.521 ms, p95=0.610 ms** | **PASS** |
| **M4** | AX 2,000-Node Uncapped Transform + Diff | transformP95 ≤ 15 ms, diffP95 ≤ 3 ms, red. ≥ 50% | **3.604 ms / 0.158 ms / 77.7%** (`2009→448`) | **PASS** |
| **M5** | Overlay Batch Draw (6 shapes, verified AppKit render) + Clear | p50 ≤ 8.0 ms & p95 ≤ 18.0 ms | **p50=2.452 ms, p95=3.723 ms** | **PASS** |
| **M6a** | Live ScreenCaptureKit Warm Frame Encode (1440w JPEG) | p50 ≤ 25 ms & p95 ≤ 45 ms | **p50=7.990 ms, p95=9.843 ms** (`1440w`, ~247 KiB, `usedLiveStream=true`) | **PASS** |
| **M6b** | Live ScreenCaptureKit Fresh Frame Acquisition (advancing seq) | p50 ≤ 80 ms & p95 ≤ 120 ms | **p50=33.106 ms, p95=34.794 ms** (10/10 live fresh frames) | **PASS** |
| **M7** | SQLite Task/VFS Write+Read+Patch Cycle | p95 ≤ 1.5 ms | **p50=0.044 ms, p95=0.168 ms** | **PASS** |
| **M8** | MCP Stdio End-to-End Tool Call Overhead | p50 ≤ 2.5 ms & p95 ≤ 6.0 ms | **p50=0.085 ms, p95=0.211 ms** | **PASS** |

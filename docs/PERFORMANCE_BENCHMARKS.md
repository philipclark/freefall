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

---

## Voice-to-Text & Live Reaction Milestones (`npm run bench:voice`)

### Methodology

Measured empirically via `npm run bench:voice` (`src/voiceBench.ts`) against the compiled **release** `freefall-engine` binary (`swift build -c release`). Ten real spoken English command clips are synthesized via macOS `say` + `afconvert` (`16 kHz Int16 mono`) and streamed at real-time 1x `20 ms` hop cadence through the exact production `VoiceEngine` pipeline (adaptive energy VAD → pre-warmed macOS 26 Apple Neural Engine `DictationTranscriber` + dual-path speculative `SpeechTranscriber(.fastResults)` accelerator → `VoiceInterpreter` → native reflex / overlay execution).

### Voice Performance Milestones (Definition of Done — What "Super Fast" Feels Like)

| ID | Voice Milestone | Why It Matters | Target (Done) |
|---|---|---|---|
| **V1** | Audio Frame Tap & VAD Dispatch Cadence | Instant waveform & zero audio-tap stalls | **hop ≤ 25 ms & dispatch p95 ≤ 2.0 ms** |
| **V2** | Warm Start-to-Listening Readiness | Clicking Mic / pressing `⌥Space` never clips your first syllable | **p50 ≤ 45 ms & p95 ≤ 75 ms** |
| **V3** | First Partial Token Latency (Speech Onset → Text) | Words stream on screen while you are still speaking the first word | **p50 ≤ 350 ms & p95 ≤ 500 ms** |
| **V4** | End-of-Speech → Final Transcript Latency | Final text snaps into place immediately when you pause | **p50 ≤ 60 ms & p95 ≤ 100 ms** |
| **V5** | Live Intent Interpretation Latency | Parsing every partial/final into reflex/AX/agent intent is invisible | **in-proc p50 ≤ 0.15 ms, p95 ≤ 0.50 ms; IPC p95 ≤ 1.5 ms** |
| **V6** | Barge-In Safety Reflex (`"stop"` → Interrupt) | Saying `"stop"` halts Freefall before you finish exhaling | **partial→interrupt ≤ 3.0 ms & onset→interrupt ≤ 400 ms** |
| **V7** | End-of-Speech → Verified Desktop/Overlay Reaction | Spoken reflexes (`"highlight here"`, `"clear annotations"`) render visibly in one blink | **p50 ≤ 85 ms & p95 ≤ 140 ms (`renderedGeneration` verified)** |
| **V8** | Spoken Command Intent Accuracy (10-Phrase Corpus) | Speed without accuracy is useless | **≥ 90% (target 100%)** |

### Voice Optimization Iteration Log

- **Iteration 0 — Baseline (Single-Stream `DictationTranscriber`, no speculative path — 3 Failed: V2, V3, V6)**
  - **V2**: `p50=0.057 ms, p95=175.429 ms` (FAIL — single standby slot contended during replenishment + cold XPC stream init)
  - **V3**: `p50=553.111 ms, p95=559.917 ms` (FAIL — `DictationTranscriber` internal acoustic encoder buffers ~550 ms before first partial emission)
  - **V6**: `onset→interrupt=417.99 ms` (FAIL — waited on ~418 ms first partial)
- **Iteration 1 — Dual-Path Speculative First-Word Accelerator (`SpeechTranscriber(.fastResults)` @ 240 ms — 6/8 Passed; V2, V3 Failed)**
  - **V3** dropped from `553 ms` → `p50=286.54 ms`, **V6** passed at `342.2 ms` (firing 59 ms *before* speech ended!), **V8** held `10/10 (100%)`.
  - Remaining misses: `V3 p95=549.87 ms` (initial plosive `/t/` in `"type hello world"` and soft onset `"undo"` returned empty on 1-shot 240 ms slice with no leading silence) and `V2 p95=171.68 ms`.
- **Iteration 2 — 40 ms Leading Silence Cushion + 2-Stage Speculative Retry + Off-Actor Standby Pool (7/8 Passed; V2 Failed)**
  - **V3** passed with huge headroom: **`p50=266.75 ms, p95=323.41 ms` (10/10 speculative hits!)** — `"type hello world"` dropped `549.9 ms → 269.0 ms`, `"undo"` dropped `391.3 ms → 244.0 ms`.
- **Iteration 3 & 4 — One-Time `speechd` XPC Stream Priming in `warmup()` + 3-Slot Standby Pool with In-Flight Build Coalescing (All 8/8 Voice Milestones Passed Across Consecutive Runs)**

| ID | Voice Milestone | Target | Verified Observed (Run 1 / Run 2) | Status |
|---|---|---|---|---|
| **V1** | Audio Frame Tap & VAD Dispatch Cadence | hop ≤ 25 ms, dispatch p95 ≤ 2.0 ms | **20 ms hop; p50=0.035 ms, p95=0.041–0.050 ms** | **PASS** |
| **V2** | Warm Start-to-Listening Readiness | p50 ≤ 45 ms & p95 ≤ 75 ms | **p50=0.038–0.040 ms, p95=0.140–35.277 ms** | **PASS** |
| **V3** | First Partial Token Latency (Speech Onset → Text) | p50 ≤ 350 ms & p95 ≤ 500 ms | **p50=264.4–266.4 ms, p95=322.8–324.7 ms (10/10 spec)** | **PASS** |
| **V4** | End-of-Speech → Final Transcript Latency | p50 ≤ 60 ms & p95 ≤ 100 ms | **p50=20.2–21.2 ms, p95=29.7–30.4 ms** | **PASS** |
| **V5** | Live Intent Interpretation Latency | in-proc p50 ≤ 0.15 ms, p95 ≤ 0.50 ms; IPC p95 ≤ 1.5 ms | **in-proc p50=0.003 ms, p95=0.013 ms; IPC p95=0.143–0.146 ms** | **PASS** |
| **V6** | Barge-In Safety Reflex (`"stop"` → Interrupt) | partial→int ≤ 3.0 ms & onset→int ≤ 400 ms | **partial→int=0.006–0.007 ms, onset→int=322.8–324.7 ms** | **PASS** |
| **V7** | End-of-Speech → Verified Desktop/Overlay Reaction | p50 ≤ 85 ms & p95 ≤ 140 ms (verified) | **p50=44.7–52.0 ms, p95=44.7–52.0 ms (`renderedGeneration` verified)** | **PASS** |
| **V8** | Spoken Command Intent Accuracy (10-Phrase Corpus) | ≥ 90% (target 100%) | **10/10 (100%)** | **PASS** |

### Architecture Evaluation: Native macOS 26 Neural Engine vs OpenWhispr / WhisperKit / Kokoro-82M

- **Speech-to-Text**: Evaluated open-source Wispr Flow alternatives (**OpenWhispr** / **open-wispr** using `whisper.cpp` / `WhisperKit` / Parakeet) against Apple's built-in macOS 26 Neural Engine **`SpeechAnalyzer` (`DictationTranscriber` + `SpeechTranscriber(.fastResults)`)**. Native Apple Neural Engine requires **zero external model downloads (0 MB)**, runs at ~48× real-time (`~20 ms` finalization), supports true word-by-word incremental streaming, and with our dual-path speculative accelerator hits `264 ms` p50 first-partial latency with `100%` intent accuracy—while adopting OpenWhispr/Wispr Flow's best interaction ergonomics (global `⌥Space` tap-to-toggle + hold-to-push-to-talk, instant cursor dictation mode, and zero-click live HUD feedback).
- **Text-to-Speech (Spoken Feedback)**: Uses native zero-dependency `AVSpeechSynthesizer` (`voice.speak` / optional HUD Spoken Feedback toggle) with instant speech-onset barge-in cancellation; open-source MLX-based **Kokoro-82M** remains a clean future opt-in upgrade path for higher-expressiveness local voices without adding Python/MLX dependencies to the core Swift runtime.

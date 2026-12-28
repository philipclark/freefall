# Freefall

**Homegrown macOS desktop vision, control, accessibility, and on-screen annotation runtime for your own AI agents** — built by reverse engineering OpenAI's **Skydive** (`Skydive.app`, `SkydiveHelper.app`, `sky.node`) using [REA](https://github.com/morluto/rea).

See [docs/REVERSE_ENGINEERING_DOSSIER.md](docs/REVERSE_ENGINEERING_DOSSIER.md) for the complete REA evidence-backed breakdown (SHA-256 digests, Evidence IDs, Mach-O/Swift 5 module map, command grammar, and design mapping).

---

## Architecture

- **`swift/FreefallEngine`** — Native macOS Swift 6 / arm64 daemon (`freefall-engine`) running as an `.accessory` AppKit agent (no Dock icon) over a persistent Unix domain socket (`~/.freefall/engine.sock`) or `--stdio`:
  - **`Capture` (`ScreenCaptureKit` + `CGWindow`)**: Warm persistent `SCStream` frame hub + GPU-backed `CIContext` JPEG/PNG encoding, self-window overlay exclusion, multi-display support, monotonic `frameSequence` freshness tracking, and unified **picture-pixel coordinates** (including crop offsets).
  - **`Control` (`DesktopInput` + `InputGuard` + `SymbolicHotKeys`)**: Serialized desktop execution queue, smooth ease-in-out cursor interpolation (`deliberate | balanced | fast`), click/double/triple/right/middle click, pre-validated curved waypoint drags, pixel scroll, surrogate-pair-safe Unicode typing, 34 macOS Symbolic Hotkeys (honoring user-disabled bindings), session-owned held-input tracking & automatic cleanup on error/disconnect/shutdown, Secure Input detection, **fail-closed** synchronously rendered `confirm` (requires explicit `confirm_respond` with exact one-use confirmation ID; Escape or timeout fails closed), and latched `CGEventTap` human-in-the-loop interruption (Double-Escape or human mouse/key conflict immediately aborts & releases all holds until explicitly cleared).
  - **`Overlay` (`DrawingOverlayManager`)**: Full-screen click-through transparent AppKit windows per display supporting `box`, `rect`, `fill`, `circle`, `arc`, `line`, `arrow`, `polyline`, smooth quadratic-spline `ink` strokes, styled `label` pills, frosted translucent `platter` cards, and `syncRender` completion verification.
  - **`Accessibility` (`AccessibilityEngine` + `AXTreeTransform`)**: Auto-enables Electron/Chromium accessibility (`AXManualAccessibility` + `AXEnhancedUserInterface`), runs Skydive's pruning/flattening passes, assigns stable cross-revision `#elementID`s bound to `(session, revision, pid)` with picture-space bounding boxes, computes lossless incremental `insert/update/remove` diffs, and executes direct AX actions (`press`, `showMenu`, `scrollToVisible`, `focus`, `setValue`).
  - **`Voice` (`VoiceEngine` + `VoiceInterpreter` + `VoiceSpeaker`)**: Ultra-low-latency on-device Apple Neural Engine streaming STT (macOS 26 `SpeechAnalyzer` / `DictationTranscriber` + pre-warmed dual-path `SpeechTranscriber(.fastResults)` speculative first-word accelerator, with macOS 14–15 on-device `SFSpeechRecognizer` fallback), `20 ms` hop `AVAudioEngine` capture + adaptive VAD, sub-millisecond deterministic 3-tier intent interpretation (instant partial barge-in safety reflexes like `"stop"`/`"allow once"`, zero-LLM direct desktop/AX/overlay reflexes like `"scroll down"`, `"open Safari"`, `"click export"`, `"clear annotations"`, and automatic Tier-2 agent goal escalation), plus optional native `AVSpeechSynthesizer` spoken feedback with instant barge-in cancellation.
  - **`CommandDSL` (`SkydiveCommandParser`)**: Line-oriented batch DSL (`move`, `click`, `drag`, `scroll`, `press`, `hold`, `release`, `text`, `hotkey`, `sleep`, `confirm`, `box`, `circle`, `arrow`, `ink`, `label`, `platter`, `clear_annotations`) to execute multi-step desktop sequences in one agent round-trip.
- **`src/` (Node >=22.13.0 TypeScript, zero runtime dependencies)**:
  - **MCP Server (`freefall mcp`)**: JSON-RPC 2.0 stdio Model Context Protocol server exposing 28 tools (including `route_step` for tiered fast/frontier routing and `voice_start`/`voice_stop`/`voice_status`/`voice_interpret`/`voice_speak` for live voice) for Claude Code, Codex, Gemini, Cursor, T3 Code, or custom MCP clients.
  - **Tiered Model Router (`src/modelRouter.ts`, `freefall run` / `freefall route`)**: Routes routine UI execution (`ax_snapshot(diffOnly: true)`, `ax_action`, batched `run_script`) to a fast/cheap model tier (e.g., Haiku / Flash / GPT-4o-mini) and automatically escalates to a frontier model (e.g., Opus / GPT-5) only for initial planning, visual ambiguity, high-risk actions, `outcomeUnknown`, or repeated failures—with automatic screenshot pruning (max 2 images in context), periodic VFS checkpoint compaction, and token-savings tracking.
  - **Native macOS Floating HUD (`Freefall.app`, `freefall gui`)**: Minimalist always-on-top SwiftUI HUD pill + menu bar companion (excluded from `ScreenCaptureKit` captures) with a live Voice-to-Text mic button & global `⌥Space` shortcut (tap to toggle, hold ≥300 ms for push-to-talk), real-time RMS waveform, streaming transcript + interpreted intent chip, plain-English live actions, an always-visible Stop button, approval prompts for destructive actions, and an optional Diagnostics drawer.
  - **CLI (`freefall`)**: Direct terminal control (`gui`, `voice`, `doctor`, `daemon`, `capture`, `ax`, `exec`, `draw`, `clear`, `windows`, `route`, `run`, `eval`).
  - **SQLite Task & Scratchpad VFS (`~/.freefall/freefall.sqlite3`)**: WAL-mode multi-process-safe task queue & virtual filesystem scratchpad (`list`, `write`, `append`, `read`, `patch`, `search`).
- **`skills/freefall/SKILL.md`**: Drop-in agent skill instructions.

---

## Requirements

- macOS 14+ (Apple Silicon or Intel, Swift 5.10+ / Xcode Command Line Tools)
- Node.js `>=22.13.0` (built-in `node:sqlite`, zero native npm dependencies)

## Quick Start

Freefall is distributed as a source-checkout macOS package (`"private": true`) because its native Swift `freefall-engine` binary is compiled locally against your macOS SDK:

```bash
git clone https://github.com/philipclark/freefall.git
cd freefall
npm install
npm run build
npm test
npm run bench
```

Check macOS permissions and daemon health:

```bash
./dist/cli.js doctor
# To trigger macOS permission dialogs:
./dist/cli.js doctor --prompt
```

### Launch the macOS Floating HUD (`Freefall.app`)

Build the native macOS app bundle (with app icon) and launch it:

```bash
npm run build:app
./dist/cli.js gui    # or double-click Freefall.app in Finder
```

### Connect to Your Own Agents (MCP)

**Claude Code:**
```bash
claude mcp add freefall -- node "$(pwd)/dist/cli.js" mcp
```

**Generic `.mcp.json` / Cursor / Codex / T3 Code:**
```json
{
  "mcpServers": {
    "freefall": {
      "command": "node",
      "args": ["/path/to/freefall/dist/cli.js", "mcp"]
    }
  }
}
```

### CLI Examples

```bash
# Capture screen (excluding Freefall's own overlay)
./dist/cli.js capture --out /tmp/screen.jpg

# Dump pruned accessibility tree of the frontmost app (or incremental diff)
./dist/cli.js ax
./dist/cli.js ax --diff

# Draw Skydive-style on-screen callouts (annotation-only RPC)
./dist/cli.js draw "platter 80,80,440,170 tint #111418CC radius 16 id card1"

# Batch multi-shape callout script
./dist/cli.js exec "
platter 80,80,440,170 tint #111418CC radius 16 id card1
label 100,104 white style title3 emphasized id lbl1 : Click Export here
arrow 260,170 360,260 red width 4 id arr1
circle 370,270,28 red width 4 id target
"

# Clear annotations
./dist/cli.js clear

# Run tiered fast/frontier agent loop (defaults to local claude/codex subscription CLIs when no API key is set; pass --backend api for HTTP API)
./dist/cli.js run "Open Notes and summarize today's checklist" --backend cli --verify-finish

# Run offline A/B routing & safety benchmark (or --live --tasks <tasks.json> --backend cli|api)
./dist/cli.js eval --simulate --out-html /tmp/freefall-eval.html

# Talk to Freefall live from the terminal (or press ⌥Space in Freefall.app)
./dist/cli.js voice listen
./dist/cli.js voice listen --mode dictate
./dist/cli.js voice interpret "click the export button"
```

---

## Performance Benchmarks & Milestones

Run the empirical benchmark suites & milestone gates:

```bash
npm run bench
npm run bench:voice
```

See [docs/PERFORMANCE_BENCHMARKS.md](docs/PERFORMANCE_BENCHMARKS.md) for the milestone definitions, empirical methodology, and optimization iteration log.

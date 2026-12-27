# Skydive Reverse Engineering Dossier

> Prepared using **REA (`rea-agents@7.2.0`)** + static Mach-O / Swift 5 reflection metadata inspection against the locally installed `Skydive.app` bundle shipped inside `/Applications/ChatGPT.app`.
> Per REA discipline, every claim below distinguishes **Observed** static facts (with SHA-256 digests and REA Evidence IDs), **Inferred** architectural relationships, and **Unknowns** (unobserved runtime behavior / server-side internals). The target binaries were **never executed**.

---

## 1. Analyzed Artifacts & REA Evidence Ledger

| Artifact | Path | Format / Arch | SHA-256 | REA Operation & Evidence ID |
|---|---|---|---|---|
| `Skydive.app` (directory) | `/Applications/ChatGPT.app/Contents/Resources/Skydive.app` (symlinked as `Hyperdrive.app`) | macOS App Bundle | `41b4a8cb400476d7b4669d5d2194e7099368d718c5c3356da756111d1924c3b2` (directory snapshot) | `inspect-desktop-application` -> `ev_91d6c3bb650dac150c0f5b40e7cd48ef59d34115adcbdaae526fb4e914e89ace` (parent `ev_ca4f0413e18c261c617477fa5eb912440108154fd8a3622822a59a0b3ce275b1`) |
| `Skydive.app/Contents/Info.plist` | Bundle metadata | Apple Plist | — | `inspect-plist` -> `ev_48cc8a6e566a09dfdac5d0b1c3f4b18654205c3560c4827ccb60752cf54bb965` |
| `Skydive.app` release exposure | Bundle root | Static audit | `5ff7a68c2552c911bc8b8a7810c986bc3e62f9ca8f3aaab539771141499eb524` | `audit-release-exposure` -> `ev_0f5241eee37977dfa1f22fbf93bfb59733367af04739121d5363f40da6cf2a4e` |
| `Skydive` executable | `.../Skydive.app/Contents/MacOS/Skydive` | Mach-O 64-bit `arm64` (18,304,080 bytes) | `1d88c39b3933e46e785f795099e91bcd0ac0dd39a18489d3a60d681844266493` | `inspect-binary-hardening` -> `ev_8c3b142b5ebd96e6cb765dd2493d340b0043ba19f42c2a36a5182d68871d82af` |
| `SkydiveHelper` executable | `.../Skydive.app/Contents/SharedSupport/SkydiveHelper.app/Contents/MacOS/SkydiveHelper` | Mach-O 64-bit `arm64` (255 KB) | `00b5515a08560cda022a144d1065db3a12f4beca05f4d0fd8f406e274ac3d33e` | `inspect-binary-hardening` -> `ev_40d2a85010ed248fac12fb8d103034ac109c85f2f93984b72950045d52fd45f0`<br>`inspect-file-strings` -> `ev_58525226a5794a59c97f21de7874d672103ce91956e41af40db9ac04f9004f0e` |
| `sky.node` native addon | `/Applications/ChatGPT.app/Contents/Resources/native/sky.node` | Mach-O 64-bit `arm64` bundle (1.4 MB) | `35894cee822578e09669669ca63131ed93a8a49e09bd7cfcafa11cf9b46dd8d0` | `inspect-binary-hardening` -> `ev_abb1db7356a7e0b43815d61d9cf7930812028bbd2870a17b286ecc1154f0ea2e`<br>`inspect-file-strings` -> `ev_d16a99ce06044bfeddc8e76dbd471c47a5cc22edd52c6d7095258c22798d1d0b` |
| `ChatGPT.app/Contents/Resources/app.asar` | Electron archive | ASAR (1,017 entries, 7 re-signed unpacked digest contradictions recorded via `--integrity-policy record-and-continue`) | `b34a0c6e552833415cd901146c1ebc071048aa08bbedcc8d33e262be3b936761` | `inspect-artifact` -> `ev_2b316614db41d15e702535613ec421469dd78cac32ee5754c59f667310005bf0` (parent `ev_034b14f6643e02b6e3846082d3c09adca5911714d84cbdc93daec7a29473c6df`) |

### Bundle Metadata (Observed)
- **Bundle ID**: `com.openai.sky.dive` (version `26.1214.1002552`, `SkydiveCommitSHA: 9e02b9abfd07fe04508ab8e1376fb203496cfede`, `LSMinimumSystemVersion: 26.0`)
- **Helper LaunchAgent**: `com.openai.sky.dive.agent` (`SkydiveHelper.plist`, `MachServices: com.openai.sky.dive.agent`, `RunAtLoad: true`, sandboxed with `com.apple.security.app-sandbox`)
- **Entitlements (`Skydive`)**: `com.apple.security.application-groups` (`2DC432GLL2.com.openai.sky.Skydive`), `com.apple.security.automation.apple-events`, `com.apple.security.device.audio-input`. Notably **not** App Sandboxed (required for `CGEventTap`, `AXUIElement`, `IOHIDSystem`, and `ScreenCaptureKit` desktop control).
- **Hardening (Observed)**: PIE (`MH_PIE`) enabled, stack execution disabled (`MH_ALLOW_STACK_EXECUTION` clear).
- **Linked Frameworks (Observed via `otool -L`)**: `ScreenCaptureKit`, `CoreGraphics`, `ApplicationServices`, `IOKit`, `Carbon`, `AppKit`, `Metal`, `MetalKit`, `MetalPerformanceShaders`, `AVFoundation`, `AVFAudio`, `CoreAudio`, `CoreMedia`, `CoreVideo`, `IOSurface`, `ScriptingBridge`, `Network`, `CryptoKit`, and embedded `@rpath/LiveKitWebRTC.framework`.

---

## 2. Internal Swift Module Architecture (Observed via `__swift5_types` & `__objc_classname`)

Parsing the `__TEXT,__swift5_types` and `__TEXT,__swift5_fieldmd` sections of the `Skydive` binary reveals **2,158 Swift type descriptors** organized into clean internal modules:

```
┌──────────────────────────────────────────────────────────────────────┐
│                         Skydive.app (Swift 6)                        │
├──────────────────────┬───────────────────────┬───────────────────────┤
│   DesktopCapture     │   DesktopControl      │  AccessibilitySupport │
│  - ScreenFrameRender │  - DesktopInput       │   + ComputerUseCore   │
│  - ScreenVideoEncode │  - IOHIDMouse         │  - AXEnablementAssert │
│  - ScreenAudioMixer  │  - DesktopText        │  - UIElementTree      │
│  - DesktopRecording  │  - SymbolicHotKey     │  - 9 Transform Passes │
│  - H264AnnexBSamples │  - ClickPacing        │  - UIElementRenderDiff│
│                      │  - InputGuard         │  - EventTap           │
│                      │  - DesktopDrawingOvly │  - FocusStealPreventer│
│                      │  - RasterInkSurface   │                       │
├──────────────────────┴───────────────────────┴───────────────────────┤
│            SkydiveTransceiver + SkydiveProtocol + RemoteDesktop      │
│  - LiveKitWebRTC (LKRTCDataChannel + ExternalScreenEncoder H.264)    │
│  - https+skydive-v1://chatgpt.com/realtime/sd                        │
│  - TaskStateSnapshot / TaskStateMutation / SQLite (skydive.sqlite3)  │
├──────────────────────────────────────────────────────────────────────┤
│   SkydiveHelper.app (LaunchAgent: com.openai.sky.dive.agent)         │
│  - CarbonHotKey global shortcut listener + NSXPCConnection bridge    │
└──────────────────────────────────────────────────────────────────────┘
```

### 2.1 Screen & Audio Capture (`DesktopCapture`) — Observed
- **`ScreenFrameRenderer` & `ScreenVideoEncoder`**: Captures desktop displays via `ScreenCaptureKit` (`SCStreamDelegate`, `SCStreamOutput`). Modes: `lowLatency`, `realtime`, `software`, `archive`. Codecs: `h264`, `hevc`, `jpeg`.
- **Self-window exclusion**: String `"ScreenCaptureKit could not identify Skydive to hide its windows."` proves Skydive excludes its own UI windows via `SCContentFilter` so the model views the clean desktop.
- **Coordinate unification**: String `"Drawing sizes use picture pixels, the same units as click coordinates."` proves all vision, input, and overlay operations share a unified **picture pixel** coordinate system tied to `displayBounds` and `DesktopScale` (`division`, `powerOfTwo`, `videoLines`).
- **Audio & Recording**: `ScreenAudioMixer` blends `system` + `microphone` audio (`ScreenAudioEncoding` Opus packets); `DesktopRecording` / `RecordingPart` records segmented movies with trailing buffers.

### 2.2 Desktop Input & Human-in-the-Loop Safety (`DesktopControl`) — Observed
- **`DesktopAction` enum**:
  `move`, `pointerAngle`, `scroll`, `click`, `confirm`, `drag`, `press`, `hold`, `symbolicHotKey`, `text`, `ink`, `task`, `legacyTask`, `sleep`, `wait`, `cancelConfirmation`, `release`, `clearAnnotations`, `legacyStop`
- **Multi-backend mouse synthesis (`RelativeMouseMethod`)**:
  `cgEvent`, `cgEventPointerLock`, `ioHIDPostEvent`, `ioHIDManager` (via `IOHIDMouse` + `IOHIDSystem`).
- **Smooth cursor interpolation (`TimedPointerMove`, `CursorSpeed`)**:
  Speeds: `deliberate`, `balanced`, `fast`. Straight drags interpolate smoothly (`hold` -> `move X,Y` -> `release`); curved drags use intermediate waypoints.
- **Held-input tracking (`DesktopInput.State`)**:
  Tracks every held key (`HeldKey`) and held mouse button (`HeldButton`). Enforces invariants:
  - `"Use release before text when any keys or modifiers are held."`
  - `"Use release before a symbolic hotkey when keys or mouse buttons are held."`
  - `"The rest of the affected reply was skipped. All held keys, modifiers, and mouse buttons were released."`
- **Human-in-the-loop `InputGuard` & `UserInputConflict`**:
  - Monitors real human input via `CGEventTap` (`AccessibilitySupport.EventTap`).
  - **Double-Escape** (`"Escape pressed twice"`) and global stop shortcut (`CarbonHotKey` via `SkydiveHelper`) immediately abort in-flight actions and release all held keys/buttons.
  - **Guardrails (`DesktopInput.Settings`)**: `keepMouseBelowMenuBar`, `avoidDock`, `collapseSleep`, `pressMilliseconds`, `textEventMilliseconds`.
  - **Interactive confirmation (`ClickPacing` / `confirm MILLISECONDS X,Y`)**: Pauses before a click (`Phase: reviewing | elapsed | continued`) until the user clicks/presses a key or cancels (`confirm cancel`).
  - **Secure Input awareness (`SecureInputFocus`)**: Detects macOS Secure Input mode (password fields) and identifies its owner PID.
- **macOS Symbolic Hotkeys (`SymbolicHotKey`)**:
  34 system shortcuts read from `kHISymbolicHotKeyCode` / `Modifiers` (`spotlight`, `missionControl`, `applicationWindows`, `showDesktop`, `spaceLeft`, `spaceRight`, `focusMenuBar`, `focusDock`, `screenshot`, etc.).

### 2.3 On-Screen Annotations & Raster Ink Overlay (`DesktopControl`) — Observed
- **Vector / Glass Overlay (`DesktopDrawingOverlay`, `DesktopCanvasWindows`, `PlatterGlassView`)**:
  - `DesktopDrawing.Kind`: `box`, `fill`, `rect`, `line`, `circle`, `arc`, `polyline`, `label`, `platter`.
  - Text styles (`DesktopDrawingTextStyle`): `largeTitle`, `title1`, `title2`, `title3`, `headline`, `body`, `callout`, `subheadline`, `footnote`, `caption1`, `caption2`.
  - Exact observed command grammar strings:
    - `box|rect|fill X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]`
    - `line X1,Y1,X2,Y2 [COLOR] [stroke COLOR] [width N] [id NAME]`
    - `circle CX,CY,R [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]`
    - `arc CX,CY,R,START,END [COLOR] [stroke COLOR] [width N] [id NAME]`
    - `polyline X1,Y1 X2,Y2 ... [COLOR] [stroke COLOR] [width N] [id NAME]`
    - `label X,Y [COLOR] [style STYLE | size N] [font "NAME"] [emphasized] [id NAME] : TEXT`
    - `platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME]`
- **Freehand Raster Ink (`RasterInkSurface`, `InkPlayback`, `InkTracking`, `SubmittedInk.metallib`)**:
  - `InkTool`: `pen`, `pen2..pen7`, `eraser`, `selection`, `bg`, `text1`; stroke phases `single`, `hold`, `lift`, `move`, `lower`; speed `@1..@10000`.
  - `InkTracking` polls window geometry (`InkWindow`) to track/hide annotations when underlying windows move and presents a floating hover `GlassCloseButton` (`InkClosePanel`) so users can dismiss annotations directly.

### 2.4 Accessibility Tree & Diffing Pipeline (`AccessibilitySupport` + `ComputerUseCore`) — Observed
- **`AXEnablementAssertion.Kind`**:
  `enableElectronAccessibility` (`AXManualAccessibility`), `enableEnhancedUserInterface` (`AXEnhancedUserInterface`), `enableVoiceOverOnPreference` — ensures Chromium/Electron apps expose accessibility hierarchies.
- **9-pass Tree Transformation Pipeline (`UIElementTreeTransformation`)**:
  1. `associateTitleUIElements`
  2. `flattenIntoSelectableAncestor`
  3. `pruneNonDescriptiveSubtrees`
  4. `pruneEmptyDisabledElements`
  5. `mergeSingleItemGroups`
  6. `flattenRedundantHierarchy`
  7. `flattenRepetitiveStaticText`
  8. `flattenLinksIntoMarkdownText`
  9. `mergeTextOnlySiblings`
- **Incremental Tree Diffing (`UIElementRenderTree`, `UIElementRenderDifference`, `UIElementTreeRevision`)**:
  Assigns sequential integer `elementID`s (`NextAvailableElementIDIterator`) and computes depth-first `insert` / `update` / `remove` diffs against prior revisions.
- **Focus Protection**: `SystemFocusStealPreventer` and `SyntheticAppFocusEnforcer` prevent background windows from hijacking focus during automated input.

### 2.5 Wire Protocol, Task Queue, & Scratchpad VFS (`SkydiveTransceiver`, `DesktopControl`) — Observed
- **Transport**: LiveKit/WebRTC (`TransceiverPeer`, `LKRTCDataChannel`) signaling against `https+skydive-v1://chatgpt.com/realtime/sd` (routes: `local`, `staging`, `production`).
- **Observed Data-Channel Event Types**:
  `session.created`, `computer.commands`, `computer.command.results`, `computer.input.nack`, `computer.inspect.started`, `computer.safety.started`, `computer.safety.finished`, `canvas.list`, `input.text.append`, `tool.result.submit`, `task.activate`, `task.dismiss`, `task.finish`, `memory.history.request`, `memory.history.page`, `memory.attachment.request`, `memory.attachment.chunk`, `memory.attachment.unavailable`, `telemetry.report`.
- **Command Streaming (`SkydiveAppEvent.Update`)**: Supports incremental command updates (`Operation: begin | delta | ready | cancelled`) so drawing/typing previews stream while the model is still generating tokens.
- **Local Persistence (`skydive.sqlite3`)**: Stores `tasks` (`active`, `queued`, `done`), `files` (VFS scratchpad supporting `list`, `write`, `append`, `read`, `search`, `patch`), `history_entries`, `context_windows`, and `context_items`.

---

## 3. Inferences & Explicit Unknowns

- **Inferred**: Skydive's cloud backend (OpenAI's realtime multimodal model) streams `computer.commands` over WebRTC data channels while ingesting low-latency H.264 screen video + Opus mic/system audio over the same PeerConnection. `Skydive.app` acts as a local execution/rendering/safety runtime, while `SkydiveHelper.app` holds a persistent LaunchAgent XPC service (`com.openai.sky.dive.agent`) for global `CarbonHotKey` activation and companion login handoff.
- **Unknowns (unobserved statically)**:
  - Server-side model prompts, safety guardian classifier logic, and exact JSON envelope schema for every server-originated event beyond the observed Swift `CodingKeys` and event type strings.
  - Exact Metal shader bytecode inside `SubmittedInk.metallib` (observed only as a compiled Metal library resource and vertex shader string snippets in the main binary).
  - Runtime behavior under specific macOS TCC edge cases (not executed).

---

## 4. Homegrown Design Mapping (`freefall`)

`freefall` reconstructs Skydive's local macOS runtime as an **agent-agnostic, open, local-first platform** that works with **any** of your own AI agents (Claude Code, Codex, Gemini, Cursor, T3 Code, or custom scripts) without requiring OpenAI's proprietary WebRTC backend:

| Skydive Subsystem | `freefall` Homegrown Equivalent |
|---|---|
| `DesktopCapture` (`ScreenCaptureKit` + `CGWindow`) | `swift/FreefallEngine/Sources/FreefallEngine/ScreenCaptureEngine.swift` (persistent warm `SCStream` frame hub + fallback screenshot capture, self-excluding overlay capture, multi-display, picture-space coordinates, window list) |
| `DesktopControl` (`DesktopInput` + `SymbolicHotKey` + `InputGuard`) | `swift/FreefallEngine/Sources/FreefallEngine/DesktopInputEngine.swift`, `swift/FreefallEngine/Sources/FreefallEngine/InputGuard.swift`, and `swift/FreefallEngine/Sources/FreefallCore/KeyMap.swift` (smooth cursor interpolation, 34 macOS symbolic hotkeys, held-input ownership & automatic release, Double-Escape + human-conflict abort, menu bar/dock guardrails, Secure Input detection, and fail-closed interactive `confirm`) |
| `DesktopDrawingOverlay` + `RasterInkSurface` + `PlatterGlassView` | `swift/FreefallEngine/Sources/FreefallEngine/DrawingOverlayManager.swift` (click-through transparent macOS overlay windows supporting `box`, `rect`, `fill`, `circle`, `arc`, `line`, `arrow`, `polyline`, static quadratic-spline `ink` paths, `label`, frosted `platter`, per-ID clear, and synchronous render verification) |
| `AccessibilitySupport` + `ComputerUseCore` | `swift/FreefallEngine/Sources/FreefallEngine/AccessibilityEngine.swift` and `swift/FreefallEngine/Sources/FreefallCore/AXTreeTransform.swift` (Electron/Chrome AX enablement, Skydive's pruning/flattening passes, `#elementID` assignment, picture-space bounding boxes, incremental tree diffs, and direct AX actions) |
| `DesktopCommandSyntax` DSL | `swift/FreefallEngine/Sources/FreefallCore/SkydiveCommandParser.swift` (batch line-oriented command scripts in one round-trip) |
| `SkydiveTransceiver` + `skydive.sqlite3` | `swift/FreefallEngine/Sources/FreefallEngine/RPCServer.swift` plus `src/mcpServer.ts`, `src/cli.ts`, `src/engineClient.ts`, and `src/taskStore.ts` (Node/TypeScript MCP server, CLI, and WAL-mode SQLite Task/VFS scratchpad store over Unix socket JSON-RPC to the persistent native Swift daemon) |

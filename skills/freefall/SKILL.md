---
name: freefall
description: Control, inspect, and annotate macOS directly through the homegrown Freefall desktop runtime (MCP + CLI) modeled after OpenAI Skydive. Use for visual desktop navigation, accessibility-first UI automation, on-screen visual annotations/ink callouts, and batch Skydive-DSL scripts.
---

# Freefall Desktop Agent Skill

Freefall gives your agent low-latency macOS vision, Accessibility tree control, smooth input synthesis, click-through desktop overlays, and latched human-in-the-loop safety (`InputGuard`).

## Recommended Workflow

1. **Check readiness first** (once per session): call `permissions_status` and `safety_status`.
2. **Prefer Accessibility (`ax_snapshot` + `ax_action`) before blind clicking**:
   - `ax_snapshot` automatically enables Chromium/Electron AX trees (`AXManualAccessibility` & `AXEnhancedUserInterface`), prunes redundant wrappers, assigns stable cross-revision `#elementID`s with picture-space bounding boxes, and supports `diffOnly: true` for low-token updates.
   - Always pass `revision` and `pid` from `ax_snapshot` into `ax_action` (`press`, `showMenu`, `scrollToVisible`, `focus`, `setValue`) to prevent acting on stale elements.
3. **Use `screen_capture` when visual layout matters**:
   - Full-display coordinates (`fullPictureWidth x fullPictureHeight`) match `input_move`, `input_click`, `input_drag`, `overlay_draw`, and `run_script`.
   - When capturing a cropped `region`, add `cropRect.x` and `cropRect.y` to convert crop-local pixel coordinates back into full-display picture coordinates before clicking or drawing.
   - Pass `requireFresh: true` immediately after an action if you need a guaranteed post-action frame (`frameSequence` strictly advances).
   - `excludeOverlay: true` (default) hides Freefall's own overlay annotations from the captured screenshot; check `excludedOwnOverlay` in the returned metadata to verify exclusion.
4. **Batch multi-step actions with `run_script`**:
   - Use Skydive's compact line-oriented DSL (`move`, `click`, `drag`, `scroll`, `press`, `hold`, `release`, `text`, `hotkey`, `sleep`, `confirm`, `box`, `circle`, `arrow`, `ink`, `label`, `platter`, `clear_annotations`) to execute serialized sequences atomically.
   - `confirm MILLISECONDS X,Y` is **fail-closed**: it synchronously renders the target highlight and requires explicit affirmative approval via `confirm_respond({ id, approve: true })` (using the exact `pendingConfirmationId` from `safety_status`), throwing an error on timeout, Escape, or cancel.
   - Always `release` held keys/modifiers before `text` or `hotkey`.
5. **Guide or teach the user with `overlay_draw`**:
   - Highlight UI targets with `circle`, `box`, `arrow`, frosted `platter`, freehand `ink`, and `label`.
   - Use stable `id`s so you can update or clear specific callouts with `overlay_clear`.
6. **Respect human interruption**:
   - If `InputGuard` interrupts execution (Double-Escape or human mouse/key conflict), all held keys/buttons are released and the interrupt **latches** until explicitly cleared via `safety_status({ clearInterrupt: true })`. Always inspect a fresh `screen_capture({ requireFresh: true })` or `ax_snapshot` before resuming.
7. **Tiered Model Routing (5–10× token savings on continuous workflows)**:
   - Call `route_step` (or use `freefall run "<goal>"`) to keep routine UI execution (`ax_snapshot(diffOnly: true)`, `ax_action`, `run_script`, `maxWidth: 1024` quick checks) on a **fast/cheap model** (`haiku`, `flash`, `mini`), and reserve **frontier models** (`opus`, `gpt-5`) strictly for initial planning, visually ambiguous layouts, destructive/confirmation steps, `outcomeUnknown`, and failure recovery (`consecutiveFailures >= 2`).
   - Prune older screenshots (keep at most 1–2 recent images in context) and checkpoint progress into `task_store` VFS every ~20 turns.

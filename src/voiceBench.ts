#!/usr/bin/env node
/**
 * Empirical Voice-to-Text & Live Reaction Benchmark Suite (V1–V8) for Freefall.
 *
 * Generates real spoken English WAV clips via macOS `say` + `afconvert` (16 kHz Int16 mono)
 * and streams them at real-time 1x 20 ms hop cadence through the compiled release `freefall-engine`
 * VoiceEngine (VAD -> Path A DictationTranscriber + Path B Speculative FastBurst -> VoiceInterpreter -> Reaction).
 *
 * Exits non-zero if any voice performance or accuracy milestone fails.
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { performance } from "node:perf_hooks";
import { EngineClient } from "./engineClient.js";

export interface VoiceMilestoneResult {
  id: string;
  name: string;
  target: string;
  observed: string;
  passed: boolean;
  details?: Record<string, unknown>;
}

interface ClipSpec {
  id: string;
  phrase: string;
  expectedIntent: string;
  executeReflex?: boolean;
  prepareOverlay?: boolean;
}

interface ClipBenchResponse {
  clipName: string;
  audioDurationMs: number;
  acousticOnsetMs: number;
  acousticOffsetMs: number;
  startToListeningMs: number;
  frameDispatchP50Ms: number;
  frameDispatchP95Ms: number;
  speechOnsetToFirstPartialMs?: number;
  speechEndToFinalMs: number;
  interpretMs: number;
  partialToInterruptMs?: number;
  onsetToInterruptMs?: number;
  reactionDispatchMs?: number;
  endToReactionMs?: number;
  usedSpeculativeFirstPartial: boolean;
  firstPartialText: string;
  finalText: string;
  intentKind: string;
  intentTier: string;
  reactionExecuted: boolean;
  reactionMessage?: string;
  renderedGenerationDelta: number;
}

const VOICE_CORPUS: ClipSpec[] = [
  { id: "stop", phrase: "stop", expectedIntent: "emergency_stop", executeReflex: true },
  { id: "scroll_down", phrase: "scroll down", expectedIntent: "scroll" },
  { id: "open_safari", phrase: "open Safari", expectedIntent: "app_activate" },
  { id: "highlight_here", phrase: "highlight here", expectedIntent: "overlay_highlight", executeReflex: true },
  {
    id: "clear_annotations",
    phrase: "clear annotations",
    expectedIntent: "overlay_clear",
    executeReflex: true,
    prepareOverlay: true
  },
  { id: "click_export", phrase: "click export", expectedIntent: "ax_action" },
  { id: "type_hello", phrase: "type hello world", expectedIntent: "type_text" },
  { id: "undo", phrase: "undo", expectedIntent: "key_press" },
  { id: "double_click", phrase: "double click", expectedIntent: "click_pointer" },
  { id: "agent_goal", phrase: "open Notes and summarize today's checklist", expectedIntent: "agent_goal" }
];

function round3(n: number): number {
  return Math.round(n * 1000) / 1000;
}

function summarize(samples: number[]): {
  count: number;
  min: number;
  p50: number;
  p95: number;
  max: number;
  mean: number;
} {
  const sorted = [...samples].sort((a, b) => a - b);
  const sum = sorted.reduce((a, b) => a + b, 0);
  const p50 = sorted[Math.floor(sorted.length * 0.5)] ?? 0;
  const p95 = sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))] ?? 0;
  return {
    count: sorted.length,
    min: round3(sorted[0] ?? 0),
    p50: round3(p50),
    p95: round3(p95),
    max: round3(sorted[sorted.length - 1] ?? 0),
    mean: round3(sum / Math.max(1, sorted.length))
  };
}

function synthesizeWav(dir: string, id: string, phrase: string): string {
  const aiff = path.join(dir, `${id}.aiff`);
  const wav = path.join(dir, `${id}.wav`);
  execFileSync("/usr/bin/say", ["-r", "205", "-o", aiff, phrase], { stdio: "ignore" });
  execFileSync("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", aiff, wav], { stdio: "ignore" });
  return wav;
}

export async function runVoiceMilestones(
  client: EngineClient,
  tmpDir: string,
  opts: { speculativeFirstPartial?: boolean; chunkMs?: number; verbose?: boolean } = {}
): Promise<{ results: VoiceMilestoneResult[]; clips: ClipBenchResponse[] }> {
  const speculative = opts.speculativeFirstPartial ?? true;
  const chunkMs = opts.chunkMs ?? 20;
  const wavDir = path.join(tmpDir, "voice-clips");
  fs.mkdirSync(wavDir, { recursive: true });

  // Synthesize real spoken audio corpus
  const wavPaths = new Map<string, string>();
  for (const spec of VOICE_CORPUS) {
    wavPaths.set(spec.id, synthesizeWav(wavDir, spec.id, spec.phrase));
  }

  // Warm up engine & overlay window once before timed milestones
  const warm = await client.call<{ ok: boolean; warmupMs: number; backend: string }>("voice.warmup", {
    locale: "en_US"
  });
  if (!warm.ok) {
    throw new Error("voice.warmup failed");
  }
  const activeDisplays = await client.call<Array<{ displayId: number }>>("screen.list_displays");
  const hasActiveDisplay = Array.isArray(activeDisplays) && activeDisplays.length > 0;
  if (hasActiveDisplay) {
    await client.call("overlay.draw", {
      kind: "box",
      id: "voice-warm",
      x1: 20,
      y1: 20,
      x2: 80,
      y2: 80,
      color: "cyan",
      syncRender: true
    });
    await client.call("overlay.clear", { syncRender: true });
  }

  const results: VoiceMilestoneResult[] = [];

  // -------------------------------------------------------------------------
  // V2: Warm Start-to-Listening Readiness (5 fresh warm starts)
  // -------------------------------------------------------------------------
  const warmStartResp = await client.call<{ ok: boolean; samplesMs: number[] }>("bench.voice_warm_start", {
    iterations: 5,
    locale: "en_US"
  });
  const warmStartStats = summarize(warmStartResp.samplesMs);
  results.push({
    id: "V2",
    name: "Warm Start-to-Listening Readiness",
    target: "p50 <= 45 ms & p95 <= 75 ms",
    observed: `p50=${warmStartStats.p50} ms, p95=${warmStartStats.p95} ms`,
    passed: warmStartStats.p50 <= 45 && warmStartStats.p95 <= 75,
    details: { ...warmStartStats, warmupMs: warm.warmupMs, backend: warm.backend }
  });

  // -------------------------------------------------------------------------
  // V5: Live Intent Interpretation Latency (500 in-process + 100 IPC RPCs)
  // -------------------------------------------------------------------------
  const interpBench = await client.call<{ p50Ms: number; p95Ms: number; maxMs: number }>("bench.voice_interpret", {
    iterations: 500
  });
  const ipcInterpSamples: number[] = [];
  for (let i = 0; i < 100; i++) {
    const phrase = VOICE_CORPUS[i % VOICE_CORPUS.length].phrase;
    const t0 = performance.now();
    await client.call("voice.interpret", { transcript: phrase, mode: "live_react", isFinal: true });
    ipcInterpSamples.push(performance.now() - t0);
  }
  const ipcInterpStats = summarize(ipcInterpSamples);
  results.push({
    id: "V5",
    name: "Live Intent Interpretation Latency",
    target: "in-proc p50 <= 0.15 ms & p95 <= 0.50 ms; IPC p95 <= 1.5 ms",
    observed: `in-proc p50=${interpBench.p50Ms} ms, p95=${interpBench.p95Ms} ms; IPC p95=${ipcInterpStats.p95} ms`,
    passed: interpBench.p50Ms <= 0.15 && interpBench.p95Ms <= 0.5 && ipcInterpStats.p95 <= 1.5,
    details: { inProcess: interpBench, ipc: ipcInterpStats }
  });

  // -------------------------------------------------------------------------
  // Run full 10-clip real-time 1x streaming corpus (V1, V3, V4, V6, V7, V8)
  // -------------------------------------------------------------------------
  const clipResults: ClipBenchResponse[] = [];
  for (const spec of VOICE_CORPUS) {
    if (spec.prepareOverlay && hasActiveDisplay) {
      await client.call("overlay.draw", {
        kind: "box",
        id: "voice-bench-target",
        x1: 60,
        y1: 60,
        x2: 240,
        y2: 180,
        color: "cyan",
        syncRender: true
      });
    }
    const res = await client.call<ClipBenchResponse>(
      "bench.voice_clip",
      {
        wavPath: wavPaths.get(spec.id)!,
        clipName: spec.id,
        executeReflex: spec.executeReflex ?? false,
        speculativeFirstPartial: speculative,
        chunkMs,
        locale: "en_US"
      },
      30_000
    );
    clipResults.push(res);
    if (opts.verbose) {
      console.log(
        `  [${spec.id}] 1st=${res.speechOnsetToFirstPartialMs ?? "nil"}ms (spec=${res.usedSpeculativeFirstPartial}) fin=${res.speechEndToFinalMs}ms react=${res.endToReactionMs ?? "-"}ms intent=${res.intentKind} (exp=${spec.expectedIntent}) text="${res.finalText}"`
      );
    }
  }
  if (hasActiveDisplay) {
    await client.call("overlay.clear", { syncRender: true });
  }

  // V1: Audio Frame Capture & VAD Dispatch Cadence
  const frameDispP95s = clipResults.map((c) => c.frameDispatchP95Ms);
  const frameStats = summarize(frameDispP95s);
  results.push({
    id: "V1",
    name: "Audio Frame Tap & VAD Dispatch Cadence",
    target: "hop <= 25 ms & dispatch p95 <= 2.0 ms",
    observed: `hop=${chunkMs} ms, dispatch p50=${frameStats.p50} ms, p95=${frameStats.p95} ms`,
    passed: chunkMs <= 25 && frameStats.p95 <= 2.0,
    details: { chunkMs, ...frameStats }
  });

  // V3: First Partial Token Latency (Speech-Onset -> First Text)
  const firstPartialSamples = clipResults
    .map((c) => c.speechOnsetToFirstPartialMs)
    .filter((v): v is number => typeof v === "number" && Number.isFinite(v));
  const fpStats = summarize(firstPartialSamples);
  const specCount = clipResults.filter((c) => c.usedSpeculativeFirstPartial).length;
  results.push({
    id: "V3",
    name: "First Partial Token Latency (Speech Onset -> Text)",
    target: "p50 <= 350 ms & p95 <= 500 ms",
    observed: `p50=${fpStats.p50} ms, p95=${fpStats.p95} ms (${specCount}/${clipResults.length} speculative)`,
    passed: firstPartialSamples.length === clipResults.length && fpStats.p50 <= 350 && fpStats.p95 <= 500,
    details: { ...fpStats, speculativeHits: specCount, totalClips: clipResults.length }
  });

  // V4: End-of-Speech -> Final Transcript Latency
  const finStats = summarize(clipResults.map((c) => c.speechEndToFinalMs));
  results.push({
    id: "V4",
    name: "End-of-Speech -> Final Transcript Latency",
    target: "p50 <= 60 ms & p95 <= 100 ms",
    observed: `p50=${finStats.p50} ms, p95=${finStats.p95} ms`,
    passed: finStats.p50 <= 60 && finStats.p95 <= 100,
    details: finStats
  });

  // V6: Barge-In Safety Reflex Latency ("stop" -> InputGuard Interrupt)
  const stopClip = clipResults.find((c) => c.clipName === "stop");
  const partialToInt = stopClip?.partialToInterruptMs;
  const onsetToInt = stopClip?.onsetToInterruptMs;
  const v6Pass =
    stopClip?.reactionExecuted === true &&
    typeof partialToInt === "number" &&
    partialToInt <= 3.0 &&
    typeof onsetToInt === "number" &&
    onsetToInt <= 400.0;
  results.push({
    id: "V6",
    name: "Barge-In Safety Reflex Latency ('stop' -> Interrupt)",
    target: "partial->interrupt <= 3.0 ms & onset->interrupt <= 400 ms",
    observed: `partial->interrupt=${partialToInt ?? "miss"} ms, onset->interrupt=${onsetToInt ?? "miss"} ms`,
    passed: v6Pass,
    details: { stopClip }
  });

  // V7: End-to-End Voice Reflex Execution (Speech End -> Verified Overlay Render)
  const overlayClips = clipResults.filter((c) => c.clipName === "highlight_here" || c.clipName === "clear_annotations");
  const overlayLats = overlayClips
    .map((c) => c.endToReactionMs)
    .filter((v): v is number => typeof v === "number" && Number.isFinite(v));
  const overlayVerified = hasActiveDisplay
    ? overlayClips.length === 2 && overlayClips.every((c) => c.reactionExecuted && c.renderedGenerationDelta > 0)
    : overlayClips.length === 2 && overlayClips.every((c) => c.reactionExecuted);
  const v7Stats = summarize(overlayLats);
  results.push({
    id: "V7",
    name: "End-of-Speech -> Verified Desktop/Overlay Reaction",
    target: "p50 <= 85 ms & p95 <= 140 ms (renderedGeneration verified)",
    observed: `p50=${v7Stats.p50} ms, p95=${v7Stats.p95} ms (${hasActiveDisplay ? "renderedGeneration verified=" : "display asleep, reflex verified="}${overlayVerified})`,
    passed: overlayVerified && v7Stats.p50 <= 85 && v7Stats.p95 <= 140,
    details: { ...v7Stats, overlayVerified, hasActiveDisplay, clips: overlayClips }
  });

  // V8: End-to-End Spoken Intent Accuracy
  let matched = 0;
  const mismatches: Array<{ id: string; expected: string; got: string; text: string }> = [];
  for (let i = 0; i < VOICE_CORPUS.length; i++) {
    const spec = VOICE_CORPUS[i];
    const res = clipResults[i];
    if (res.intentKind === spec.expectedIntent) {
      matched += 1;
    } else {
      mismatches.push({ id: spec.id, expected: spec.expectedIntent, got: res.intentKind, text: res.finalText });
    }
  }
  const accPct = round3((matched / VOICE_CORPUS.length) * 100);
  results.push({
    id: "V8",
    name: "Spoken Command Intent Accuracy (10-Phrase Corpus)",
    target: ">= 90% (target 100%)",
    observed: `${matched}/${VOICE_CORPUS.length} (${accPct}%)`,
    passed: accPct >= 90,
    details: { matched, total: VOICE_CORPUS.length, accPct, mismatches }
  });

  results.sort((a, b) => a.id.localeCompare(b.id));
  return { results, clips: clipResults };
}

async function main(): Promise<void> {
  // Keep Unix domain socket path well below macOS sockaddr_un.sun_path 104-byte limit
  const baseTmp = os.tmpdir().length > 48 ? "/tmp" : os.tmpdir();
  const tmpDir = fs.mkdtempSync(path.join(baseTmp, "ffv-"));
  const sock = path.join(tmpDir, "v.sock");
  const client = new EngineClient({ socketPath: sock, autoStart: true });
  const speculative = !process.argv.includes("--no-speculative");
  const verbose = process.argv.includes("--verbose");

  try {
    await client.call("ping");
    const { results, clips } = await runVoiceMilestones(client, tmpDir, {
      speculativeFirstPartial: speculative,
      verbose
    });
    const allPassed = results.every((r) => r.passed);

    console.log(`\n=== Freefall Voice-to-Text Empirical Benchmark Report (speculative=${speculative}) ===\n`);
    console.log("| ID | Milestone | Target | Observed | Status |");
    console.log("|---|---|---|---|---|");
    for (const r of results) {
      console.log(`| ${r.id} | ${r.name} | ${r.target} | ${r.observed} | ${r.passed ? "PASS" : "FAIL"} |`);
    }
    console.log("");

    if (process.argv.includes("--json")) {
      console.log(JSON.stringify({ allPassed, speculative, results, clips }, null, 2));
    }

    if (!allPassed) {
      console.error("One or more voice milestones FAILED.");
      process.exitCode = 1;
    } else {
      console.log("ALL VOICE MILESTONES PASSED!");
    }
  } finally {
    try {
      await client.stopDaemon();
    } catch {
      client.close();
    }
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

const isDirectEntry = process.argv[1] && path.resolve(process.argv[1]).endsWith("voiceBench.js");
if (isDirectEntry) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}

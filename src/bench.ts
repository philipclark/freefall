#!/usr/bin/env node
/**
 * Empirical Performance Benchmark Suite & Milestone Gate for Freefall.
 * - Tracks every spawned daemon and SQLite store for guaranteed cleanup in `finally`
 * - M4: Uncapped AX transformation reduction + expected diff entry verification
 * - M5: Synchronous CoreAnimation render generation strictly advancing on BOTH draw AND clear + 6 IDs verified
 * - M6a: Warm SCStream capture verifying `usedLiveStream === true`, expected width, and valid JPEG header
 * - M6b: Fresh advancing-sequence capture warmed with IDENTICAL config (`excludeOverlay: false`), verifying `usedLiveStream === true`, advancing `frameSequence`, valid JPEG, and expected width
 * - M8: Real `dist/cli.js mcp` stdio child process verifying exact JSON-RPC `id` correlation and tool payload structure
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { performance } from "node:perf_hooks";
import { EngineClient } from "./engineClient.js";
import { TaskVFSStore } from "./taskStore.js";

interface Stats {
  count: number;
  min: number;
  p50: number;
  p95: number;
  max: number;
  mean: number;
}

interface MilestoneResult {
  id: string;
  name: string;
  target: string;
  observed: string;
  passed: boolean;
  details?: Record<string, unknown>;
}

function summarize(samples: number[]): Stats {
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

function round3(n: number): number {
  return Math.round(n * 1000) / 1000;
}

function assertValidJpeg(base64Data: string | undefined): number {
  if (!base64Data) throw new Error("Capture returned empty base64Data");
  const buf = Buffer.from(base64Data, "base64");
  if (buf.length < 4 || buf[0] !== 0xff || buf[1] !== 0xd8) {
    throw new Error(`Invalid JPEG header (got ${buf.subarray(0, 4).toString("hex")})`);
  }
  return buf.length;
}

async function runBenchmarks(): Promise<void> {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "freefall-bench-"));
  const trackedClients: EngineClient[] = [];
  const trackedStores: TaskVFSStore[] = [];
  const results: MilestoneResult[] = [];

  try {
    // -----------------------------------------------------------------------
    // M2: Engine Cold-Start to Ready (5 fresh cold starts)
    // -----------------------------------------------------------------------
    const coldSamples: number[] = [];
    for (let i = 0; i < 5; i++) {
      const sock = path.join(tmpDir, `cold-${i}.sock`);
      const c = new EngineClient({ socketPath: sock, autoStart: true });
      trackedClients.push(c);
      const t0 = performance.now();
      const pong = await c.call<{ ok: boolean }>("ping");
      if (!pong.ok) throw new Error("Cold-start ping failed");
      coldSamples.push(performance.now() - t0);
      await c.stopDaemon();
    }
    const coldStats = summarize(coldSamples);
    results.push({
      id: "M2",
      name: "Engine Cold-Start to Ready",
      target: "p50 <= 300 ms",
      observed: `p50=${coldStats.p50} ms, p95=${coldStats.p95} ms`,
      passed: coldStats.p50 <= 300,
      details: coldStats as unknown as Record<string, unknown>
    });

    const warmSock = path.join(tmpDir, "warm.sock");
    const client = new EngineClient({ socketPath: warmSock, autoStart: true });
    trackedClients.push(client);
    await client.call("ping");

    // -----------------------------------------------------------------------
    // M1: Warm Unix-Socket IPC Round-Trip Latency (200 pings)
    // -----------------------------------------------------------------------
    const pingSamples: number[] = [];
    for (let i = 0; i < 200; i++) {
      const t0 = performance.now();
      const res = await client.call<{ ok: boolean }>("ping");
      if (!res.ok) throw new Error("ping returned ok=false");
      pingSamples.push(performance.now() - t0);
    }
    const pingStats = summarize(pingSamples);
    results.push({
      id: "M1",
      name: "Warm Unix-Socket IPC Round-Trip",
      target: "p50 <= 1.0 ms & p95 <= 2.5 ms",
      observed: `p50=${pingStats.p50} ms, p95=${pingStats.p95} ms`,
      passed: pingStats.p50 <= 1.0 && pingStats.p95 <= 2.5,
      details: pingStats as unknown as Record<string, unknown>
    });

    // -----------------------------------------------------------------------
    // M3: 100-Command DSL Parse & Validate (IPC)
    // -----------------------------------------------------------------------
    const bigScript = Array.from({ length: 20 }, (_, i) =>
      [
        `move ${100 + i * 10},${100 + i * 5} fast`,
        `click left ${100 + i * 10},${100 + i * 5}`,
        `box ${10 + i},${10 + i},${200 + i},${120 + i} red width 3 id b${i}`,
        `label ${20 + i},${20 + i} white style headline id l${i} : Step ${i}`,
        `clear_annotations b${i}`
      ].join("\n")
    ).join("\n");

    const dslSamples: number[] = [];
    for (let i = 0; i < 100; i++) {
      const t0 = performance.now();
      const res = await client.call<{ ok: boolean; commandCount: number }>("script.run", {
        script: bigScript,
        dryRun: true
      });
      if (!res.ok || res.commandCount !== 100) {
        throw new Error(`Unexpected DSL count: ${res.commandCount}`);
      }
      dslSamples.push(performance.now() - t0);
    }
    const dslStats = summarize(dslSamples);
    results.push({
      id: "M3",
      name: "100-Command DSL Parse & Validate (IPC)",
      target: "p95 <= 2.0 ms",
      observed: `p50=${dslStats.p50} ms, p95=${dslStats.p95} ms`,
      passed: dslStats.p95 <= 2.0,
      details: dslStats as unknown as Record<string, unknown>
    });

    // -----------------------------------------------------------------------
    // M4: Uncapped AX 2,000-Node Transform + Render + Diff Pipeline
    // -----------------------------------------------------------------------
    const axBench = await client.call<{
      rawNodeCount: number;
      renderedNodeCount: number;
      nodeReductionPct: number;
      diffCount: number;
      diffs: Array<{ kind: string; text: string }>;
      transformP50Ms: number;
      transformP95Ms: number;
      diffP50Ms: number;
      diffP95Ms: number;
    }>("bench.ax_pipeline", { nodeCount: 2000, iterations: 50 });

    const hasExpectedUpdate = axBench.diffs.some((d) => d.kind === "update" && d.text === "Updated Action 0");
    const hasExpectedInsert = axBench.diffs.some((d) => d.kind === "insert" && d.text === "New Toggle");
    if (!hasExpectedUpdate || !hasExpectedInsert) {
      throw new Error("M4 AX diff missed expected update/insert entries");
    }

    results.push({
      id: "M4",
      name: "AX 2,000-Node Uncapped Transform + Diff",
      target: "transformP95 <= 15 ms & diffP95 <= 3 ms & reduction >= 50%",
      observed: `transformP95=${axBench.transformP95Ms} ms, diffP95=${axBench.diffP95Ms} ms, reduction=${axBench.nodeReductionPct}% (${axBench.rawNodeCount}->${axBench.renderedNodeCount})`,
      passed: axBench.transformP95Ms <= 15 && axBench.diffP95Ms <= 3 && axBench.nodeReductionPct >= 50,
      details: axBench as unknown as Record<string, unknown>
    });

    // -----------------------------------------------------------------------
    // M5: Verified Overlay Render (6 shapes + strict generation checks on BOTH draw & clear)
    // -----------------------------------------------------------------------
    await client.call("overlay.draw", {
      kind: "box",
      id: "warm",
      x1: 10,
      y1: 10,
      x2: 100,
      y2: 100,
      color: "red",
      syncRender: true
    });
    let prevGen = (await client.call<{ renderedGeneration: number }>("overlay.clear", { syncRender: true }))
      .renderedGeneration;

    const expectedOverlayIds = ["o1", "o2", "o3", "o4", "o5", "o6"];
    const overlaySamples: number[] = [];
    for (let i = 0; i < 30; i++) {
      const t0 = performance.now();
      await Promise.all([
        client.call("overlay.draw", { kind: "box", id: "o1", x1: 50, y1: 50, x2: 300, y2: 200, color: "red" }),
        client.call("overlay.draw", { kind: "circle", id: "o2", x: 400, y: 300, radius: 45, color: "blue" }),
        client.call("overlay.draw", { kind: "arrow", id: "o3", x1: 100, y1: 100, x2: 380, y2: 280, color: "yellow" }),
        client.call("overlay.draw", {
          kind: "platter",
          id: "o4",
          x1: 40,
          y1: 220,
          x2: 360,
          y2: 340,
          tint: "#111418CC"
        }),
        client.call("overlay.draw", { kind: "label", id: "o5", x: 60, y: 240, text: `Callout ${i}`, color: "white" })
      ]);
      const drawn = await client.call<{ renderedGeneration: number }>("overlay.draw", {
        kind: "ink",
        id: "o6",
        points: [
          { x: 500, y: 100 },
          { x: 540, y: 120 },
          { x: 590, y: 105 },
          { x: 630, y: 140 }
        ],
        color: "green",
        syncRender: true
      });
      if (drawn.renderedGeneration <= prevGen) {
        throw new Error(`M5 draw did not advance render generation: ${drawn.renderedGeneration} <= ${prevGen}`);
      }
      const listed = await client.call<Array<{ id: string }>>("overlay.list");
      const listedIds = listed.map((a) => a.id).sort();
      if (JSON.stringify(listedIds) !== JSON.stringify(expectedOverlayIds)) {
        throw new Error(`M5 expected overlay IDs ${expectedOverlayIds.join(",")}, got ${listedIds.join(",")}`);
      }
      const cleared = await client.call<{ renderedGeneration: number }>("overlay.clear", { syncRender: true });
      if (cleared.renderedGeneration <= drawn.renderedGeneration) {
        throw new Error(
          `M5 clear did not advance render generation: ${cleared.renderedGeneration} <= ${drawn.renderedGeneration}`
        );
      }
      prevGen = cleared.renderedGeneration;
      overlaySamples.push(performance.now() - t0);
    }
    const overlayStats = summarize(overlaySamples);
    results.push({
      id: "M5",
      name: "Overlay Batch Draw (6 shapes, verified AppKit render) + Clear",
      target: "p50 <= 8.0 ms & p95 <= 18.0 ms",
      observed: `p50=${overlayStats.p50} ms, p95=${overlayStats.p95} ms`,
      passed: overlayStats.p50 <= 8.0 && overlayStats.p95 <= 18.0,
      details: overlayStats as unknown as Record<string, unknown>
    });

    // -----------------------------------------------------------------------
    // M6a (Warm Live SCStream Encode) & M6b (Verified Fresh Advancing Frame Capture)
    // -----------------------------------------------------------------------
    const perms = await client.call<{ screenRecording: boolean }>("permissions.status");
    const displays = await client.call<Array<{ isMain: boolean; bounds: { width: number } }>>("screen.list_displays");
    const mainDisplay = displays.find((d) => d.isMain) ?? displays[0];
    const expectedWidth = Math.min(1440, Math.round(mainDisplay?.bounds.width ?? 1440));

    if (!perms.screenRecording) {
      results.push({
        id: "M6a",
        name: "Live ScreenCaptureKit Warm Frame Encode (1440w JPEG)",
        target: "p50 <= 25 ms & p95 <= 45 ms",
        observed: "BLOCKED: Screen Recording TCC permission not granted",
        passed: false
      });
      results.push({
        id: "M6b",
        name: "Live ScreenCaptureKit Fresh Frame Acquisition (advancing seq)",
        target: "p50 <= 80 ms & p95 <= 120 ms",
        observed: "BLOCKED: Screen Recording TCC permission not granted",
        passed: false
      });
    } else {
      // Warmup exact M6a configuration (excludeOverlay: true, maxWidth: 1440)
      const warm0 = await client.call<{ base64Data?: string; pictureWidth: number; usedLiveStream: boolean }>(
        "screen.capture",
        { maxWidth: 1440, format: "jpeg", quality: 0.8, excludeOverlay: true }
      );
      assertValidJpeg(warm0.base64Data);

      const warmSamples: number[] = [];
      let lastBytes = 0;
      for (let i = 0; i < 15; i++) {
        const t0 = performance.now();
        const cap = await client.call<{
          base64Data?: string;
          pictureWidth: number;
          pictureHeight: number;
          usedLiveStream: boolean;
        }>("screen.capture", { maxWidth: 1440, format: "jpeg", quality: 0.8, excludeOverlay: true });
        warmSamples.push(performance.now() - t0);
        lastBytes = assertValidJpeg(cap.base64Data);
        if (!cap.usedLiveStream) {
          throw new Error("M6a fell back to single-shot capture instead of warm SCStream");
        }
        if (cap.pictureWidth !== expectedWidth) {
          throw new Error(`M6a expected pictureWidth=${expectedWidth}, got ${cap.pictureWidth}`);
        }
      }
      const warmStats = summarize(warmSamples);
      results.push({
        id: "M6a",
        name: "Live ScreenCaptureKit Warm Frame Encode (1440w JPEG)",
        target: "p50 <= 25 ms & p95 <= 45 ms",
        observed: `p50=${warmStats.p50} ms, p95=${warmStats.p95} ms (${expectedWidth}w, ~${Math.round(lastBytes / 1024)} KiB)`,
        passed: warmStats.p50 <= 25 && warmStats.p95 <= 45,
        details: { ...warmStats, frameBytes: lastBytes, expectedWidth }
      });

      // Warmup exact M6b configuration (`excludeOverlay: false`) BEFORE starting timer!
      await client.call("overlay.draw", {
        kind: "circle",
        id: "fresh-tick",
        x: 24,
        y: 24,
        radius: 3,
        color: "red",
        syncRender: true
      });
      const m6bWarm = await client.call<{ frameSequence: number; base64Data?: string }>("screen.capture", {
        maxWidth: 1440,
        format: "jpeg",
        quality: 0.8,
        excludeOverlay: false
      });
      assertValidJpeg(m6bWarm.base64Data);

      const freshSamples: number[] = [];
      let prevSeq = m6bWarm.frameSequence;
      let liveFreshCount = 0;
      for (let i = 0; i < 10; i++) {
        // Every measured iteration (including i=0 vs warmup at 24,24 red) moves and recolors
        // the visible overlay marker so WindowServer ALWAYS produces a fresh compositor frame (#30).
        await client.call("overlay.draw", {
          kind: "circle",
          id: "fresh-tick",
          x: 48 + i * 16,
          y: 40 + (i % 2) * 16,
          radius: 4,
          color: i % 2 === 0 ? "blue" : "green",
          syncRender: true
        });
        const t0 = performance.now();
        const cap = await client.call<{
          base64Data?: string;
          frameSequence: number;
          pictureWidth: number;
          usedLiveStream: boolean;
        }>("screen.capture", {
          maxWidth: 1440,
          format: "jpeg",
          quality: 0.8,
          excludeOverlay: false,
          requireFresh: true
        });
        freshSamples.push(performance.now() - t0);
        assertValidJpeg(cap.base64Data);
        if (cap.pictureWidth !== expectedWidth) {
          throw new Error(`M6b expected pictureWidth=${expectedWidth}, got ${cap.pictureWidth}`);
        }
        if (cap.frameSequence <= prevSeq) {
          throw new Error(`M6b sequence did not advance: ${cap.frameSequence} <= ${prevSeq}`);
        }
        if (cap.usedLiveStream) liveFreshCount += 1;
        prevSeq = cap.frameSequence;
      }
      await client.call("overlay.clear", { id: "fresh-tick", syncRender: true });
      if (liveFreshCount < 8) {
        throw new Error(`M6b expected majority live-stream fresh frames, got ${liveFreshCount}/10`);
      }
      const freshStats = summarize(freshSamples);
      results.push({
        id: "M6b",
        name: "Live ScreenCaptureKit Fresh Frame Acquisition (advancing seq)",
        target: "p50 <= 80 ms & p95 <= 120 ms",
        observed: `p50=${freshStats.p50} ms, p95=${freshStats.p95} ms (${liveFreshCount}/10 live fresh frames)`,
        passed: freshStats.p50 <= 80 && freshStats.p95 <= 120,
        details: { ...freshStats, liveFreshCount }
      });
    }

    // -----------------------------------------------------------------------
    // M7: SQLite Task/VFS Write+Read+Patch+Search Cycle
    // -----------------------------------------------------------------------
    const dbPath = path.join(tmpDir, "bench.sqlite3");
    const store = new TaskVFSStore(dbPath);
    trackedStores.push(store);
    const vfsSamples: number[] = [];
    for (let i = 0; i < 200; i++) {
      const t0 = performance.now();
      const file = `tasks/note-${i % 20}.md`;
      store.vfsWrite(file, `# Note ${i}\nStatus: active\nPayload line ${i}\n`);
      const r = store.vfsRead(file);
      if (!r) throw new Error("vfsRead failed");
      const p = store.vfsPatch(file, "Status: active", "Status: verified");
      if (!p.ok) throw new Error("vfsPatch failed");
      if (i % 5 === 0) {
        const hits = store.vfsSearch("verified", 10);
        if (hits.length === 0) throw new Error("vfsSearch returned 0 hits");
      }
      vfsSamples.push(performance.now() - t0);
    }
    const vfsStats = summarize(vfsSamples);
    results.push({
      id: "M7",
      name: "SQLite Task/VFS Write+Read+Patch Cycle",
      target: "p95 <= 1.5 ms",
      observed: `p50=${vfsStats.p50} ms, p95=${vfsStats.p95} ms`,
      passed: vfsStats.p95 <= 1.5,
      details: vfsStats as unknown as Record<string, unknown>
    });

    // -----------------------------------------------------------------------
    // M8: Real MCP Stdio Process End-to-End Tool Call Overhead (correlated by exact ID & payload!)
    // -----------------------------------------------------------------------
    const cliPath = path.resolve(import.meta.dirname, "cli.js");
    const mcpProc = spawn(process.execPath, [cliPath, "mcp"], {
      env: { ...process.env, FREEFALL_SOCKET: warmSock, FREEFALL_DB: dbPath },
      stdio: ["pipe", "pipe", "pipe"]
    });
    let mcpBuf = "";
    const pendingById = new Map<number, (msg: Record<string, unknown>) => void>();
    mcpProc.stdout.setEncoding("utf8");
    mcpProc.stdout.on("data", (chunk: string) => {
      mcpBuf += chunk;
      for (;;) {
        const idx = mcpBuf.indexOf("\n");
        if (idx === -1) break;
        const line = mcpBuf.slice(0, idx).trim();
        mcpBuf = mcpBuf.slice(idx + 1);
        if (!line) continue;
        const parsed = JSON.parse(line) as Record<string, unknown>;
        if (typeof parsed.id === "number") {
          const cb = pendingById.get(parsed.id);
          if (cb) {
            pendingById.delete(parsed.id);
            cb(parsed);
          }
        }
      }
    });
    const sendMcp = (
      id: number,
      method: string,
      params: Record<string, unknown> = {}
    ): Promise<Record<string, unknown>> =>
      new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          pendingById.delete(id);
          reject(new Error(`MCP stdio reply timeout for id=${id}`));
        }, 5000);
        pendingById.set(id, (msg) => {
          clearTimeout(timer);
          resolve(msg);
        });
        mcpProc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
      });

    try {
      const initReply = await sendMcp(1, "initialize");
      if (initReply.id !== 1 || !initReply.result) throw new Error("MCP initialize failed");
      const warmCall = await sendMcp(2, "tools/call", { name: "safety_status", arguments: {} });
      if (warmCall.id !== 2 || (warmCall.result as { isError?: boolean })?.isError) {
        throw new Error("MCP warmup tool call errored");
      }

      const mcpSamples: number[] = [];
      for (let i = 0; i < 50; i++) {
        const reqId = i + 10;
        const toolName = i % 2 === 0 ? "safety_status" : "overlay_list";
        const t0 = performance.now();
        const reply = await sendMcp(reqId, "tools/call", { name: toolName, arguments: {} });
        mcpSamples.push(performance.now() - t0);

        if (reply.id !== reqId) {
          throw new Error(`M8 ID mismatch: expected ${reqId}, got ${String(reply.id)}`);
        }
        const res = reply.result as { isError?: boolean; content?: Array<{ text?: string }> } | undefined;
        if (!res || res.isError || !Array.isArray(res.content) || !res.content[0]?.text) {
          throw new Error(`M8 tool call failed on sample ${i}: ${JSON.stringify(reply)}`);
        }
        const payload = JSON.parse(res.content[0].text);
        if (toolName === "safety_status" && typeof payload.inputGuardActive !== "boolean") {
          throw new Error(`M8 unexpected safety_status payload: ${res.content[0].text}`);
        }
        if (toolName === "overlay_list" && !Array.isArray(payload)) {
          throw new Error(`M8 unexpected overlay_list payload: ${res.content[0].text}`);
        }
      }
      const mcpStats = summarize(mcpSamples);
      results.push({
        id: "M8",
        name: "MCP Stdio End-to-End Tool Call Overhead",
        target: "p50 <= 2.5 ms & p95 <= 6.0 ms",
        observed: `p50=${mcpStats.p50} ms, p95=${mcpStats.p95} ms`,
        passed: mcpStats.p50 <= 2.5 && mcpStats.p95 <= 6.0,
        details: mcpStats as unknown as Record<string, unknown>
      });
    } finally {
      mcpProc.stdin.end();
      await new Promise<void>((r) => {
        const t = setTimeout(() => {
          mcpProc.kill("SIGKILL");
          r();
        }, 1500);
        mcpProc.once("close", () => {
          clearTimeout(t);
          r();
        });
      });
    }

    results.sort((a, b) => a.id.localeCompare(b.id));
    const allPassed = results.every((r) => r.passed);

    console.log("\n=== Freefall Empirical Performance Benchmark Report ===\n");
    console.log("| ID | Milestone | Target | Observed | Status |");
    console.log("|---|---|---|---|---|");
    for (const r of results) {
      console.log(`| ${r.id} | ${r.name} | ${r.target} | ${r.observed} | ${r.passed ? "PASS" : "FAIL"} |`);
    }
    console.log("");

    if (process.argv.includes("--json")) {
      console.log(JSON.stringify({ allPassed, timestamp: new Date().toISOString(), results }, null, 2));
    }

    if (!allPassed) {
      console.error("One or more performance milestones FAILED.");
      process.exitCode = 1;
    } else {
      console.log("ALL PERFORMANCE MILESTONES PASSED!");
    }
  } finally {
    for (const c of trackedClients) {
      try {
        await c.stopDaemon();
      } catch {
        c.close();
      }
    }
    for (const s of trackedStores) {
      try {
        s.close();
      } catch {
        // ignore
      }
    }
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

runBenchmarks().catch((err) => {
  console.error(err);
  process.exit(1);
});

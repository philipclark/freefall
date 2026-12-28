#!/usr/bin/env node
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { EngineClient, computeScriptTimeoutMs } from "./engineClient.js";
import { APP_BUILD, APP_VERSION, APP_VERSION_STRING } from "./version.js";

function usage(): void {
  console.log(`freefall — Homegrown Skydive macOS desktop runtime for your own AI agents

Usage:
  freefall gui                              Launch the native macOS Freefall floating HUD & menu bar app
  freefall mcp                              Start the stdio MCP server (auto-starts native daemon)
  freefall doctor [--prompt]                Check macOS permissions, daemon health, and display info
  freefall daemon <start|stop|status>       Manage the native freefall-engine background daemon
  freefall capture [--out file.jpg] [--include-overlay] [--max-width 1440] [--fresh]
  freefall ax [--app Name] [--diff]         Print pruned accessibility tree with #elementIDs
  freefall exec "<skydive-dsl script>" [--dry-run] [--timeout-ms 60000]
  freefall draw "<drawing command>"         Draw an annotation on the desktop overlay (drawing-only!)
  freefall clear [id]                       Clear one or all desktop overlay annotations
  freefall windows                          List on-screen macOS windows
  freefall voice <listen|start|stop|status|warmup|interpret|speak> [--mode live_react|dictate|transcribe_only]
                                            Live ultra-fast on-device Voice-to-Text & instant voice reaction
  freefall route "<step>" [--phase ...] [--failures N] [--needs-vision] [--destructive]
                                            Classify step into fast vs frontier model tier
  freefall run "<goal>" [--backend auto|cli|api] [--fast-model M] [--frontier-model M] [--frontier-only] [--effort low|medium|high] [--no-auto-observe] [--max-duration-ms 600000] [--max-steps N] [--no-plan] [--verify-finish]
                                            Run tiered fast/frontier desktop agent loop (subscription CLI or API)
  freefall eval [--simulate | --live --tasks file.json] [--backend auto|cli|api] [--out-html report.html] [--out-json report.json]
                                            Run A/B benchmark comparing frontier-only vs tiered vs tiered+verify
  freefall version [--json]                 Print application version and build counter (--version / -v)
`);
}

function getFlag(args: string[], name: string): string | undefined {
  const i = args.indexOf(name);
  if (i === -1) return undefined;
  if (i + 1 >= args.length || args[i + 1].startsWith("--")) {
    throw new Error(`Flag '${name}' requires a value.`);
  }
  return args[i + 1];
}

function assertOutputFileWritable(rawPath: string, flagName: string): string {
  const abs = path.resolve(rawPath);
  const dir = path.dirname(abs);
  try {
    fs.accessSync(dir, fs.constants.W_OK);
  } catch {
    throw new Error(`Output directory for ${flagName} is missing or not writable: '${dir}'.`);
  }
  try {
    const st = fs.statSync(abs);
    if (st.isDirectory()) {
      throw new Error(`Output path for ${flagName} is a directory: '${abs}'.`);
    }
    // Check write permission on existing files (e.g. rejects 0444 read-only files before running, R22 #17)
    fs.accessSync(abs, fs.constants.W_OK);
  } catch (err) {
    if ((err as NodeJS.ErrnoException)?.code !== "ENOENT") {
      throw err instanceof Error && err.message.startsWith("Output path")
        ? err
        : new Error(`Output file for ${flagName} is not writable: '${abs}'.`);
    }
  }
  return abs;
}

interface CanonicalFileIdentity {
  key: string;
  devIno?: string;
}

function canonicalizeFileIdentity(absPath: string): CanonicalFileIdentity {
  const caseFold = process.platform === "darwin" || process.platform === "win32";
  // Resolve the parent directory's real path at EVERY symlink hop so relative symlink targets
  // inside symlinked folders resolve from the folder's real location (R23 #12, R24 #10)!
  let resolved = absPath;
  for (let hop = 0; hop < 16; hop++) {
    let realParent: string;
    try {
      realParent = fs.realpathSync(path.dirname(resolved));
    } catch {
      break;
    }
    const candidate = path.join(realParent, path.basename(resolved));
    resolved = candidate;
    try {
      const lst = fs.lstatSync(candidate);
      if (!lst.isSymbolicLink()) break;
      resolved = path.resolve(realParent, fs.readlinkSync(candidate));
    } catch {
      break;
    }
  }
  try {
    const st = fs.statSync(resolved);
    const real = fs.realpathSync(resolved);
    return {
      key: caseFold ? real.toLowerCase() : real,
      devIno: `${st.dev}:${st.ino}`
    };
  } catch {
    const parentReal = fs.realpathSync(path.dirname(resolved));
    const combined = path.join(parentReal, path.basename(resolved));
    return {
      key: caseFold ? combined.toLowerCase() : combined
    };
  }
}

function sameCanonicalFile(a: CanonicalFileIdentity, b: CanonicalFileIdentity): boolean {
  return a.key === b.key || (a.devIno !== undefined && a.devIno === b.devIno);
}

function attachTerminationAbort(): { controller: AbortController; detach: () => void } {
  const controller = new AbortController();
  const onSignal = () => {
    if (!controller.signal.aborted) {
      controller.abort();
    }
  };
  process.on("SIGINT", onSignal);
  process.on("SIGTERM", onSignal);
  process.on("SIGHUP", onSignal);
  return {
    controller,
    detach: () => {
      process.off("SIGINT", onSignal);
      process.off("SIGTERM", onSignal);
      process.off("SIGHUP", onSignal);
    }
  };
}

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  const cmd = args[0];

  if (!cmd || cmd === "-h" || cmd === "--help") {
    usage();
    return;
  }

  if (cmd === "version" || cmd === "-v" || cmd === "--version") {
    if (args.includes("--json")) {
      console.log(JSON.stringify({ name: "freefall", version: APP_VERSION, build: APP_BUILD }));
    } else {
      console.log(`freefall v${APP_VERSION_STRING}`);
    }
    return;
  }

  const client = new EngineClient();

  if (cmd === "mcp") {
    // Lazy import so non-MCP CLI commands don't load node:sqlite unnecessarily
    const [{ TaskVFSStore }, { FreefallMCPServer }] = await Promise.all([
      import("./taskStore.js"),
      import("./mcpServer.js")
    ]);
    const store = new TaskVFSStore();
    const server = new FreefallMCPServer(client, store);
    server.runStdio();
    return;
  }

  try {
    switch (cmd) {
      case "gui": {
        const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
        const appBundle = path.join(repoRoot, "Freefall.app");
        const rawBin = path.join(repoRoot, "swift", "FreefallEngine", ".build", "release", "freefall-app");
        if (fs.existsSync(appBundle)) {
          const child = spawn("open", [appBundle], { detached: true, stdio: "ignore" });
          child.unref();
          console.log(JSON.stringify({ launched: appBundle }));
        } else if (fs.existsSync(rawBin)) {
          const child = spawn(rawBin, [], {
            detached: true,
            stdio: "ignore",
            env: { ...process.env, FREEFALL_REPO_ROOT: repoRoot }
          });
          child.unref();
          console.log(JSON.stringify({ launched: rawBin }));
        } else {
          throw new Error("Freefall GUI app is not built yet. Run `npm run build:app` first.");
        }
        break;
      }

      case "daemon": {
        const sub = args[1] ?? "status";
        if (sub === "start") {
          const info = await client.ensureDaemonRunning();
          console.log(JSON.stringify(info, null, 2));
        } else if (sub === "stop") {
          const stopped = await client.stopDaemon();
          console.log(JSON.stringify({ stopped }, null, 2));
        } else {
          const noAuto = new EngineClient({ autoStart: false, requestTimeoutMs: 1000 });
          try {
            const pong = await noAuto.call("ping");
            console.log(JSON.stringify({ running: true, ...((pong as object) ?? {}) }, null, 2));
          } catch {
            console.log(JSON.stringify({ running: false, socketPath: client.socketPath }, null, 2));
          } finally {
            noAuto.close();
          }
        }
        break;
      }

      case "doctor": {
        const prompt = args.includes("--prompt");
        const daemon = await client.ensureDaemonRunning();
        const perms = await client.call("permissions.status", { prompt });
        const safety = await client.call("safety.status");
        const displays = await client.call("screen.list_displays");
        console.log(JSON.stringify({ daemon, permissions: perms, safety, displays }, null, 2));
        break;
      }

      case "capture": {
        const rawOut = getFlag(args, "--out") ?? "freefall-capture.jpg";
        const absOut = path.resolve(rawOut);
        const rawWidth = getFlag(args, "--max-width");
        const maxWidth = rawWidth !== undefined ? Number(rawWidth) : 1440;
        if (!Number.isInteger(maxWidth) || maxWidth < 64 || maxWidth > 8192) {
          throw new Error(`Invalid --max-width '${rawWidth}'. Must be an integer between 64 and 8192.`);
        }
        const excludeOverlay = !args.includes("--include-overlay");
        const requireFresh = args.includes("--fresh");
        const format = absOut.toLowerCase().endsWith(".png") ? "png" : "jpeg";
        const res = await client.call("screen.capture", {
          outputPath: absOut,
          maxWidth,
          format,
          excludeOverlay,
          requireFresh
        });
        console.log(JSON.stringify(res, null, 2));
        break;
      }

      case "ax": {
        const appName = getFlag(args, "--app");
        const diffOnly = args.includes("--diff");
        const sessionKey = getFlag(args, "--session") ?? "cli-default";
        const res = await client.call<{
          appName: string;
          revision: number;
          elementCount: number;
          textPresentation: string;
        }>("ax.snapshot", { appName, diffOnly, sessionKey });
        console.log(`# ${res.appName} (rev ${res.revision}, ${res.elementCount} elements)`);
        console.log(res.textPresentation);
        break;
      }

      case "exec": {
        const dryRun = args.includes("--dry-run");
        const timeoutRaw = getFlag(args, "--timeout-ms");
        const explicitTimeout = timeoutRaw !== undefined ? Number(timeoutRaw) : undefined;
        const scriptParts: string[] = [];
        for (let i = 1; i < args.length; i++) {
          if (args[i] === "--dry-run") continue;
          if (args[i] === "--timeout-ms") {
            i += 1;
            continue;
          }
          scriptParts.push(args[i]);
        }
        const script = scriptParts.join("\n");
        if (!script.trim()) {
          throw new Error("Provide a Skydive-DSL command or multi-line script.");
        }
        // Refresh cached live input timings before computing dynamic CLI script timeout (P2-1)
        if (!dryRun && explicitTimeout === undefined) {
          try {
            await client.call("input.settings", {}, 1000);
          } catch {
            // Fall back to default timings if settings query is unavailable
          }
        }
        const timings = client.getCachedInputTimings();
        const timeoutMs = computeScriptTimeoutMs(
          script,
          explicitTimeout,
          30_000,
          timings.textEventMs,
          timings.pressMs,
          timings.cursorSpeedMs
        );
        const res = await client.call("script.run", { script, dryRun }, timeoutMs);
        console.log(JSON.stringify(res, null, 2));
        break;
      }

      case "draw": {
        const line = args.slice(1).join(" ");
        if (!line.trim()) {
          throw new Error("Provide a drawing command, e.g.: freefall draw circle 500,400,60 red id c1");
        }
        // Uses drawing-only RPC so `freefall draw` can never execute mouse/keyboard input commands
        const res = await client.call("overlay.draw_dsl", { script: line, syncRender: true });
        console.log(JSON.stringify(res, null, 2));
        break;
      }

      case "clear": {
        const id = args[1];
        const res = await client.call(
          "overlay.clear",
          id !== undefined ? { id, syncRender: true } : { syncRender: true }
        );
        console.log(JSON.stringify(res, null, 2));
        break;
      }

      case "windows": {
        const res = await client.call("screen.list_windows", { onScreenOnly: true });
        console.log(JSON.stringify(res, null, 2));
        break;
      }

      case "voice": {
        const sub = args[1] ?? "status";
        const mode = getFlag(args, "--mode") ?? "live_react";
        const locale = getFlag(args, "--locale") ?? "en_US";
        const spokenFeedback = args.includes("--spoken-feedback");
        if (sub === "warmup") {
          const res = await client.call("voice.warmup", { locale });
          console.log(JSON.stringify(res, null, 2));
        } else if (sub === "start") {
          const res = await client.call("voice.start", {
            mode,
            locale,
            spokenFeedback,
            continuous: !args.includes("--once")
          });
          console.log(JSON.stringify(res, null, 2));
        } else if (sub === "stop") {
          const res = await client.call("voice.stop", {});
          console.log(JSON.stringify(res, null, 2));
        } else if (sub === "status") {
          const res = await client.call("voice.status", {});
          console.log(JSON.stringify(res, null, 2));
        } else if (sub === "interpret") {
          const textParts: string[] = [];
          for (let i = 2; i < args.length; i++) {
            if (args[i] === "--mode" || args[i] === "--locale") {
              i += 1;
              continue;
            }
            textParts.push(args[i]);
          }
          const transcript = textParts.join(" ").trim();
          if (!transcript) {
            throw new Error('Provide transcript text, e.g.: freefall voice interpret "scroll down"');
          }
          const res = await client.call("voice.interpret", { transcript, mode, isFinal: true });
          console.log(JSON.stringify(res, null, 2));
        } else if (sub === "speak") {
          const text = args.slice(2).join(" ").trim();
          if (!text) throw new Error('Provide text to speak, e.g.: freefall voice speak "Ready"');
          const res = await client.call("voice.speak", { text });
          console.log(JSON.stringify(res, null, 2));
        } else if (sub === "listen") {
          await client.call("voice.warmup", { locale });
          const started = await client.call<{ backend: string; lastLatency?: { startToListeningMs?: number } }>(
            "voice.start",
            {
              mode,
              locale,
              spokenFeedback,
              continuous: true
            }
          );
          console.error(
            `[Freefall Voice] Listening (${mode}) via ${started.backend} — started in ${started.lastLatency?.startToListeningMs ?? 0} ms. Speak now (Ctrl+C to stop)...`
          );
          let seq = 0;
          let running = true;
          const stopListener = () => {
            running = false;
          };
          process.on("SIGINT", stopListener);
          process.on("SIGTERM", stopListener);
          try {
            while (running) {
              const polled = await client.call<{
                latestSeq: number;
                events: Array<{
                  seq: number;
                  kind: string;
                  fullText: string;
                  isFinal: boolean;
                  intent?: { kind: string; tier: string; summary: string };
                  reactionExecuted?: boolean;
                  reactionMessage?: string;
                  latency?: {
                    speechOnsetToFirstPartialMs?: number;
                    speechEndToFinalMs?: number;
                    interpretMs?: number;
                    endToReactionMs?: number;
                  };
                }>;
              }>("voice.poll", { sinceSeq: seq, limit: 64 });
              seq = polled.latestSeq;
              for (const ev of polled.events) {
                if (ev.kind === "partial_transcript" || ev.kind === "final_transcript") {
                  const tag = ev.isFinal ? "FINAL" : "LIVE ";
                  const intentStr = ev.intent ? ` -> [${ev.intent.tier}] ${ev.intent.summary}` : "";
                  const latParts: string[] = [];
                  if (ev.latency?.speechOnsetToFirstPartialMs !== undefined)
                    latParts.push(`1st=${ev.latency.speechOnsetToFirstPartialMs}ms`);
                  if (ev.isFinal && ev.latency?.speechEndToFinalMs !== undefined)
                    latParts.push(`fin=${ev.latency.speechEndToFinalMs}ms`);
                  if (ev.latency?.interpretMs !== undefined) latParts.push(`parse=${ev.latency.interpretMs}ms`);
                  const latStr = latParts.length ? ` (${latParts.join(", ")})` : "";
                  console.log(`[${tag}] "${ev.fullText}"${intentStr}${latStr}`);
                } else if (ev.kind === "reaction_executed" || ev.kind === "agent_goal_ready") {
                  console.log(`  ⚡ ${ev.reactionMessage ?? ev.intent?.summary ?? "Reacted"}`);
                } else if (ev.kind === "error") {
                  console.error(`  [ERROR] ${ev.reactionMessage ?? "Voice error"}`);
                }
              }
              await new Promise((r) => setTimeout(r, 35));
            }
          } finally {
            process.off("SIGINT", stopListener);
            process.off("SIGTERM", stopListener);
            await client.call("voice.stop", {}).catch(() => {});
          }
        } else {
          throw new Error(
            `Unknown voice subcommand '${sub}'. Expected listen, start, stop, status, warmup, interpret, or speak.`
          );
        }
        break;
      }

      case "route": {
        const { classifyStep, defaultRouterConfigFromEnv } = await import("./modelRouter.js");
        const phaseRaw = getFlag(args, "--phase");
        const failuresRaw = getFlag(args, "--failures");
        const needsVision = args.includes("--needs-vision");
        const isDestructive = args.includes("--destructive");
        const noPlan = args.includes("--no-plan");
        const parts: string[] = [];
        for (let i = 1; i < args.length; i++) {
          if (args[i] === "--needs-vision" || args[i] === "--destructive" || args[i] === "--no-plan") continue;
          if (args[i] === "--phase" || args[i] === "--failures") {
            i += 1;
            continue;
          }
          parts.push(args[i]);
        }
        const instruction = parts.join(" ").trim() || undefined;
        const phase =
          phaseRaw === "plan" || phaseRaw === "execute" || phaseRaw === "recover" || phaseRaw === "verify"
            ? phaseRaw
            : undefined;
        if (phaseRaw !== undefined && phase === undefined) {
          throw new Error(`Invalid --phase '${phaseRaw}'. Expected plan, execute, recover, or verify.`);
        }
        const consecutiveFailures = failuresRaw !== undefined ? Number(failuresRaw) : undefined;
        if (
          consecutiveFailures !== undefined &&
          (!Number.isSafeInteger(consecutiveFailures) || consecutiveFailures < 0)
        ) {
          throw new Error(`Invalid --failures '${failuresRaw}'. Must be a nonnegative integer.`);
        }
        const decision = classifyStep({
          instruction,
          phase,
          consecutiveFailures,
          hasActivePlan: !noPlan,
          requiresVisualGrounding: needsVision,
          isDestructive
        });
        const cfg = defaultRouterConfigFromEnv();
        const spec = decision.tier === "frontier" ? cfg.frontier : cfg.fast;
        console.log(JSON.stringify({ ...decision, provider: spec.provider, model: spec.model }, null, 2));
        break;
      }

      case "run": {
        const [
          { TaskVFSStore },
          { FreefallMCPServer, MCP_TOOLS },
          { TieredAgentRunner, defaultRouterConfigFromEnv, hasHeldCommandKey },
          {
            assertValidBackendConfig,
            createModelBackend,
            describeEffectiveTierModel,
            resolveEffectiveBackendLabel,
            resolveModelBackendMode
          }
        ] = await Promise.all([
          import("./taskStore.js"),
          import("./mcpServer.js"),
          import("./modelRouter.js"),
          import("./cliModelBackend.js")
        ]);
        const valueFlags = new Set([
          "--backend",
          "--fast-model",
          "--frontier-model",
          "--fast-provider",
          "--frontier-provider",
          "--max-steps",
          "--max-duration-ms",
          "--effort",
          "--trace-file"
        ]);
        const boolFlags = new Set([
          "--no-plan",
          "--verify-finish",
          "--stream-events",
          "--frontier-only",
          "--auto-observe",
          "--no-auto-observe",
          "--allow-destructive"
        ]);
        let backendRaw: string | undefined;
        let fastModel: string | undefined;
        let frontierModel: string | undefined;
        let fastProvider: string | undefined;
        let frontierProvider: string | undefined;
        let maxStepsRaw: string | undefined;
        let maxDurationMsRaw: string | undefined;
        let effortRaw: string | undefined;
        let traceFileRaw: string | undefined;
        let noPlan = false;
        let verifyFinish = false;
        let streamEvents = false;
        let frontierOnly = false;
        let noAutoObserve = false;
        let allowDestructive = false;
        let endOfFlags = false;
        const goalParts: string[] = [];
        for (let i = 1; i < args.length; i++) {
          const tok = args[i];
          if (!endOfFlags && tok === "--") {
            endOfFlags = true;
            continue;
          }
          if (!endOfFlags && (tok === "-h" || tok === "--help")) {
            usage();
            return;
          }
          if (!endOfFlags && boolFlags.has(tok)) {
            if (tok === "--no-plan") noPlan = true;
            if (tok === "--verify-finish") verifyFinish = true;
            if (tok === "--stream-events") streamEvents = true;
            if (tok === "--frontier-only") frontierOnly = true;
            if (tok === "--no-auto-observe") noAutoObserve = true;
            if (tok === "--auto-observe") noAutoObserve = false;
            if (tok === "--allow-destructive") allowDestructive = true;
            continue;
          }
          if (!endOfFlags && valueFlags.has(tok)) {
            if (i + 1 >= args.length || args[i + 1].startsWith("--")) {
              throw new Error(`Flag '${tok}' requires a value.`);
            }
            const val = args[++i];
            if (tok === "--backend") backendRaw = val;
            else if (tok === "--fast-model") fastModel = val;
            else if (tok === "--frontier-model") frontierModel = val;
            else if (tok === "--fast-provider") fastProvider = val;
            else if (tok === "--frontier-provider") frontierProvider = val;
            else if (tok === "--max-steps") maxStepsRaw = val;
            else if (tok === "--max-duration-ms") maxDurationMsRaw = val;
            else if (tok === "--effort") effortRaw = val;
            else if (tok === "--trace-file") traceFileRaw = val;
            continue;
          }
          if (!endOfFlags && tok.startsWith("-")) {
            throw new Error(`Unknown flag '${tok}' for 'freefall run'. Use '--' before goal text starting with '-'.`);
          }
          goalParts.push(tok);
        }
        const goal = goalParts.join(" ").trim();
        if (!goal) {
          throw new Error('Provide a desktop goal, e.g.: freefall run "Open Calculator and compute 24*7"');
        }
        const backendMode = resolveModelBackendMode(backendRaw, process.env);
        if (fastProvider !== undefined && fastProvider !== "anthropic" && fastProvider !== "openai") {
          throw new Error(`Invalid --fast-provider '${fastProvider}'. Expected 'anthropic' or 'openai'.`);
        }
        if (frontierProvider !== undefined && frontierProvider !== "anthropic" && frontierProvider !== "openai") {
          throw new Error(`Invalid --frontier-provider '${frontierProvider}'. Expected 'anthropic' or 'openai'.`);
        }
        if (effortRaw !== undefined && effortRaw !== "low" && effortRaw !== "medium" && effortRaw !== "high") {
          throw new Error(`Invalid --effort '${effortRaw}'. Expected 'low', 'medium', or 'high'.`);
        }
        const effectiveEffort =
          (effortRaw as "low" | "medium" | "high" | undefined) ??
          (process.env.FREEFALL_EFFORT?.trim().toLowerCase() as "low" | "medium" | "high" | undefined) ??
          "low";
        const cfg = defaultRouterConfigFromEnv(process.env, {
          fastProvider: fastProvider as "anthropic" | "openai" | undefined,
          frontierProvider: frontierProvider as "anthropic" | "openai" | undefined,
          fastModel,
          frontierModel,
          effort:
            effectiveEffort === "low" || effectiveEffort === "medium" || effectiveEffort === "high"
              ? effectiveEffort
              : "low"
        });
        if (maxStepsRaw !== undefined) {
          const ms = Number(maxStepsRaw);
          if (!Number.isSafeInteger(ms) || ms < 0) {
            throw new Error(`Invalid --max-steps '${maxStepsRaw}'. Must be a non-negative integer (0 = unlimited).`);
          }
          cfg.maxSteps = ms === 0 ? undefined : ms;
        }
        if (maxDurationMsRaw !== undefined) {
          const dur = Number(maxDurationMsRaw);
          if (!Number.isSafeInteger(dur) || dur < 0) {
            throw new Error(
              `Invalid --max-duration-ms '${maxDurationMsRaw}'. Must be a non-negative integer in milliseconds (0 = unlimited).`
            );
          }
          cfg.maxDurationMs = dur;
        }
        cfg.verifyFinishWithFrontier = verifyFinish;
        cfg.frontierOnly = frontierOnly;
        cfg.autoObserveAfterAction = !noAutoObserve;
        cfg.requireHumanApprovalForDestructive = !allowDestructive;
        cfg.traceFilePath = traceFileRaw
          ? path.resolve(traceFileRaw)
          : path.join(os.homedir(), ".freefall", "last-run-trace.jsonl");
        assertValidBackendConfig(backendMode, cfg.fast, cfg.frontier);
        // Apply identical same-model & effective-Codex-model accounting in `freefall run` too (R25 #7)
        const runBackendLabel = resolveEffectiveBackendLabel(backendMode, cfg.fast, cfg.frontier);
        const effFast = describeEffectiveTierModel(cfg.fast, runBackendLabel);
        const effFrontier = describeEffectiveTierModel(cfg.frontier, runBackendLabel);
        if (effFast === "openai/codex-default") cfg.fast.model = "codex-default";
        if (effFrontier === "openai/codex-default") cfg.frontier.model = "codex-default";
        if (effFast === effFrontier) cfg.frontierWeightRatio = 1.0;
        const backend = createModelBackend(backendMode);
        const store = new TaskVFSStore();
        const sig = attachTerminationAbort();
        const emitStreamEvent = (ev: Record<string, unknown>) => {
          if (streamEvents) {
            process.stdout.write(`${JSON.stringify(ev)}\n`);
          }
        };
        try {
          const mcp = new FreefallMCPServer(client, store);
          emitStreamEvent({
            type: "start",
            label: goal,
            ...(cfg.maxSteps !== undefined ? { maxSteps: cfg.maxSteps } : {}),
            ...(cfg.maxDurationMs !== undefined ? { maxDurationMs: cfg.maxDurationMs } : {})
          });
          let hudRingClearTimer: NodeJS.Timeout | undefined;
          const showHudRing = (toolArgs: Record<string, unknown>, color = "cyan") => {
            if (!streamEvents || typeof toolArgs.x !== "number" || typeof toolArgs.y !== "number") return;
            if (hudRingClearTimer) {
              clearTimeout(hudRingClearTimer);
              hudRingClearTimer = undefined;
            }
            const drawParams: Record<string, unknown> = {
              script: `circle ${Math.round(toolArgs.x)},${Math.round(toolArgs.y)},28 ${color} id ff-hud-ring`
            };
            if (typeof toolArgs.maxWidth === "number") drawParams.maxWidth = toolArgs.maxWidth;
            if (typeof toolArgs.displayId === "number") drawParams.displayId = toolArgs.displayId;
            client.call("overlay.draw_dsl", drawParams, 1000).catch(() => {});
            hudRingClearTimer = setTimeout(() => {
              hudRingClearTimer = undefined;
              client.call("overlay.clear", { id: "ff-hud-ring" }, 1000).catch(() => {});
            }, 1600);
            hudRingClearTimer.unref();
          };
          const runner = new TieredAgentRunner({
            config: cfg,
            backend,
            // Never expose `confirm_respond` to the autonomous model loop — only the human HUD can approve/deny!
            tools: MCP_TOOLS.filter((t) => t.name !== "route_step" && t.name !== "confirm_respond"),
            store,
            checkHeldKeys: async (signal) => {
              const st = await client.call<{ heldKeys?: string[]; heldModifiers?: string[] }>(
                "safety.status",
                {},
                { timeoutMs: 2000, signal }
              );
              return hasHeldCommandKey(st?.heldKeys, st?.heldModifiers);
            },
            requestHumanApproval: cfg.requireHumanApprovalForDestructive
              ? async (req, signal) => {
                  const res = await client.call<{ approved?: boolean; reason?: string }>(
                    "confirm.request",
                    { message: req.summary, timeoutMs: 60_000 },
                    { timeoutMs: 65_000, signal }
                  );
                  return { approved: res?.approved === true, reason: res?.reason };
                }
              : undefined,
            onProgress: (ev) => {
              emitStreamEvent(ev as unknown as Record<string, unknown>);
            },
            executeTool: async (name, toolArgs, signal) => {
              // When running via HUD (`--stream-events`), briefly pulse a click-through ring at the exact
              // coordinate space (`maxWidth` + `displayId`) of click / targeted-scroll actions, then auto-clear
              // so a stale ring never stays frozen on screen across later steps.
              if (name === "input_click") {
                showHudRing(toolArgs, "cyan");
              } else if (name === "input_scroll") {
                showHudRing(toolArgs, "blue");
              }
              return mcp.invokeTool(name, toolArgs, signal);
            }
          });
          const res = await runner.run(goal, { startWithPlan: !noPlan, signal: sig.controller.signal });
          if (hudRingClearTimer) {
            clearTimeout(hudRingClearTimer);
            hudRingClearTimer = undefined;
          }
          if (streamEvents) {
            client.call("overlay.clear", { id: "ff-hud-ring" }, 1000).catch(() => {});
            emitStreamEvent({
              type: "done",
              completed: res.completed,
              summary: res.summary,
              label: res.completed ? "Done" : res.summary,
              step: res.steps.length
            });
          } else {
            console.log(JSON.stringify(res, null, 2));
          }
          if (!res.completed) {
            process.exitCode = 1;
          }
        } finally {
          try {
            await backend.dispose?.();
          } catch {
            // ignore
          }
          sig.detach();
          store.close();
        }
        break;
      }

      case "eval": {
        if (args.includes("-h") || args.includes("--help")) {
          usage();
          return;
        }
        const [
          { defaultRouterConfigFromEnv, hasHeldCommandKey },
          { assertValidBackendConfig, createModelBackend, resolveModelBackendMode, resolveEffectiveBackendLabel },
          { runSimulatedABEval, runLiveABEval, loadEvalScenariosFromFile, renderEvalHtmlReport, DEFAULT_EVAL_SCENARIOS }
        ] = await Promise.all([import("./modelRouter.js"), import("./cliModelBackend.js"), import("./evalHarness.js")]);
        const allowedBoolFlags = new Set(["--simulate", "--live"]);
        const allowedValueFlags = new Set([
          "--backend",
          "--fast-model",
          "--frontier-model",
          "--fast-provider",
          "--frontier-provider",
          "--tasks",
          "--out-html",
          "--out-json"
        ]);
        for (let i = 1; i < args.length; i++) {
          const tok = args[i];
          if (allowedBoolFlags.has(tok)) continue;
          if (allowedValueFlags.has(tok)) {
            if (i + 1 >= args.length || args[i + 1].startsWith("--")) {
              throw new Error(`Flag '${tok}' requires a value.`);
            }
            i += 1;
            continue;
          }
          throw new Error(`Unknown argument '${tok}' for 'freefall eval'.`);
        }
        const useLive = args.includes("--live");
        const useSimulate = args.includes("--simulate") || !useLive;
        if (useLive && args.includes("--simulate")) {
          throw new Error("Specify either --simulate or --live, not both.");
        }
        const backendRaw = getFlag(args, "--backend");
        const fastModel = getFlag(args, "--fast-model");
        const frontierModel = getFlag(args, "--frontier-model");
        const fastProvider = getFlag(args, "--fast-provider");
        const frontierProvider = getFlag(args, "--frontier-provider");
        const tasksFile = getFlag(args, "--tasks");
        const outHtml = getFlag(args, "--out-html");
        const outJson = getFlag(args, "--out-json");
        if (useSimulate && tasksFile) {
          throw new Error("--tasks is only supported with --live; --simulate runs the built-in 12-scenario suite.");
        }
        if (useLive && !tasksFile) {
          throw new Error(
            "--live requires --tasks <file.json> with explicit user scenarios and 'verifyAx' desktop verifiers (the built-in simulated suite is not allowed on the live desktop)."
          );
        }
        const backendMode = resolveModelBackendMode(backendRaw, process.env);
        if (fastProvider !== undefined && fastProvider !== "anthropic" && fastProvider !== "openai") {
          throw new Error(`Invalid --fast-provider '${fastProvider}'. Expected 'anthropic' or 'openai'.`);
        }
        if (frontierProvider !== undefined && frontierProvider !== "anthropic" && frontierProvider !== "openai") {
          throw new Error(`Invalid --frontier-provider '${frontierProvider}'. Expected 'anthropic' or 'openai'.`);
        }
        // Validate output paths BEFORE running the eval so a bad/read-only/aliased path never discards a completed run
        // or overwrites `--tasks` (resolving symlinked parent dirs, case-insensitivity on macOS, and dev/inode, R21 #10, R22 #17, R23 #12)
        const absTasksFile = tasksFile ? path.resolve(tasksFile) : undefined;
        const absOutJson = outJson ? assertOutputFileWritable(outJson, "--out-json") : undefined;
        const absOutHtml = outHtml ? assertOutputFileWritable(outHtml, "--out-html") : undefined;
        const jsonId = absOutJson ? canonicalizeFileIdentity(absOutJson) : undefined;
        const htmlId = absOutHtml ? canonicalizeFileIdentity(absOutHtml) : undefined;
        if (jsonId && htmlId && sameCanonicalFile(jsonId, htmlId)) {
          throw new Error(`--out-json and --out-html cannot point to the same path: '${absOutJson}'.`);
        }
        if (absTasksFile) {
          let tasksId: CanonicalFileIdentity | undefined;
          try {
            tasksId = canonicalizeFileIdentity(absTasksFile);
          } catch {
            // loadEvalScenariosFromFile below will report missing/invalid tasks path
          }
          if (tasksId) {
            if (jsonId && sameCanonicalFile(jsonId, tasksId)) {
              throw new Error(`--out-json cannot overwrite --tasks input file: '${absOutJson}'.`);
            }
            if (htmlId && sameCanonicalFile(htmlId, tasksId)) {
              throw new Error(`--out-html cannot overwrite --tasks input file: '${absOutHtml}'.`);
            }
          }
        }
        const cfg = defaultRouterConfigFromEnv(process.env, {
          fastProvider: fastProvider as "anthropic" | "openai" | undefined,
          frontierProvider: frontierProvider as "anthropic" | "openai" | undefined,
          fastModel,
          frontierModel
        });
        if (useLive) {
          assertValidBackendConfig(backendMode, cfg.fast, cfg.frontier);
        }
        const scenarios = absTasksFile ? loadEvalScenariosFromFile(absTasksFile) : DEFAULT_EVAL_SCENARIOS;
        const sig = attachTerminationAbort();
        let report: Awaited<ReturnType<typeof runSimulatedABEval>>;
        try {
          if (useSimulate) {
            report = await runSimulatedABEval({ config: cfg, scenarios, signal: sig.controller.signal });
          } else {
            const [{ TaskVFSStore }, { FreefallMCPServer, MCP_TOOLS }] = await Promise.all([
              import("./taskStore.js"),
              import("./mcpServer.js")
            ]);
            const backend = createModelBackend(backendMode);
            const backendLabel = resolveEffectiveBackendLabel(backendMode, cfg.fast, cfg.frontier);
            const store = new TaskVFSStore();
            try {
              const mcp = new FreefallMCPServer(client, store);
              report = await runLiveABEval({
                config: cfg,
                backend,
                backendLabel,
                tools: MCP_TOOLS.filter((t) => t.name !== "route_step"),
                checkHeldKeys: async (signal) => {
                  const st = await client.call<{ heldKeys?: string[]; heldModifiers?: string[] }>(
                    "safety.status",
                    {},
                    { timeoutMs: 2000, signal }
                  );
                  return hasHeldCommandKey(st?.heldKeys, st?.heldModifiers);
                },
                executeTool: (name, toolArgs, signal) => mcp.invokeTool(name, toolArgs, signal),
                scenarios,
                signal: sig.controller.signal
              });
            } finally {
              store.close();
            }
          }
        } finally {
          sig.detach();
        }
        // Print JSON to stdout BEFORE writing files so output is never lost on a late I/O error (R21 #10)
        console.log(JSON.stringify(report, null, 2));
        if (absOutJson) {
          fs.writeFileSync(absOutJson, JSON.stringify(report, null, 2), "utf8");
        }
        if (absOutHtml) {
          fs.writeFileSync(absOutHtml, renderEvalHtmlReport(report), "utf8");
        }
        if (!report.allMilestonesPassed) {
          process.exitCode = 1;
        }
        break;
      }

      default:
        console.error(`Unknown command: ${cmd}`);
        usage();
        process.exitCode = 1;
    }
  } finally {
    client.close();
  }
}

main().catch((err) => {
  console.error(err instanceof Error ? err.message : String(err));
  process.exit(1);
});

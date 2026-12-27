import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { spawn } from "node:child_process";
import {
  HttpModelBackend,
  ModelBackend,
  ModelTier,
  ModelTurnRequest,
  ModelTurnResponse,
  RouterContentBlock,
  RouterToolCall,
  TierModelSpec
} from "./modelRouter.js";

export type ModelBackendMode = "auto" | "api" | "cli";

export interface SubscriptionCliModelBackendOptions {
  timeoutMs?: number;
  claudeBin?: string;
  codexBin?: string;
  /** When false (default), strips API keys/tokens from child CLI env so subscription login is used. */
  preserveApiKeysInEnv?: boolean;
}

const MAX_CLI_STDOUT_BYTES = 16 * 1024 * 1024;
const MAX_CLI_STDERR_BYTES = 2 * 1024 * 1024;

/**
 * Structured output schema for `claude` CLI (no model-chosen `id` — IDs are always generated locally, R22 #9).
 */
export const CLAUDE_TURN_RESPONSE_JSON_SCHEMA = {
  type: "object",
  additionalProperties: false,
  properties: {
    text: { type: ["string", "null"] },
    toolCalls: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        properties: {
          name: { type: "string" },
          arguments: { type: "object" }
        },
        required: ["name", "arguments"]
      }
    }
  },
  required: ["text", "toolCalls"]
};

/**
 * OpenAI strict-mode JSON Schema for `codex exec --output-schema` (R22 #1, #9):
 * - Every property is listed in `required`
 * - Every object sets `additionalProperties: false`
 * - `argumentsJson` is a JSON-encoded object string parsed & validated locally
 */
export const CODEX_TURN_RESPONSE_JSON_SCHEMA = {
  type: "object",
  additionalProperties: false,
  properties: {
    text: { type: ["string", "null"] },
    toolCalls: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        properties: {
          name: { type: "string" },
          argumentsJson: { type: "string" }
        },
        required: ["name", "argumentsJson"]
      }
    }
  },
  required: ["text", "toolCalls"]
};

function sanitizeModelArg(model: string): string {
  const trimmed = model.trim();
  if (!trimmed || trimmed.startsWith("-") || /[\0\r\n]/.test(trimmed)) {
    throw new Error(`Invalid CLI model name '${model}'.`);
  }
  return trimmed;
}

function collectRequestImages(request: ModelTurnRequest): Array<{ data: string; mimeType: string }> {
  const images: Array<{ data: string; mimeType: string }> = [];
  for (const m of request.messages) {
    for (const b of m.content) {
      if (b.type === "image" && b.data) {
        images.push({ data: b.data, mimeType: b.mimeType || "image/jpeg" });
      }
    }
  }
  return images;
}

function buildCliPrompt(
  request: ModelTurnRequest,
  opts: { includeSystemPrompt: boolean; attachedImageCount: number; codexStrictArgs: boolean }
): string {
  const sections: string[] = [];
  if (opts.includeSystemPrompt) {
    sections.push(`System Instructions:\n${request.systemPrompt}`);
  }
  const toolCatalog = request.tools.map((t) => ({
    name: t.name,
    description: t.description,
    inputSchema: t.inputSchema
  }));
  sections.push(`Available Tools (JSON):\n${JSON.stringify(toolCatalog)}`);

  const transcript = request.messages.map((m) => ({
    role: m.role,
    ...(m.toolCallId ? { toolCallId: m.toolCallId } : {}),
    ...(m.toolName ? { toolName: m.toolName } : {}),
    ...(m.toolCalls ? { toolCalls: m.toolCalls } : {}),
    content: m.content.map((b: RouterContentBlock) =>
      b.type === "image"
        ? { type: "image", mimeType: b.mimeType || "image/jpeg", attached: opts.attachedImageCount > 0 }
        : { type: "text", text: b.text ?? "" }
    )
  }));
  sections.push(`Conversation History (JSON):\n${JSON.stringify(transcript)}`);
  const shapeHint = opts.codexStrictArgs
    ? '{"text": string | null, "toolCalls": [{"name": string, "argumentsJson": string (JSON object)}]}'
    : '{"text": string | null, "toolCalls": [{"name": string, "arguments": object}]}';
  sections.push(
    [
      `Respond ONLY with a JSON object matching the required output schema: ${shapeHint}.`,
      "Emit concrete Freefall tool calls in `toolCalls` (or `finish_task` once verified complete). Do not execute shell commands directly."
    ].join(" ")
  );
  return sections.join("\n\n");
}

function makeLocalToolCallId(): string {
  return `cli_call_${crypto.randomUUID().replace(/-/g, "").slice(0, 24)}`;
}

function parseStructuredTurnPayload(raw: unknown, mode: "claude" | "codex"): { text?: string; toolCalls: RouterToolCall[] } {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("Subscription CLI returned a non-object structured payload.");
  }
  const obj = raw as Record<string, unknown>;
  const text = typeof obj.text === "string" && obj.text.trim() ? obj.text.trim() : undefined;
  const rawCalls = obj.toolCalls;
  if (!Array.isArray(rawCalls)) {
    throw new Error("Subscription CLI payload missing required 'toolCalls' array.");
  }
  const toolCalls: RouterToolCall[] = [];
  for (let i = 0; i < rawCalls.length; i++) {
    const id = makeLocalToolCallId();
    const item = rawCalls[i];
    if (!item || typeof item !== "object" || Array.isArray(item)) {
      toolCalls.push({
        id,
        name: "invalid_tool",
        arguments: {},
        parseError: `Malformed toolCalls[${i}] entry from subscription CLI.`
      });
      continue;
    }
    const tcObj = item as Record<string, unknown>;
    const name = typeof tcObj.name === "string" ? tcObj.name.trim() : "";
    if (!name) {
      toolCalls.push({
        id,
        name: "invalid_tool",
        arguments: {},
        parseError: `Missing tool name in toolCalls[${i}].`
      });
      continue;
    }

    if (mode === "codex" || typeof tcObj.argumentsJson === "string") {
      if (typeof tcObj.argumentsJson !== "string") {
        toolCalls.push({
          id,
          name,
          arguments: {},
          parseError: `Missing string 'argumentsJson' for tool '${name}'.`
        });
        continue;
      }
      try {
        const parsedArgs = JSON.parse(tcObj.argumentsJson) as unknown;
        if (parsedArgs !== null && typeof parsedArgs === "object" && !Array.isArray(parsedArgs)) {
          toolCalls.push({ id, name, arguments: parsedArgs as Record<string, unknown> });
        } else {
          toolCalls.push({
            id,
            name,
            arguments: {},
            parseError: `Tool '${name}' argumentsJson did not decode to a JSON object.`
          });
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        toolCalls.push({
          id,
          name,
          arguments: {},
          parseError: `Malformed JSON in argumentsJson for tool '${name}': ${msg}`
        });
      }
      continue;
    }

    if (tcObj.arguments !== null && typeof tcObj.arguments === "object" && !Array.isArray(tcObj.arguments)) {
      toolCalls.push({
        id,
        name,
        arguments: tcObj.arguments as Record<string, unknown>
      });
    } else {
      toolCalls.push({
        id,
        name,
        arguments: {},
        parseError: `Invalid non-object arguments for tool '${name}'.`
      });
    }
  }
  return { text, toolCalls };
}

function parseJsonObjectFromText(text: string): unknown {
  const trimmed = text.trim();
  if (!trimmed) {
    throw new Error("Subscription CLI returned empty output.");
  }
  try {
    return JSON.parse(trimmed);
  } catch {
    const fenced = /```(?:json)?\s*([\s\S]*?)```/i.exec(trimmed);
    if (fenced) {
      return JSON.parse(fenced[1].trim());
    }
    throw new Error(`Subscription CLI output was not valid JSON: ${trimmed.slice(0, 200)}`);
  }
}

interface SubprocessResult {
  code: number | null;
  stdout: string;
  stderr: string;
}

function runCliProcess(opts: {
  bin: string;
  args: string[];
  stdinData: string;
  cwd: string;
  env: NodeJS.ProcessEnv;
  timeoutMs: number;
  signal?: AbortSignal;
}): Promise<SubprocessResult> {
  return new Promise((resolve, reject) => {
    if (opts.signal?.aborted) {
      reject(new Error("Operation was cancelled"));
      return;
    }
    const child = spawn(opts.bin, opts.args, {
      stdio: ["pipe", "pipe", "pipe"],
      cwd: opts.cwd,
      env: opts.env,
      detached: process.platform !== "win32"
    });

    let settled = false;
    let pendingErr: Error | null = null;
    let stdoutBytes = 0;
    let stderrBytes = 0;
    const stdoutChunks: Buffer[] = [];
    const stderrChunks: Buffer[] = [];
    let killTimer: NodeJS.Timeout | undefined;
    let settleFallbackTimer: NodeJS.Timeout | undefined;
    let postExitCloseTimer: NodeJS.Timeout | undefined;

    const signalProcessTree = (sig: NodeJS.Signals) => {
      if (process.platform !== "win32" && typeof child.pid === "number" && child.pid > 0) {
        try {
          process.kill(-child.pid, sig);
        } catch {
          // Process group may already have exited
        }
      }
      try {
        child.kill(sig);
      } catch {
        // Direct child may already have exited
      }
    };

    const destroyPipes = () => {
      try {
        child.stdin.destroy();
      } catch {
        // ignore
      }
      try {
        child.stdout.destroy();
      } catch {
        // ignore
      }
      try {
        child.stderr.destroy();
      } catch {
        // ignore
      }
    };

    const cleanup = () => {
      clearTimeout(timeoutHandle);
      if (killTimer) clearTimeout(killTimer);
      if (settleFallbackTimer) clearTimeout(settleFallbackTimer);
      if (postExitCloseTimer) clearTimeout(postExitCloseTimer);
      opts.signal?.removeEventListener("abort", onAbort);
    };

    // Wait for child process group exit (bounded) before rejecting so caller's `finally` temp-dir cleanup
    // runs AFTER both child and any grandchildren have terminated, and destroy pipes on fallback (R22 #12, R23 #9)!
    const abortChildAndReject = (err: Error) => {
      if (pendingErr || settled) return;
      pendingErr = err;
      clearTimeout(timeoutHandle);
      opts.signal?.removeEventListener("abort", onAbort);
      try {
        child.stdin.destroy();
      } catch {
        // ignore
      }
      signalProcessTree("SIGTERM");
      killTimer = setTimeout(() => {
        signalProcessTree("SIGKILL");
      }, 1000);
      killTimer.unref();
      settleFallbackTimer = setTimeout(() => {
        if (settled) return;
        signalProcessTree("SIGKILL");
        destroyPipes();
        try {
          child.unref();
        } catch {
          // ignore
        }
        settled = true;
        cleanup();
        reject(err);
      }, 2200);
      settleFallbackTimer.unref();
    };

    const onAbort = () => abortChildAndReject(new Error("Operation was cancelled"));
    opts.signal?.addEventListener("abort", onAbort, { once: true });

    const timeoutHandle = setTimeout(() => {
      abortChildAndReject(new Error(`Subscription CLI '${opts.bin}' timed out after ${opts.timeoutMs} ms.`));
    }, opts.timeoutMs);
    timeoutHandle.unref();

    child.stdout.on("data", (chunk: Buffer) => {
      if (pendingErr) return;
      stdoutBytes += chunk.length;
      if (stdoutBytes > MAX_CLI_STDOUT_BYTES) {
        abortChildAndReject(new Error(`Subscription CLI '${opts.bin}' stdout exceeded ${MAX_CLI_STDOUT_BYTES} bytes.`));
        return;
      }
      stdoutChunks.push(chunk);
    });

    child.stderr.on("data", (chunk: Buffer) => {
      if (pendingErr) return;
      stderrBytes += chunk.length;
      if (stderrBytes <= MAX_CLI_STDERR_BYTES) {
        stderrChunks.push(chunk);
      }
    });

    child.on("error", (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(pendingErr ?? new Error(`Failed to spawn subscription CLI '${opts.bin}': ${err.message}`));
    });

    let exitCode: number | null = null;
    const reapOrphanedGroup = () => {
      signalProcessTree("SIGTERM");
      const gcKill = setTimeout(() => {
        signalProcessTree("SIGKILL");
      }, 250);
      gcKill.unref();
    };

    child.on("exit", (code) => {
      exitCode = code;
      if (settled) return;
      if (pendingErr) {
        // Ensure entire process group is terminated and don't let orphaned pipe holders pin the event loop (R23 #9)
        signalProcessTree("SIGKILL");
        postExitCloseTimer = setTimeout(() => {
          if (settled) return;
          destroyPipes();
          settled = true;
          cleanup();
          reject(pendingErr);
        }, 150);
        postExitCloseTimer.unref();
      } else {
        // On normal exit, wait briefly for buffered stdout/stderr flush, then reap any grandchild
        // still holding pipes open so valid CLI output is never lost as a timeout (R24 #11)!
        postExitCloseTimer = setTimeout(() => {
          if (settled) return;
          reapOrphanedGroup();
          destroyPipes();
          settled = true;
          cleanup();
          resolve({
            code: exitCode,
            stdout: Buffer.concat(stdoutChunks).toString("utf8"),
            stderr: Buffer.concat(stderrChunks).toString("utf8")
          });
        }, 150);
        postExitCloseTimer.unref();
      }
    });

    child.on("close", (code) => {
      if (settled) return;
      settled = true;
      cleanup();
      // Terminate any detached grandchildren that survived normal child exit (R24 #11)
      reapOrphanedGroup();
      if (pendingErr) {
        reject(pendingErr);
        return;
      }
      resolve({
        code,
        stdout: Buffer.concat(stdoutChunks).toString("utf8"),
        stderr: Buffer.concat(stderrChunks).toString("utf8")
      });
    });

    child.stdin.on("error", () => {
      // Child may exit before consuming all stdin; close/error handlers report the real error
    });
    child.stdin.end(opts.stdinData, "utf8");
  });
}

function parseClaudeResultEnvelope(stdout: string, isStreamJson: boolean): Record<string, unknown> {
  if (!isStreamJson) {
    return parseJsonObjectFromText(stdout) as Record<string, unknown>;
  }
  let resultEnvelope: Record<string, unknown> | null = null;
  for (const line of stdout.split(/\r?\n/)) {
    const t = line.trim();
    if (!t) continue;
    try {
      const ev = JSON.parse(t) as Record<string, unknown>;
      if (ev && typeof ev === "object" && ev.type === "result") {
        resultEnvelope = ev;
      }
    } catch {
      // Ignore non-JSON log lines
    }
  }
  if (!resultEnvelope) {
    throw new Error(`Claude CLI stream-json output did not contain a result event: ${stdout.trim().slice(0, 200)}`);
  }
  return resultEnvelope;
}

const CODEX_AUTH_LOCK_STALE_MS = 180_000;

function isProcessAlive(pid: number): boolean {
  if (!Number.isSafeInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    // EPERM means process exists under another UID; ESRCH means dead!
    return (err as NodeJS.ErrnoException)?.code === "EPERM";
  }
}

async function acquireCodexAuthLock(sourceCodexHome: string, timeoutMs: number, signal?: AbortSignal): Promise<() => void> {
  const realKey = (() => {
    try {
      return fs.realpathSync(sourceCodexHome);
    } catch {
      return path.resolve(sourceCodexHome);
    }
  })();
  const hash = crypto.createHash("sha256").update(realKey).digest("hex").slice(0, 16);
  const lockPath = path.join(os.tmpdir(), `freefall-codex-auth-${hash}.lock`);
  // Wait up to full `timeoutMs` (not capped at 30s) and never steal a live lock (R25 #3)
  const deadline = Date.now() + Math.max(timeoutMs, 30_000);
  const effectiveStaleMs = Math.max(CODEX_AUTH_LOCK_STALE_MS, timeoutMs + 30_000);

  while (true) {
    if (signal?.aborted) {
      throw new Error("Operation was cancelled");
    }
    try {
      const fd = fs.openSync(lockPath, "wx", 0o600);
      fs.writeSync(fd, `${process.pid}\n`);
      fs.closeSync(fd);
      return () => {
        try {
          fs.unlinkSync(lockPath);
        } catch {
          // ignore
        }
      };
    } catch (err) {
      if ((err as NodeJS.ErrnoException)?.code !== "EEXIST") {
        // Non-lock error (e.g. unwritable tmpdir); proceed unlocked
        return () => {};
      }
      // Check holder PID liveness AND age; atomically rename before unlink so two waiters never delete each other's fresh lock (R25 #3)!
      let shouldReclaim = false;
      try {
        const st = fs.statSync(lockPath);
        const content = fs.readFileSync(lockPath, "utf8").trim();
        const holderPid = Number.parseInt(content, 10);
        if (Number.isSafeInteger(holderPid) && holderPid > 0) {
          if (!isProcessAlive(holderPid)) {
            shouldReclaim = true;
          }
        } else if (Date.now() - st.mtimeMs > effectiveStaleMs) {
          shouldReclaim = true;
        }
        if (!shouldReclaim && Date.now() - st.mtimeMs > effectiveStaleMs && (!Number.isSafeInteger(holderPid) || !isProcessAlive(holderPid))) {
          shouldReclaim = true;
        }
      } catch {
        continue;
      }
      if (shouldReclaim) {
        const reclaimPath = `${lockPath}.reclaim.${process.pid}.${crypto.randomBytes(6).toString("hex")}`;
        try {
          fs.renameSync(lockPath, reclaimPath);
          try {
            fs.unlinkSync(reclaimPath);
          } catch {
            // ignore
          }
          continue;
        } catch {
          // Another waiter already reclaimed or lock disappeared; retry
          continue;
        }
      }
      if (Date.now() >= deadline) {
        throw new Error(`Timed out waiting for Codex auth lock (${lockPath}).`);
      }
      await new Promise<void>((resolve) => {
        const onAbort = () => {
          clearTimeout(t);
          resolve();
        };
        const t = setTimeout(() => {
          signal?.removeEventListener("abort", onAbort);
          resolve();
        }, 40);
        signal?.addEventListener("abort", onAbort, { once: true });
      });
    }
  }
}

function writeFileAtomicallyPrivate(targetPath: string, data: Buffer): void {
  const dir = path.dirname(targetPath);
  const tmpTarget = path.join(dir, `.${path.basename(targetPath)}.freefall.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`);
  fs.writeFileSync(tmpTarget, data, { mode: 0o600 });
  try {
    fs.chmodSync(tmpTarget, 0o600);
  } catch {
    // ignore
  }
  fs.renameSync(tmpTarget, targetPath);
}

/**
 * Subscription-backed CLI model backend for Freefall's `TieredAgentRunner`:
 * - Uses local `claude` CLI in `--safe-mode --strict-mcp-config --tools ""` inside an empty isolated dir,
 *   forwarding screenshots natively via `--input-format stream-json --output-format stream-json --verbose` (R22 #2, #4).
 * - Uses local `codex exec` CLI with `--ignore-user-config --ignore-rules -C <tmpDir>` and disabled shell/web/multi-agent
 *   tools plus OpenAI strict-mode `--output-schema` and `--image=<file>` (R22 #1, #3, #7).
 * - Strips API keys/tokens from child env so subscription auth is strictly used (R22 #13).
 * - Keeps `HttpModelBackend` intact for API-key / custom-gateway usage.
 */
export class SubscriptionCliModelBackend implements ModelBackend {
  private readonly timeoutMs: number;
  private readonly claudeBin: string;
  private readonly codexBin: string;
  private readonly preserveApiKeysInEnv: boolean;

  constructor(opts: SubscriptionCliModelBackendOptions = {}) {
    this.timeoutMs =
      Number.isFinite(opts.timeoutMs) && (opts.timeoutMs as number) > 0 ? (opts.timeoutMs as number) : 120_000;
    this.claudeBin = opts.claudeBin || process.env.FREEFALL_CLAUDE_BIN || "claude";
    this.codexBin = opts.codexBin || process.env.FREEFALL_CODEX_BIN || "codex";
    this.preserveApiKeysInEnv = opts.preserveApiKeysInEnv === true;
  }

  private buildChildEnv(extraOverrides?: Record<string, string>): NodeJS.ProcessEnv {
    const env: NodeJS.ProcessEnv = { ...process.env };
    if (!this.preserveApiKeysInEnv) {
      // Strip all vendor/cloud-billing env vars & Freefall API keys so child CLIs strictly use subscription login (R22 #13, R23 #13)
      delete env.ANTHROPIC_API_KEY;
      delete env.ANTHROPIC_AUTH_TOKEN;
      delete env.ANTHROPIC_BASE_URL;
      delete env.ANTHROPIC_CUSTOM_HEADERS;
      delete env.OPENAI_API_KEY;
      delete env.OPENAI_BASE_URL;
      delete env.CODEX_API_KEY;
      delete env.AWS_BEARER_TOKEN_BEDROCK;
      for (const k of Object.keys(env)) {
        if (/^FREEFALL_.*_API_KEY$/i.test(k) || /^CLAUDE_CODE_USE_/i.test(k)) {
          delete env[k];
        }
      }
    }
    if (extraOverrides) {
      for (const [k, v] of Object.entries(extraOverrides)) {
        env[k] = v;
      }
    }
    return env;
  }

  async complete(
    _tier: ModelTier,
    spec: TierModelSpec,
    request: ModelTurnRequest,
    signal?: AbortSignal
  ): Promise<ModelTurnResponse> {
    if (spec.baseUrl) {
      throw new Error(
        `Subscription CLI backend (--backend cli) cannot route to custom baseUrl '${spec.baseUrl}'. Use --backend api or unset the base URL.`
      );
    }
    if (spec.provider === "anthropic") {
      return this.callClaudeCli(spec, request, signal);
    }
    return this.callCodexCli(spec, request, signal);
  }

  private async callClaudeCli(
    spec: TierModelSpec,
    request: ModelTurnRequest,
    signal?: AbortSignal
  ): Promise<ModelTurnResponse> {
    const model = sanitizeModelArg(spec.model);
    const images = collectRequestImages(request);
    const useStreamJson = images.length > 0;
    const prompt = buildCliPrompt(request, {
      includeSystemPrompt: false,
      attachedImageCount: images.length,
      codexStrictArgs: false
    });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "freefall-claude-"));
    try {
      fs.chmodSync(tmpDir, 0o700);
      const args = [
        "-p",
        "--model",
        model,
        "--safe-mode",
        "--strict-mcp-config",
        "--no-session-persistence",
        "--tools",
        "",
        "--permission-prompts",
        "none",
        "--system-prompt",
        request.systemPrompt,
        "--json-schema",
        JSON.stringify(CLAUDE_TURN_RESPONSE_JSON_SCHEMA)
      ];
      let stdinData: string;
      if (useStreamJson) {
        args.push("--input-format", "stream-json", "--output-format", "stream-json", "--verbose");
        const contentBlocks: unknown[] = [
          { type: "text", text: prompt },
          ...images.map((img) => ({
            type: "image",
            source: { type: "base64", media_type: img.mimeType, data: img.data }
          }))
        ];
        stdinData = `${JSON.stringify({ type: "user", message: { role: "user", content: contentBlocks } })}\n`;
      } else {
        args.push("--output-format", "json");
        stdinData = prompt;
      }

      const res = await runCliProcess({
        bin: this.claudeBin,
        args,
        stdinData,
        cwd: tmpDir,
        env: this.buildChildEnv(),
        timeoutMs: this.timeoutMs,
        signal
      });

      if (res.code !== 0) {
        const detail = (res.stderr || res.stdout).trim().slice(0, 300);
        throw new Error(`Claude CLI exited with code ${res.code}: ${detail}`);
      }

      const envelope = parseClaudeResultEnvelope(res.stdout, useStreamJson);
      const subtype = typeof envelope.subtype === "string" ? envelope.subtype : "";
      if (envelope.is_error === true || subtype.startsWith("error")) {
        const errMsg = typeof envelope.result === "string" && envelope.result.trim() ? envelope.result : `Claude CLI error (${subtype || "unknown"}).`;
        throw new Error(`Claude CLI error: ${errMsg.slice(0, 300)}`);
      }

      const payloadRaw =
        envelope.structured_output !== undefined
          ? envelope.structured_output
          : typeof envelope.result === "string"
            ? parseJsonObjectFromText(envelope.result)
            : envelope;

      const { text, toolCalls } = parseStructuredTurnPayload(payloadRaw, "claude");
      const usageObj = envelope.usage as
        | { input_tokens?: number; output_tokens?: number; cache_read_input_tokens?: number; cache_creation_input_tokens?: number }
        | undefined;
      const usage =
        usageObj && typeof usageObj.input_tokens === "number" && typeof usageObj.output_tokens === "number"
          ? {
              inputTokens:
                usageObj.input_tokens +
                (typeof usageObj.cache_read_input_tokens === "number" ? usageObj.cache_read_input_tokens : 0) +
                (typeof usageObj.cache_creation_input_tokens === "number" ? usageObj.cache_creation_input_tokens : 0),
              outputTokens: usageObj.output_tokens
            }
          : undefined;

      return {
        text,
        toolCalls,
        stopReason: toolCalls.length > 0 ? "tool_use" : "end_turn",
        rawStopReason: subtype || "cli_success",
        usage
      };
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  }

  private async callCodexCli(
    spec: TierModelSpec,
    request: ModelTurnRequest,
    signal?: AbortSignal
  ): Promise<ModelTurnResponse> {
    // Omit `--model` when using Freefall's built-in HTTP API defaults (`modelExplicit === false`) so Codex uses its own
    // subscription catalog default instead of rejecting uncatalogued API defaults like `gpt-4o-mini`/`gpt-5` (R23 #14).
    const explicitModel = spec.modelExplicit === false ? undefined : sanitizeModelArg(spec.model);
    const images = collectRequestImages(request);
    const sourceCodexHome =
      process.env.CODEX_HOME && process.env.CODEX_HOME.trim()
        ? process.env.CODEX_HOME.trim()
        : path.join(os.homedir(), ".codex");
    const hasFileAuth = ["auth.json", "credentials.json"].some((f) => {
      try {
        const p = path.join(sourceCodexHome, f);
        return fs.existsSync(p) && fs.statSync(p).isFile();
      } catch {
        return false;
      }
    });
    const releaseAuthLock = hasFileAuth
      ? await acquireCodexAuthLock(sourceCodexHome, this.timeoutMs, signal)
      : () => {};
    let tmpDir: string | null = null;
    const copiedAuthOriginals = new Map<string, { realSrcPath: string; copyPath: string; initialBytes: Buffer }>();
    try {
      tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "freefall-codex-"));
      fs.chmodSync(tmpDir, 0o700);
      // Private isolated HOME and CODEX_HOME containing ONLY auth credentials (never user AGENTS.md, config.toml, or ~/.agents/skills, R23 #3)
      const isolatedHome = path.join(tmpDir, "home");
      const isolatedCodexHome = path.join(tmpDir, "codex-home");
      fs.mkdirSync(isolatedHome, { mode: 0o700 });
      fs.mkdirSync(isolatedCodexHome, { mode: 0o700 });
      for (const authFile of ["auth.json", "credentials.json"]) {
        const srcAuth = path.join(sourceCodexHome, authFile);
        const dstAuth = path.join(isolatedCodexHome, authFile);
        try {
          if (fs.existsSync(srcAuth) && fs.statSync(srcAuth).isFile()) {
            // Resolve symlinks to their real target so atomic rename write-back never replaces a symlink (R25 #8)
            const realSrcPath = fs.realpathSync(srcAuth);
            const bytes = fs.readFileSync(realSrcPath);
            fs.writeFileSync(dstAuth, bytes, { mode: 0o600 });
            copiedAuthOriginals.set(authFile, { realSrcPath, copyPath: dstAuth, initialBytes: bytes });
          }
        } catch {
          // Best-effort copy of file-based auth (Keychain auth still works without auth.json)
        }
      }

      const schemaPath = path.join(tmpDir, "schema.json");
      const outPath = path.join(tmpDir, "last-message.json");
      fs.writeFileSync(schemaPath, JSON.stringify(CODEX_TURN_RESPONSE_JSON_SCHEMA), { mode: 0o600 });

      const imagePaths: string[] = [];
      for (let i = 0; i < images.length; i++) {
        const img = images[i];
        const ext = img.mimeType === "image/png" ? "png" : img.mimeType === "image/webp" ? "webp" : "jpg";
        const imgPath = path.join(tmpDir, `img-${i + 1}.${ext}`);
        fs.writeFileSync(imgPath, Buffer.from(img.data, "base64"), { mode: 0o600 });
        imagePaths.push(imgPath);
      }

      const prompt = buildCliPrompt(request, {
        includeSystemPrompt: true,
        attachedImageCount: imagePaths.length,
        codexStrictArgs: true
      });
      // Strict Codex sandbox/tool/home isolation: private HOME/CODEX_HOME + disabled sub-agents (`agents.enabled=false`),
      // `include_apply_patch_tool=false`, code_mode_host, shell, exec, multi_agent, apps, plugins, browser/computer_use,
      // goals, hooks, memories, view_image, web_search (R22 #1/#3/#7, R23 #3, R24 #2)
      const args = ["exec"];
      if (explicitModel) {
        args.push("--model", explicitModel);
      }
      args.push(
        "--ignore-user-config",
        "--ignore-rules",
        "-C",
        tmpDir,
        "--sandbox",
        "read-only",
        "--ephemeral",
        "--skip-git-repo-check",
        "-c",
        "agents.enabled=false",
        "-c",
        'web_search="disabled"',
        "--disable",
        "shell_tool",
        "--disable",
        "unified_exec",
        "--disable",
        "multi_agent",
        "--disable",
        "code_mode_host",
        "--disable",
        "code_mode_interrupt",
        "--disable",
        "code_mode_host_output_truncation",
        "--disable",
        "apps",
        "--disable",
        "plugins",
        "--disable",
        "browser_use",
        "--disable",
        "computer_use",
        "--disable",
        "goals",
        "--disable",
        "hooks",
        "--disable",
        "memories",
        "--disable",
        "image_generation",
        "--disable",
        "sleep_tool",
        "--disable",
        "in_app_browser",
        "--disable",
        "in_app_local_automation",
        "--disable",
        "view_image",
        "--json",
        "--output-schema",
        schemaPath,
        "-o",
        outPath
      );
      for (const p of imagePaths) {
        args.push(`--image=${p}`);
      }
      args.push("-");

      const res = await runCliProcess({
        bin: this.codexBin,
        args,
        stdinData: prompt,
        cwd: tmpDir,
        env: this.buildChildEnv({
          HOME: isolatedHome,
          CODEX_HOME: isolatedCodexHome
        }),
        timeoutMs: this.timeoutMs,
        signal
      });

      if (res.code !== 0) {
        const detail = (res.stderr || res.stdout).trim().slice(0, 300);
        throw new Error(`Codex CLI exited with code ${res.code}: ${detail}`);
      }

      let rawPayloadText = "";
      if (fs.existsSync(outPath)) {
        rawPayloadText = fs.readFileSync(outPath, "utf8");
      }

      let usage: { inputTokens: number; outputTokens: number } | undefined;
      for (const line of res.stdout.split(/\r?\n/)) {
        const t = line.trim();
        if (!t) continue;
        try {
          const ev = JSON.parse(t) as {
            type?: string;
            usage?: { input_tokens?: number; output_tokens?: number };
            item?: { type?: string; text?: string };
          };
          if (ev.type === "turn.completed" && ev.usage && typeof ev.usage.input_tokens === "number" && typeof ev.usage.output_tokens === "number") {
            usage = { inputTokens: ev.usage.input_tokens, outputTokens: ev.usage.output_tokens };
          }
          if (!rawPayloadText && ev.type === "item.completed" && ev.item?.type === "agent_message" && typeof ev.item.text === "string") {
            rawPayloadText = ev.item.text;
          }
        } catch {
          // Ignore non-JSON log lines on stdout
        }
      }

      const payloadRaw = parseJsonObjectFromText(rawPayloadText);
      const { text, toolCalls } = parseStructuredTurnPayload(payloadRaw, "codex");
      return {
        text,
        toolCalls,
        stopReason: toolCalls.length > 0 ? "tool_use" : "end_turn",
        rawStopReason: "codex_cli_success",
        usage
      };
    } finally {
      try {
        // Atomically write back any rotated/refreshed single-use OAuth tokens BEFORE deleting tmpDir (R24 #1, R25 #6, #8):
        // - Writes to resolved `realSrcPath` so symlinks stay intact.
        // - Skips write-back if `realSrcPath` was deleted (e.g. `codex logout`) so credentials are never resurrected!
        for (const { realSrcPath, copyPath, initialBytes } of copiedAuthOriginals.values()) {
          try {
            if (fs.existsSync(copyPath) && fs.statSync(copyPath).isFile()) {
              const afterBytes = fs.readFileSync(copyPath);
              if (!afterBytes.equals(initialBytes) && afterBytes.length > 0) {
                JSON.parse(afterBytes.toString("utf8"));
                if (fs.existsSync(realSrcPath) && fs.statSync(realSrcPath).isFile()) {
                  const currentSrc = fs.readFileSync(realSrcPath);
                  if (currentSrc.equals(initialBytes)) {
                    writeFileAtomicallyPrivate(realSrcPath, afterBytes);
                  }
                }
              }
            }
          } catch {
            // Never mask the main result/error if source auth file is read-only or invalid
          }
        }
        if (tmpDir) {
          try {
            fs.rmSync(tmpDir, { recursive: true, force: true });
          } catch {
            // Never discard a valid CLI reply if a stray process briefly locks tmpDir (R25 #6)
          }
        }
      } finally {
        releaseAuthLock();
      }
    }
  }
}

export function resolveModelBackendMode(
  explicitMode: string | undefined,
  env: NodeJS.ProcessEnv = process.env
): ModelBackendMode {
  // Treat empty FREEFALL_BACKEND="" as unset ("auto") instead of throwing (R22 #18)
  const envVal = typeof env.FREEFALL_BACKEND === "string" ? env.FREEFALL_BACKEND.trim() : "";
  const raw = explicitMode ?? (envVal || "auto");
  if (raw === "auto" || raw === "api" || raw === "cli") {
    return raw;
  }
  throw new Error(`Invalid backend mode '${raw}'. Expected 'auto', 'api', or 'cli'.`);
}

function assertNoDroppedGateway(tier: ModelTier, spec: TierModelSpec, mode: ModelBackendMode): void {
  // Refuse to silently send desktop data to cloud endpoints (CLI or vendor HTTP API) whenever a
  // configured Freefall gateway URL was dropped — even when an API key is also present (R23 #8, R24 #12)!
  if (!spec.baseUrl && spec.droppedBaseUrlEnv) {
    throw new Error(
      `Configured gateway env var '${spec.droppedBaseUrlEnv}' was dropped for the '${tier}' tier due to a provider mismatch or CLI override. ` +
        `Refusing to silently route to cloud endpoints in '${mode}' mode; set a per-tier base URL, unset '${spec.droppedBaseUrlEnv}', or pass '--backend cli' explicitly.`
    );
  }
}

export function assertValidBackendConfig(
  mode: ModelBackendMode,
  fastSpec: TierModelSpec,
  frontierSpec: TierModelSpec
): void {
  if (mode === "auto" || mode === "api") {
    assertNoDroppedGateway("fast", fastSpec, mode);
    assertNoDroppedGateway("frontier", frontierSpec, mode);
  }
}

export function describeEffectiveTierModel(
  spec: TierModelSpec,
  backendLabel: "simulated" | "cli" | "api" | "hybrid"
): string {
  const usesCli = backendLabel === "cli" || (backendLabel === "hybrid" && !spec.apiKey && !spec.baseUrl);
  if (usesCli && spec.provider === "openai" && spec.modelExplicit === false) {
    return "openai/codex-default";
  }
  return `${spec.provider}/${spec.model}`;
}

export function resolveEffectiveBackendLabel(
  mode: ModelBackendMode,
  fastSpec: TierModelSpec,
  frontierSpec: TierModelSpec
): "cli" | "api" | "hybrid" {
  assertValidBackendConfig(mode, fastSpec, frontierSpec);
  if (mode === "cli") return "cli";
  if (mode === "api") return "api";
  const fastUsesHttp = Boolean(fastSpec.apiKey || fastSpec.baseUrl);
  const frontierUsesHttp = Boolean(frontierSpec.apiKey || frontierSpec.baseUrl);
  if (fastUsesHttp && frontierUsesHttp) return "api";
  if (!fastUsesHttp && !frontierUsesHttp) return "cli";
  return "hybrid";
}

export function createModelBackend(
  mode: ModelBackendMode,
  cliOpts?: SubscriptionCliModelBackendOptions
): ModelBackend {
  if (mode === "cli") return new SubscriptionCliModelBackend(cliOpts);
  const http = new HttpModelBackend();
  if (mode === "api") {
    return {
      async complete(tier, spec, request, signal) {
        assertNoDroppedGateway(tier, spec, "api");
        return http.complete(tier, spec, request, signal);
      }
    };
  }
  const cli = new SubscriptionCliModelBackend(cliOpts);
  return {
    async complete(tier, spec, request, signal) {
      // Never silently route to cloud CLI OR cloud HTTP API when a Freefall gateway URL was dropped (R23 #8, R24 #12)
      assertNoDroppedGateway(tier, spec, "auto");
      // In `auto` mode, if `apiKey` OR `baseUrl` is configured, route via HTTP so custom local
      // gateways never silently send desktop traffic to a cloud CLI (R22 #14).
      return spec.apiKey || spec.baseUrl
        ? http.complete(tier, spec, request, signal)
        : cli.complete(tier, spec, request, signal);
    }
  };
}

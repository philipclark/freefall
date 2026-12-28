import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import {
  HttpModelBackend,
  type ModelBackend,
  type ModelTier,
  type ModelTurnRequest,
  type ModelTurnResponse,
  type RouterContentBlock,
  type RouterMessage,
  type RouterToolCall,
  type TierModelSpec
} from "./modelRouter.js";

export type ModelBackendMode = "auto" | "api" | "cli";

export interface SubscriptionCliModelBackendOptions {
  timeoutMs?: number;
  claudeBin?: string;
  codexBin?: string;
  /** When false (default), strips API keys/tokens from child CLI env so subscription login is used. */
  preserveApiKeysInEnv?: boolean;
  /** Keep a persistent bidirectional `claude -p --input-format stream-json --output-format stream-json` process alive across turns for ~99% prompt caching and zero respawn overhead. */
  persistentSession?: boolean;
  /** Context token threshold at which the persistent Claude session restarts cleanly from a fresh summary/state (default 120,000). */
  maxPersistentContextTokens?: number;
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

function collectImagesFromMessages(
  messages: RouterMessage[]
): Array<{ data: string; mimeType: string; width?: number; height?: number }> {
  const images: Array<{ data: string; mimeType: string; width?: number; height?: number }> = [];
  for (const m of messages) {
    for (const b of m.content) {
      if (b.type === "image" && b.data) {
        images.push({
          data: b.data,
          mimeType: b.mimeType || "image/jpeg",
          width: b.width,
          height: b.height
        });
      }
    }
  }
  return images;
}

function collectRequestImages(
  request: ModelTurnRequest
): Array<{ data: string; mimeType: string; width?: number; height?: number }> {
  return collectImagesFromMessages(request.messages);
}

function serializeMessagesForCli(messages: RouterMessage[], attachedImageCount: number): string {
  const transcript = messages.map((m) => ({
    role: m.role,
    ...(m.toolCallId ? { toolCallId: m.toolCallId } : {}),
    ...(m.toolName ? { toolName: m.toolName } : {}),
    ...(m.toolCalls ? { toolCalls: m.toolCalls } : {}),
    content: m.content.map((b: RouterContentBlock) =>
      b.type === "image"
        ? {
            type: "image",
            mimeType: b.mimeType || "image/jpeg",
            ...(b.width && b.height ? { width: b.width, height: b.height } : {}),
            attached: attachedImageCount > 0
          }
        : { type: "text", text: b.text ?? "" }
    )
  }));
  return JSON.stringify(transcript);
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
  sections.push(
    `Freefall Action Catalog (JSON data ONLY — these are NOT native CLI tools; do NOT invoke native tool_use):\n${JSON.stringify(toolCatalog)}`
  );
  sections.push(`Conversation History (JSON):\n${serializeMessagesForCli(request.messages, opts.attachedImageCount)}`);
  const shapeHint = opts.codexStrictArgs
    ? '{"text": string | null, "toolCalls": [{"name": string, "argumentsJson": string (JSON object)}]}'
    : '{"text": string | null, "toolCalls": [{"name": string, "arguments": object}]}';
  sections.push(
    [
      "IMPORTANT: No native CLI tools are enabled. Do NOT attempt native tool calls (they will fail).",
      `Respond ONLY with a single raw JSON object (no markdown fences, no text outside JSON) matching: ${shapeHint}.`,
      "Place concrete Freefall actions from the Action Catalog inside `toolCalls` (or `finish_task` once verified complete). Do not execute shell commands directly."
    ].join(" ")
  );
  return sections.join("\n\n");
}

function makeLocalToolCallId(): string {
  return `cli_call_${crypto.randomUUID().replace(/-/g, "").slice(0, 24)}`;
}

function parseStructuredTurnPayload(
  raw: unknown,
  mode: "claude" | "codex"
): { text?: string; toolCalls: RouterToolCall[] } {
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
    const firstBrace = trimmed.indexOf("{");
    const lastBrace = trimmed.lastIndexOf("}");
    if (firstBrace >= 0 && lastBrace > firstBrace) {
      try {
        return JSON.parse(trimmed.slice(firstBrace, lastBrace + 1));
      } catch {
        // Fall through to structured error
      }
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

async function acquireCodexAuthLock(
  sourceCodexHome: string,
  timeoutMs: number,
  signal?: AbortSignal
): Promise<() => void> {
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
        if (
          !shouldReclaim &&
          Date.now() - st.mtimeMs > effectiveStaleMs &&
          (!Number.isSafeInteger(holderPid) || !isProcessAlive(holderPid))
        ) {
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
  const tmpTarget = path.join(
    dir,
    `.${path.basename(targetPath)}.freefall.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`
  );
  fs.writeFileSync(tmpTarget, data, { mode: 0o600 });
  try {
    fs.chmodSync(tmpTarget, 0o600);
  } catch {
    // ignore
  }
  fs.renameSync(tmpTarget, targetPath);
}

function extractClaudeEnvelopeMetrics(envelope: Record<string, unknown>): {
  innerTurns?: number;
  usage?: {
    inputTokens: number;
    outputTokens: number;
    cacheReadInputTokens?: number;
    cacheCreationInputTokens?: number;
  };
} {
  const innerTurns = typeof envelope.num_turns === "number" ? envelope.num_turns : undefined;
  const usageObj = envelope.usage as
    | {
        input_tokens?: number;
        output_tokens?: number;
        cache_read_input_tokens?: number;
        cache_creation_input_tokens?: number;
      }
    | undefined;
  const cacheRead =
    typeof usageObj?.cache_read_input_tokens === "number" ? usageObj.cache_read_input_tokens : undefined;
  const cacheCreate =
    typeof usageObj?.cache_creation_input_tokens === "number" ? usageObj.cache_creation_input_tokens : undefined;
  const usage =
    usageObj && typeof usageObj.input_tokens === "number" && typeof usageObj.output_tokens === "number"
      ? {
          inputTokens: usageObj.input_tokens + (cacheRead ?? 0) + (cacheCreate ?? 0),
          outputTokens: usageObj.output_tokens,
          ...(cacheRead !== undefined ? { cacheReadInputTokens: cacheRead } : {}),
          ...(cacheCreate !== undefined ? { cacheCreationInputTokens: cacheCreate } : {})
        }
      : undefined;
  return { innerTurns, usage };
}

function buildStreamJsonContentBlocks(
  textPrompt: string,
  images: Array<{ data: string; mimeType: string; width?: number; height?: number }>
): unknown[] {
  const contentBlocks: unknown[] = [{ type: "text", text: textPrompt }];
  for (let idx = 0; idx < images.length; idx++) {
    const img = images[idx];
    if (img.width && img.height) {
      contentBlocks.push({
        type: "text",
        text: `Attached Screenshot #${idx + 1}: exact picture dimensions ${img.width}x${img.height} (top-left origin 0,0; pass maxWidth=${img.width} if clicking from this image).`
      });
    }
    contentBlocks.push({
      type: "image",
      source: { type: "base64", media_type: img.mimeType, data: img.data }
    });
  }
  return contentBlocks;
}

const PRUNED_IMAGE_PLACEHOLDER = "[earlier screenshot pruned to conserve context tokens]";

function messageFingerprint(msg: RouterMessage | undefined): string {
  if (!msg) return "";
  const hash = crypto.createHash("sha1");
  hash.update(msg.role);
  if (msg.toolCallId) hash.update(`:${msg.toolCallId}`);
  if (msg.toolName) hash.update(`:${msg.toolName}`);
  for (const b of msg.content) {
    // Treat an image block and its pruned placeholder identically so `pruneContextImages` never
    // invalidates the persistent Claude CLI session anchor and triggers a cold restart!
    if (b.type === "image" || (b.type === "text" && b.text === PRUNED_IMAGE_PLACEHOLDER)) {
      hash.update("|img_slot");
      continue;
    }
    hash.update(`|${b.type}:`);
    if (b.type === "text" && b.text) {
      hash.update(b.text.slice(0, 256));
      hash.update(`#${b.text.length}`);
    }
  }
  return hash.digest("hex");
}

interface PendingPersistentTurn {
  resolve: (envelope: Record<string, unknown>) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
  onAbort?: () => void;
  signal?: AbortSignal;
}

class PersistentClaudeSession {
  readonly model: string;
  readonly effort: string | undefined;
  readonly systemPrompt: string;
  readonly toolsHash: string;
  private readonly child: ChildProcessWithoutNullStreams;
  private readonly tmpDir: string;
  private readonly timeoutMs: number;
  private lineBuffer = "";
  private stderrTail = "";
  private pending: PendingPersistentTurn | null = null;
  private disposed = false;
  private exited = false;
  sentMessageCount = 0;
  lastSentFingerprint = "";
  lastContextTokens = 0;

  constructor(opts: {
    bin: string;
    model: string;
    effort?: string;
    systemPrompt: string;
    toolsHash: string;
    env: NodeJS.ProcessEnv;
    timeoutMs: number;
  }) {
    this.model = opts.model;
    this.effort = opts.effort;
    this.systemPrompt = opts.systemPrompt;
    this.toolsHash = opts.toolsHash;
    this.timeoutMs = opts.timeoutMs;
    this.tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "freefall-claude-sess-"));
    fs.chmodSync(this.tmpDir, 0o700);

    const persistentSysPrompt = [
      opts.systemPrompt,
      "CRITICAL OUTPUT CONTRACT: You have NO native CLI tools enabled. NEVER emit native tool_use calls.",
      'Every reply MUST be a single raw JSON object (no markdown fences, no commentary outside JSON) with exact shape: {"text": string | null, "toolCalls": [{"name": string, "arguments": object}]}.',
      'Keep "text" null on routine action turns to maximize speed; use one short sentence in "text" only when recording key discovered state, changing plan, or reporting an error/side effect.',
      "Select actions strictly from the Freefall Action Catalog provided in the first user message."
    ].join("\n\n");

    const args = [
      "-p",
      "--model",
      opts.model,
      ...(opts.effort ? ["--effort", opts.effort] : []),
      "--safe-mode",
      "--strict-mcp-config",
      "--no-session-persistence",
      "--tools",
      "",
      "--permission-prompts",
      "none",
      "--system-prompt",
      persistentSysPrompt,
      "--input-format",
      "stream-json",
      "--output-format",
      "stream-json",
      "--verbose"
    ];

    this.child = spawn(opts.bin, args, {
      stdio: ["pipe", "pipe", "pipe"],
      cwd: this.tmpDir,
      env: opts.env,
      detached: process.platform !== "win32"
    });

    this.child.stdout.setEncoding("utf8");
    this.child.stdout.on("data", (chunk: string) => {
      this.lineBuffer += chunk;
      let nlIdx = this.lineBuffer.indexOf("\n");
      while (nlIdx !== -1) {
        const line = this.lineBuffer.slice(0, nlIdx).trim();
        this.lineBuffer = this.lineBuffer.slice(nlIdx + 1);
        if (line) {
          this.handleStdoutLine(line);
        }
        nlIdx = this.lineBuffer.indexOf("\n");
      }
    });

    this.child.stderr.setEncoding("utf8");
    this.child.stderr.on("data", (chunk: string) => {
      if (this.stderrTail.length < 4000) {
        this.stderrTail = (this.stderrTail + chunk).slice(-4000);
      }
    });

    this.child.stdin.on("error", () => {
      // Exit handler rejects any in-flight turn
    });

    this.child.on("error", (err) => {
      this.exited = true;
      this.rejectPending(new Error(`Persistent Claude CLI failed: ${err.message}`));
    });

    this.child.on("close", (code) => {
      this.exited = true;
      const detail = this.stderrTail.trim().slice(0, 300);
      this.rejectPending(
        new Error(`Persistent Claude CLI exited unexpectedly (code ${code ?? "null"})${detail ? `: ${detail}` : ""}`)
      );
      this.cleanupTmpDir();
    });
  }

  get isAlive(): boolean {
    return !this.disposed && !this.exited && !this.child.killed;
  }

  private handleStdoutLine(line: string): void {
    try {
      const ev = JSON.parse(line) as Record<string, unknown>;
      if (ev && typeof ev === "object" && ev.type === "result" && this.pending) {
        const p = this.pending;
        this.pending = null;
        clearTimeout(p.timer);
        if (p.onAbort && p.signal) {
          p.signal.removeEventListener("abort", p.onAbort);
        }
        p.resolve(ev);
      }
    } catch {
      // Ignore non-JSON stdout noise
    }
  }

  private rejectPending(err: Error): void {
    if (!this.pending) return;
    const p = this.pending;
    this.pending = null;
    clearTimeout(p.timer);
    if (p.onAbort && p.signal) {
      p.signal.removeEventListener("abort", p.onAbort);
    }
    p.reject(err);
  }

  sendUserTurn(contentBlocks: unknown[], signal?: AbortSignal): Promise<Record<string, unknown>> {
    if (!this.isAlive) {
      return Promise.reject(new Error("Persistent Claude CLI session is not alive."));
    }
    if (this.pending) {
      return Promise.reject(new Error("Persistent Claude CLI session already has an in-flight turn."));
    }
    if (signal?.aborted) {
      return Promise.reject(new Error("Operation was cancelled"));
    }

    return new Promise<Record<string, unknown>>((resolve, reject) => {
      const onAbort = () => {
        this.dispose();
        reject(new Error("Operation was cancelled"));
      };
      signal?.addEventListener("abort", onAbort, { once: true });
      const timer = setTimeout(() => {
        this.dispose();
        this.rejectPending(new Error(`Persistent Claude CLI turn timed out after ${this.timeoutMs} ms.`));
      }, this.timeoutMs);
      timer.unref();

      this.pending = { resolve, reject, timer, onAbort, signal };
      const line = `${JSON.stringify({ type: "user", message: { role: "user", content: contentBlocks } })}\n`;
      this.child.stdin.write(line, "utf8");
    });
  }

  private signalGroup(sig: NodeJS.Signals): void {
    if (process.platform !== "win32" && typeof this.child.pid === "number" && this.child.pid > 0) {
      try {
        process.kill(-this.child.pid, sig);
      } catch {
        // Already exited
      }
    }
    try {
      this.child.kill(sig);
    } catch {
      // Already exited
    }
  }

  private cleanupTmpDir(): void {
    try {
      fs.rmSync(this.tmpDir, { recursive: true, force: true });
    } catch {
      // ignore
    }
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.rejectPending(new Error("Persistent Claude CLI session closed."));
    try {
      this.child.stdin.end();
    } catch {
      // ignore
    }
    this.signalGroup("SIGTERM");
    const killTimer = setTimeout(() => {
      if (!this.exited) {
        this.signalGroup("SIGKILL");
      }
      this.cleanupTmpDir();
    }, 450);
    killTimer.unref();
  }
}

/**
 * Subscription-backed CLI model backend for Freefall's `TieredAgentRunner`:
 * - Uses local `claude` CLI in `--safe-mode --strict-mcp-config --tools ""` inside an empty isolated dir,
 *   forwarding screenshots natively via `--input-format stream-json --output-format stream-json --verbose` (R22 #2, #4).
 * - Keeps a persistent bidirectional `stream-json` Claude CLI process alive across turns by default so
 *   repeated steps skip CLI startup and achieve ~99% server-side prompt cache hits while `TieredAgentRunner`
 *   retains 100% control over safety gates, repeat-click breakers, InputGuard, and HUD events.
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
  private readonly persistentSessionEnabled: boolean;
  private readonly maxPersistentContextTokens: number;
  private activeClaudeSession: PersistentClaudeSession | null = null;

  constructor(opts: SubscriptionCliModelBackendOptions = {}) {
    this.timeoutMs =
      Number.isFinite(opts.timeoutMs) && (opts.timeoutMs as number) > 0 ? (opts.timeoutMs as number) : 120_000;
    this.claudeBin = opts.claudeBin || process.env.FREEFALL_CLAUDE_BIN || "claude";
    this.codexBin = opts.codexBin || process.env.FREEFALL_CODEX_BIN || "codex";
    this.preserveApiKeysInEnv = opts.preserveApiKeysInEnv === true;
    this.persistentSessionEnabled =
      opts.persistentSession ??
      (!opts.claudeBin && !process.env.FREEFALL_CLAUDE_BIN && process.env.FREEFALL_DISABLE_PERSISTENT_CLI !== "1");
    this.maxPersistentContextTokens =
      Number.isFinite(opts.maxPersistentContextTokens) && (opts.maxPersistentContextTokens as number) >= 16_000
        ? Math.floor(opts.maxPersistentContextTokens as number)
        : 120_000;
  }

  resetSession(_reason?: string): void {
    if (this.activeClaudeSession) {
      this.activeClaudeSession.dispose();
      this.activeClaudeSession = null;
    }
  }

  dispose(): void {
    this.resetSession("dispose");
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
      if (this.persistentSessionEnabled) {
        return this.callClaudeCliPersistent(spec, request, signal);
      }
      return this.callClaudeCli(spec, request, signal);
    }
    return this.callCodexCli(spec, request, signal);
  }

  private async callClaudeCliPersistent(
    spec: TierModelSpec,
    request: ModelTurnRequest,
    signal?: AbortSignal
  ): Promise<ModelTurnResponse> {
    const model = sanitizeModelArg(spec.model);
    const effort = spec.effort;
    const toolsJson = JSON.stringify(
      request.tools.map((t) => ({ name: t.name, description: t.description, inputSchema: t.inputSchema }))
    );
    const toolsHash = crypto.createHash("sha1").update(toolsJson).digest("hex");

    const getRestartReason = (sess: PersistentClaudeSession | null): string | null => {
      if (!sess) return "initial";
      if (!sess.isAlive) return "process_dead";
      if (sess.model !== model) return "model_changed";
      if (sess.effort !== effort) return "effort_changed";
      if (sess.systemPrompt !== request.systemPrompt) return "system_prompt_changed";
      if (sess.toolsHash !== toolsHash) return "tools_changed";
      if (sess.lastContextTokens >= this.maxPersistentContextTokens) return "context_limit";
      if (sess.sentMessageCount <= 0 || request.messages.length < sess.sentMessageCount) return "history_compacted";
      const anchorFp = messageFingerprint(request.messages[sess.sentMessageCount - 1]);
      if (anchorFp !== sess.lastSentFingerprint) return "anchor_mismatch";
      return null;
    };

    const runPersistentAttempt = async (allowRestartOnCrash: boolean): Promise<ModelTurnResponse> => {
      let sess = this.activeClaudeSession;
      let isFreshSession = false;
      const restartReason = getRestartReason(sess);
      if (restartReason !== null || !sess) {
        this.resetSession(restartReason ?? "fresh");
        sess = new PersistentClaudeSession({
          bin: this.claudeBin,
          model,
          effort,
          systemPrompt: request.systemPrompt,
          toolsHash,
          env: this.buildChildEnv(),
          timeoutMs: this.timeoutMs
        });
        this.activeClaudeSession = sess;
        isFreshSession = true;
      }

      let promptText: string;
      let turnImages: Array<{ data: string; mimeType: string; width?: number; height?: number }>;
      if (isFreshSession) {
        turnImages = collectRequestImages(request);
        promptText = [
          `Freefall Action Catalog (JSON data ONLY — NOT native CLI tools; do NOT invoke native tool_use):\n${toolsJson}`,
          `Conversation History (JSON):\n${serializeMessagesForCli(request.messages, turnImages.length)}`,
          'Respond ONLY with a single raw JSON object matching {"text": string | null, "toolCalls": [{"name": string, "arguments": object}]}.'
        ].join("\n\n");
      } else {
        const deltaAll = request.messages.slice(sess.sentMessageCount);
        const deltaForSession = deltaAll.filter((m) => m.role !== "assistant");
        const effectiveDelta = deltaForSession.length > 0 ? deltaForSession : deltaAll;
        turnImages = collectImagesFromMessages(effectiveDelta);
        promptText = [
          `New Tool Results / Updates (JSON):\n${serializeMessagesForCli(effectiveDelta, turnImages.length)}`,
          'Respond ONLY with a single raw JSON object matching {"text": string | null, "toolCalls": [{"name": string, "arguments": object}]}.'
        ].join("\n\n");
      }

      const contentBlocks = buildStreamJsonContentBlocks(promptText, turnImages);
      let envelope: Record<string, unknown>;
      try {
        envelope = await sess.sendUserTurn(contentBlocks, signal);
      } catch (err) {
        this.resetSession("turn_error");
        if (allowRestartOnCrash && !signal?.aborted) {
          return runPersistentAttempt(false);
        }
        throw err;
      }

      const subtype = typeof envelope.subtype === "string" ? envelope.subtype : "";
      if (envelope.is_error === true || subtype.startsWith("error")) {
        this.resetSession("cli_error");
        const errMsg =
          typeof envelope.result === "string" && envelope.result.trim()
            ? envelope.result
            : `Claude CLI error (${subtype || "unknown"}).`;
        throw new Error(`Claude CLI error: ${errMsg.slice(0, 300)}`);
      }

      let totalInnerTurns = typeof envelope.num_turns === "number" ? envelope.num_turns : 1;
      let metrics = extractClaudeEnvelopeMetrics(envelope);
      let parsed: { text?: string; toolCalls: RouterToolCall[] };
      try {
        const payloadRaw =
          envelope.structured_output !== undefined
            ? envelope.structured_output
            : typeof envelope.result === "string"
              ? parseJsonObjectFromText(envelope.result)
              : envelope;
        parsed = parseStructuredTurnPayload(payloadRaw, "claude");
      } catch {
        // One ultra-fast in-session JSON repair turn (cached prefix -> ~0.8s)
        const repairEnvelope = await sess.sendUserTurn(
          [
            {
              type: "text",
              text: 'Your previous reply was not valid JSON. Reply now with ONLY a single raw JSON object (no markdown fences, no extra prose) matching {"text": string | null, "toolCalls": [{"name": string, "arguments": object}]}.'
            }
          ],
          signal
        );
        const repairMetrics = extractClaudeEnvelopeMetrics(repairEnvelope);
        totalInnerTurns += repairMetrics.innerTurns ?? 1;
        if (repairMetrics.usage) metrics = repairMetrics;
        const repairRaw =
          repairEnvelope.structured_output !== undefined
            ? repairEnvelope.structured_output
            : typeof repairEnvelope.result === "string"
              ? parseJsonObjectFromText(repairEnvelope.result)
              : repairEnvelope;
        parsed = parseStructuredTurnPayload(repairRaw, "claude");
      }

      sess.sentMessageCount = request.messages.length;
      sess.lastSentFingerprint = messageFingerprint(request.messages[request.messages.length - 1]);
      if (metrics.usage) {
        sess.lastContextTokens = metrics.usage.inputTokens;
      }

      return {
        text: parsed.text,
        toolCalls: parsed.toolCalls,
        stopReason: parsed.toolCalls.length > 0 ? "tool_use" : "end_turn",
        rawStopReason: subtype || "cli_persistent_success",
        innerTurns: totalInnerTurns,
        ...(restartReason ? { sessionRestartReason: restartReason } : {}),
        usage: metrics.usage
      };
    };

    return runPersistentAttempt(true);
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
        ...(spec.effort ? ["--effort", spec.effort] : []),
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
        const contentBlocks = buildStreamJsonContentBlocks(prompt, images);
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
        const errMsg =
          typeof envelope.result === "string" && envelope.result.trim()
            ? envelope.result
            : `Claude CLI error (${subtype || "unknown"}).`;
        throw new Error(`Claude CLI error: ${errMsg.slice(0, 300)}`);
      }

      const payloadRaw =
        envelope.structured_output !== undefined
          ? envelope.structured_output
          : typeof envelope.result === "string"
            ? parseJsonObjectFromText(envelope.result)
            : envelope;

      const { text, toolCalls } = parseStructuredTurnPayload(payloadRaw, "claude");
      const { innerTurns, usage } = extractClaudeEnvelopeMetrics(envelope);

      return {
        text,
        toolCalls,
        stopReason: toolCalls.length > 0 ? "tool_use" : "end_turn",
        rawStopReason: subtype || "cli_success",
        ...(innerTurns !== undefined ? { innerTurns } : {}),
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
    const sourceCodexHome = process.env.CODEX_HOME?.trim()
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
          if (
            ev.type === "turn.completed" &&
            ev.usage &&
            typeof ev.usage.input_tokens === "number" &&
            typeof ev.usage.output_tokens === "number"
          ) {
            usage = { inputTokens: ev.usage.input_tokens, outputTokens: ev.usage.output_tokens };
          }
          if (
            !rawPayloadText &&
            ev.type === "item.completed" &&
            ev.item?.type === "agent_message" &&
            typeof ev.item.text === "string"
          ) {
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

export function createModelBackend(mode: ModelBackendMode, cliOpts?: SubscriptionCliModelBackendOptions): ModelBackend {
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
    },
    resetSession(reason?: string) {
      cli.resetSession(reason);
    },
    dispose() {
      cli.dispose();
    }
  };
}

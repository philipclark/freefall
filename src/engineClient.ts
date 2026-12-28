import net from "node:net";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const MAX_RESPONSE_BUFFER_BYTES = 64 * 1024 * 1024; // 64 MiB
const MAX_ENGINE_REQUEST_BYTES = 4 * 1024 * 1024; // Matches Swift RPCServer maxLineBytes (4 MiB)
const strictUtf8Decoder = new TextDecoder("utf-8", { fatal: true });
const CANONICAL_SAFE_INT_LEXEME = /^-?(?:0|[1-9][0-9]*)$/;

export const MIN_SCRIPT_TIMEOUT_MS = 1_000;
export const MAX_SCRIPT_TIMEOUT_MS = 600_000;
export const DEFAULT_TEXT_EVENT_MS = 8;
export const DEFAULT_PRESS_MS = 35;
export const DEFAULT_CURSOR_SPEED_MS = 180;

export function cursorSpeedDurationMs(speed?: string): number {
  switch (speed) {
    case "deliberate":
      return 450;
    case "fast":
      return 50;
    default:
      return 180;
  }
}

export function computeInputTypeTimeoutMs(
  text: string,
  textEventMs = DEFAULT_TEXT_EVENT_MS,
  explicitTimeoutMs?: number,
  baseTimeoutMs = 30_000,
  pressMs = DEFAULT_PRESS_MS
): number {
  if (explicitTimeoutMs !== undefined) {
    if (
      !Number.isSafeInteger(explicitTimeoutMs) ||
      explicitTimeoutMs < MIN_SCRIPT_TIMEOUT_MS ||
      explicitTimeoutMs > MAX_SCRIPT_TIMEOUT_MS
    ) {
      throw new Error(`timeoutMs must be an integer between ${MIN_SCRIPT_TIMEOUT_MS} and ${MAX_SCRIPT_TIMEOUT_MS}.`);
    }
    return explicitTimeoutMs;
  }
  const perScalarMs = Math.max(DEFAULT_TEXT_EVENT_MS, textEventMs) + 6;
  const perControlKeyMs = Math.max(5, pressMs) + Math.max(DEFAULT_TEXT_EVENT_MS, textEventMs) + 15;
  let estimatedMs = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    // Count surrogate pairs as a single Unicode scalar (matching Swift `text.unicodeScalars`)
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const low = text.charCodeAt(i + 1);
      if (low >= 0xdc00 && low <= 0xdfff) {
        i += 1;
      }
      estimatedMs += perScalarMs;
      continue;
    }
    if (code === 0x0d) {
      // Coalesce CRLF (`\r\n`) into one Return press (matching `DesktopInputEngine.typeText`, R19 #6)
      if (i + 1 < text.length && text.charCodeAt(i + 1) === 0x0a) {
        i += 1;
      }
      estimatedMs += perControlKeyMs;
    } else if (code === 0x0a || code === 0x09) {
      estimatedMs += perControlKeyMs;
    } else {
      estimatedMs += perScalarMs;
    }
  }
  return Math.min(MAX_SCRIPT_TIMEOUT_MS, Math.max(baseTimeoutMs, Math.ceil(estimatedMs * 1.25) + baseTimeoutMs));
}

export function computeInputDragTimeoutMs(
  waypointCount: number,
  explicitTimeoutMs?: number,
  baseTimeoutMs = 30_000
): number {
  if (explicitTimeoutMs !== undefined) {
    if (
      !Number.isSafeInteger(explicitTimeoutMs) ||
      explicitTimeoutMs < MIN_SCRIPT_TIMEOUT_MS ||
      explicitTimeoutMs > MAX_SCRIPT_TIMEOUT_MS
    ) {
      throw new Error(`timeoutMs must be an integer between ${MIN_SCRIPT_TIMEOUT_MS} and ${MAX_SCRIPT_TIMEOUT_MS}.`);
    }
    return explicitTimeoutMs;
  }
  const segments = Math.max(1, waypointCount + 1);
  return Math.min(MAX_SCRIPT_TIMEOUT_MS, Math.max(baseTimeoutMs, segments * 300 + baseTimeoutMs));
}

export function isExactSafeIntegerLexeme(source: string | undefined, value: number): boolean {
  if (!Number.isSafeInteger(value)) return false;
  if (typeof source !== "string") return true;
  if (source === "-0") return false;
  if (!CANONICAL_SAFE_INT_LEXEME.test(source)) return false;
  return String(value) === source;
}

export const DSL_NEWLINE_REGEX = /\r\n|[\n\r\v\f\u0085\u2028\u2029]/;

const CLICK_ALIAS_VERBS = new Set([
  "click",
  "left_click",
  "right_click",
  "double_click",
  "triple_click",
  "middle_click"
]);

/**
 * Canonicalizes intuitive Skydive DSL aliases into exact engine syntax BEFORE risk inspection,
 * repeat-click tracking, and execution (so safety gates always inspect the exact script that runs):
 * - `wait <ms>` -> `sleep <ms>`
 * - `type <raw>` -> `text <raw>` (preserving raw quotes verbatim)
 * - `<clickVerb> x, y` -> `<clickVerb> x,y`
 * - `<clickVerb> x y` -> `<clickVerb> x,y` ONLY when at least one coordinate is >= 10 (leaving small
 *   click counts like `click 300,400 2` and `click 2 3` untouched).
 */
export function canonicalizeSkydiveScript(script: string): string {
  const lines = script.split(DSL_NEWLINE_REGEX);
  const out: string[] = [];
  for (const raw of lines) {
    const trimmed = raw.trim();
    if (!trimmed || trimmed.startsWith("#") || trimmed.startsWith("//")) {
      out.push(raw);
      continue;
    }
    // 1. Raw `type <rest>` -> `text <rest>` (preserving odd quotes verbatim, matching Swift `text`)
    const typeMatch = /^type(?:([ \t]+)([\s\S]*))?$/i.exec(trimmed);
    if (typeMatch) {
      out.push(typeMatch[1] ? `text${typeMatch[1]}${typeMatch[2] ?? ""}` : "text");
      continue;
    }
    // 2. `wait` -> `sleep`
    const waitMatch = /^wait(?:([ \t]+)([\s\S]*))?$/i.exec(trimmed);
    if (waitMatch) {
      out.push(waitMatch[1] ? `sleep${waitMatch[1]}${waitMatch[2] ?? ""}` : "sleep");
      continue;
    }
    // 3. Click coordinate spacing fixes (`click 270, 300` and `click 270 300`)
    const spacedCommaClick = /^([a-z_]+)[ \t]+(-?\d+(?:\.\d+)?),[ \t]+(-?\d+(?:\.\d+)?)([\s\S]*)$/i.exec(trimmed);
    if (spacedCommaClick && CLICK_ALIAS_VERBS.has(spacedCommaClick[1].toLowerCase())) {
      out.push(`${spacedCommaClick[1]} ${spacedCommaClick[2]},${spacedCommaClick[3]}${spacedCommaClick[4]}`);
      continue;
    }
    const twoNumClick = /^([a-z_]+)[ \t]+(-?\d+(?:\.\d+)?)[ \t]+(-?\d+(?:\.\d+)?)([ \t]+[\s\S]*)?$/i.exec(trimmed);
    if (twoNumClick && CLICK_ALIAS_VERBS.has(twoNumClick[1].toLowerCase())) {
      const n1 = Number(twoNumClick[2]);
      const n2 = Number(twoNumClick[3]);
      if (Number.isFinite(n1) && Number.isFinite(n2) && (Math.abs(n1) >= 10 || Math.abs(n2) >= 10)) {
        out.push(`${twoNumClick[1]} ${twoNumClick[2]},${twoNumClick[3]}${twoNumClick[4] ?? ""}`);
        continue;
      }
    }
    out.push(raw);
  }
  return out.join("\n");
}

export function tokenizeScriptLine(line: string): string[] | null {
  const tokens: string[] = [];
  let cur = "";
  let hasToken = false;
  let inQuotes = false;
  let escaped = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (escaped) {
      cur += ch;
      escaped = false;
      hasToken = true;
    } else if (ch === "\\" && inQuotes) {
      escaped = true;
    } else if (ch === '"') {
      inQuotes = !inQuotes;
      hasToken = true;
    } else if ((ch === " " || ch === "\t") && !inQuotes) {
      if (hasToken) {
        tokens.push(cur);
        cur = "";
        hasToken = false;
      }
    } else {
      cur += ch;
      hasToken = true;
    }
  }
  if (inQuotes || escaped) return null;
  if (hasToken) tokens.push(cur);
  return tokens;
}

function isDslPointToken(token: string): boolean {
  const parts = token.split(",");
  if (parts.length !== 2) return false;
  const a = parts[0].trim();
  const b = parts[1].trim();
  if (!a || !b) return false;
  const x = Number(a);
  const y = Number(b);
  return Number.isFinite(x) && Number.isFinite(y);
}

/**
 * Computes a script-appropriate RPC timeout matching `SkydiveCommandParser`'s exact wait/sleep/confirm
 * syntax — including compact `sleep60000`, quoted tokens `sleep "60000"`, signed positive integers
 * `sleep +60000`, and bare `sleep`/`wait` (implicit 250 ms default) (#16, #18).
 */
export function computeScriptTimeoutMs(
  script: string,
  explicitTimeoutMs?: number,
  baseTimeoutMs = 30_000,
  textEventMs = DEFAULT_TEXT_EVENT_MS,
  pressMs = DEFAULT_PRESS_MS,
  defaultMoveMs = DEFAULT_CURSOR_SPEED_MS
): number {
  if (explicitTimeoutMs !== undefined) {
    if (
      !Number.isSafeInteger(explicitTimeoutMs) ||
      explicitTimeoutMs < MIN_SCRIPT_TIMEOUT_MS ||
      explicitTimeoutMs > MAX_SCRIPT_TIMEOUT_MS
    ) {
      throw new Error(`timeoutMs must be an integer between ${MIN_SCRIPT_TIMEOUT_MS} and ${MAX_SCRIPT_TIMEOUT_MS}.`);
    }
    return explicitTimeoutMs;
  }
  let waitTotalMs = 0;
  const perScalarMs = Math.max(DEFAULT_TEXT_EVENT_MS, textEventMs) + 6;
  const perControlKeyMs = Math.max(5, pressMs) + Math.max(DEFAULT_TEXT_EVENT_MS, textEventMs) + 15;
  const effPressMs = Math.max(5, pressMs);
  const effMoveMs = Math.max(50, defaultMoveMs);
  const lines = script.split(DSL_NEWLINE_REGEX);
  for (const raw of lines) {
    const leadingTrimmed = raw.replace(/^[ \t]+/, "");
    const trimmed = leadingTrimmed.trim();
    if (!trimmed || trimmed.startsWith("#") || trimmed.startsWith("//")) continue;
    // Handle raw `text` lines BEFORE quote tokenization (matching `SkydiveCommandParser.parseLine`),
    // so unbalanced quotes in `text` payloads still receive full typing timeout (R17 #2)!
    if (leadingTrimmed === "text" || leadingTrimmed.startsWith("text ") || leadingTrimmed.startsWith("text\t")) {
      const rest = leadingTrimmed.length > 5 ? leadingTrimmed.slice(5) : "";
      for (let i = 0; i < rest.length; i++) {
        const ch = rest[i];
        if (ch === "\\" && i + 1 < rest.length) {
          const next = rest[i + 1];
          if (next === "n" || next === "r" || next === "t") {
            waitTotalMs += perControlKeyMs;
            i += 1;
            continue;
          }
        }
        if (ch === "\n" || ch === "\r" || ch === "\t") {
          waitTotalMs += perControlKeyMs;
        } else {
          waitTotalMs += perScalarMs;
        }
      }
      continue;
    }
    const tokens = tokenizeScriptLine(trimmed);
    if (!tokens || tokens.length === 0) continue;
    const verb = tokens[0].toLowerCase();
    if (verb === "sleep" || verb === "wait") {
      if (tokens.length === 1) {
        waitTotalMs += 250; // Bare `sleep` / `wait` defaults to 250ms in SkydiveCommandParser
      } else if (/^\+?\d+$/.test(tokens[1])) {
        const ms = Number.parseInt(tokens[1], 10);
        if (Number.isFinite(ms) && ms > 0) waitTotalMs += Math.min(60_000, ms);
      }
    } else if (/^(?:sleep|wait)(\+?\d+)$/.test(verb)) {
      const m = /^(?:sleep|wait)(\+?\d+)$/.exec(verb);
      if (m) {
        const ms = Number.parseInt(m[1], 10);
        if (Number.isFinite(ms) && ms > 0) waitTotalMs += Math.min(60_000, ms);
      }
    } else if (verb === "confirm" && tokens.length >= 2 && tokens[1].toLowerCase() !== "cancel") {
      if (/^\+?\d+$/.test(tokens[1])) {
        const ms = Number.parseInt(tokens[1], 10);
        if (Number.isFinite(ms) && ms > 0) waitTotalMs += Math.min(60_000, ms);
      }
    } else if (verb === "type") {
      const rest = trimmed.slice(tokens[0].length).trim();
      for (let i = 0; i < rest.length; i++) {
        const ch = rest[i];
        if (ch === "\\" && i + 1 < rest.length) {
          const next = rest[i + 1];
          if (next === "n" || next === "r" || next === "t") {
            waitTotalMs += perControlKeyMs;
            i += 1;
            continue;
          }
        }
        if (ch === "\n" || ch === "\r" || ch === "\t") {
          waitTotalMs += perControlKeyMs;
        } else {
          waitTotalMs += perScalarMs;
        }
      }
    } else if (verb === "move" || (verb.startsWith("move") && verb.length > 4 && isDslPointToken(verb.slice(4)))) {
      const lowerLine = trimmed.toLowerCase();
      if (lowerLine.includes("deliberate")) {
        waitTotalMs += 480;
      } else if (lowerLine.includes("fast")) {
        waitTotalMs += 80;
      } else if (lowerLine.includes("balanced")) {
        waitTotalMs += 210;
      } else {
        waitTotalMs += effMoveMs + 30;
      }
    } else if (
      verb === "click" ||
      verb === "left_click" ||
      verb === "right_click" ||
      verb === "middle_click" ||
      verb === "double_click" ||
      verb === "triple_click"
    ) {
      // Match `SkydiveCommandParser.parseClick`: numeric click count `1|2|3`, words `double`/`triple`, and general finite point tokens (R17 #9, R18 #3)
      let clickCount = verb === "triple_click" ? 3 : verb === "double_click" ? 2 : 1;
      let hasCoords = false;
      for (const arg of tokens.slice(1)) {
        const low = arg.toLowerCase();
        if (low === "double") {
          clickCount = 2;
        } else if (low === "triple") {
          clickCount = 3;
        } else if (/^\+?0*[123]$/.test(low)) {
          clickCount = Number.parseInt(low, 10);
        } else if (isDslPointToken(arg)) {
          hasCoords = true;
        }
      }
      waitTotalMs += (hasCoords ? effMoveMs + 30 : 0) + clickCount * (effPressMs + 45);
    } else if (verb === "press" || verb === "key" || verb === "hotkey") {
      waitTotalMs += effPressMs + 25;
    } else if (verb === "drag") {
      const segments = Math.max(1, tokens.length - 1);
      waitTotalMs += segments * 300 + 120;
    }
  }
  return Math.min(MAX_SCRIPT_TIMEOUT_MS, Math.max(baseTimeoutMs, Math.ceil(waitTotalMs * 1.25) + baseTimeoutMs));
}

export interface EngineClientOptions {
  socketPath?: string;
  engineBinaryPath?: string;
  autoStart?: boolean;
  startupTimeoutMs?: number;
  requestTimeoutMs?: number;
}

export interface EngineCallOptions {
  timeoutMs?: number;
  signal?: AbortSignal;
}

interface PendingCall {
  resolve: (value: unknown) => void;
  reject: (reason: Error) => void;
  timer: NodeJS.Timeout;
  opId?: string;
  cleanup?: () => void;
}

export function defaultSocketPath(): string {
  return process.env.FREEFALL_SOCKET || path.join(os.homedir(), ".freefall", "engine.sock");
}

export function resolveAppBundlePath(): string | null {
  const repoRoot = path.resolve(__dirname, "..");
  const appDir = path.join(repoRoot, "Freefall.app");
  const exePath = path.join(appDir, "Contents", "MacOS", "Freefall");
  if (fs.existsSync(exePath)) {
    return appDir;
  }
  return null;
}

export function resolveEngineBinary(override?: string): string {
  if (override && fs.existsSync(override)) return override;
  if (process.env.FREEFALL_ENGINE_BIN && fs.existsSync(process.env.FREEFALL_ENGINE_BIN)) {
    return process.env.FREEFALL_ENGINE_BIN;
  }
  const repoRoot = path.resolve(__dirname, "..");
  const candidates = [
    path.join(repoRoot, "swift", "FreefallEngine", ".build", "release", "freefall-engine"),
    path.join(repoRoot, "swift", "FreefallEngine", ".build", "arm64-apple-macosx", "release", "freefall-engine"),
    path.join(repoRoot, "swift", "FreefallEngine", ".build", "debug", "freefall-engine")
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  throw new Error(
    `freefall-engine binary not found. Run 'npm run build:swift' first. Checked:\n${candidates.join("\n")}`
  );
}

/**
 * Isolated per-socket connection state with:
 * - Strict per-frame & residual byte limits
 * - Local per-connection live `operationId` reservation (rejects duplicate live operation IDs BEFORE
 *   writing to the wire so aborting a duplicate can NEVER cancel the original operation!) (#2)
 * - Wire-request-bound cancellation (`requestId: id`) with reservation retained until settlement
 */
class SocketConnection {
  readonly socket: net.Socket;
  private chunks: Buffer[] = [];
  private bufferedBytes = 0;
  private pending = new Map<number, PendingCall>();
  private activeOperationIds = new Set<string>();
  private closed = false;
  private onClosedCallback: () => void;

  constructor(socket: net.Socket, onClosed: () => void) {
    this.socket = socket;
    this.onClosedCallback = onClosed;

    socket.on("data", (chunk: Buffer) => {
      if (this.closed) return;
      let start = 0;
      while (start < chunk.length) {
        const nlIdx = chunk.indexOf(0x0a, start);
        if (nlIdx === -1) {
          const rem = start === 0 ? chunk : chunk.subarray(start);
          this.bufferedBytes += rem.length;
          if (this.bufferedBytes > MAX_RESPONSE_BUFFER_BYTES) {
            this.failAndClose(new Error("Engine partial response exceeded maximum byte limit."));
            return;
          }
          this.chunks.push(rem);
          return;
        }

        const piece = chunk.subarray(start, nlIdx);
        const lineBytes = this.bufferedBytes + piece.length;
        if (lineBytes > MAX_RESPONSE_BUFFER_BYTES) {
          this.failAndClose(new Error("Engine response frame exceeded maximum byte limit."));
          return;
        }
        const lineBuf = this.chunks.length === 0 ? piece : Buffer.concat([...this.chunks, piece], lineBytes);
        this.chunks = [];
        this.bufferedBytes = 0;
        start = nlIdx + 1;

        if (lineBuf.length === 0) continue;
        let rawLine: string;
        try {
          rawLine = strictUtf8Decoder.decode(lineBuf);
        } catch {
          this.failAndClose(new Error("Malformed UTF-8 frame received from freefall-engine"));
          return;
        }
        const line = rawLine.trim();
        if (!line) continue;
        this.handleLine(line);
        if (this.closed) return;
      }
    });

    socket.on("close", () => {
      this.failAndClose(new Error("Connection to freefall-engine closed"));
    });

    socket.on("error", (err: Error) => {
      this.failAndClose(err);
    });
  }

  get isOpen(): boolean {
    return !this.closed && !this.socket.destroyed;
  }

  hasActiveOperationId(opId: string): boolean {
    return this.activeOperationIds.has(opId);
  }

  send<T>(
    id: number,
    method: string,
    params: Record<string, unknown>,
    timeoutMs: number,
    opId?: string,
    onCancelRequest?: (requestId: number) => Promise<void>,
    signal?: AbortSignal
  ): Promise<T> {
    if (!this.isOpen) {
      return Promise.reject(new Error("SocketConnection is closed"));
    }
    if (signal?.aborted) {
      return Promise.reject(new Error("Operation was cancelled"));
    }
    // Serialize BEFORE committing any reservation or pending state so synchronous errors
    // (BigInt, circular objects) or reentrant `toJSON()` side effects NEVER leak reservations,
    // transmit an already-aborted request, or spoof another operation's live token (#9, #13)!
    let payload: string;
    try {
      payload = JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n";
    } catch (err) {
      return Promise.reject(err instanceof Error ? err : new Error(String(err)));
    }

    // Re-check connection state & AbortSignal AFTER serialization in case a `toJSON()` hook aborted or closed (#9)
    if (!this.isOpen) {
      return Promise.reject(new Error("SocketConnection is closed"));
    }
    if (signal?.aborted) {
      return Promise.reject(new Error("Operation was cancelled"));
    }

    // Enforce native RPCServer maxLineBytes (4 MiB) locally BEFORE reserving or transmitting so an
    // oversized request rejects only its caller instead of terminating the shared multiplexed socket (#14)
    const frameBodyBytes = Buffer.byteLength(payload, "utf8") - 1;
    if (frameBodyBytes > MAX_ENGINE_REQUEST_BYTES) {
      return Promise.reject(
        new Error(
          `RPC '${method}' request frame (${frameBodyBytes} bytes) exceeds native engine limit (${MAX_ENGINE_REQUEST_BYTES} bytes).`
        )
      );
    }

    // Verify frozen wire operationId matches the reserved token (prevents `toJSON()` token substitution!) (#9)
    let reservedOpId: string | undefined = opId;
    if (opId !== undefined) {
      let wireOpId: unknown;
      try {
        wireOpId = (JSON.parse(payload) as { params?: { operationId?: unknown } }).params?.operationId;
      } catch {
        return Promise.reject(new Error("Failed to verify serialized wire frame."));
      }
      if (typeof wireOpId !== "string" || wireOpId.length === 0 || wireOpId !== opId) {
        return Promise.reject(
          new Error("Inconsistent serialized operationId (parameter serialization altered operationId).")
        );
      }
      if (this.activeOperationIds.has(wireOpId)) {
        return Promise.reject(
          new Error(`Duplicate live operation token '${wireOpId}' is already in flight on this connection.`)
        );
      }
      this.activeOperationIds.add(wireOpId);
      reservedOpId = wireOpId;
    }

    return new Promise<T>((resolve, reject) => {
      const releaseOpReservation = () => {
        if (reservedOpId !== undefined) {
          this.activeOperationIds.delete(reservedOpId);
        }
      };

      const cleanupAbort = signal
        ? () => {
            signal.removeEventListener("abort", handleAbort);
          }
        : undefined;

      const cancelAndRelease = () => {
        if (onCancelRequest && this.isOpen) {
          // Retain opId reservation until cancellation settles so reuse cannot race the cancel!
          onCancelRequest(id)
            .catch(() => {})
            .finally(() => releaseOpReservation());
        } else {
          releaseOpReservation();
        }
      };

      const handleAbort = () => {
        const entry = this.pending.get(id);
        if (!entry) return;
        clearTimeout(entry.timer);
        this.pending.delete(id);
        cleanupAbort?.();
        cancelAndRelease();
        reject(new Error("Operation was cancelled"));
      };

      const timer = setTimeout(() => {
        this.pending.delete(id);
        cleanupAbort?.();
        cancelAndRelease();
        reject(new Error(`RPC '${method}' timed out after ${timeoutMs} ms`));
      }, timeoutMs);
      timer.unref?.();

      if (signal) {
        signal.addEventListener("abort", handleAbort, { once: true });
      }

      this.pending.set(id, {
        resolve: (v) => resolve(v as T),
        reject,
        timer,
        opId,
        cleanup: cleanupAbort
      });

      this.socket.write(payload, (err) => {
        if (err) {
          const entry = this.pending.get(id);
          if (entry) {
            clearTimeout(entry.timer);
            entry.cleanup?.();
            this.pending.delete(id);
            releaseOpReservation();
          }
          reject(err);
        }
      });
    });
  }

  close(): void {
    this.failAndClose(new Error("EngineClient closed"));
  }

  private handleLine(line: string): void {
    const numSources = new WeakMap<object, Map<string, string>>();
    let raw: unknown;
    try {
      raw = JSON.parse(line, function (this: unknown, key: string, value: unknown, context?: { source?: string }) {
        if (
          typeof value === "number" &&
          (key === "id" || key === "code") &&
          context &&
          typeof context.source === "string" &&
          this !== null &&
          typeof this === "object"
        ) {
          let map = numSources.get(this as object);
          if (!map) {
            map = new Map<string, string>();
            numSources.set(this as object, map);
          }
          map.set(key, context.source);
        }
        return value;
      });
    } catch {
      this.failAndClose(new Error("Malformed JSON frame received from freefall-engine"));
      return;
    }
    if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
      this.failAndClose(new Error("Malformed JSON-RPC response (expected object) received from freefall-engine"));
      return;
    }
    const msg = raw as Record<string, unknown>;
    if (msg.jsonrpc !== "2.0") {
      this.failAndClose(
        new Error("Malformed JSON-RPC response (invalid jsonrpc version) received from freefall-engine")
      );
      return;
    }
    const hasId = Object.hasOwn(msg, "id");
    const id = msg.id;
    const idLexeme = numSources.get(msg)?.get("id");
    const validId =
      hasId &&
      (id === null || typeof id === "string" || (typeof id === "number" && isExactSafeIntegerLexeme(idLexeme, id)));
    if (!validId) {
      this.failAndClose(new Error("Malformed JSON-RPC response (invalid id) received from freefall-engine"));
      return;
    }

    const hasResult = Object.hasOwn(msg, "result");
    const hasError = Object.hasOwn(msg, "error");
    if (hasResult === hasError) {
      this.failAndClose(
        new Error(
          "Malformed JSON-RPC response (must contain exclusively result or error) received from freefall-engine"
        )
      );
      return;
    }

    let parsedError: { code: number; message: string } | null = null;
    if (hasError) {
      const errObj = msg.error;
      const errCode =
        errObj !== null && typeof errObj === "object" && !Array.isArray(errObj)
          ? (errObj as Record<string, unknown>).code
          : undefined;
      const errCodeLexeme =
        errObj !== null && typeof errObj === "object" ? numSources.get(errObj as object)?.get("code") : undefined;
      if (
        errObj === null ||
        typeof errObj !== "object" ||
        Array.isArray(errObj) ||
        typeof errCode !== "number" ||
        !isExactSafeIntegerLexeme(errCodeLexeme, errCode) ||
        typeof (errObj as Record<string, unknown>).message !== "string"
      ) {
        this.failAndClose(new Error("Malformed JSON-RPC error object received from freefall-engine"));
        return;
      }
      parsedError = {
        code: errCode,
        message: (errObj as Record<string, unknown>).message as string
      };
    }

    if (typeof id !== "number") {
      if (parsedError) {
        this.failAndClose(new Error(`freefall-engine protocol error (${parsedError.code}): ${parsedError.message}`));
      }
      return;
    }
    const entry = this.pending.get(id);
    if (!entry) return;
    clearTimeout(entry.timer);
    entry.cleanup?.();
    this.pending.delete(id);
    if (entry.opId !== undefined) {
      this.activeOperationIds.delete(entry.opId);
    }
    if (parsedError) {
      const rpcErr = new Error(`freefall-engine error (${parsedError.code}): ${parsedError.message}`) as Error & {
        rpcCode?: number;
      };
      rpcErr.rpcCode = parsedError.code;
      entry.reject(rpcErr);
    } else {
      entry.resolve(msg.result);
    }
  }

  private failAndClose(err: Error): void {
    if (this.closed) return;
    this.closed = true;
    this.chunks = [];
    this.bufferedBytes = 0;
    this.activeOperationIds.clear();
    const entries = Array.from(this.pending.values());
    this.pending.clear();
    for (const p of entries) {
      clearTimeout(p.timer);
      p.cleanup?.();
      p.reject(err);
    }
    if (!this.socket.destroyed) {
      this.socket.destroy();
    }
    this.onClosedCallback();
  }
}

/**
 * Persistent multiplexed Unix-socket JSON-RPC 2.0 client for `freefall-engine`.
 * - Relies on `freefall-engine`'s OS-backed kernel `flock` for race-free single-daemon startup
 * - Propagates `AbortSignal` across BOTH connection establishment AND in-flight execution
 * - Reserves live `operationId`s per connection and binds timeout/abort cancellation to the exact
 *   wire `requestId` so aborting a duplicate can NEVER cancel the original operation (#2)
 */
export class EngineClient {
  readonly socketPath: string;
  readonly engineBinaryPath?: string;
  readonly autoStart: boolean;
  readonly startupTimeoutMs: number;
  readonly requestTimeoutMs: number;

  private nextId = 1;
  private conn: SocketConnection | null = null;
  private connectPromise: Promise<SocketConnection> | null = null;
  // Explicit FIFO send queue preserving strict submission order across cold connect, reentrant getters,
  // and mid-queue aborts without breaking predecessor->successor ordering, plus local unsent operationId registry (#2, #3, #8).
  private sendQueue: Array<{
    method: string;
    params: Record<string, unknown>;
    timeoutMs: number;
    hasExplicitTimeout: boolean;
    opId?: string;
    injectOpId: boolean;
    signal?: AbortSignal;
    preparing: boolean;
    cancelled: boolean;
    cleanupAbort?: () => void;
    resolve: (v: unknown) => void;
    reject: (err: Error) => void;
  }> = [];
  private queuedOpIds = new Map<string, (typeof this.sendQueue)[number]>();
  // Tracks operations currently executing user-controlled getter / spread / `JSON.stringify` / `toJSON()` hooks
  // so reentrant `cancelOperation()` immediately aborts before `socket.write` and reentrant `input.release`
  // queues strictly behind the outer request (#8)!
  private serializingOpIds = new Map<string, { cancel: () => void; readonly cancelled: boolean }>();
  private serializingDepth = 0;
  private drainingSendQueue = false;
  private clientClosed = false;
  private lastKnownTextEventMs = DEFAULT_TEXT_EVENT_MS;
  private lastKnownPressMs = DEFAULT_PRESS_MS;
  private lastKnownCursorSpeedMs = DEFAULT_CURSOR_SPEED_MS;

  getCachedInputTimings(): { textEventMs: number; pressMs: number; cursorSpeedMs: number } {
    return {
      textEventMs: this.lastKnownTextEventMs,
      pressMs: this.lastKnownPressMs,
      cursorSpeedMs: this.lastKnownCursorSpeedMs
    };
  }

  private computeDynamicTimeoutMs(method: string, params: Record<string, unknown>, explicitTimeout?: number): number {
    if (explicitTimeout !== undefined) return explicitTimeout;
    if (method === "script.run" && params.dryRun !== true && typeof params.script === "string") {
      return computeScriptTimeoutMs(
        params.script,
        undefined,
        this.requestTimeoutMs,
        this.lastKnownTextEventMs,
        this.lastKnownPressMs,
        this.lastKnownCursorSpeedMs
      );
    }
    if (method === "input.type" && typeof params.text === "string") {
      return computeInputTypeTimeoutMs(
        params.text,
        this.lastKnownTextEventMs,
        undefined,
        this.requestTimeoutMs,
        this.lastKnownPressMs
      );
    }
    if (method === "input.drag" && Array.isArray(params.waypoints)) {
      return computeInputDragTimeoutMs(params.waypoints.length, undefined, this.requestTimeoutMs);
    }
    return this.requestTimeoutMs;
  }

  private trackSettingsResult<T>(method: string, promise: Promise<T>): Promise<T> {
    if (method !== "input.settings") return promise;
    return promise.then((res) => {
      if (res && typeof res === "object") {
        const obj = res as Record<string, unknown>;
        if (
          typeof obj.textEventMilliseconds === "number" &&
          Number.isFinite(obj.textEventMilliseconds) &&
          obj.textEventMilliseconds >= 1 &&
          obj.textEventMilliseconds <= 1000
        ) {
          this.lastKnownTextEventMs = obj.textEventMilliseconds;
        }
        if (
          typeof obj.pressMilliseconds === "number" &&
          Number.isFinite(obj.pressMilliseconds) &&
          obj.pressMilliseconds >= 5 &&
          obj.pressMilliseconds <= 5000
        ) {
          this.lastKnownPressMs = obj.pressMilliseconds;
        }
        if (typeof obj.cursorSpeed === "string") {
          this.lastKnownCursorSpeedMs = cursorSpeedDurationMs(obj.cursorSpeed);
        }
      }
      return res;
    });
  }

  private deleteQueuedOpIdIfOwner(opId: string | undefined, entry: (typeof this.sendQueue)[number]): void {
    if (opId && this.queuedOpIds.get(opId) === entry) {
      this.queuedOpIds.delete(opId);
    }
  }

  private static readonly nonOwningControlMethods = new Set([
    "request.cancel",
    "ping",
    "shutdown",
    "safety.status",
    "safety.interrupt",
    "safety.clear_interrupt",
    "confirm.respond",
    "input.release",
    "voice.status",
    "voice.poll",
    "voice.interpret",
    "voice.speak",
    "voice.stop_speaking"
  ]);

  constructor(opts: EngineClientOptions = {}) {
    this.socketPath = opts.socketPath ?? defaultSocketPath();
    this.engineBinaryPath = opts.engineBinaryPath;
    this.autoStart = opts.autoStart ?? true;
    this.startupTimeoutMs = opts.startupTimeoutMs ?? 5000;
    this.requestTimeoutMs = opts.requestTimeoutMs ?? 30_000;
  }

  private makeProvisionalCancel(signal: AbortSignal | undefined): {
    provisional: { cancel: () => void; readonly cancelled: boolean };
    effectiveSignal: AbortSignal;
    cleanupSignalLink: () => void;
  } {
    const localAbort = new AbortController();
    let cleanupSignalLink = () => {};
    if (signal) {
      if (signal.aborted) {
        localAbort.abort();
      } else {
        const onOuterAbort = () => {
          if (!localAbort.signal.aborted) localAbort.abort();
        };
        signal.addEventListener("abort", onOuterAbort, { once: true });
        cleanupSignalLink = () => signal.removeEventListener("abort", onOuterAbort);
      }
    }
    const provisional = {
      cancel: () => {
        if (!localAbort.signal.aborted) localAbort.abort();
      },
      get cancelled(): boolean {
        return localAbort.signal.aborted;
      }
    };
    return { provisional, effectiveSignal: localAbort.signal, cleanupSignalLink };
  }

  private transmitOnConnection<T>(
    conn: SocketConnection,
    method: string,
    params: Record<string, unknown>,
    explicitTimeoutMs: number | undefined,
    opId: string | undefined,
    injectOpId: boolean,
    signal: AbortSignal | undefined,
    existingProvisional?: {
      provisional: { cancel: () => void; readonly cancelled: boolean };
      effectiveSignal: AbortSignal;
      cleanupSignalLink: () => void;
    }
  ): Promise<T> {
    if (this.clientClosed) {
      existingProvisional?.cleanupSignalLink();
      return Promise.reject(new Error("EngineClient has been closed"));
    }
    if (signal?.aborted || existingProvisional?.provisional.cancelled) {
      existingProvisional?.cleanupSignalLink();
      return Promise.reject(new Error("Operation was cancelled"));
    }

    // Register provisional abort-backed cancellation BEFORE any user-controlled getter/spread/`toJSON()` runs (#8, #9, R15 #7)
    let provBundle = existingProvisional;
    let registeredLocally = false;
    if (opId !== undefined && !provBundle) {
      if (this.serializingOpIds.has(opId) || this.queuedOpIds.has(opId) || conn.hasActiveOperationId(opId)) {
        return Promise.reject(
          new Error(`Duplicate live operation token '${opId}' is already in flight on this connection.`)
        );
      }
      provBundle = this.makeProvisionalCancel(signal);
      this.serializingOpIds.set(opId, provBundle.provisional);
      registeredLocally = true;
    }

    const effectiveSignal = provBundle ? provBundle.effectiveSignal : signal;
    const cleanupSignalLink = provBundle ? provBundle.cleanupSignalLink : undefined;

    this.serializingDepth += 1;
    try {
      const id = this.nextId++;
      const ownsOpToken = !EngineClient.nonOwningControlMethods.has(method);
      // Compute dynamic timeout INSIDE the `serializingOpIds` + `serializingDepth` guard so any getter
      // calling `cancelOperation(opId)` during timeout recomputation cancels cleanly before `socket.write` (R15 #7)!
      const timeoutMs =
        explicitTimeoutMs !== undefined ? explicitTimeoutMs : this.computeDynamicTimeoutMs(method, params, undefined);
      const wireParams = opId && injectOpId ? { ...params, operationId: opId } : params;

      if (effectiveSignal?.aborted) {
        cleanupSignalLink?.();
        return Promise.reject(new Error("Operation was cancelled"));
      }

      const sendCancel = ownsOpToken
        ? async (reqId: number): Promise<void> => {
            if (conn.isOpen) {
              const cancelId = this.nextId++;
              await conn.send(cancelId, "request.cancel", { requestId: reqId }, 1000);
            }
          }
        : undefined;

      const p = conn.send<T>(id, method, wireParams, timeoutMs, opId, sendCancel, effectiveSignal);
      if (cleanupSignalLink) {
        return p.finally(cleanupSignalLink);
      }
      return p;
    } catch (err) {
      cleanupSignalLink?.();
      return Promise.reject(err instanceof Error ? err : new Error(String(err)));
    } finally {
      this.serializingDepth = Math.max(0, this.serializingDepth - 1);
      if (
        registeredLocally &&
        opId !== undefined &&
        provBundle &&
        this.serializingOpIds.get(opId) === provBundle.provisional
      ) {
        this.serializingOpIds.delete(opId);
      }
      if (this.serializingDepth === 0 && this.sendQueue.length > 0 && !this.clientClosed) {
        void this.drainSendQueue();
      }
    }
  }

  private async drainSendQueue(): Promise<void> {
    if (this.drainingSendQueue) return;
    this.drainingSendQueue = true;
    try {
      while (this.sendQueue.length > 0) {
        if (this.serializingDepth > 0) {
          return;
        }
        const head = this.sendQueue[0];
        if (head.preparing) {
          return;
        }
        if (head.cancelled) {
          this.sendQueue.shift();
          this.deleteQueuedOpIdIfOwner(head.opId, head);
          continue;
        }
        if (this.clientClosed) {
          this.sendQueue.shift();
          head.cleanupAbort?.();
          this.deleteQueuedOpIdIfOwner(head.opId, head);
          head.reject(new Error("EngineClient has been closed"));
          continue;
        }
        let conn: SocketConnection;
        try {
          conn = await this.awaitConnectionWithAbort(head.signal);
        } catch (err) {
          // Identity-conditional cleanup: NEVER delete a replacement entry's `queuedOpIds` reservation (#2)!
          if (this.sendQueue[0] === head) {
            this.sendQueue.shift();
          }
          head.cleanupAbort?.();
          this.deleteQueuedOpIdIfOwner(head.opId, head);
          if (!head.cancelled) {
            head.cancelled = true;
            head.reject(err instanceof Error ? err : new Error(String(err)));
          }
          continue;
        }
        if (head.cancelled || head.signal?.aborted) {
          if (this.sendQueue[0] === head) {
            this.sendQueue.shift();
          }
          head.cleanupAbort?.();
          this.deleteQueuedOpIdIfOwner(head.opId, head);
          if (!head.cancelled) {
            head.cancelled = true;
            head.reject(new Error("Operation was cancelled"));
          }
          continue;
        }
        this.sendQueue.shift();
        head.cleanupAbort?.();
        this.deleteQueuedOpIdIfOwner(head.opId, head);

        // Wrap synchronous transmission in try/catch; dynamic timeout recomputation happens INSIDE
        // `transmitOnConnection` AFTER `serializingOpIds` is registered (prevents unguarded getter cancel race, R15 #7)!
        try {
          const p = this.transmitOnConnection(
            conn,
            head.method,
            head.params,
            head.hasExplicitTimeout ? head.timeoutMs : undefined,
            head.opId,
            head.injectOpId,
            head.signal
          );
          p.then(head.resolve, head.reject);
        } catch (err) {
          head.reject(err instanceof Error ? err : new Error(String(err)));
        }
      }
    } finally {
      this.drainingSendQueue = false;
      if (
        this.serializingDepth === 0 &&
        this.sendQueue.length > 0 &&
        !this.clientClosed &&
        !this.sendQueue[0].preparing
      ) {
        void this.drainSendQueue();
      }
    }
  }

  call<T = unknown>(
    method: string,
    params: Record<string, unknown> = {},
    timeoutOrOpts?: number | EngineCallOptions
  ): Promise<T> {
    // Snapshot queue/connection state BEFORE invoking ANY user-controlled getter on `params` or `timeoutOrOpts`!
    // Incrementing `serializingDepth` immediately ensures a reentrant `input.release` inside `get script()`
    // or `get operationId()` NEVER overtakes this outer request!
    const wasIdleWarm =
      !this.clientClosed &&
      this.conn !== null &&
      this.conn.isOpen &&
      this.sendQueue.length === 0 &&
      !this.drainingSendQueue &&
      this.serializingDepth === 0;
    const isEmergencyBypass = method === "request.cancel" || method === "safety.interrupt";
    const canEmergencyDirect =
      !wasIdleWarm && isEmergencyBypass && !this.clientClosed && this.conn?.isOpen && this.serializingDepth === 0;

    this.serializingDepth += 1;
    let directProvOpId: string | undefined;
    let directProvRef: { cancel: () => void; readonly cancelled: boolean } | undefined;
    let directProvBundle:
      | {
          provisional: { cancel: () => void; readonly cancelled: boolean };
          effectiveSignal: AbortSignal;
          cleanupSignalLink: () => void;
        }
      | undefined;
    let queuedEntry: (typeof this.sendQueue)[number] | undefined;

    try {
      if (this.clientClosed) {
        return Promise.reject(new Error("EngineClient has been closed"));
      }

      const willTransmitDirect = (wasIdleWarm || canEmergencyDirect) && this.conn !== null && this.conn.isOpen;

      // Fast-path local cancellation for `request.cancel` targeting a serializing or unsent queued operation
      if (method === "request.cancel") {
        const cancelTarget = params.operationId;
        if (typeof cancelTarget === "string" && cancelTarget.length > 0) {
          const serializing = this.serializingOpIds.get(cancelTarget);
          if (serializing) {
            serializing.cancel();
            return Promise.resolve({ ok: true, cancelled: cancelTarget } as T);
          }
          const queued = this.queuedOpIds.get(cancelTarget);
          if (queued) {
            queued.cancelled = true;
            queued.cleanupAbort?.();
            this.deleteQueuedOpIdIfOwner(cancelTarget, queued);
            const idx = this.sendQueue.indexOf(queued);
            if (idx !== -1) this.sendQueue.splice(idx, 1);
            queued.reject(new Error("Operation was cancelled"));
            return Promise.resolve({ ok: true, cancelled: cancelTarget } as T);
          }
        }
      }

      if (!willTransmitDirect) {
        // Reserve FIFO slot in `sendQueue` BEFORE accessing ANY user getter on `timeoutOrOpts` or `params`
        // so a reentrant `input.release` inside `get timeoutMs()`, `get signal()`, or `get script()` queues
        // strictly AFTER this outer entry (#10)!
        let resolveEntry!: (v: unknown) => void;
        let rejectEntry!: (err: Error) => void;
        const queuedPromise = new Promise<T>((resolve, reject) => {
          resolveEntry = (v) => resolve(v as T);
          rejectEntry = reject;
        });
        // Prevent Node unhandledRejection crash if a getter cancels `queuedEntry` AND then throws (P3-5)
        queuedPromise.catch(() => {});
        queuedEntry = {
          method,
          params,
          timeoutMs: this.requestTimeoutMs,
          hasExplicitTimeout: false,
          opId: undefined,
          injectOpId: false,
          signal: undefined,
          preparing: true,
          cancelled: false,
          resolve: resolveEntry,
          reject: rejectEntry
        };
        this.sendQueue.push(queuedEntry);

        const explicitTimeout = typeof timeoutOrOpts === "number" ? timeoutOrOpts : timeoutOrOpts?.timeoutMs;
        const signal = typeof timeoutOrOpts === "number" ? undefined : timeoutOrOpts?.signal;
        queuedEntry.signal = signal;
        queuedEntry.hasExplicitTimeout = explicitTimeout !== undefined;

        if (queuedEntry.cancelled) {
          this.removeQueuedEntry(queuedEntry);
          queuedEntry = undefined;
          return queuedPromise;
        }
        if (signal?.aborted) {
          this.removeQueuedEntry(queuedEntry);
          queuedEntry = undefined;
          return Promise.reject(new Error("Operation was cancelled"));
        }

        const ownsOpToken = !EngineClient.nonOwningControlMethods.has(method);
        const rawOpId = ownsOpToken ? params.operationId : undefined;
        const explicitOpId = typeof rawOpId === "string" && rawOpId.length > 0 ? rawOpId : undefined;
        const opId = ownsOpToken ? (explicitOpId ?? `op-${crypto.randomBytes(6).toString("hex")}`) : undefined;
        const injectOpId = opId !== undefined && explicitOpId === undefined;

        if (queuedEntry.cancelled) {
          this.removeQueuedEntry(queuedEntry);
          queuedEntry = undefined;
          return queuedPromise;
        }
        if (signal?.aborted) {
          this.removeQueuedEntry(queuedEntry);
          queuedEntry = undefined;
          return Promise.reject(new Error("Operation was cancelled"));
        }

        if (opId !== undefined) {
          if (this.serializingOpIds.has(opId) || this.queuedOpIds.has(opId) || this.conn?.hasActiveOperationId(opId)) {
            this.removeQueuedEntry(queuedEntry);
            queuedEntry = undefined;
            return Promise.reject(
              new Error(`Duplicate live operation token '${opId}' is already in flight on this connection.`)
            );
          }
          queuedEntry.opId = opId;
          queuedEntry.injectOpId = injectOpId;
          this.queuedOpIds.set(opId, queuedEntry);
        }

        // Compute dynamic timeout AFTER reserving `queuedOpIds` so reentrant `cancelOperation(opId)` inside
        // `get script()`, `get text()`, or `get dryRun()` cancels `queuedEntry` cleanly!
        queuedEntry.timeoutMs = this.computeDynamicTimeoutMs(method, params, explicitTimeout);

        if (queuedEntry.cancelled) {
          this.removeQueuedEntry(queuedEntry);
          queuedEntry = undefined;
          return queuedPromise;
        }
        if (signal?.aborted) {
          this.removeQueuedEntry(queuedEntry);
          queuedEntry = undefined;
          return Promise.reject(new Error("Operation was cancelled"));
        }

        if (signal) {
          const entryRef = queuedEntry;
          const onAbort = () => {
            if (entryRef.cancelled) return;
            entryRef.cancelled = true;
            entryRef.cleanupAbort?.();
            this.deleteQueuedOpIdIfOwner(entryRef.opId, entryRef);
            const idx = this.sendQueue.indexOf(entryRef);
            if (idx > 0) this.sendQueue.splice(idx, 1);
            entryRef.reject(new Error("Operation was cancelled"));
          };
          signal.addEventListener("abort", onAbort, { once: true });
          entryRef.cleanupAbort = () => signal.removeEventListener("abort", onAbort);
        }

        queuedEntry.preparing = false;
        queuedEntry = undefined; // Ownership transferred to queue
        return this.trackSettingsResult(method, queuedPromise);
      }

      const explicitTimeout = typeof timeoutOrOpts === "number" ? timeoutOrOpts : timeoutOrOpts?.timeoutMs;
      const signal = typeof timeoutOrOpts === "number" ? undefined : timeoutOrOpts?.signal;

      if (signal?.aborted) {
        return Promise.reject(new Error("Operation was cancelled"));
      }

      // Direct warm transmission path: register `serializingOpIds` BEFORE reading `dryRun`/`script`/`text` so
      // reentrant `cancelOperation(opId)` inside `get script()` immediately aborts before `socket.write`!
      const ownsOpToken = !EngineClient.nonOwningControlMethods.has(method);
      const rawOpId = ownsOpToken ? params.operationId : undefined;
      const explicitOpId = typeof rawOpId === "string" && rawOpId.length > 0 ? rawOpId : undefined;
      const opId = ownsOpToken ? (explicitOpId ?? `op-${crypto.randomBytes(6).toString("hex")}`) : undefined;
      const injectOpId = opId !== undefined && explicitOpId === undefined;

      if (opId !== undefined) {
        if (this.serializingOpIds.has(opId) || this.queuedOpIds.has(opId) || this.conn!.hasActiveOperationId(opId)) {
          return Promise.reject(
            new Error(`Duplicate live operation token '${opId}' is already in flight on this connection.`)
          );
        }
        directProvBundle = this.makeProvisionalCancel(signal);
        directProvOpId = opId;
        directProvRef = directProvBundle.provisional;
        this.serializingOpIds.set(opId, directProvBundle.provisional);
      }

      const timeoutMs = this.computeDynamicTimeoutMs(method, params, explicitTimeout);

      if (directProvBundle?.provisional.cancelled || signal?.aborted) {
        directProvBundle?.cleanupSignalLink();
        return Promise.reject(new Error("Operation was cancelled"));
      }
      if (!this.conn?.isOpen) {
        directProvBundle?.cleanupSignalLink();
        return Promise.reject(new Error("SocketConnection is closed"));
      }

      const bundleToPass = directProvBundle;
      directProvBundle = undefined; // Cleanup ownership transferred to transmitOnConnection
      return this.trackSettingsResult(
        method,
        this.transmitOnConnection<T>(this.conn, method, params, timeoutMs, opId, injectOpId, signal, bundleToPass)
      );
    } catch (err) {
      if (queuedEntry) {
        this.removeQueuedEntry(queuedEntry);
      }
      directProvBundle?.cleanupSignalLink();
      return Promise.reject(err instanceof Error ? err : new Error(String(err)));
    } finally {
      this.serializingDepth = Math.max(0, this.serializingDepth - 1);
      if (
        directProvOpId !== undefined &&
        directProvRef &&
        this.serializingOpIds.get(directProvOpId) === directProvRef
      ) {
        this.serializingOpIds.delete(directProvOpId);
      }
      if (
        this.serializingDepth === 0 &&
        this.sendQueue.length > 0 &&
        !this.clientClosed &&
        !this.sendQueue[0].preparing
      ) {
        void this.drainSendQueue();
      }
    }
  }

  private removeQueuedEntry(entry: (typeof this.sendQueue)[number]): void {
    entry.preparing = false;
    entry.cancelled = true;
    entry.cleanupAbort?.();
    this.deleteQueuedOpIdIfOwner(entry.opId, entry);
    const idx = this.sendQueue.indexOf(entry);
    if (idx !== -1) this.sendQueue.splice(idx, 1);
  }

  async cancelOperation(operationId: string): Promise<boolean> {
    if (this.clientClosed) return false;
    // Cancel locally if target is mid-serialization (reentrant getter/`toJSON()`) or unsent in `sendQueue` (#3, #8)
    const serializing = this.serializingOpIds.get(operationId);
    if (serializing) {
      serializing.cancel();
      return true;
    }
    const queued = this.queuedOpIds.get(operationId);
    if (queued) {
      queued.cancelled = true;
      queued.cleanupAbort?.();
      this.deleteQueuedOpIdIfOwner(operationId, queued);
      const idx = this.sendQueue.indexOf(queued);
      if (idx !== -1) this.sendQueue.splice(idx, 1);
      queued.reject(new Error("Operation was cancelled"));
      return true;
    }
    if (!this.conn?.isOpen) return false;
    const res = await this.call<{ ok?: boolean }>("request.cancel", { operationId }, 1500);
    return res.ok === true;
  }

  async ensureDaemonRunning(): Promise<{ pid: number; socketPath: string; started: boolean }> {
    try {
      const pong = await this.probePing(500);
      return { pid: pong.pid, socketPath: this.socketPath, started: false };
    } catch {
      const pong = await this.startDaemon();
      return { pid: pong.pid, socketPath: this.socketPath, started: true };
    }
  }

  async stopDaemon(): Promise<boolean> {
    try {
      const temp = new EngineClient({
        socketPath: this.socketPath,
        autoStart: false,
        requestTimeoutMs: 1500
      });
      try {
        await temp.call("shutdown", {}, 1500);
      } finally {
        temp.close();
      }
      this.close();
      return true;
    } catch {
      this.close();
      return false;
    }
  }

  close(): void {
    this.clientClosed = true;
    const queued = this.sendQueue;
    this.sendQueue = [];
    this.queuedOpIds.clear();
    for (const item of queued) {
      item.cleanupAbort?.();
      if (!item.cancelled) {
        item.cancelled = true;
        item.reject(new Error("EngineClient closed"));
      }
    }
    const c = this.conn;
    this.conn = null;
    this.connectPromise = null;
    c?.close();
  }

  private async awaitConnectionWithAbort(signal?: AbortSignal): Promise<SocketConnection> {
    if (!signal) {
      return this.ensureConnected();
    }
    if (signal.aborted) {
      throw new Error("Operation was cancelled");
    }
    return new Promise<SocketConnection>((resolve, reject) => {
      const onAbort = () => reject(new Error("Operation was cancelled"));
      signal.addEventListener("abort", onAbort, { once: true });
      this.ensureConnected().then(
        (c) => {
          signal.removeEventListener("abort", onAbort);
          resolve(c);
        },
        (err) => {
          signal.removeEventListener("abort", onAbort);
          reject(err);
        }
      );
    });
  }

  private async ensureConnected(): Promise<SocketConnection> {
    if (this.clientClosed) throw new Error("EngineClient has been closed");
    if (this.conn?.isOpen) return this.conn;
    if (this.connectPromise) return this.connectPromise;

    let p: Promise<SocketConnection> | null = null;
    p = (async () => {
      try {
        let conn: SocketConnection;
        try {
          conn = await this.openConnection(1500);
        } catch (err) {
          if (!this.autoStart || this.clientClosed) throw err;
          await this.startDaemon();
          if (this.clientClosed) throw new Error("EngineClient closed during startup");
          conn = await this.openConnection(1500);
        }
        // Prime cached live input timings on connect BEFORE draining the queue (when autoStart is enabled,
        // e.g. MCP/CLI against the live daemon) so `input_type`/`run_script` timeouts honor custom engine
        // settings without ever breaking submission wire order (R14 P3-2)!
        if (this.autoStart && conn.isOpen && !this.clientClosed) {
          try {
            const probeId = this.nextId++;
            const settings = await conn.send<Record<string, unknown>>(probeId, "input.settings", {}, 500);
            if (settings && typeof settings === "object") {
              if (
                typeof settings.textEventMilliseconds === "number" &&
                Number.isFinite(settings.textEventMilliseconds) &&
                settings.textEventMilliseconds >= 1 &&
                settings.textEventMilliseconds <= 1000
              ) {
                this.lastKnownTextEventMs = settings.textEventMilliseconds;
              }
              if (
                typeof settings.pressMilliseconds === "number" &&
                Number.isFinite(settings.pressMilliseconds) &&
                settings.pressMilliseconds >= 5 &&
                settings.pressMilliseconds <= 5000
              ) {
                this.lastKnownPressMs = settings.pressMilliseconds;
              }
              if (typeof settings.cursorSpeed === "string") {
                this.lastKnownCursorSpeedMs = cursorSpeedDurationMs(settings.cursorSpeed);
              }
            }
          } catch {
            // Non-fatal if server doesn't implement input.settings (e.g. minimal mock)
          }
        }
        return conn;
      } finally {
        if (this.connectPromise === p) {
          this.connectPromise = null;
        }
      }
    })();

    this.connectPromise = p;
    return p;
  }

  private openConnection(timeoutMs: number): Promise<SocketConnection> {
    return new Promise((resolve, reject) => {
      if (this.clientClosed) {
        reject(new Error("EngineClient closed"));
        return;
      }
      const sock = net.createConnection({ path: this.socketPath });
      const timer = setTimeout(() => {
        sock.destroy();
        reject(new Error(`Timed out connecting to ${this.socketPath}`));
      }, timeoutMs);
      timer.unref?.();

      const onError = (err: Error) => {
        clearTimeout(timer);
        sock.removeAllListeners();
        reject(err);
      };
      sock.once("error", onError);
      sock.once("connect", () => {
        clearTimeout(timer);
        sock.off("error", onError);
        if (this.clientClosed) {
          sock.destroy();
          reject(new Error("EngineClient closed during connect"));
          return;
        }
        const conn = new SocketConnection(sock, () => {
          if (this.conn === conn) {
            this.conn = null;
          }
        });
        this.conn = conn;
        resolve(conn);
      });
    });
  }

  private async probePing(timeoutMs: number): Promise<{ pid: number }> {
    const temp = new EngineClient({
      socketPath: this.socketPath,
      autoStart: false,
      requestTimeoutMs: timeoutMs
    });
    try {
      return await temp.call<{ pid: number }>("ping", {}, timeoutMs);
    } finally {
      temp.close();
    }
  }

  private validateSocketPathnameSafety(): void {
    if (!fs.existsSync(this.socketPath)) return;
    const st = fs.lstatSync(this.socketPath);
    if (!st.isSocket()) {
      throw new Error(`Refusing to start daemon: '${this.socketPath}' already exists and is not a Unix socket.`);
    }
  }

  private async startDaemon(): Promise<{ pid: number }> {
    const sockDir = path.dirname(this.socketPath);
    const sockDirExisted = fs.existsSync(sockDir);
    fs.mkdirSync(sockDir, { recursive: true, mode: 0o700 });
    if (!sockDirExisted) {
      try {
        fs.chmodSync(sockDir, 0o700);
      } catch {
        // ignore
      }
    }
    this.validateSocketPathnameSafety();

    try {
      return await this.probePing(250);
    } catch {
      // Not listening yet; spawn daemon (kernel flock deduplicates concurrent spawns)
    }

    const deadline = Date.now() + this.startupTimeoutMs;
    await this.spawnDaemonProcess();
    return await this.waitForDaemon(deadline);
  }

  private shouldLaunchViaAppBundle(): string | null {
    if (process.platform !== "darwin") return null;
    if (this.engineBinaryPath || process.env.FREEFALL_ENGINE_BIN || process.env.FREEFALL_PREFER_RAW_ENGINE) {
      return null;
    }
    if (path.resolve(this.socketPath) !== path.resolve(defaultSocketPath())) {
      return null;
    }
    return resolveAppBundlePath();
  }

  private spawnDaemonProcess(): Promise<void> {
    const appBundle = this.shouldLaunchViaAppBundle();
    if (appBundle) {
      // Launch Freefall.app via LaunchServices (`open -g`) so macOS TCC attributes Screen Recording
      // and Accessibility to `dev.freefall.app` instead of inheriting the calling terminal's permissions.
      return new Promise((resolve, reject) => {
        const child = spawn("/usr/bin/open", ["-g", appBundle, "--args", "--background"], {
          detached: true,
          stdio: "ignore"
        });
        let settled = false;
        child.once("error", () => {
          if (!settled) {
            settled = true;
            this.spawnRawEngineBinary().then(resolve, reject);
          }
        });
        child.once("spawn", () => {
          if (!settled) {
            settled = true;
            child.unref();
            resolve();
          }
        });
      });
    }
    return this.spawnRawEngineBinary();
  }

  private spawnRawEngineBinary(): Promise<void> {
    const bin = resolveEngineBinary(this.engineBinaryPath);
    return new Promise((resolve, reject) => {
      const child = spawn(bin, ["--socket", this.socketPath], {
        detached: true,
        stdio: "ignore"
      });
      let settled = false;
      child.once("error", (err) => {
        if (!settled) {
          settled = true;
          reject(new Error(`Failed to spawn freefall-engine (${bin}): ${err.message}`));
        }
      });
      child.once("spawn", () => {
        if (!settled) {
          settled = true;
          child.unref();
          resolve();
        }
      });
    });
  }

  private async waitForDaemon(deadline: number): Promise<{ pid: number }> {
    while (Date.now() < deadline) {
      if (fs.existsSync(this.socketPath)) {
        const remaining = Math.max(50, Math.min(250, deadline - Date.now()));
        try {
          return await this.probePing(remaining);
        } catch {
          // retry until ready
        }
      }
      await new Promise((r) => setTimeout(r, 15));
    }
    throw new Error(`Timed out waiting for freefall-engine at ${this.socketPath}`);
  }
}

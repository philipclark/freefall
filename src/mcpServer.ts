import crypto from "node:crypto";
import {
  type EngineClient,
  MIN_SCRIPT_TIMEOUT_MS,
  MAX_SCRIPT_TIMEOUT_MS,
  canonicalizeSkydiveScript
} from "./engineClient.js";
import { type TaskVFSStore, type TaskState, TASK_STORE_READONLY_OPS } from "./taskStore.js";
import { APP_VERSION } from "./version.js";
import {
  classifyStep,
  defaultRouterConfigFromEnv,
  estimateImageTokens,
  estimateTextTokens,
  type RouterContentBlock
} from "./modelRouter.js";

export interface MCPToolDefinition {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
}

class ProtocolError extends Error {
  readonly code: number;
  constructor(code: number, message: string) {
    super(message);
    this.code = code;
  }
}

export const MCP_TOOLS: MCPToolDefinition[] = [
  {
    name: "screen_capture",
    description:
      "Capture a macOS display (or region) via ScreenCaptureKit with picture-space coordinate metadata, freshness sequence/age, and optional self-overlay exclusion. Returns an image block + metadata (never writes files).",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        displayId: { type: "number" },
        maxWidth: { type: "number" },
        format: { type: "string", enum: ["jpeg", "png"] },
        quality: { type: "number" },
        excludeOverlay: { type: "boolean" },
        requireFresh: { type: "boolean" },
        maxFrameAgeMs: { type: "number" },
        waitMs: {
          type: "number",
          description: "Optional pause in ms (0-5000) before capturing so a loading page or animation can finish."
        },
        region: {
          type: "object",
          additionalProperties: false,
          properties: {
            x: { type: "number" },
            y: { type: "number" },
            width: { type: "number" },
            height: { type: "number" }
          },
          required: ["x", "y", "width", "height"]
        }
      }
    }
  },
  {
    name: "screen_list_displays",
    description:
      "List active macOS displays with IDs, global bounds, visible (Dock/menu-bar-free) bounds, pixel dimensions, and scale factors.",
    inputSchema: { type: "object", additionalProperties: false, properties: {} }
  },
  {
    name: "screen_list_windows",
    description:
      "Enumerate macOS windows (CGWindowList) with window IDs, owner app names, PIDs, titles, bounds, and layer levels.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: { onScreenOnly: { type: "boolean" } }
    }
  },
  {
    name: "ax_snapshot",
    description:
      "Capture a pruned, flattened macOS Accessibility tree (with Electron/Chromium AX auto-enablement) assigning stable cross-revision #elementIDs and picture-space bounding boxes. Supports incremental diffOnly mode.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        appName: { type: "string" },
        pid: { type: "number" },
        maxDepth: {
          type: "number",
          description: "Tree traversal depth (1-32, default 14; values outside range are clamped)."
        },
        maxElements: {
          type: "number",
          description: "Max returned elements (1-2000, default 350; values outside range are clamped)."
        },
        diffOnly: { type: "boolean" },
        enableAccessibility: { type: "boolean" },
        maxWidth: { type: "number" },
        sessionKey: { type: "string" }
      }
    }
  },
  {
    name: "ax_action",
    description:
      "Perform a direct macOS Accessibility action (press, showMenu, scrollToVisible, focus, setValue) on an #elementID bound to a snapshot revision and PID. Serialized with InputGuard.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        elementID: { type: "number" },
        action: { type: "string" },
        value: { type: "string" },
        revision: { type: "number" },
        pid: { type: "number" },
        sessionKey: { type: "string" }
      },
      required: ["elementID", "action"]
    }
  },
  {
    name: "app_activate",
    description:
      "Bring a running macOS application to the foreground by exact bundle ID, exact name, or unique partial name and enable its accessibility tree. Serialized with InputGuard.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: { app: { type: "string" } },
      required: ["app"]
    }
  },
  {
    name: "open_url",
    description:
      "Open an http:// or https:// URL directly via macOS NSWorkspace (prefer this over cmd+l + typing URLs). Optionally specify target browser/app name or bundle ID.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        url: { type: "string" },
        app: { type: "string" }
      },
      required: ["url"]
    }
  },
  {
    name: "input_move",
    description:
      "Move the cursor smoothly in full-picture pixel coordinates (or relative offsets). Coordinates use picture space for maxWidth (default 1440); pass matching maxWidth when using coordinates from a custom-width screen_capture.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        x: { type: "number" },
        y: { type: "number" },
        relative: { type: "boolean" },
        speed: { type: "string", enum: ["deliberate", "balanced", "fast"] },
        displayId: { type: "number" },
        maxWidth: { type: "number" }
      },
      required: ["x", "y"]
    }
  },
  {
    name: "input_click",
    description:
      "Click at full-picture pixel coordinates (both x and y required if moving) or current pointer location (omit both x and y). Coordinates use picture space for maxWidth (default 1440); pass matching maxWidth when using coordinates from a custom-width screen_capture. Supports left/right/middle and single/double/triple click.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        x: { type: "number" },
        y: { type: "number" },
        button: { type: "string", enum: ["left", "right", "middle"] },
        count: { type: "number" },
        displayId: { type: "number" },
        maxWidth: { type: "number" }
      }
    }
  },
  {
    name: "input_drag",
    description:
      "Drag from (fromX, fromY) to (toX, toY) with optional curved waypoints in picture coordinates. Entire path is validated before mouse-down.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        fromX: { type: "number" },
        fromY: { type: "number" },
        toX: { type: "number" },
        toY: { type: "number" },
        waypoints: {
          type: "array",
          items: { type: "object", properties: { x: { type: "number" }, y: { type: "number" } }, required: ["x", "y"] }
        },
        button: { type: "string", enum: ["left", "right", "middle"] },
        displayId: { type: "number" },
        maxWidth: { type: "number" },
        timeoutMs: { type: "number" }
      },
      required: ["fromX", "fromY", "toX", "toY"]
    }
  },
  {
    name: "input_scroll",
    description:
      "Scroll by pixel deltas dy (vertical: negative scrolls DOWN to reveal lower content, positive scrolls UP; use pixel magnitudes like -400 to -700, not tiny line counts like -3) and dx (horizontal). Optionally pass both x and y (in picture coordinates matching maxWidth, default 1440) to move the pointer over the target scrollable pane before scrolling.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        dy: { type: "number" },
        dx: { type: "number" },
        x: { type: "number" },
        y: { type: "number" },
        displayId: { type: "number" },
        maxWidth: { type: "number" }
      },
      required: ["dy"]
    }
  },
  {
    name: "input_key",
    description: "Press or hold a key or modifier chord (e.g. 'return', 'escape', 'cmd+k', 'cmd+shift+p').",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        key: { type: "string" },
        mode: { type: "string", enum: ["press", "hold"] }
      },
      required: ["key"]
    }
  },
  {
    name: "input_type",
    description:
      "Type Unicode text (surrogate-pair safe, with physical Return/Tab for \\n and \\t). Requires no keys/modifiers currently held. During autonomous runs, blocks typing into non-editable elements unless allowUnfocused:true is set.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        text: { type: "string" },
        timeoutMs: { type: "number" },
        allowUnfocused: { type: "boolean" },
        requireEditableFocus: { type: "boolean" }
      },
      required: ["text"]
    }
  },
  {
    name: "input_hotkey",
    description: "Trigger a macOS Symbolic Hotkey (respects user-disabled bindings in System Settings).",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: { name: { type: "string" } },
      required: ["name"]
    }
  },
  {
    name: "input_release",
    description: "Release all currently held keys, modifiers, and mouse buttons immediately.",
    inputSchema: { type: "object", additionalProperties: false, properties: {} }
  },
  {
    name: "overlay_draw",
    description:
      "Draw a click-through on-screen annotation directly over the Mac desktop (box, rect, fill, circle, arc, line, arrow, polyline, ink, label, platter) in full-picture pixel coordinates.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        kind: {
          type: "string",
          enum: ["box", "rect", "fill", "circle", "arc", "line", "arrow", "polyline", "ink", "label", "platter"]
        },
        id: { type: "string" },
        x: { type: "number" },
        y: { type: "number" },
        x1: { type: "number" },
        y1: { type: "number" },
        x2: { type: "number" },
        y2: { type: "number" },
        points: {
          type: "array",
          items: { type: "object", properties: { x: { type: "number" }, y: { type: "number" } }, required: ["x", "y"] }
        },
        radius: { type: "number" },
        startAngle: { type: "number" },
        endAngle: { type: "number" },
        color: { type: "string" },
        stroke: { type: "string" },
        fill: { type: "string" },
        tint: { type: "string" },
        width: { type: "number" },
        text: { type: "string" },
        style: {
          type: "string",
          enum: [
            "largeTitle",
            "title1",
            "title2",
            "title3",
            "headline",
            "body",
            "callout",
            "subheadline",
            "footnote",
            "caption1",
            "caption2"
          ]
        },
        fontSize: { type: "number" },
        fontName: { type: "string" },
        emphasized: { type: "boolean" },
        cornerRadius: { type: "number" },
        tool: { type: "string", enum: ["pen", "marker", "highlighter"] },
        syncRender: { type: "boolean" },
        displayId: { type: "number" },
        maxWidth: { type: "number" }
      },
      required: ["kind"]
    }
  },
  {
    name: "overlay_clear",
    description: "Clear one overlay annotation by id, or clear all desktop annotations when id is omitted.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        id: { type: "string" },
        syncRender: { type: "boolean" }
      }
    }
  },
  {
    name: "overlay_list",
    description: "List all active annotations currently rendered on the desktop overlay.",
    inputSchema: { type: "object", additionalProperties: false, properties: {} }
  },
  {
    name: "run_script",
    description:
      "Execute a serialized multi-line batch of Skydive-DSL desktop & overlay commands atomically with InputGuard human-conflict protection. Syntax: click x,y | right_click x,y | double_click x,y | move x,y | scroll dy [dx] | press cmd+k | text hello | sleep 200 | release.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        script: { type: "string" },
        dryRun: { type: "boolean" },
        displayId: { type: "number" },
        maxWidth: { type: "number" },
        timeoutMs: { type: "number" },
        allowUnfocused: { type: "boolean" },
        requireEditableFocus: { type: "boolean" }
      },
      required: ["script"]
    }
  },
  {
    name: "permissions_status",
    description: "Check macOS Screen Recording, Accessibility, Input Monitoring, and Secure Input status.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: { prompt: { type: "boolean" } }
    }
  },
  {
    name: "safety_status",
    description:
      "Inspect InputGuard state (active, interrupted latch, generation, shuttingDown, reason, secureInputActive, heldKeys, heldButtons, pendingConfirmationId) or explicitly clear an interrupt latch.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: { clearInterrupt: { type: "boolean" } }
    }
  },
  {
    name: "confirm_respond",
    description:
      "Approve or cancel a pending fail-closed `confirm` prompt. Requires the exact non-empty confirmation `id`.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        id: { type: "string" },
        approve: { type: "boolean" }
      },
      required: ["id", "approve"]
    }
  },
  {
    name: "task_store",
    description:
      "Manage persistent agent tasks and scratchpad VFS files in SQLite (~/.freefall/freefall.sqlite3). Validates required parameters strictly per operation.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        op: {
          type: "string",
          enum: [
            "task_create",
            "task_state",
            "task_get",
            "task_list",
            "vfs_list",
            "vfs_write",
            "vfs_append",
            "vfs_read",
            "vfs_patch",
            "vfs_search"
          ]
        },
        title: { type: "string" },
        request: { type: "string" },
        state: { type: "string", enum: ["active", "queued", "done"] },
        id: { type: "number" },
        path: { type: "string" },
        content: { type: "string" },
        target: { type: "string" },
        replacement: { type: "string" },
        query: { type: "string" },
        offset: { type: "number" },
        limit: { type: "number" },
        charOffset: { type: "number" }
      },
      required: ["op"]
    }
  },
  {
    name: "route_step",
    description:
      "Classify the next desktop automation step for tiered model routing: routes routine UI execution to the fast/cheap model tier (AX-diff + batch DSL) and escalates planning, visual ambiguity, high-risk actions, or repeated failures to the frontier tier.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        instruction: { type: "string" },
        phase: { type: "string", enum: ["plan", "execute", "recover", "verify"] },
        consecutiveFailures: { type: "number" },
        maxFastRetries: { type: "number" },
        hasActivePlan: { type: "boolean" },
        requiresVisualGrounding: { type: "boolean" },
        hasSafetyInterrupt: { type: "boolean" },
        hasPendingConfirmation: { type: "boolean" },
        outcomeUnknown: { type: "boolean" },
        isDestructive: { type: "boolean" },
        toolNames: { type: "array", items: { type: "string" } }
      }
    }
  },
  {
    name: "voice_start",
    description:
      "Start ultra-low-latency on-device macOS voice-to-text streaming and live interpretation/reaction (Apple Neural Engine DictationTranscriber + speculative fast first-word accelerator).",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        mode: { type: "string", enum: ["live_react", "dictate", "transcribe_only"] },
        locale: { type: "string" },
        autoEndpointMs: { type: "number" },
        partialReact: { type: "boolean" },
        continuous: { type: "boolean" },
        spokenFeedback: { type: "boolean" },
        speculativeFirstPartial: { type: "boolean" }
      }
    }
  },
  {
    name: "voice_stop",
    description: "Stop live microphone listening and immediately finalize any in-flight spoken utterance.",
    inputSchema: { type: "object", additionalProperties: false, properties: {} }
  },
  {
    name: "voice_status",
    description:
      "Inspect live voice-to-text state (transcript, audio RMS level, VAD speech activity, live interpreted intent, latency metrics, mic permission) and optionally poll incremental voice events since `sinceSeq`.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        sinceSeq: { type: "number" },
        limit: { type: "number" }
      }
    }
  },
  {
    name: "voice_interpret",
    description:
      "Deterministically interpret a spoken transcript in sub-millisecond time into structured safety reflex, direct desktop/AX/overlay reflex, or tiered agent goal intent.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        transcript: { type: "string" },
        mode: { type: "string", enum: ["live_react", "dictate", "transcribe_only"] },
        isFinal: { type: "boolean" }
      },
      required: ["transcript"]
    }
  },
  {
    name: "voice_speak",
    description:
      "Speak brief low-latency native macOS TTS feedback (automatically interrupts immediately if the user starts talking).",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        text: { type: "string" },
        rate: { type: "number" },
        stop: { type: "boolean" }
      }
    }
  }
];

const TOOLS_BY_NAME = new Map<string, MCPToolDefinition>(MCP_TOOLS.map((t) => [t.name, t]));

/** Strict recursive schema validator for tool arguments (prevents null/wrong-type coercion #13). */
function validateAgainstSchema(value: unknown, schema: Record<string, unknown>, fieldPath: string): void {
  if (value === null || value === undefined) {
    throw new ProtocolError(-32602, `Invalid value for ${fieldPath}: cannot be null or undefined.`);
  }
  const expectedType = schema.type as string | undefined;
  if (expectedType === "object") {
    if (typeof value !== "object" || Array.isArray(value)) {
      throw new ProtocolError(-32602, `Expected object for ${fieldPath}.`);
    }
    const obj = value as Record<string, unknown>;
    const props = (schema.properties as Record<string, Record<string, unknown>>) ?? {};
    const required = (schema.required as string[]) ?? [];
    for (const reqKey of required) {
      if (!Object.hasOwn(obj, reqKey) || obj[reqKey] === undefined) {
        throw new ProtocolError(-32602, `Missing required parameter '${fieldPath}.${reqKey}'.`);
      }
    }
    if (schema.additionalProperties === false) {
      for (const k of Object.keys(obj)) {
        if (!Object.hasOwn(props, k)) {
          throw new ProtocolError(-32602, `Disallowed parameter '${k}' in ${fieldPath}.`);
        }
      }
    }
    for (const [k, v] of Object.entries(obj)) {
      if (v === undefined) continue;
      const propSchema = props[k];
      if (propSchema) {
        validateAgainstSchema(v, propSchema, `${fieldPath}.${k}`);
      }
    }
  } else if (expectedType === "array") {
    if (!Array.isArray(value)) {
      throw new ProtocolError(-32602, `Expected array for ${fieldPath}.`);
    }
    const itemSchema = schema.items as Record<string, unknown> | undefined;
    if (itemSchema) {
      for (let i = 0; i < value.length; i++) {
        validateAgainstSchema(value[i], itemSchema, `${fieldPath}[${i}]`);
      }
    }
  } else if (expectedType === "string") {
    if (typeof value !== "string") {
      throw new ProtocolError(-32602, `Expected string for ${fieldPath}.`);
    }
    const enumVals = schema.enum as string[] | undefined;
    if (enumVals && !enumVals.includes(value)) {
      throw new ProtocolError(
        -32602,
        `Invalid value '${value}' for ${fieldPath}. Expected one of: ${enumVals.join(", ")}.`
      );
    }
  } else if (expectedType === "number") {
    if (typeof value !== "number" || !Number.isFinite(value)) {
      throw new ProtocolError(-32602, `Expected finite number for ${fieldPath}.`);
    }
  } else if (expectedType === "boolean") {
    if (typeof value !== "boolean") {
      throw new ProtocolError(-32602, `Expected boolean for ${fieldPath}.`);
    }
  }
}

const MAX_MCP_LINE_BYTES = 16 * 1024 * 1024; // 16 MiB per stdio JSON-RPC line
const MAX_MCP_RESPONSE_BYTES = 32 * 1024 * 1024; // 32 MiB per single stdio JSON-RPC reply (#2)
const MAX_MCP_WORK_IN_FLIGHT = 64;
const MAX_MCP_ASYNC_CONTROL_IN_FLIGHT = 16;
const MAX_MCP_EMERGENCY_IN_FLIGHT = 16;

const MUTATING_MCP_TOOLS = new Set([
  "input_move",
  "input_click",
  "input_drag",
  "input_scroll",
  "input_key",
  "input_type",
  "input_hotkey",
  "run_script",
  "ax_action",
  "app_activate"
]);

const EMERGENCY_MCP_TOOLS = new Set(["safety_status", "input_release", "confirm_respond"]);

const ASYNC_CONTROL_MCP_TOOLS = new Set(["overlay_list", "permissions_status"]);

function isDSLNewlineCode(code: number): boolean {
  return (
    code === 0x0a || // \n
    code === 0x0d || // \r
    code === 0x0b || // \v
    code === 0x0c || // \f
    code === 0x85 || // NEL
    code === 0x2028 || // LINE SEPARATOR
    code === 0x2029 // PARAGRAPH SEPARATOR
  );
}

/**
 * Quote-and-escape-aware single-line tokenizer matching `SkydiveCommandParser.tokenize` 1-for-1.
 * Returns `null` on unterminated quote or trailing escape.
 */
function tokenizeDSLLine(line: string): string[] | null {
  const tokens: string[] = [];
  let current = "";
  let hasToken = false;
  let inQuotes = false;
  let escaped = false;

  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (escaped) {
      current += ch;
      escaped = false;
      hasToken = true;
    } else if (ch === "\\" && inQuotes) {
      escaped = true;
    } else if (ch === '"') {
      inQuotes = !inQuotes;
      hasToken = true;
    } else if ((ch === " " || ch === "\t") && !inQuotes) {
      if (hasToken) {
        tokens.push(current);
        current = "";
        hasToken = false;
      }
    } else {
      current += ch;
      hasToken = true;
    }
  }
  if (inQuotes || escaped) return null;
  if (hasToken) tokens.push(current);
  return tokens;
}

/**
 * Strictly O(N) linear-time, zero-regex standalone confirmation-cancellation classifier (#2, #3):
 * - Matches `SkydiveCommandParser.isStandaloneCancelConfirmation` 1-for-1 across Unicode newlines
 *   (`\n`, `\r`, `\v`, `\f`, `\u0085`, `\u2028`, `\u2029`), comments (`#`, `//`), and quoted tokens (`confirm "cancel"`)
 * - Bails out immediately upon encountering a 2nd meaningful command line
 */
export function isStandaloneCancelConfirmationScript(script: string): boolean {
  let commandLine: string | null = null;
  const n = script.length;
  let i = 0;

  while (i < n) {
    const lineStart = i;
    while (i < n && !isDSLNewlineCode(script.charCodeAt(i))) {
      i += 1;
    }
    const lineEnd = i;
    if (i < n) {
      // Consume \r\n as a single newline pair
      if (script.charCodeAt(i) === 0x0d && i + 1 < n && script.charCodeAt(i + 1) === 0x0a) {
        i += 2;
      } else {
        i += 1;
      }
    }

    // Linear index trim of leading & trailing space/tab (zero regex backtracking!)
    let s = lineStart;
    let e = lineEnd;
    while (s < e && (script.charCodeAt(s) === 0x20 || script.charCodeAt(s) === 0x09)) {
      s += 1;
    }
    while (e > s && (script.charCodeAt(e - 1) === 0x20 || script.charCodeAt(e - 1) === 0x09)) {
      e -= 1;
    }
    if (s === e) continue;

    const firstCode = script.charCodeAt(s);
    if (firstCode === 0x23) continue; // '#'
    if (firstCode === 0x2f && s + 1 < e && script.charCodeAt(s + 1) === 0x2f) continue; // '//'

    if (commandLine !== null) {
      return false; // Immediate bailout on 2nd meaningful command line
    }
    commandLine = script.slice(s, e);
  }

  if (commandLine === null) return false;
  const tokens = tokenizeDSLLine(commandLine);
  if (!tokens || tokens.length === 0) return false;
  const verb = tokens[0].toLowerCase();
  if (verb === "cancel_confirmation") {
    return tokens.length === 1;
  }
  if (verb === "confirm") {
    return tokens.length === 2 && tokens[1].toLowerCase() === "cancel";
  }
  return false;
}

function isAuthorityGrantingOrMutatingTool(
  name: string,
  args: Record<string, unknown>,
  standaloneCancelScript: boolean
): boolean {
  if (name === "run_script") {
    if (args.dryRun === true) return false;
    if (standaloneCancelScript) return false;
    return true;
  }
  if (MUTATING_MCP_TOOLS.has(name)) {
    return true;
  }
  if (name === "confirm_respond" && args.approve === true) {
    return true;
  }
  if (name === "safety_status" && args.clearInterrupt === true) {
    return true;
  }
  // Reject persistent SQLite writes on EOF while permitting read-only task_store ops (#8)
  if (name === "task_store") {
    const op = typeof args.op === "string" ? args.op : "";
    return !TASK_STORE_READONLY_OPS.has(op);
  }
  return false;
}

const strictUtf8Decoder = new TextDecoder("utf-8", { fatal: true });
const CANONICAL_SAFE_INT_LEXEME = /^-?(?:0|[1-9][0-9]*)$/;

function isExactSafeIntegerLexeme(source: string | undefined, value: number): boolean {
  if (!Number.isSafeInteger(value)) return false;
  if (typeof source !== "string") return true;
  if (source === "-0") return false;
  if (!CANONICAL_SAFE_INT_LEXEME.test(source)) return false;
  return String(value) === source;
}

const TOOL_INTEGER_ARGS: Record<string, Set<string>> = {
  screen_capture: new Set(["displayId", "maxWidth"]),
  ax_snapshot: new Set(["pid", "maxDepth", "maxElements", "maxWidth"]),
  ax_action: new Set(["elementID", "revision", "pid"]),
  input_move: new Set(["displayId", "maxWidth"]),
  input_click: new Set(["count", "displayId", "maxWidth"]),
  input_drag: new Set(["displayId", "maxWidth", "timeoutMs"]),
  input_scroll: new Set(["dy", "dx", "displayId", "maxWidth"]),
  input_type: new Set(["timeoutMs"]),
  overlay_draw: new Set(["displayId", "maxWidth"]),
  run_script: new Set(["displayId", "maxWidth", "timeoutMs"]),
  task_store: new Set(["id", "offset", "limit", "charOffset"]),
  route_step: new Set(["consecutiveFailures", "maxFastRetries"]),
  voice_start: new Set(["autoEndpointMs"]),
  voice_status: new Set(["sinceSeq", "limit"])
};

/**
 * Parses a raw JSON-RPC 2.0 text line while capturing exact raw numeric lexemes (`context.source`)
 * on ALL numeric properties so MCP rejects lossy floating-point aliases on JSON-RPC IDs,
 * `notifications/cancelled.params.requestId`, AND every integer-valued tool argument (#1, #12, #15).
 */
export function parseJsonRpcMessageStrict(rawJson: string): {
  parsed: unknown;
  invalidNumericId: boolean;
  invalidCancelRequestId: boolean;
  numSources: WeakMap<object, Map<string, string>>;
} {
  const numSources = new WeakMap<object, Map<string, string>>();
  const parsed = JSON.parse(
    rawJson,
    function (this: unknown, key: string, value: unknown, context?: { source?: string }) {
      if (
        typeof value === "number" &&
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
    }
  );

  let invalidNumericId = false;
  let invalidCancelRequestId = false;
  if (parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)) {
    const root = parsed as Record<string, unknown>;
    if (typeof root.id === "number") {
      const src = numSources.get(root)?.get("id");
      if (!isExactSafeIntegerLexeme(src, root.id)) {
        invalidNumericId = true;
      }
    }
    if (
      !Object.hasOwn(root, "id") &&
      root.method === "notifications/cancelled" &&
      root.params !== null &&
      typeof root.params === "object" &&
      !Array.isArray(root.params)
    ) {
      const p = root.params as Record<string, unknown>;
      if (typeof p.requestId === "number") {
        const src = numSources.get(p)?.get("requestId");
        if (!isExactSafeIntegerLexeme(src, p.requestId)) {
          invalidCancelRequestId = true;
        }
      }
    }
  }
  return { parsed, invalidNumericId, invalidCancelRequestId, numSources };
}

function isSqliteBusyError(err: unknown): boolean {
  if (!err || typeof err !== "object") return false;
  const e = err as { code?: unknown; errcode?: unknown };
  if (e.code !== "ERR_SQLITE_ERROR" || typeof e.errcode !== "number") return false;
  const primary = e.errcode & 0xff;
  return primary === 5 || primary === 6; // SQLITE_BUSY (5) or SQLITE_LOCKED (6)
}

function typedRequestKey(id: unknown): string | null {
  if (typeof id === "string") return `s:${id}`;
  if (typeof id === "number" && Number.isSafeInteger(id)) return `n:${id}`;
  if (id === null) return "null";
  return null;
}

interface ActiveOperationEntry {
  operationId: string;
  controller: AbortController;
  isAuthorityOrMutating: boolean;
}

type RequestLane = "emergency" | "async_control" | "work";

/**
 * Serialized bounded stdout writer for MCP stdio transport (#1, #13):
 * - NEVER pauses `process.stdin` so emergency controls and EOF remain immediately observable
 * - Keeps at most ONE active `process.stdout.write(chunk, cb)` in flight at a time, coalescing
 *   pipelined small messages into <=32KB chunks and safely slicing oversized messages on non-surrogate
 *   boundaries (<=48KB UTF-8, strictly below Node's 64KB `writableHighWaterMark`) so:
 *   * High-volume pipelined bursts (e.g. 300+ pings in one tick) never hit an arbitrary message-count cliff
 *   * Large healthy responses (e.g. multi-MB screenshots) make continuous progress without false backpressure
 *   * Any stalled/unread stdout pipe (even below HWM where `write()` returns `true`) triggers backpressure
 *     after 150ms and fatal exit(1) after 1000ms without forward progress
 * - Strictly bounds total queued + in-flight memory by `maxBytes` (64 MiB)
 */
class BoundedStdoutWriter {
  private queue: Array<{ text: string; bytes: number }> = [];
  private queueHead = 0;
  private queuedBytes = 0;
  private inFlight: { startedAt: number; bytes: number } | null = null;
  private waitingDrain = false;
  private drainStartedAt = 0;
  private stallTimer: NodeJS.Timeout | null = null;
  private closed = false;
  private fatalFired = false;
  private drainResolvers: Array<() => void> = [];

  private readonly coalesceTargetBytes = 2048;
  private readonly splitMaxCodeUnits = 1024; // <= 1 KiB ASCII (<= 3 KiB UTF-8)
  private readonly maxBytes = 64 * 1024 * 1024;
  private readonly errorReserveBytes = 2 * 1024 * 1024; // Reserve 2 MiB for correlated busy/oversize errors (P3-1)
  private readonly highWaterBytes = 8 * 1024 * 1024;
  // 5000ms stall budget accommodates a full 64 KiB parent Readable buffer window at ~15 KiB/s
  // (e.g. 1 KiB / 45ms -> ~3.08s pipe pause between parent refills) while still terminating
  // permanently stalled/unread pipes deterministically (#1).
  private readonly stallTimeoutMs = 5000;
  private readonly backpressureDelayMs = 150;
  private readonly onFatal: () => void;

  constructor(onFatal: () => void) {
    this.onFatal = onFatal;
    process.stdout.once("error", () => this.triggerFatal());
    process.stdout.once("close", () => this.triggerFatal());
  }

  private get queueLength(): number {
    return this.queue.length - this.queueHead;
  }

  get isBackpressured(): boolean {
    if (this.waitingDrain) {
      return true;
    }
    if (this.inFlight !== null) {
      const elapsed = Date.now() - this.inFlight.startedAt;
      if (elapsed >= this.backpressureDelayMs) {
        return true;
      }
      if (this.queuedBytes >= this.highWaterBytes && elapsed >= 50) {
        return true;
      }
    }
    return false;
  }

  /** Returns `true` iff a normal reply fits within the non-error buffer budget (preserving `errorReserveBytes` for small errors, P3-1). */
  canAcceptNormalReply(bytes: number): boolean {
    if (this.closed) return false;
    const inFlightBytes = this.inFlight ? this.inFlight.bytes : 0;
    return this.queuedBytes + inFlightBytes + bytes <= this.maxBytes - this.errorReserveBytes;
  }

  enqueue(text: string): void {
    if (this.closed) return;
    const bytes = Buffer.byteLength(text, "utf8");
    const inFlightBytes = this.inFlight ? this.inFlight.bytes : 0;
    if (this.queuedBytes + inFlightBytes + bytes > this.maxBytes) {
      this.triggerFatal();
      return;
    }

    if (bytes <= this.coalesceTargetBytes) {
      // Coalesce consecutive small messages into <=32KB chunks so pipelined bursts
      // never allocate unbounded queue entries or starve the writer with per-line syscalls.
      if (this.queueLength > 0) {
        const tail = this.queue[this.queue.length - 1];
        if (tail.bytes + bytes <= this.coalesceTargetBytes) {
          tail.text += text;
          tail.bytes += bytes;
          this.queuedBytes += bytes;
          this.flush();
          return;
        }
      }
      this.queue.push({ text, bytes });
      this.queuedBytes += bytes;
    } else {
      // Split oversized responses into UTF-16-safe chunks (<=48 KiB UTF-8, never splitting
      // a surrogate pair) so healthy large responses advance `inFlight.startedAt` continuously
      // and never trigger spurious backpressure or stall timeouts.
      let pos = 0;
      while (pos < text.length) {
        let end = Math.min(text.length, pos + this.splitMaxCodeUnits);
        if (end < text.length) {
          const code = text.charCodeAt(end - 1);
          if (code >= 0xd800 && code <= 0xdbff) {
            end += 1;
          }
        }
        const slice = text.slice(pos, end);
        const sliceBytes = Buffer.byteLength(slice, "utf8");
        this.queue.push({ text: slice, bytes: sliceBytes });
        this.queuedBytes += sliceBytes;
        pos = end;
      }
    }
    this.flush();
  }

  /**
   * Waits until all queued and in-flight stdout chunks have genuinely drained to idle (or the writer closes/fails).
   * Unlike a fixed timeout, this NEVER truncates healthy, continuously draining responses while keeping the
   * progress-based stall watchdog armed to exit(1) if the reader stops making progress (#1).
   */
  waitForIdle(): Promise<void> {
    if (this.closed || (this.queueLength === 0 && !this.waitingDrain && this.inFlight === null)) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve) => {
      this.drainResolvers.push(resolve);
    });
  }

  close(): void {
    this.closed = true;
    this.clearStallTimer();
    this.queue = [];
    this.queueHead = 0;
    this.queuedBytes = 0;
    this.inFlight = null;
    this.waitingDrain = false;
    this.notifyIdle();
  }

  private clearStallTimer(): void {
    if (this.stallTimer) {
      clearTimeout(this.stallTimer);
      this.stallTimer = null;
    }
  }

  private refreshStallTimer(): void {
    this.clearStallTimer();
    if (this.closed) return;
    if (this.inFlight === null && !this.waitingDrain) return;
    const oldestStart = this.inFlight !== null ? this.inFlight.startedAt : this.drainStartedAt;
    const remaining = Math.max(1, oldestStart + this.stallTimeoutMs - Date.now());
    // Intentionally keep stallTimer ref'd while output is unresolved so even after stdin EOF,
    // a stalled reader deterministically triggers fatal exit(1) (#1). Cleared immediately on idle.
    this.stallTimer = setTimeout(() => {
      this.triggerFatal();
    }, remaining);
  }

  private triggerFatal(): void {
    if (this.fatalFired) return;
    this.fatalFired = true;
    this.close();
    this.onFatal();
  }

  private shiftChunk(): { text: string; bytes: number } | undefined {
    if (this.queueHead >= this.queue.length) return undefined;
    const item = this.queue[this.queueHead];
    this.queueHead += 1;
    if (this.queueHead >= 64 && this.queueHead * 2 >= this.queue.length) {
      this.queue = this.queue.slice(this.queueHead);
      this.queueHead = 0;
    }
    return item;
  }

  private flush(): void {
    if (this.closed || this.waitingDrain || this.inFlight !== null) return;
    const item = this.shiftChunk();
    if (!item) {
      this.notifyIdle();
      return;
    }
    this.queuedBytes = Math.max(0, this.queuedBytes - item.bytes);
    const entry = { startedAt: Date.now(), bytes: item.bytes };
    this.inFlight = entry;
    this.refreshStallTimer();

    const ok = process.stdout.write(item.text, (err) => {
      if (this.closed) return;
      if (this.inFlight === entry) {
        this.inFlight = null;
      }
      if (err) {
        this.triggerFatal();
        return;
      }
      this.refreshStallTimer();
      if (!this.waitingDrain) {
        this.flush();
      }
    });

    if (!ok) {
      this.waitingDrain = true;
      this.drainStartedAt = entry.startedAt;
      this.refreshStallTimer();
      process.stdout.once("drain", () => {
        if (this.closed) return;
        this.waitingDrain = false;
        this.refreshStallTimer();
        if (this.inFlight === null) {
          this.flush();
        }
      });
    }
  }

  private notifyIdle(): void {
    const list = this.drainResolvers;
    this.drainResolvers = [];
    for (const fn of list) fn();
  }
}

export class FreefallMCPServer {
  private client: EngineClient;
  private store: TaskVFSStore;
  // Type-preserving map of live MCP request IDs (`s:` vs `n:`) -> AbortController + operationId
  private inFlightOperations = new Map<string, ActiveOperationEntry>();
  private liveRequestIds = new Set<string>();
  private activeWorkCount = 0;
  private activeAsyncControlCount = 0;
  private activeEmergencyCount = 0;

  constructor(client: EngineClient, store: TaskVFSStore) {
    this.client = client;
    this.store = store;
    // Put SQLite into non-blocking mode so `DatabaseSync` NEVER freezes the Node event loop
    // for 5 seconds under contention; `runTaskStoreOpAsync` yields to the event loop between retries (#5)!
    this.store.setBusyTimeout(0);
  }

  /**
   * Immediately cancels all in-flight mutating AND authority-granting calls when stdin closes
   * or stdout stalls fatally (#1, #5, #10).
   */
  cancelAllAuthorityAndMutating(): void {
    for (const entry of this.inFlightOperations.values()) {
      if (entry.isAuthorityOrMutating) {
        entry.controller.abort();
      }
    }
  }

  private classifyLane(method: string, params: Record<string, unknown>, standaloneCancelScript: boolean): RequestLane {
    if (method === "ping" || method === "initialize" || method === "tools/list") {
      return "emergency";
    }
    if (method === "tools/call" && typeof params.name === "string") {
      const toolName = params.name;
      if (EMERGENCY_MCP_TOOLS.has(toolName)) {
        return "emergency";
      }
      if (ASYNC_CONTROL_MCP_TOOLS.has(toolName)) {
        return "async_control";
      }
      if (toolName === "run_script" && standaloneCancelScript) {
        return "emergency";
      }
    }
    return "work";
  }

  /**
   * Validates and handles a single parsed JSON-RPC 2.0 value (`unknown`).
   * - Three isolated concurrency lanes: Emergency (`input_release`, `confirm_respond`, `safety_status`,
   *   standalone `confirm cancel`), Async Controls (`overlay_list`, `permissions_status`), and Work (#5, #7)
   * - Rejects ordinary work under stdout backpressure while keeping emergency controls responsive (#1)
   * - Rejects mutating, authority-granting, AND SQLite write calls arriving on EOF (#5, #8)
   */
  async handleRequest(
    raw: unknown,
    options?: {
      fromEOF?: boolean;
      outputBackpressured?: boolean;
      numSources?: WeakMap<object, Map<string, string>>;
    }
  ): Promise<Record<string, unknown> | null> {
    if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
      return {
        jsonrpc: "2.0",
        id: null,
        error: { code: -32600, message: "Invalid Request: expected JSON-RPC object." }
      };
    }

    const req = raw as Record<string, unknown>;
    const hasId = Object.hasOwn(req, "id");
    const id = hasId ? req.id : undefined;

    if (hasId && id !== null && typeof id !== "string" && (typeof id !== "number" || !Number.isSafeInteger(id))) {
      return {
        jsonrpc: "2.0",
        id: null,
        error: { code: -32600, message: "Invalid Request: 'id' must be a string, safe integer, or null." }
      };
    }

    if (req.jsonrpc !== "2.0") {
      return {
        jsonrpc: "2.0",
        id: hasId ? id : null,
        error: { code: -32600, message: "Invalid Request: 'jsonrpc' must be '2.0'." }
      };
    }

    if (typeof req.method !== "string" || req.method.length === 0) {
      return {
        jsonrpc: "2.0",
        id: hasId ? id : null,
        error: { code: -32600, message: "Invalid Request: missing string 'method'." }
      };
    }

    const method = req.method;

    // Valid JSON-RPC 2.0 notification (valid envelope, no `id` field): NEVER reply (even for positional
    // array params or unknown methods), and NEVER blocked by request caps (#15)!
    if (!hasId) {
      if (
        method === "notifications/cancelled" &&
        req.params &&
        typeof req.params === "object" &&
        !Array.isArray(req.params) &&
        (req.params as Record<string, unknown>).requestId !== undefined
      ) {
        const key = typedRequestKey((req.params as Record<string, unknown>).requestId);
        if (key && key !== "null") {
          const entry = this.inFlightOperations.get(key);
          if (entry) {
            entry.controller.abort();
          }
        }
      }
      return null;
    }

    if (
      req.params !== undefined &&
      (req.params === null || typeof req.params !== "object" || Array.isArray(req.params))
    ) {
      return {
        jsonrpc: "2.0",
        id,
        error: { code: -32602, message: "Invalid params: expected JSON object." }
      };
    }

    const params = (req.params as Record<string, unknown> | undefined) ?? {};

    // Compute standalone-cancellation classification ONCE per request and reuse for both lane & authority (#3)
    let standaloneCancelScript = false;
    if (
      method === "tools/call" &&
      params.name === "run_script" &&
      params.arguments &&
      typeof params.arguments === "object" &&
      !Array.isArray(params.arguments)
    ) {
      const a = params.arguments as Record<string, unknown>;
      if (a.dryRun !== true && typeof a.script === "string") {
        standaloneCancelScript = isStandaloneCancelConfirmationScript(a.script);
      }
    }

    const lane = this.classifyLane(method, params, standaloneCancelScript);

    // Reject new ordinary work when stdout is backpressured while keeping emergency controls open (#1)
    if (options?.outputBackpressured && lane !== "emergency") {
      return {
        jsonrpc: "2.0",
        id,
        error: { code: -32008, message: "Server busy: stdout output is backpressured." }
      };
    }

    if (lane === "emergency") {
      if (this.activeEmergencyCount >= MAX_MCP_EMERGENCY_IN_FLIGHT) {
        return {
          jsonrpc: "2.0",
          id,
          error: { code: -32008, message: "Server busy: too many in-flight emergency control requests." }
        };
      }
    } else if (lane === "async_control") {
      if (this.activeAsyncControlCount >= MAX_MCP_ASYNC_CONTROL_IN_FLIGHT) {
        return {
          jsonrpc: "2.0",
          id,
          error: { code: -32008, message: "Server busy: too many in-flight async control requests." }
        };
      }
    } else {
      if (this.activeWorkCount >= MAX_MCP_WORK_IN_FLIGHT) {
        return {
          jsonrpc: "2.0",
          id,
          error: { code: -32008, message: "Server busy: too many in-flight MCP requests." }
        };
      }
    }

    const reqKey = typedRequestKey(id);
    if (reqKey && reqKey !== "null" && this.liveRequestIds.has(reqKey)) {
      return {
        jsonrpc: "2.0",
        id,
        error: { code: -32600, message: `Invalid Request: duplicate live request id ${JSON.stringify(id)}.` }
      };
    }

    if (reqKey && reqKey !== "null") {
      this.liveRequestIds.add(reqKey);
    }
    if (lane === "emergency") {
      this.activeEmergencyCount += 1;
    } else if (lane === "async_control") {
      this.activeAsyncControlCount += 1;
    } else {
      this.activeWorkCount += 1;
    }

    try {
      switch (method) {
        case "initialize":
          return {
            jsonrpc: "2.0",
            id,
            result: {
              protocolVersion: "2024-11-05",
              capabilities: { tools: {} },
              serverInfo: { name: "freefall-mcp", version: APP_VERSION }
            }
          };

        case "ping":
          return { jsonrpc: "2.0", id, result: {} };

        case "tools/list":
          return { jsonrpc: "2.0", id, result: { tools: MCP_TOOLS } };

        case "tools/call": {
          const name = params.name;
          if (typeof name !== "string" || !TOOLS_BY_NAME.has(name)) {
            throw new ProtocolError(-32602, `Unknown tool: ${String(name)}`);
          }
          const rawArgs = params.arguments;
          if (rawArgs !== undefined && (rawArgs === null || typeof rawArgs !== "object" || Array.isArray(rawArgs))) {
            throw new ProtocolError(-32602, "Tool 'arguments' must be a JSON object.");
          }
          const args = (rawArgs as Record<string, unknown> | undefined) ?? {};
          const toolDef = TOOLS_BY_NAME.get(name)!;
          validateAgainstSchema(args, toolDef.inputSchema, name);

          const isAuthOrMut = isAuthorityGrantingOrMutatingTool(name, args, standaloneCancelScript);
          if (options?.fromEOF && isAuthOrMut) {
            throw new Error(`Rejected '${name}': client stdin reached EOF before execution.`);
          }

          const operationId = `mcp-${crypto.randomBytes(6).toString("hex")}`;
          const controller = new AbortController();
          const entry: ActiveOperationEntry = { operationId, controller, isAuthorityOrMutating: isAuthOrMut };
          const mapKey = reqKey && reqKey !== "null" ? reqKey : `anon:${operationId}`;
          this.inFlightOperations.set(mapKey, entry);
          try {
            const content = await this.executeTool(name, args, operationId, controller.signal, options?.numSources);
            return { jsonrpc: "2.0", id, result: { content } };
          } finally {
            if (this.inFlightOperations.get(mapKey) === entry) {
              this.inFlightOperations.delete(mapKey);
            }
          }
        }

        default:
          return {
            jsonrpc: "2.0",
            id,
            error: { code: -32601, message: `Method not found: ${method}` }
          };
      }
    } catch (err) {
      if (err instanceof ProtocolError) {
        return {
          jsonrpc: "2.0",
          id,
          error: { code: err.code, message: err.message }
        };
      }
      const msg = err instanceof Error ? err.message : String(err);
      if (method === "tools/call") {
        return {
          jsonrpc: "2.0",
          id,
          result: {
            isError: true,
            content: [{ type: "text", text: msg }]
          }
        };
      }
      return {
        jsonrpc: "2.0",
        id,
        error: { code: -32000, message: msg }
      };
    } finally {
      if (reqKey && reqKey !== "null") {
        this.liveRequestIds.delete(reqKey);
      }
      if (lane === "emergency") {
        this.activeEmergencyCount = Math.max(0, this.activeEmergencyCount - 1);
      } else if (lane === "async_control") {
        this.activeAsyncControlCount = Math.max(0, this.activeAsyncControlCount - 1);
      } else {
        this.activeWorkCount = Math.max(0, this.activeWorkCount - 1);
      }
    }
  }

  /** Public validated tool invocation entry point for in-process runners (e.g. `TieredAgentRunner`). */
  async invokeTool(name: string, args: Record<string, unknown>, signal?: AbortSignal): Promise<RouterContentBlock[]> {
    const toolDef = TOOLS_BY_NAME.get(name);
    if (!toolDef) {
      throw new ProtocolError(-32602, `Unknown tool: '${name}'.`);
    }
    validateAgainstSchema(args, toolDef.inputSchema, `arguments(${name})`);
    const rawBlocks = await this.executeTool(name, args, undefined, signal);
    let capturedWidth: number | undefined;
    let capturedHeight: number | undefined;
    if (name === "screen_capture") {
      for (const b of rawBlocks) {
        if (b.type === "text" && typeof b.text === "string") {
          try {
            const meta = JSON.parse(b.text) as Record<string, unknown>;
            if (typeof meta.pictureWidth === "number" && Number.isFinite(meta.pictureWidth)) {
              capturedWidth = meta.pictureWidth;
            }
            if (typeof meta.pictureHeight === "number" && Number.isFinite(meta.pictureHeight)) {
              capturedHeight = meta.pictureHeight;
            }
          } catch {
            // ignore non-JSON text
          }
        }
      }
    }
    return rawBlocks.map((b) =>
      b.type === "image"
        ? {
            type: "image",
            data: typeof b.data === "string" ? b.data : "",
            mimeType: typeof b.mimeType === "string" ? b.mimeType : "image/jpeg",
            ...(capturedWidth !== undefined ? { width: capturedWidth } : {}),
            ...(capturedHeight !== undefined ? { height: capturedHeight } : {})
          }
        : {
            type: "text",
            text: typeof b.text === "string" ? b.text : JSON.stringify(b)
          }
    );
  }

  async executeTool(
    name: string,
    args: Record<string, unknown>,
    operationId?: string,
    signal?: AbortSignal,
    numSources?: WeakMap<object, Map<string, string>>
  ): Promise<Array<Record<string, unknown>>> {
    if (signal?.aborted) {
      throw new Error("Operation was cancelled");
    }

    // Validate exact raw numeric lexemes on EVERY integer-typed tool argument BEFORE forwarding to
    // Swift or executing SQLite operations (prevents `1.00000000000000001` rounding to `1`!) (#1)
    const intKeys = TOOL_INTEGER_ARGS[name];
    if (intKeys) {
      const argLexemes = numSources?.get(args);
      for (const k of intKeys) {
        const v = args[k];
        if (typeof v === "number") {
          const src = argLexemes?.get(k);
          if (!isExactSafeIntegerLexeme(src, v)) {
            throw new ProtocolError(
              -32602,
              `Tool '${name}' integer parameter '${k}' must be an exact canonical safe integer.`
            );
          }
        }
      }
    }
    if (name === "task_store") {
      const res = await this.runTaskStoreOpAsync(args, signal);
      return [{ type: "text", text: JSON.stringify(res, null, 2) }];
    }

    if (name === "route_step") {
      const decision = classifyStep({
        instruction: typeof args.instruction === "string" ? args.instruction : undefined,
        phase:
          args.phase === "plan" || args.phase === "execute" || args.phase === "recover" || args.phase === "verify"
            ? args.phase
            : undefined,
        consecutiveFailures: typeof args.consecutiveFailures === "number" ? args.consecutiveFailures : undefined,
        maxFastRetries: typeof args.maxFastRetries === "number" ? args.maxFastRetries : undefined,
        hasActivePlan: typeof args.hasActivePlan === "boolean" ? args.hasActivePlan : undefined,
        requiresVisualGrounding:
          typeof args.requiresVisualGrounding === "boolean" ? args.requiresVisualGrounding : undefined,
        hasSafetyInterrupt: typeof args.hasSafetyInterrupt === "boolean" ? args.hasSafetyInterrupt : undefined,
        hasPendingConfirmation:
          typeof args.hasPendingConfirmation === "boolean" ? args.hasPendingConfirmation : undefined,
        outcomeUnknown: typeof args.outcomeUnknown === "boolean" ? args.outcomeUnknown : undefined,
        isDestructive: typeof args.isDestructive === "boolean" ? args.isDestructive : undefined,
        toolNames: Array.isArray(args.toolNames) ? (args.toolNames as string[]) : undefined
      });
      const cfg = defaultRouterConfigFromEnv();
      const recommendedSpec = decision.tier === "frontier" ? cfg.frontier : cfg.fast;
      return [
        {
          type: "text",
          text: JSON.stringify(
            {
              ...decision,
              recommendedProvider: recommendedSpec.provider,
              recommendedModel: recommendedSpec.model,
              estimatedScreenshotTokens: estimateImageTokens(
                decision.recommendedMaxWidth,
                Math.round(decision.recommendedMaxWidth * 0.625),
                recommendedSpec.provider
              ),
              estimatedInstructionTokens:
                typeof args.instruction === "string" ? estimateTextTokens(args.instruction) : 0
            },
            null,
            2
          )
        }
      ];
    }

    if (name === "screen_capture") {
      let captureArgs: Record<string, unknown> = args;
      if (typeof args.waitMs === "number" && Number.isFinite(args.waitMs)) {
        const clampedWait = Math.max(0, Math.min(5_000, Math.floor(args.waitMs)));
        if (clampedWait > 0) {
          await new Promise<void>((resolve, reject) => {
            if (signal?.aborted) {
              reject(new Error("Operation was cancelled"));
              return;
            }
            const onAbort = () => {
              clearTimeout(timer);
              reject(new Error("Operation was cancelled"));
            };
            const timer = setTimeout(() => {
              signal?.removeEventListener("abort", onAbort);
              resolve();
            }, clampedWait);
            timer.unref();
            signal?.addEventListener("abort", onAbort, { once: true });
          });
        }
        const { waitMs: _omitWait, ...rest } = args;
        captureArgs = rest;
      }
      const res = await this.client.call<{
        displayId: number;
        displayBounds: unknown;
        fullPictureWidth: number;
        fullPictureHeight: number;
        pictureWidth: number;
        pictureHeight: number;
        cropRect?: unknown;
        scaleFactor: number;
        format: string;
        cursorPicturePosition: unknown;
        requestedExcludeOverlay: boolean;
        excludedOwnOverlay: boolean;
        frameSequence: number;
        frameAgeMs: number;
        usedLiveStream: boolean;
        base64Data?: string;
      }>("screen.capture", captureArgs, { signal });

      if (!res.base64Data) {
        throw new Error("screen_capture returned no image data.");
      }

      const meta = {
        displayId: res.displayId,
        displayBounds: res.displayBounds,
        fullPictureWidth: res.fullPictureWidth,
        fullPictureHeight: res.fullPictureHeight,
        pictureWidth: res.pictureWidth,
        pictureHeight: res.pictureHeight,
        cropRect: res.cropRect ?? null,
        scaleFactor: res.scaleFactor,
        cursorPicturePosition: res.cursorPicturePosition,
        requestedExcludeOverlay: res.requestedExcludeOverlay,
        excludedOwnOverlay: res.excludedOwnOverlay,
        frameSequence: res.frameSequence,
        frameAgeMs: res.frameAgeMs,
        usedLiveStream: res.usedLiveStream
      };
      return [
        { type: "text", text: JSON.stringify(meta, null, 2) },
        {
          type: "image",
          data: res.base64Data,
          mimeType: res.format === "png" ? "image/png" : "image/jpeg"
        }
      ];
    }

    if (name === "input_click") {
      const hasX = args.x !== undefined;
      const hasY = args.y !== undefined;
      if (hasX !== hasY) {
        throw new ProtocolError(-32602, "input_click requires either both x and y or neither.");
      }
    }

    if (name === "input_scroll") {
      const hasX = args.x !== undefined;
      const hasY = args.y !== undefined;
      if (hasX !== hasY) {
        throw new ProtocolError(-32602, "input_scroll requires either both x and y or neither.");
      }
      if (hasX && hasY) {
        const moveArgs: Record<string, unknown> = {
          x: args.x,
          y: args.y,
          speed: "fast"
        };
        if (args.displayId !== undefined) moveArgs.displayId = args.displayId;
        if (args.maxWidth !== undefined) moveArgs.maxWidth = args.maxWidth;
        if (operationId) moveArgs.operationId = `${operationId}-move`;
        await this.client.call("input.move", moveArgs, { signal });
      }
      const scrollArgs: Record<string, unknown> = { dy: args.dy };
      if (args.dx !== undefined) scrollArgs.dx = args.dx;
      if (operationId) scrollArgs.operationId = operationId;
      const res = await this.client.call("input.scroll", scrollArgs, { signal });
      return [{ type: "text", text: JSON.stringify(res, null, 2) }];
    }

    if (name === "confirm_respond") {
      const idStr = String(args.id ?? "").trim();
      if (!idStr) {
        throw new ProtocolError(-32602, "confirm_respond requires a non-empty confirmation 'id'.");
      }
    }

    if (name === "safety_status") {
      const method = args.clearInterrupt === true ? "safety.clear_interrupt" : "safety.status";
      const res = await this.client.call(method, {}, { signal });
      return [{ type: "text", text: JSON.stringify(res, null, 2) }];
    }

    if (name === "voice_status") {
      if (args.sinceSeq !== undefined || args.limit !== undefined) {
        const res = await this.client.call("voice.poll", args, { signal });
        return [{ type: "text", text: JSON.stringify(res, null, 2) }];
      }
      const res = await this.client.call("voice.status", {}, { signal });
      return [{ type: "text", text: JSON.stringify(res, null, 2) }];
    }

    if (name === "voice_speak") {
      if (args.stop === true) {
        const res = await this.client.call("voice.stop_speaking", {}, { signal });
        return [{ type: "text", text: JSON.stringify(res, null, 2) }];
      }
      const text = typeof args.text === "string" ? args.text.trim() : "";
      if (!text) {
        throw new ProtocolError(-32602, "voice_speak requires non-empty 'text' unless 'stop: true' is set.");
      }
      const speakArgs: Record<string, unknown> = { text };
      if (args.rate !== undefined) speakArgs.rate = args.rate;
      const res = await this.client.call("voice.speak", speakArgs, { signal });
      return [{ type: "text", text: JSON.stringify(res, null, 2) }];
    }

    const rpcMap: Record<string, string> = {
      screen_list_displays: "screen.list_displays",
      screen_list_windows: "screen.list_windows",
      ax_snapshot: "ax.snapshot",
      ax_action: "ax.action",
      app_activate: "app.activate",
      open_url: "app.open_url",
      input_move: "input.move",
      input_click: "input.click",
      input_drag: "input.drag",
      input_scroll: "input.scroll",
      input_key: "input.key",
      input_type: "input.type",
      input_hotkey: "input.hotkey",
      input_release: "input.release",
      overlay_draw: "overlay.draw",
      overlay_clear: "overlay.clear",
      overlay_list: "overlay.list",
      run_script: "script.run",
      permissions_status: "permissions.status",
      confirm_respond: "confirm.respond",
      voice_start: "voice.start",
      voice_stop: "voice.stop",
      voice_interpret: "voice.interpret"
    };

    const rpcMethod = rpcMap[name];
    if (!rpcMethod) {
      throw new ProtocolError(-32602, `Unknown tool: ${name}`);
    }
    let callTimeoutMs: number | undefined;
    let cleanedArgs = args;
    if (name === "ax_snapshot") {
      const next: Record<string, unknown> = { ...args };
      if (typeof next.maxDepth === "number" && Number.isFinite(next.maxDepth)) {
        next.maxDepth = Math.min(32, Math.max(1, Math.floor(next.maxDepth)));
      }
      if (typeof next.maxElements === "number" && Number.isFinite(next.maxElements)) {
        next.maxElements = Math.min(2000, Math.max(1, Math.floor(next.maxElements)));
      }
      cleanedArgs = next;
    }
    if (name === "run_script" && typeof cleanedArgs.script === "string") {
      cleanedArgs = { ...cleanedArgs, script: canonicalizeSkydiveScript(cleanedArgs.script) };
    }
    if (name === "run_script" || name === "input_type" || name === "input_drag") {
      // Only pass `timeoutMs` to `EngineClient.call` when explicitly supplied by the caller so that
      // `EngineClient` computes dynamic timeouts AFTER connect-time `input.settings` priming (R15 #6)!
      const explicitTimeout = cleanedArgs.timeoutMs;
      if (explicitTimeout !== undefined) {
        if (
          typeof explicitTimeout !== "number" ||
          !Number.isSafeInteger(explicitTimeout) ||
          explicitTimeout < MIN_SCRIPT_TIMEOUT_MS ||
          explicitTimeout > MAX_SCRIPT_TIMEOUT_MS
        ) {
          throw new ProtocolError(
            -32602,
            `${name} 'timeoutMs' must be an integer between ${MIN_SCRIPT_TIMEOUT_MS} and ${MAX_SCRIPT_TIMEOUT_MS}.`
          );
        }
        callTimeoutMs = explicitTimeout;
      }
      if (Object.hasOwn(cleanedArgs, "timeoutMs")) {
        const { timeoutMs: _omit, ...rest } = cleanedArgs;
        cleanedArgs = rest;
      }
    }
    const wireArgs = operationId ? { ...cleanedArgs, operationId } : cleanedArgs;
    const res = await this.client.call(
      rpcMethod,
      wireArgs,
      callTimeoutMs !== undefined ? { signal, timeoutMs: callTimeoutMs } : { signal }
    );
    // Avoid pretty-printing giant AX snapshots (saves ~40-50% bytes immediately; runner further compacts for model!)
    return [{ type: "text", text: name === "ax_snapshot" ? JSON.stringify(res) : JSON.stringify(res, null, 2) }];
  }

  /**
   * Executes SQLite `task_store` operations with non-blocking event-loop-yielding retries
   * on `SQLITE_BUSY` / `"database is locked"`, so DB lock contention NEVER freezes emergency
   * controls (`input_release`), cancellation notifications, or the stdout watchdog (#5)!
   */
  private async runTaskStoreOpAsync(args: Record<string, unknown>, signal?: AbortSignal): Promise<unknown> {
    const deadline = Date.now() + 5000;
    let delayMs = 10;
    while (true) {
      if (signal?.aborted) {
        throw new Error("Operation was cancelled");
      }
      try {
        return this.runTaskStoreOp(args);
      } catch (err) {
        if (!isSqliteBusyError(err) || Date.now() >= deadline) {
          throw err;
        }
        const waitMs = Math.min(delayMs, Math.max(1, deadline - Date.now()));
        await new Promise<void>((resolve) => {
          const onAbort = () => {
            clearTimeout(t);
            resolve();
          };
          const t = setTimeout(() => {
            signal?.removeEventListener("abort", onAbort);
            resolve();
          }, waitMs);
          if (signal) {
            signal.addEventListener("abort", onAbort, { once: true });
          }
        });
        delayMs = Math.min(50, delayMs + 5);
      }
    }
  }

  private runTaskStoreOp(args: Record<string, unknown>): unknown {
    const op = args.op;
    if (typeof op !== "string") {
      throw new ProtocolError(-32602, "task_store requires string 'op'.");
    }
    const requireStr = (key: string): string => {
      if (typeof args[key] !== "string") {
        throw new ProtocolError(-32602, `task_store op '${op}' requires string '${key}'.`);
      }
      return args[key] as string;
    };
    const optionalSafePositiveInt = (key: string): number | null => {
      if (args[key] === undefined) return null;
      const v = args[key];
      if (typeof v !== "number" || !Number.isSafeInteger(v) || v <= 0) {
        throw new ProtocolError(-32602, `task_store '${key}' must be a positive safe integer.`);
      }
      return v;
    };
    const optionalNonNegInt = (key: string): number | undefined => {
      if (args[key] === undefined) return undefined;
      const v = args[key];
      if (typeof v !== "number" || !Number.isSafeInteger(v) || v < 0) {
        throw new ProtocolError(-32602, `task_store '${key}' must be a nonnegative safe integer.`);
      }
      return v;
    };
    const optionalState = (key: string): TaskState | undefined => {
      if (args[key] === undefined) return undefined;
      if (args[key] !== "active" && args[key] !== "queued" && args[key] !== "done") {
        throw new ProtocolError(-32602, `Invalid task state '${String(args[key])}'. Expected active, queued, or done.`);
      }
      return args[key] as TaskState;
    };

    switch (op) {
      case "task_create":
        return this.store.createTask(requireStr("title"), requireStr("request"), optionalState("state") ?? "active");
      case "task_state": {
        const tid = optionalSafePositiveInt("id");
        if (tid === null) throw new ProtocolError(-32602, "task_state requires positive safe integer 'id'.");
        const st = optionalState("state");
        if (!st) throw new ProtocolError(-32602, "task_state requires 'state'.");
        return this.store.updateTaskState(tid, st);
      }
      case "task_get": {
        const tid = optionalSafePositiveInt("id");
        if (tid === null) throw new ProtocolError(-32602, "task_get requires positive safe integer 'id'.");
        return this.store.getTask(tid);
      }
      case "task_list":
        return this.store.listTasksPage(
          optionalState("state"),
          optionalNonNegInt("limit") ?? 50,
          optionalNonNegInt("offset") ?? 0
        );
      case "vfs_list":
        return this.store.vfsList(args.path !== undefined ? requireStr("path") : "");
      case "vfs_write":
        return this.store.vfsWrite(requireStr("path"), requireStr("content"), optionalSafePositiveInt("id"));
      case "vfs_append":
        return this.store.vfsAppend(requireStr("path"), requireStr("content"), optionalSafePositiveInt("id"));
      case "vfs_read":
        return this.store.vfsRead(
          requireStr("path"),
          optionalNonNegInt("offset") ?? 0,
          optionalNonNegInt("limit"),
          optionalNonNegInt("charOffset") ?? 0
        );
      case "vfs_patch":
        return this.store.vfsPatch(requireStr("path"), requireStr("target"), requireStr("replacement"));
      case "vfs_search":
        return this.store.vfsSearch(requireStr("query"), optionalNonNegInt("limit") ?? 50);
      default:
        throw new ProtocolError(-32602, `Unknown task_store op: ${op}`);
    }
  }

  runStdio(): void {
    const inFlight = new Set<Promise<void>>();
    let chunks: Buffer[] = [];
    let bufferedBytes = 0;
    let closed = false;

    const stdoutWriter = new BoundedStdoutWriter(() => {
      // Writer stalled past deadline, overflowed, or errored: immediately revoke authority/mutating
      // work, close the native socket (releasing any persistent holds), and exit cleanly (#1)!
      closed = true;
      this.cancelAllAuthorityAndMutating();
      this.client.close();
      try {
        this.store.close();
      } catch {
        // ignore
      }
      process.stdin.pause();
      process.exit(1);
    });

    const dispatchRawLineBuf = (lineBuf: Buffer, fromEOF: boolean) => {
      if (lineBuf.length === 0) return;
      let rawLine: string;
      try {
        rawLine = strictUtf8Decoder.decode(lineBuf);
      } catch {
        stdoutWriter.enqueue(
          JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error: invalid UTF-8" } }) +
            "\n"
        );
        return;
      }
      const trimmed = rawLine.trim();
      if (!trimmed) return;

      const work = (async () => {
        let parsed: unknown;
        let invalidNumericId = false;
        let invalidCancelRequestId = false;
        let numSources: WeakMap<object, Map<string, string>> | undefined;
        try {
          const strict = parseJsonRpcMessageStrict(trimmed);
          parsed = strict.parsed;
          invalidNumericId = strict.invalidNumericId;
          invalidCancelRequestId = strict.invalidCancelRequestId;
          numSources = strict.numSources;
        } catch {
          stdoutWriter.enqueue(
            JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } }) + "\n"
          );
          return;
        }
        if (invalidNumericId) {
          stdoutWriter.enqueue(
            JSON.stringify({
              jsonrpc: "2.0",
              id: null,
              error: { code: -32600, message: "Invalid Request: numeric 'id' must be an exact canonical safe integer." }
            }) + "\n"
          );
          return;
        }
        if (invalidCancelRequestId) {
          // Notification with lossy/invalid numeric requestId MUST NOT alias a live request or produce a reply (#15)
          return;
        }
        try {
          const reply = await this.handleRequest(parsed, {
            fromEOF,
            outputBackpressured: stdoutWriter.isBackpressured,
            numSources
          });
          if (reply) {
            const serialized = JSON.stringify(reply) + "\n";
            const replyBytes = Buffer.byteLength(serialized, "utf8");
            const safeId =
              reply.id === null ||
              typeof reply.id === "number" ||
              (typeof reply.id === "string" && reply.id.length <= 4096)
                ? reply.id
                : null;
            if (replyBytes > MAX_MCP_RESPONSE_BYTES) {
              stdoutWriter.enqueue(
                JSON.stringify({
                  jsonrpc: "2.0",
                  id: safeId,
                  error: {
                    code: -32000,
                    message: `Response payload exceeded maximum allowed size (${MAX_MCP_RESPONSE_BYTES} bytes).`
                  }
                }) + "\n"
              );
            } else if (!stdoutWriter.canAcceptNormalReply(replyBytes)) {
              // Combined stdout queue saturated by concurrent large replies: emit small correlated busy error
              // from the reserved error budget instead of terminating the MCP server (P3-1)!
              stdoutWriter.enqueue(
                JSON.stringify({
                  jsonrpc: "2.0",
                  id: safeId,
                  error: {
                    code: -32008,
                    message: "Server busy: stdout response queue saturated; retry request."
                  }
                }) + "\n"
              );
            } else {
              stdoutWriter.enqueue(serialized);
            }
          }
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          stdoutWriter.enqueue(
            JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32603, message: msg } }) + "\n"
          );
        }
      })();

      inFlight.add(work);
      work.finally(() => inFlight.delete(work));
    };

    const shutdownOnEOF = async () => {
      if (closed) return;
      closed = true;

      // 1. Immediately revoke all in-flight mutating/authority calls AND close the native engine socket
      //    so completed persistent holds on the native daemon release in <1ms without waiting for
      //    any slow/unanswered read-only engine calls (#5, #10)!
      this.cancelAllAuthorityAndMutating();
      this.client.close();

      // 2. Process final newline-less line if present (strict UTF-8; mutating & authority-granting calls
      //    rejected via fromEOF:true, while local read-only requests like `ping` or parse errors still flush!)
      if (bufferedBytes > 0 && bufferedBytes <= MAX_MCP_LINE_BYTES) {
        const finalBuf = chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, bufferedBytes);
        chunks = [];
        bufferedBytes = 0;
        dispatchRawLineBuf(finalBuf, true);
      } else {
        chunks = [];
        bufferedBytes = 0;
      }

      await Promise.race([
        Promise.allSettled(Array.from(inFlight)),
        new Promise<void>((r) => {
          const t = setTimeout(r, 1000);
          t.unref?.();
        })
      ]);
      // Wait until stdout genuinely drains to idle OR the progress-based stall watchdog exits(1) (#1).
      // Never cut off a healthy continuously-draining response or disarm the stall timer early!
      await stdoutWriter.waitForIdle();
      stdoutWriter.close();
      this.store.close();
    };

    process.stdin.on("data", (chunk: Buffer | string) => {
      if (closed) return;
      const buf = typeof chunk === "string" ? Buffer.from(chunk, "utf8") : chunk;
      let start = 0;
      while (start < buf.length) {
        const nlIdx = buf.indexOf(0x0a, start);
        if (nlIdx === -1) {
          const rem = start === 0 ? buf : buf.subarray(start);
          bufferedBytes += rem.length;
          if (bufferedBytes > MAX_MCP_LINE_BYTES) {
            chunks = [];
            bufferedBytes = 0;
            stdoutWriter.enqueue(
              JSON.stringify({
                jsonrpc: "2.0",
                id: null,
                error: { code: -32600, message: `Unterminated request exceeded ${MAX_MCP_LINE_BYTES} byte limit.` }
              }) + "\n"
            );
            process.stdin.pause();
            void shutdownOnEOF();
            return;
          }
          chunks.push(rem);
          return;
        }

        const piece = buf.subarray(start, nlIdx);
        const lineBytes = bufferedBytes + piece.length;
        start = nlIdx + 1;

        if (lineBytes > MAX_MCP_LINE_BYTES) {
          chunks = [];
          bufferedBytes = 0;
          stdoutWriter.enqueue(
            JSON.stringify({
              jsonrpc: "2.0",
              id: null,
              error: { code: -32600, message: `Request line exceeded ${MAX_MCP_LINE_BYTES} byte limit.` }
            }) + "\n"
          );
          continue;
        }
        const lineBuf = chunks.length === 0 ? piece : Buffer.concat([...chunks, piece], lineBytes);
        chunks = [];
        bufferedBytes = 0;
        dispatchRawLineBuf(lineBuf, false);
      }
    });

    process.stdin.on("end", () => {
      void shutdownOnEOF();
    });

    process.stdin.on("close", () => {
      void shutdownOnEOF();
    });
  }
}

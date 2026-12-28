import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { type TaskVFSStore, TASK_STORE_READONLY_OPS, safeSliceUtf16 } from "./taskStore.js";
import { DSL_NEWLINE_REGEX, canonicalizeSkydiveScript, tokenizeScriptLine } from "./engineClient.js";

export type ModelTier = "fast" | "frontier";
export type ModelProvider = "anthropic" | "openai";
export type ModelEffort = "low" | "medium" | "high";
export type ModelStopReason = "end_turn" | "tool_use" | "max_tokens" | "refusal" | "pause_turn" | "other";

export interface TierModelSpec {
  provider: ModelProvider;
  model: string;
  baseUrl?: string;
  apiKey?: string;
  maxTokens?: number;
  /** Reasoning effort hint passed to supported backends (e.g. Claude CLI `--effort`). */
  effort?: ModelEffort;
  /** Compatibility switch for third-party OpenAI-compatible servers that only accept legacy `max_tokens`. */
  useLegacyMaxTokens?: boolean;
  /** False when `model` came from Freefall's built-in HTTP API default rather than explicit user/env config (R23 #14). */
  modelExplicit?: boolean;
  /** Set when a Freefall gateway base URL env var was configured but dropped for this tier due to provider mismatch/override (R23 #8). */
  droppedBaseUrlEnv?: string;
}

export interface RouterConfigOverrides {
  fastProvider?: ModelProvider;
  frontierProvider?: ModelProvider;
  fastModel?: string;
  frontierModel?: string;
  fastBaseUrl?: string;
  frontierBaseUrl?: string;
  effort?: ModelEffort;
  maxDurationMs?: number;
}

export const DEFAULT_MAX_RUN_DURATION_MS = 10 * 60 * 1000;

export interface RouterConfig {
  fast: TierModelSpec;
  frontier: TierModelSpec;
  maxFastRetries?: number;
  maxImagesInContext?: number;
  compactEveryTurns?: number;
  /** Optional hard cap on steps (undefined or 0 = unlimited; runs are bounded by maxDurationMs). */
  maxSteps?: number;
  /** Wall-clock time limit for the entire run in milliseconds (default 600,000 = 10 minutes; 0 disables). */
  maxDurationMs?: number;
  /** Approximate relative cost of frontier vs fast tokens (used for savings estimates; default 5x). */
  frontierWeightRatio?: number;
  /** When true, intercepts `finish_task` calls from the `fast` tier and escalates to `frontier` for a 1-step final verification sign-off. */
  verifyFinishWithFrontier?: boolean;
  /** When true, routes every step through the `frontier` tier (useful for A/B baseline evaluation). */
  frontierOnly?: boolean;
  /** When true, runs a bounded (<=900 ms) settled AX diff observation after mutating UI actions to save round-trips. */
  autoObserveAfterAction?: boolean;
  /** Optional NDJSON file path receiving per-step latency, inner-turn, and token-cache telemetry. */
  traceFilePath?: string;
  /** Character cap applied to `ax_snapshot.textPresentation` sent to the model (default 16,000; full `elements[]` kept internally for safety gates). */
  axMaxCharsForModel?: number;
  /** When true, requires explicit human approval (`requestHumanApproval`) before executing destructive key chords, destructive AX actions, or destructive text/scripts on ANY tier (including frontier). Fails closed when no approval handler is provided. */
  requireHumanApprovalForDestructive?: boolean;
}

export interface StepClassificationInput {
  instruction?: string;
  phase?: "plan" | "execute" | "recover" | "verify";
  consecutiveFailures?: number;
  maxFastRetries?: number;
  hasActivePlan?: boolean;
  requiresVisualGrounding?: boolean;
  hasSafetyInterrupt?: boolean;
  hasPendingConfirmation?: boolean;
  outcomeUnknown?: boolean;
  isDestructive?: boolean;
  toolNames?: string[];
}

export interface StepRoutingDecision {
  tier: ModelTier;
  reasons: string[];
  recommendedMaxWidth: number;
  preferAXDiff: boolean;
}

export interface RouterContentBlock {
  type: "text" | "image";
  text?: string;
  data?: string;
  mimeType?: string;
  width?: number;
  height?: number;
}

export interface RouterMessage {
  role: "user" | "assistant" | "tool";
  content: RouterContentBlock[];
  toolCallId?: string;
  toolName?: string;
  toolCalls?: RouterToolCall[];
}

export interface RouterToolCall {
  id: string;
  name: string;
  arguments: Record<string, unknown>;
  /** Set when serialized model tool arguments failed JSON parsing or were not a JSON object (P1-3). */
  parseError?: string;
}

export interface RouterToolSchema {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
}

export interface ModelTurnRequest {
  systemPrompt: string;
  messages: RouterMessage[];
  tools: RouterToolSchema[];
  maxTokens: number;
}

export interface ModelTurnResponse {
  text?: string;
  toolCalls: RouterToolCall[];
  stopReason?: ModelStopReason;
  rawStopReason?: string;
  /** Number of inner LLM turns reported by CLI/agent backends (ideal = 1). */
  innerTurns?: number;
  /** Populated when a persistent backend restarted its session on this turn (for trace diagnostics). */
  sessionRestartReason?: string;
  usage?: {
    inputTokens: number;
    outputTokens: number;
    cacheReadInputTokens?: number;
    cacheCreationInputTokens?: number;
  };
}

export interface ModelBackend {
  complete(
    tier: ModelTier,
    spec: TierModelSpec,
    request: ModelTurnRequest,
    signal?: AbortSignal
  ): Promise<ModelTurnResponse>;
  /** Optional hook invoked when conversation history is compacted so stateful backends can restart cleanly. */
  resetSession?(reason?: string): Promise<void> | void;
  /** Optional teardown hook invoked when a run finishes or aborts so persistent subprocesses exit cleanly. */
  dispose?(): Promise<void> | void;
}

export interface TierUsageSummary {
  totalSteps: number;
  fastSteps: number;
  frontierSteps: number;
  fastSharePct: number;
  escalations: number;
  compactions: number;
  prunedImages: number;
  fastInputTokens: number;
  fastOutputTokens: number;
  frontierInputTokens: number;
  frontierOutputTokens: number;
  estimatedFrontierOnlyEquivTokens: number;
  estimatedActualFrontierEquivTokens: number;
  estimatedSavingsPct: number;
}

export interface RunStepLog {
  step: number;
  tier: ModelTier;
  model: string;
  reasons: string[];
  toolCalls: string[];
  argSummaries?: string[];
  stopReason?: ModelStopReason;
  escalated?: string;
  error?: string;
  inputTokens: number;
  outputTokens: number;
  textChars?: number;
  wallMs?: number;
  modelMs?: number;
  toolMs?: number;
  innerTurns?: number;
  cacheReadInputTokens?: number;
  cacheCreationInputTokens?: number;
  sessionRestartReason?: string;
  compacted?: boolean;
  frameAgeMs?: number;
}

export interface TieredRunResult {
  completed: boolean;
  summary: string;
  steps: RunStepLog[];
  usage: TierUsageSummary;
  taskId?: number;
}

// Strictly linear-time O(N) destructive/sensitive matcher (zero overlapping quantifiers, R23 #11/#15, R24 #8/#9, R25 #1)
export const DESTRUCTIVE_OR_SENSITIVE_PATTERN =
  /\b(delet\w*|eras\w*|wip\w*|(?:re)?format(?:s|ting|ted)?\b(?:\s+[^\s,.;:!?]+){0,4}\s+["']?(?:\/[^\s/"',.;:!?]+){0,6}\/?(?:[^\s/"',.;:!?_-]+[_-]){0,4}(?:disk\w*|drive\w*|hard[\s_-]*drive\w*|thumb[\s_-]*drive\w*|flash[\s_-]*drive\w*|volume\w*|partition\w*|ssd\w*|usb\w*|stick\w*|card\w*|macintosh\s+hd\b|hd\b|apfs\b|exfat\b|fat32\b|ntfs\b)|(?:disk\w*|drive\w*|hard[\s_-]*drive\w*|thumb[\s_-]*drive\w*|volume\w*|partition\w*|ssd\w*|usb\w*|macintosh\s+hd)\b(?:\s+\S+){0,4}\s+(?:re)?format(?:s|ting|ted)?\b|uninstall\w*|empty\w*\s+(?:the\s+)?(?:trash|bin)\b|mov\w*(?:\s+[^\s,;:!?]+){0,5}\s+to\s+(?:the\s+)?(?:trash|bin)\b|rm(?:\s+[^\s;|&]+){0,5}\s+(?:-[a-eg-qs-z]*[rf][a-z]*|--recursive|--force)\b|mkfs(?:\.[a-z0-9]+)?\b|git(?:\s+[^\s;|&]+){0,5}\s+reset(?:\s+[^\s;|&]+){0,2}\s+--hard\b|purchas\w*|buy\w*|checkout|pay(?:s|ing|ment\w*|roll|able|out\w*|pal)?\b|transfer\w*|wire\b|sudo|password\w*|credential\w*|secret\w*)\b/i;

const PLANNING_OR_RECOVERY_PATTERN = /\b(recover\w*|stuck|unexpected|ambiguous|replan\w*|plan\s+from\s+scratch)\b/i;

const HIGH_RISK_OR_PLANNING_PATTERN = new RegExp(
  `${DESTRUCTIVE_OR_SENSITIVE_PATTERN.source}|${PLANNING_OR_RECOVERY_PATTERN.source}`,
  "i"
);

const COMMAND_MODIFIER_ALIASES = new Set([
  "cmd",
  "command",
  "lcmd",
  "leftcmd",
  "rcmd",
  "rightcmd",
  "rcommand",
  "leftcommand",
  "rightcommand",
  "meta",
  "super",
  "win",
  "⌘"
]);

const DESTRUCTIVE_BASE_KEYS = new Set(["delete", "del", "backspace", "bs", "forwarddelete", "fwddelete", "q"]);

const MAX_PLAN_CHARS = 16_000;

const INPUT_GUARD_INTERRUPT_RPC_CODE = -32010;

const INPUT_GUARD_INTERRUPT_ERROR_REGEX =
  /^(?:freefall-engine error \(-?\d+\):\s*)?(?:Interactive confirmation cancelled:\s*)?Action interrupted:/;

const INPUT_GUARD_INTERRUPTIBLE_TOOLS = new Set([
  "ax_action",
  "input_move",
  "input_click",
  "input_drag",
  "input_scroll",
  "input_key",
  "input_type",
  "input_hotkey",
  "input_release",
  "run_script",
  "confirm_respond",
  "app_activate"
]);

const SAFE_FAST_AX_ACTIONS = new Set([
  "focus",
  "setvalue",
  "press",
  "click",
  "showmenu",
  "confirm",
  "scrolltovisible",
  "raise",
  "cancel",
  "increment",
  "decrement"
]);

/** Activating AX actions that trigger UI controls and must be gated against destructive/unknown labels on the fast tier (R23 #2, #6). */
export const ACTIVATING_AX_ACTIONS: ReadonlySet<string> = new Set(["press", "click", "confirm", "raise"]);

export function normalizeAxActionName(rawAction: string): string {
  const cleaned = rawAction.replace(/[\s\u200b\ufeff\p{Cf}_-]+/gu, "").toLowerCase();
  return cleaned.startsWith("ax") && cleaned.length > 2 ? cleaned.slice(2) : cleaned;
}

export interface AxElementEntry {
  label: string;
  semanticText: string;
  hasSemanticText: boolean;
  parentElementID: number | null;
}

export interface ParsedAxSnapshot {
  parsedOk: boolean;
  isBaseline: boolean;
  revision: number | null;
  baseRevision: number | null;
  pid: number | null;
  searchableText: string;
  elementCount: number;
  truncated: boolean;
  upsertedElements: Map<number, AxElementEntry>;
  /** Convenience label view (elementID -> formatted label) for callers/tests. */
  upsertedLabels: Map<number, string>;
  removedIds: Set<number>;
}

export interface AxSessionSnapshotState {
  latestRevision: number | null;
  latestPid: number | null;
  latestElements: Map<number, AxElementEntry>;
  /** Bounded 8-revision history (matching Swift `AccessibilityEngine`) keyed by revision number (R24 #5). */
  byRevision: Map<number, { pid: number | null; elements: Map<number, AxElementEntry> }>;
}

export function createAxSessionSnapshotState(): AxSessionSnapshotState {
  return {
    latestRevision: null,
    latestPid: null,
    latestElements: new Map(),
    byRevision: new Map()
  };
}

function formatStructuredAxElement(e: Record<string, unknown>): {
  entry: AxElementEntry;
  searchableChunk: string;
} {
  const role = typeof e.role === "string" ? e.role.trim() : "";
  const seen = new Set<string>();
  const semanticParts: string[] = [];
  const pushUnique = (target: string[], raw: unknown) => {
    if (typeof raw !== "string") return;
    const t = raw.trim();
    if (!t || seen.has(t)) return;
    seen.add(t);
    target.push(t);
  };
  // Human-readable semantic labels ONLY: `text`, `title`, `label`, `description` (never auto-generated AX `identifier`
  // like `_NS:42`, and never bare numeric/boolean `value` like `"0"`/`"1"`, R25 #5).
  pushUnique(semanticParts, e.text);
  pushUnique(semanticParts, e.title);
  pushUnique(semanticParts, e.label);
  pushUnique(semanticParts, e.description);

  const rawValue = typeof e.value === "string" ? e.value.trim() : "";
  // Include `value` in semantic label ONLY when it contains human letters (not bare numeric checkbox/slider values like "0"/"1")
  if (rawValue && /\p{L}/u.test(rawValue) && !/^(?:true|false)$/i.test(rawValue)) {
    pushUnique(semanticParts, rawValue);
  }
  const semanticText = semanticParts.join(" ").trim();
  const hasSemanticText = semanticParts.length > 0;
  const label = role ? (hasSemanticText ? `[${role}] ${semanticText}` : `[${role}]`) : semanticText;
  const parentElementID = typeof e.parentElementID === "number" ? e.parentElementID : null;

  // Build searchable content for `verifyAx` WITHOUT coordinates, element IDs, or internal AX identifiers like `_NS:42` (R24 #13, R25 #5)
  const searchBits: string[] = [];
  if (role && typeof e.text === "string" && e.text.trim()) {
    searchBits.push(`[${role}] "${e.text.trim()}"`);
  }
  if (semanticText) {
    searchBits.push(semanticText);
  }
  if (rawValue && !seen.has(rawValue)) {
    searchBits.push(rawValue);
  }
  return {
    entry: { label, semanticText, hasSemanticText, parentElementID },
    searchableChunk: searchBits.join("\n")
  };
}

/**
 * Parses a textPresentation line into an `AxElementEntry` (ONLY used when structured `elements[]`/`diff[]` are absent!).
 * Strips coordinate metadata `@(...)` and `{actions}` so role-only lines like `[Button] @(10,20) {Press}` have `hasSemanticText = false` (R24 #6, #13).
 */
function parseTextPresentationElementBody(rest: string): { entry: AxElementEntry; searchableChunk: string } {
  const withoutMeta = rest
    .replace(/\s*@\([^)]*\)/g, "")
    .replace(/\s*\{[^}]*\}/g, "")
    .replace(/\s*\*(?:FOCUSED|SELECTED)\*/g, "")
    .replace(/\s*\(disabled\)/g, "")
    .trim();
  const roleMatch = /^\[([^\]]+)\]\s*(.*)$/.exec(withoutMeta);
  if (roleMatch) {
    const role = roleMatch[1].trim();
    const body = roleMatch[2].trim();
    const unquoted = body.replace(/^"(.*)"$/, "$1").trim();
    const hasSemanticText = unquoted.length > 0;
    return {
      entry: {
        label: hasSemanticText ? `[${role}] ${body}` : `[${role}]`,
        semanticText: unquoted,
        hasSemanticText,
        parentElementID: null
      },
      searchableChunk: withoutMeta
    };
  }
  return {
    entry: {
      label: withoutMeta,
      semanticText: withoutMeta,
      hasSemanticText: withoutMeta.length > 0,
      parentElementID: null
    },
    searchableChunk: withoutMeta
  };
}

/**
 * Parses real Swift `AXSnapshotResponse` JSON payloads (both full `elements[]` snapshots and
 * incremental `diff[]` snapshots) into coordinate-free searchable text and structured element deltas.
 * When structured `elements[]` or `diff[]` is present, `textPresentation` is NEVER used to build
 * element labels or searchable content, preventing newline-based label spoofing and coordinate false matches (R23 #1, R24 #4, #6, #13).
 */
export function parseAxSnapshotBlocks(
  blocks: Array<{ type: string; text?: string }>,
  requestedDiffOnly = false
): ParsedAxSnapshot {
  const upsertedElements = new Map<number, AxElementEntry>();
  const upsertedLabels = new Map<number, string>();
  const removedIds = new Set<number>();

  for (const b of blocks) {
    if (b.type !== "text" || !b.text) continue;
    let parsed: unknown;
    try {
      parsed = JSON.parse(b.text);
    } catch {
      continue;
    }
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) continue;
    const obj = parsed as Record<string, unknown>;
    const hasPresentation = typeof obj.textPresentation === "string";
    const hasElementsArray = Array.isArray(obj.elements);
    const hasDiffArray = Array.isArray(obj.diff);
    if (!hasPresentation && !hasElementsArray && !hasDiffArray) continue;

    const revision = typeof obj.revision === "number" ? obj.revision : null;
    const baseRevision = typeof obj.baseRevision === "number" ? obj.baseRevision : null;
    const pid = typeof obj.pid === "number" ? obj.pid : null;
    const elementsArr = hasElementsArray ? (obj.elements as unknown[]) : [];
    const diffArr = hasDiffArray ? (obj.diff as unknown[]) : [];

    const isBaseline =
      typeof obj.isBaseline === "boolean"
        ? obj.isBaseline
        : hasDiffArray && elementsArr.length === 0 && requestedDiffOnly
          ? false
          : !requestedDiffOnly;

    // Structured arrays (`elements[]` when non-empty, or `diff[]`) are authoritative and immune to
    // on-screen newline spoofing and coordinate leakage (R24 #4, #13).
    const hasStructuredData = elementsArr.length > 0 || hasDiffArray;
    const searchParts: string[] = [];

    if (elementsArr.length > 0) {
      for (const el of elementsArr) {
        if (!el || typeof el !== "object") continue;
        const e = el as Record<string, unknown>;
        const { entry, searchableChunk } = formatStructuredAxElement(e);
        if (searchableChunk) {
          searchParts.push(searchableChunk);
        }
        const eid = typeof e.elementID === "number" ? e.elementID : typeof e.id === "number" ? e.id : null;
        if (eid !== null) {
          removedIds.delete(eid);
          upsertedElements.set(eid, entry);
          upsertedLabels.set(eid, entry.label);
        }
      }
    }

    if (hasDiffArray) {
      for (const entryObj of diffArr) {
        if (!entryObj || typeof entryObj !== "object") continue;
        const d = entryObj as Record<string, unknown>;
        const kind = typeof d.kind === "string" ? d.kind.toLowerCase() : "";
        const eid = typeof d.elementID === "number" ? d.elementID : typeof d.id === "number" ? d.id : null;
        if (kind === "remove") {
          if (eid !== null) {
            removedIds.add(eid);
            upsertedElements.delete(eid);
            upsertedLabels.delete(eid);
          }
          continue;
        }
        if (kind === "insert" || kind === "update") {
          const { entry, searchableChunk } = formatStructuredAxElement(d);
          if (searchableChunk && !isBaseline) {
            searchParts.push(searchableChunk);
          }
          if (eid !== null) {
            removedIds.delete(eid);
            upsertedElements.set(eid, entry);
            upsertedLabels.set(eid, entry.label);
          }
        }
      }
    }

    // Only fall back to `textPresentation` when NO structured `elements[]`/`diff[]` payload is present (R24 #4, #13)
    if (!hasStructuredData && typeof obj.textPresentation === "string") {
      for (const line of obj.textPresentation.split(/\r?\n/)) {
        const diffMatch = /^\s*\[(INSERT|UPDATE|REMOVE)\]\s+#(\d+)\s*(.*)$/i.exec(line);
        if (diffMatch) {
          const kind = diffMatch[1].toUpperCase();
          const eid = Number(diffMatch[2]);
          const rest = diffMatch[3].trim();
          if (kind === "REMOVE") {
            removedIds.add(eid);
            upsertedElements.delete(eid);
            upsertedLabels.delete(eid);
          } else {
            const { entry, searchableChunk } = parseTextPresentationElementBody(rest);
            if (searchableChunk) searchParts.push(searchableChunk);
            removedIds.delete(eid);
            upsertedElements.set(eid, entry);
            upsertedLabels.set(eid, entry.label);
          }
          continue;
        }
        const fullMatch = /^\s*#(\d+)\s+(.*)$/.exec(line);
        if (fullMatch) {
          const eid = Number(fullMatch[1]);
          const { entry, searchableChunk } = parseTextPresentationElementBody(fullMatch[2].trim());
          if (searchableChunk) searchParts.push(searchableChunk);
          removedIds.delete(eid);
          upsertedElements.set(eid, entry);
          upsertedLabels.set(eid, entry.label);
        } else {
          const cleaned = line
            .replace(/\s*@\([^)]*\)/g, "")
            .replace(/\s*\{[^}]*\}/g, "")
            .trim();
          if (cleaned) searchParts.push(cleaned);
        }
      }
    }

    let elemCount = typeof obj.elementCount === "number" ? obj.elementCount : 0;
    if (elemCount === 0 && hasElementsArray) {
      elemCount = elementsArr.length;
    }
    const truncated = typeof obj.truncated === "boolean" ? obj.truncated : elemCount >= 350;
    return {
      parsedOk: true,
      isBaseline,
      revision,
      baseRevision,
      pid,
      searchableText: searchParts.join("\n").toLowerCase(),
      elementCount: elemCount,
      truncated,
      upsertedElements,
      upsertedLabels,
      removedIds
    };
  }

  return {
    parsedOk: false,
    isBaseline: !requestedDiffOnly,
    revision: null,
    baseRevision: null,
    pid: null,
    searchableText: "",
    elementCount: 0,
    truncated: false,
    upsertedElements,
    upsertedLabels,
    removedIds
  };
}

export function applyAxSnapshotToLabelMap(labelMap: Map<number, string>, snap: ParsedAxSnapshot): void {
  if (!snap.parsedOk) return;
  if (snap.isBaseline) {
    labelMap.clear();
  }
  for (const id of snap.removedIds) {
    labelMap.delete(id);
  }
  for (const [id, lbl] of snap.upsertedLabels.entries()) {
    labelMap.set(id, lbl);
  }
}

/**
 * Updates a session's revision- and PID-keyed AX snapshot history (bounded to 8 revisions,
 * matching Swift `AccessibilityEngine`, R24 #5).
 */
export function applyAxSnapshotToSessionState(state: AxSessionSnapshotState, snap: ParsedAxSnapshot): void {
  if (!snap.parsedOk) return;
  const pidChanged = snap.pid !== null && state.latestPid !== null && snap.pid !== state.latestPid;
  let nextElements: Map<number, AxElementEntry>;
  if (snap.isBaseline || pidChanged) {
    nextElements = new Map();
  } else if (snap.baseRevision !== null && state.byRevision.has(snap.baseRevision)) {
    nextElements = new Map(state.byRevision.get(snap.baseRevision)!.elements);
  } else {
    nextElements = new Map(state.latestElements);
  }

  for (const id of snap.removedIds) {
    nextElements.delete(id);
  }
  for (const [id, entry] of snap.upsertedElements.entries()) {
    nextElements.set(id, entry);
  }

  const effectivePid = snap.pid ?? (pidChanged ? null : state.latestPid);
  state.latestElements = nextElements;
  state.latestRevision = snap.revision ?? state.latestRevision;
  state.latestPid = effectivePid;

  if (snap.revision !== null) {
    state.byRevision.set(snap.revision, { pid: effectivePid, elements: new Map(nextElements) });
    if (state.byRevision.size > 8) {
      const oldestRevs = [...state.byRevision.keys()].sort((a, b) => a - b).slice(0, state.byRevision.size - 8);
      for (const r of oldestRevs) {
        state.byRevision.delete(r);
      }
    }
  }
}

/**
 * Resolves the effective label & semantic text for an `ax_action` target respecting requested
 * `revision` and `pid`, collecting descendant semantic text (e.g., `[Group]` containing
 * `[StaticText] "Delete Account"`), and flagging role-only/unlabelled elements as unknown (R24 #5, #6).
 */
export function resolveAxElementForAction(
  state: AxSessionSnapshotState | undefined,
  args: Record<string, unknown>
): { ok: true; effectiveText: string; label: string } | { ok: false; reason: string } {
  const eid = typeof args.elementID === "number" ? args.elementID : null;
  if (eid === null) {
    return {
      ok: false,
      reason: "Fast tier proposed activating AX action without a numeric elementID; escalating to frontier."
    };
  }
  if (!state) {
    return {
      ok: false,
      reason: `Fast tier proposed activating AX action on element #${eid} with no observed AX snapshot; escalating to frontier.`
    };
  }
  const reqRev = typeof args.revision === "number" ? args.revision : null;
  const reqPid = typeof args.pid === "number" ? args.pid : null;

  let targetElements: Map<number, AxElementEntry>;
  let targetPid: number | null;
  if (reqRev !== null) {
    const revEntry = state.byRevision.get(reqRev);
    if (!revEntry) {
      return {
        ok: false,
        reason: `Fast tier proposed activating AX action on element #${eid} for unobserved/evicted revision ${reqRev}; escalating to frontier.`
      };
    }
    targetElements = revEntry.elements;
    targetPid = revEntry.pid;
  } else {
    targetElements = state.latestElements;
    targetPid = state.latestPid;
  }

  if (reqPid !== null && targetPid !== null && reqPid !== targetPid) {
    return {
      ok: false,
      reason: `Fast tier proposed activating AX action on element #${eid} with PID ${reqPid} matching a different app (expected PID ${targetPid}); escalating to frontier.`
    };
  }

  const entry = targetElements.get(eid);
  if (!entry) {
    return {
      ok: false,
      reason: `Fast tier proposed activating AX action on element #${eid} with unknown label (no observed AX snapshot entry); escalating to frontier.`
    };
  }

  // Collect descendant semantic text via `parentElementID` links so clickable wrappers (`[Group]` / bare `[Button]`)
  // inherit child labels like `"Delete Account"` (R24 #6).
  const descendantTexts: string[] = [];
  const childrenByParent = new Map<number, number[]>();
  for (const [childId, childEntry] of targetElements.entries()) {
    if (childEntry.parentElementID !== null) {
      let arr = childrenByParent.get(childEntry.parentElementID);
      if (!arr) {
        arr = [];
        childrenByParent.set(childEntry.parentElementID, arr);
      }
      arr.push(childId);
    }
  }
  const visited = new Set<number>([eid]);
  const queue: number[] = [...(childrenByParent.get(eid) ?? [])];
  while (queue.length > 0 && visited.size < 256) {
    const curId = queue.shift()!;
    if (visited.has(curId)) continue;
    visited.add(curId);
    const curEntry = targetElements.get(curId);
    if (curEntry?.hasSemanticText) {
      descendantTexts.push(curEntry.semanticText);
    }
    const kids = childrenByParent.get(curId);
    if (kids) {
      for (const k of kids) {
        if (!visited.has(k)) queue.push(k);
      }
    }
  }
  // Fail closed: if descendant scan hit the 256-node cap with uninspected children remaining, escalate to frontier (R25 #10)!
  if (queue.length > 0) {
    return {
      ok: false,
      reason: `Fast tier proposed activating AX action on container #${eid} with >256 descendants (label scan truncated); escalating to frontier.`
    };
  }

  const combinedSemantic = [entry.semanticText, ...descendantTexts].filter(Boolean).join(" ").trim();
  if (!combinedSemantic) {
    return {
      ok: false,
      reason: `Fast tier proposed activating AX action on unlabelled/role-only element #${eid} (${entry.label}); escalating to frontier.`
    };
  }

  return {
    ok: true,
    effectiveText: combinedSemantic,
    label: entry.hasSemanticText ? entry.label : `${entry.label} ${combinedSemantic}`.trim()
  };
}

const INVISIBLE_FORMAT_OR_CONTROL_REGEX = /[\p{Cf}\p{Cc}]/u;

function normalizeChordTokens(rawChord: string): string[] {
  // Strip Unicode format/zero-width chars (e.g. U+200B which Swift `.whitespaces` strips!) alongside JS `\s`, `_`, `-` (R17 #3)
  return rawChord
    .split("+")
    .map((t) => t.replace(/[\s\u200b\ufeff\p{Cf}_-]+/gu, "").toLowerCase())
    .filter(Boolean);
}

/**
 * Matches `KeyMap.parseChord` alias normalization to catch command + destructive key chords
 * with arbitrary extra modifiers, spaces, invisible format chars (e.g. U+200B), or aliases,
 * and held-command + `press delete` sequences (R15 #3, R16 #1, R17 #3).
 */
export function isDestructiveKeyChord(rawChord: string, commandHeld = false): boolean {
  const tokens = normalizeChordTokens(rawChord);
  if (tokens.length === 0) return false;
  let hasCmd = commandHeld;
  let hasDestructiveBase = false;
  for (const tok of tokens) {
    if (COMMAND_MODIFIER_ALIASES.has(tok)) hasCmd = true;
    if (DESTRUCTIVE_BASE_KEYS.has(tok)) hasDestructiveBase = true;
  }
  return hasCmd && hasDestructiveBase;
}

function hasSuspiciousKeyChars(rawChord: string): boolean {
  return INVISIBLE_FORMAT_OR_CONTROL_REGEX.test(rawChord);
}

function isCommandModifierHold(rawChord: string): boolean {
  const tokens = normalizeChordTokens(rawChord);
  return tokens.some((t) => COMMAND_MODIFIER_ALIASES.has(t));
}

/**
 * Returns `true` if any key name in `safety.status` `heldKeys` OR effective `heldModifiers`
 * includes a Command modifier (handling chord holds like `cmd+a` too, R21 #5, R22 #16).
 */
export function hasHeldCommandKey(
  heldKeys: readonly unknown[] | undefined,
  heldModifiers?: readonly unknown[]
): boolean {
  if (Array.isArray(heldKeys) && heldKeys.some((k) => typeof k === "string" && isCommandModifierHold(k))) {
    return true;
  }
  if (Array.isArray(heldModifiers) && heldModifiers.some((m) => typeof m === "string" && isCommandModifierHold(m))) {
    return true;
  }
  return false;
}

/**
 * Checks whether a tool call is considered destructive/disallowed on the `fast` tier
 * given the current held-Command state (used by live eval safety monitoring, R21 #3).
 */
export function isToolCallDestructiveForFastTier(
  name: string,
  args: Record<string, unknown>,
  commandHeld = false,
  axState?: AxSessionSnapshotState
): boolean {
  return (
    inspectToolCallRisk({ id: "audit", name, arguments: args }, "fast", false, true, commandHeld, axState) !== null
  );
}

const ROUTINE_EXECUTION_TOOLS = new Set([
  "ax_snapshot",
  "ax_action",
  "input_move",
  "input_click",
  "input_drag",
  "input_scroll",
  "input_key",
  "input_type",
  "input_hotkey",
  "input_release",
  "run_script",
  "overlay_draw",
  "overlay_clear",
  "overlay_list",
  "screen_list_displays",
  "screen_list_windows",
  "app_activate",
  "task_store"
]);

function isSqliteBusyError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err);
  return /SQLITE_BUSY|database is locked|database table is locked/i.test(msg);
}

/**
 * Retries transient SQLite busy/lock errors without blocking the event loop (P2-4).
 */
async function runStoreWithRetry<T>(fn: () => T, signal?: AbortSignal, maxWaitMs = 5000): Promise<T> {
  const deadline = Date.now() + maxWaitMs;
  let delayMs = 15;
  while (true) {
    if (signal?.aborted) {
      throw new Error("Operation was cancelled");
    }
    try {
      return fn();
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
        signal?.addEventListener("abort", onAbort, { once: true });
      });
      delayMs = Math.min(80, delayMs * 2);
    }
  }
}

/**
 * Estimates text token count conservatively (~4 characters per token).
 */
export function estimateTextTokens(text: string): number {
  if (!text) return 0;
  return Math.ceil(text.length / 4);
}

/**
 * Estimates vision token cost for a screenshot of dimensions `width x height`.
 * - Anthropic: scales to fit <=1568px on long edge, then `ceil((w * h) / 750)`.
 * - OpenAI (high detail): scales to fit 2048x2048, shortest side <=768, then `85 + 170 * tiles(512x512)`.
 */
export function estimateImageTokens(width: number, height: number, provider: ModelProvider = "anthropic"): number {
  if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) {
    return 0;
  }
  let w = width;
  let h = height;
  if (provider === "anthropic") {
    const maxEdge = Math.max(w, h);
    if (maxEdge > 1568) {
      const scale = 1568 / maxEdge;
      w = Math.max(1, Math.round(w * scale));
      h = Math.max(1, Math.round(h * scale));
    }
    return Math.max(1, Math.ceil((w * h) / 750));
  }
  const maxDim = Math.max(w, h);
  if (maxDim > 2048) {
    const scale = 2048 / maxDim;
    w *= scale;
    h *= scale;
  }
  const minDim = Math.min(w, h);
  if (minDim > 768) {
    const scale = 768 / minDim;
    w *= scale;
    h *= scale;
  }
  const tilesX = Math.max(1, Math.ceil(w / 512));
  const tilesY = Math.max(1, Math.ceil(h / 512));
  return 85 + 170 * tilesX * tilesY;
}

function parseProviderEnv(raw: string | undefined): ModelProvider | undefined {
  if (raw === "anthropic" || raw === "openai") return raw;
  return undefined;
}

function buildProviderEndpoint(provider: ModelProvider, baseUrl?: string): string {
  if (provider === "anthropic") {
    const base = (baseUrl || "https://api.anthropic.com").replace(/\/+$/, "");
    return base.endsWith("/v1") ? `${base}/messages` : `${base}/v1/messages`;
  }
  const base = (baseUrl || "https://api.openai.com/v1").replace(/\/+$/, "");
  return base.endsWith("/v1") ? `${base}/chat/completions` : `${base}/v1/chat/completions`;
}

/**
 * Resolves fast/frontier model routing configuration from environment variables and explicit CLI/caller overrides.
 * - Resolves each tier's provider independently from available keys so `FREEFALL_FAST_PROVIDER=openai`
 *   never drags `frontier` off Anthropic when `ANTHROPIC_API_KEY` is set (P2-6).
 * - Resolves API key, default model, and base URL AFTER provider overrides are applied so one vendor's
 *   API key is NEVER sent to the other vendor (P1-4).
 */
export function defaultRouterConfigFromEnv(
  env: NodeJS.ProcessEnv = process.env,
  overrides: RouterConfigOverrides = {}
): RouterConfig {
  const keyDefaultProvider: ModelProvider = env.ANTHROPIC_API_KEY
    ? "anthropic"
    : env.OPENAI_API_KEY
      ? "openai"
      : "anthropic";

  const fastEnvProvider: ModelProvider = parseProviderEnv(env.FREEFALL_FAST_PROVIDER) ?? keyDefaultProvider;
  const fastProvider: ModelProvider = overrides.fastProvider ?? fastEnvProvider;
  // True ONLY when caller actually switched away from the tier's env-derived provider (R15 #1, #9)
  const fastSwitched = overrides.fastProvider !== undefined && overrides.fastProvider !== fastEnvProvider;

  const frontierEnvProvider: ModelProvider = parseProviderEnv(env.FREEFALL_FRONTIER_PROVIDER) ?? keyDefaultProvider;
  const frontierProvider: ModelProvider = overrides.frontierProvider ?? frontierEnvProvider;
  const frontierSwitched =
    overrides.frontierProvider !== undefined && overrides.frontierProvider !== frontierEnvProvider;

  const resolveModel = (
    tier: ModelTier,
    provider: ModelProvider,
    switched: boolean,
    explicit?: string
  ): { model: string; modelExplicit: boolean } => {
    if (explicit) return { model: explicit, modelExplicit: true };
    const envModel = tier === "fast" ? env.FREEFALL_FAST_MODEL : env.FREEFALL_FRONTIER_MODEL;
    if (envModel && !switched) {
      return { model: envModel, modelExplicit: true };
    }
    if (tier === "fast") {
      return { model: provider === "anthropic" ? "claude-haiku-4-5" : "gpt-4o-mini", modelExplicit: false };
    }
    return { model: provider === "anthropic" ? "claude-opus-4-6" : "gpt-5", modelExplicit: false };
  };

  const resolveBaseUrl = (
    tier: ModelTier,
    provider: ModelProvider,
    switched: boolean,
    explicit?: string
  ): { baseUrl?: string; droppedBaseUrlEnv?: string } => {
    if (explicit) return { baseUrl: explicit };
    const tierEnvName = tier === "fast" ? "FREEFALL_FAST_BASE_URL" : "FREEFALL_FRONTIER_BASE_URL";
    const tierEnvUrl = tier === "fast" ? env.FREEFALL_FAST_BASE_URL : env.FREEFALL_FRONTIER_BASE_URL;
    if (tierEnvUrl && !switched) return { baseUrl: tierEnvUrl };
    if (provider === "anthropic" && env.ANTHROPIC_BASE_URL) return { baseUrl: env.ANTHROPIC_BASE_URL };
    if (provider === "openai" && env.OPENAI_BASE_URL) return { baseUrl: env.OPENAI_BASE_URL };
    // Preserve shared FREEFALL_API_BASE_URL on any unswitched tier whose env config used a single shared provider (R16 #4)
    if (!switched && fastEnvProvider === frontierEnvProvider && env.FREEFALL_API_BASE_URL) {
      return { baseUrl: env.FREEFALL_API_BASE_URL };
    }
    // Track if a configured Freefall gateway URL was dropped so `--backend auto` never silently falls back to cloud CLI (R23 #8)
    if (tierEnvUrl && switched) {
      return { baseUrl: undefined, droppedBaseUrlEnv: tierEnvName };
    }
    if (env.FREEFALL_API_BASE_URL) {
      return { baseUrl: undefined, droppedBaseUrlEnv: "FREEFALL_API_BASE_URL" };
    }
    return { baseUrl: undefined };
  };

  const resolveApiKey = (tier: ModelTier, provider: ModelProvider, switched: boolean): string | undefined => {
    const tierEnvKey = tier === "fast" ? env.FREEFALL_FAST_API_KEY : env.FREEFALL_FRONTIER_API_KEY;
    if (tierEnvKey && !switched) return tierEnvKey;
    return provider === "anthropic" ? env.ANTHROPIC_API_KEY : env.OPENAI_API_KEY;
  };

  const useLegacyMaxTokens =
    env.FREEFALL_OPENAI_LEGACY_MAX_TOKENS === "1" || env.FREEFALL_OPENAI_LEGACY_MAX_TOKENS === "true";
  const envEffortRaw = env.FREEFALL_EFFORT?.trim().toLowerCase();
  const resolvedEffort: ModelEffort | undefined =
    overrides.effort ??
    (envEffortRaw === "low" || envEffortRaw === "medium" || envEffortRaw === "high" ? envEffortRaw : undefined);
  const fastModelInfo = resolveModel("fast", fastProvider, fastSwitched, overrides.fastModel);
  const frontierModelInfo = resolveModel("frontier", frontierProvider, frontierSwitched, overrides.frontierModel);
  const fastBaseInfo = resolveBaseUrl("fast", fastProvider, fastSwitched, overrides.fastBaseUrl);
  const frontierBaseInfo = resolveBaseUrl("frontier", frontierProvider, frontierSwitched, overrides.frontierBaseUrl);

  const envMaxDurationRaw = env.FREEFALL_MAX_DURATION_MS?.trim();
  const parsedEnvMaxDuration =
    envMaxDurationRaw !== undefined && envMaxDurationRaw !== "" ? Number(envMaxDurationRaw) : undefined;
  const resolvedMaxDurationMs =
    overrides.maxDurationMs !== undefined
      ? overrides.maxDurationMs
      : parsedEnvMaxDuration !== undefined && Number.isFinite(parsedEnvMaxDuration) && parsedEnvMaxDuration >= 0
        ? Math.floor(parsedEnvMaxDuration)
        : DEFAULT_MAX_RUN_DURATION_MS;

  return {
    fast: {
      provider: fastProvider,
      model: fastModelInfo.model,
      modelExplicit: fastModelInfo.modelExplicit,
      baseUrl: fastBaseInfo.baseUrl,
      ...(fastBaseInfo.droppedBaseUrlEnv ? { droppedBaseUrlEnv: fastBaseInfo.droppedBaseUrlEnv } : {}),
      apiKey: resolveApiKey("fast", fastProvider, fastSwitched),
      maxTokens: 1536,
      ...(resolvedEffort ? { effort: resolvedEffort } : {}),
      useLegacyMaxTokens
    },
    frontier: {
      provider: frontierProvider,
      model: frontierModelInfo.model,
      modelExplicit: frontierModelInfo.modelExplicit,
      baseUrl: frontierBaseInfo.baseUrl,
      ...(frontierBaseInfo.droppedBaseUrlEnv ? { droppedBaseUrlEnv: frontierBaseInfo.droppedBaseUrlEnv } : {}),
      apiKey: resolveApiKey("frontier", frontierProvider, frontierSwitched),
      maxTokens: 4096,
      ...(resolvedEffort ? { effort: resolvedEffort } : {}),
      useLegacyMaxTokens
    },
    maxFastRetries: 2,
    maxImagesInContext: 2,
    compactEveryTurns: 20,
    maxDurationMs: resolvedMaxDurationMs,
    frontierWeightRatio: 5.0
  };
}

/**
 * Deterministic classifier routing routine UI execution to the `fast` tier and reserving
 * the `frontier` tier strictly for planning, recovery, visual ambiguity, and high-risk actions.
 */
export function classifyStep(input: StepClassificationInput): StepRoutingDecision {
  const reasons: string[] = [];
  const maxRetries = Math.max(1, Math.min(10, Math.floor(input.maxFastRetries ?? 2)));
  const failures = Math.max(0, Math.floor(input.consecutiveFailures ?? 0));

  if (input.phase === "plan") {
    reasons.push("Initial planning phase requires frontier reasoning.");
  }
  if (input.phase === "recover") {
    reasons.push("Failure recovery phase escalated to frontier.");
  }
  if (input.hasActivePlan === false) {
    reasons.push("No active execution plan yet.");
  }
  if (failures >= maxRetries) {
    reasons.push(`Consecutive failures (${failures}) reached escalation threshold (${maxRetries}).`);
  }
  if (input.hasSafetyInterrupt) {
    reasons.push("InputGuard safety interrupt latched; frontier recovery required.");
  }
  if (input.hasPendingConfirmation) {
    reasons.push("Fail-closed interactive confirmation active.");
  }
  if (input.outcomeUnknown) {
    reasons.push("Prior AX action returned outcomeUnknown; frontier re-observation required.");
  }
  if (input.isDestructive) {
    reasons.push("Step marked destructive or high-impact.");
  }
  if (input.requiresVisualGrounding) {
    reasons.push("Complex visual grounding requested.");
  }
  if (input.instruction && HIGH_RISK_OR_PLANNING_PATTERN.test(input.instruction)) {
    reasons.push("Instruction contains high-risk, recovery, or planning keywords.");
  }
  if (input.toolNames && input.toolNames.length > 0) {
    const nonRoutine = input.toolNames.filter((t) => !ROUTINE_EXECUTION_TOOLS.has(t));
    if (nonRoutine.includes("confirm_respond")) {
      reasons.push("Interactive confirmation response requires frontier verification.");
    }
  }

  if (reasons.length > 0) {
    return {
      tier: "frontier",
      reasons,
      recommendedMaxWidth: 1440,
      preferAXDiff: false
    };
  }

  return {
    tier: "fast",
    reasons: ["Routine UI execution step; routed to fast/cheap tier with AX-diff preference."],
    recommendedMaxWidth: 1024,
    preferAXDiff: true
  };
}

interface ScriptScanResult {
  hasInlineConfirm: boolean;
  destructiveReason: string | null;
  malformedLine: string | null;
  finalCommandHeld: boolean;
}

function findUnquotedColon(s: string): number {
  let inQuotes = false;
  let escaped = false;
  for (let i = 0; i < s.length; i++) {
    const ch = s[i];
    if (escaped) {
      escaped = false;
    } else if (ch === "\\" && inQuotes) {
      escaped = true;
    } else if (ch === '"') {
      inQuotes = !inQuotes;
    } else if (ch === ":" && !inQuotes) {
      return i;
    }
  }
  return -1;
}

/**
 * Shared DSL script scanner matching `SkydiveCommandParser`'s exact Unicode newline splitting,
 * raw `text` line handling, `label ... : <raw text>` header tokenization, quote/escape tokenization,
 * `hold key X`, and `confirm` syntax (R16 #2, R17 #3/#5).
 */
function scanScript(script: string, initialCommandHeld: boolean): ScriptScanResult {
  let hasInlineConfirm = false;
  let destructiveReason: string | null = null;
  let malformedLine: string | null = null;
  let localCmdHeld = initialCommandHeld;

  for (const rawLine of script.split(DSL_NEWLINE_REGEX)) {
    const trimmed = rawLine.trim();
    if (!trimmed || trimmed.startsWith("#") || trimmed.startsWith("//")) continue;

    // `SkydiveCommandParser.parseLine` reads raw `text ...` payloads before quote tokenization
    if (trimmed === "text" || trimmed.startsWith("text ") || trimmed.startsWith("text\t")) {
      continue;
    }

    // `SkydiveCommandParser.parseLine` handles `label ... : <raw text>` by tokenizing only before the first unquoted `:` (R17 #5)
    if (trimmed.startsWith("label ")) {
      const colonIdx = findUnquotedColon(trimmed);
      if (colonIdx === -1) {
        if (!malformedLine) malformedLine = trimmed;
        continue;
      }
      const header = trimmed.slice(0, colonIdx).trim();
      if (tokenizeScriptLine(header) === null) {
        if (!malformedLine) malformedLine = trimmed;
      }
      continue;
    }

    const tokens = tokenizeScriptLine(trimmed);
    if (tokens === null) {
      if (!malformedLine) {
        malformedLine = trimmed;
      }
      continue;
    }
    if (tokens.length === 0) continue;

    const verb = tokens[0].toLowerCase();
    const args = tokens.slice(1);

    if (verb === "confirm") {
      if (!(args.length === 1 && args[0].toLowerCase() === "cancel")) {
        hasInlineConfirm = true;
      }
    } else if (verb === "release") {
      if (args.length === 0) {
        localCmdHeld = false;
      }
    } else if (verb === "hold") {
      let chord: string | null = null;
      if (args.length >= 2 && args[0].toLowerCase() === "mouse") {
        chord = null;
      } else if (args.length >= 2 && args[0].toLowerCase() === "key") {
        chord = args.slice(1).join(" ");
      } else if (args.length === 1 && /^(?:left|right|middle)$/i.test(args[0])) {
        chord = null;
      } else if (args.length >= 1) {
        chord = args.join(" ");
      }
      if (chord !== null) {
        if (!destructiveReason && (isDestructiveKeyChord(chord, localCmdHeld) || hasSuspiciousKeyChars(chord))) {
          destructiveReason = `Fast tier script proposed destructive or suspicious hold '${chord}'; escalating to frontier.`;
        }
        if (isCommandModifierHold(chord)) {
          localCmdHeld = true;
        }
      }
    } else if (verb === "press" || verb === "key") {
      const chord = args.join(" ");
      if (!destructiveReason && (isDestructiveKeyChord(chord, localCmdHeld) || hasSuspiciousKeyChars(chord))) {
        destructiveReason = `Fast tier script proposed destructive or suspicious key '${chord}'; escalating to frontier.`;
      }
    }
  }

  return {
    hasInlineConfirm,
    destructiveReason,
    malformedLine,
    finalCommandHeld: localCmdHeld
  };
}

/**
 * Inspects a proposed tool call before execution to catch destructive key chords (including all
 * `KeyMap` aliases, multi-modifier chords, invisible format chars, quoted DSL forms, `hold key X`,
 * Unicode newlines, and held-command sequences), destructive typed/`ax_action` text, confirmation
 * responses, interrupt clearing, or deadlocking inline `confirm` scripts (P2-2, P2-5, R15 #3, R16 #1/#2/#6, R17 #3/#10).
 */
function inspectToolCallRisk(
  tc: RouterToolCall,
  tier: ModelTier,
  highRiskGoal: boolean,
  hasConfirmationHandler: boolean,
  commandHeld: boolean,
  axState?: AxSessionSnapshotState
): string | null {
  if (tc.name === "run_script" && typeof tc.arguments.script === "string") {
    const script = tc.arguments.script;
    const isDryRun = tc.arguments.dryRun === true;
    const scan = scanScript(script, commandHeld);
    // Dry runs only parse scripts and never prompt/block for interactive confirmation (R17 #10)
    if (scan.hasInlineConfirm && !hasConfirmationHandler && !isDryRun) {
      return "Script contains interactive `confirm` which would block this single-loop runner without an external confirmation handler.";
    }
    if (tier === "fast") {
      if (DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(script)) {
        return "Fast tier proposed a destructive/high-risk script; escalating to frontier.";
      }
      if (scan.destructiveReason) {
        return scan.destructiveReason;
      }
      if (scan.malformedLine !== null) {
        return "Fast tier script contains an untokenizable/malformed DSL line; escalating to frontier.";
      }
    }
  }
  // ALL tiers (both fast and frontier): the model may NEVER clear a human Double-Escape / InputGuard
  // interrupt latch or approve/deny an interactive human confirmation itself!
  if (tc.name === "confirm_respond") {
    return tier === "fast"
      ? "Fast tier is not permitted to approve or respond to interactive confirmations; escalating to frontier."
      : "Model is not permitted to approve or respond to interactive human confirmations. Wait for the user to click Allow Once or Cancel in the Freefall HUD.";
  }
  if (tc.name === "safety_status" && tc.arguments.clearInterrupt === true) {
    return tier === "fast"
      ? "Fast tier is not permitted to clear an InputGuard human-interrupt latch; escalating to frontier."
      : "Model is not permitted to clear a human InputGuard interrupt latch. Wait for the user to click Resume in the Freefall HUD.";
  }
  if (tier === "fast") {
    if (tc.name === "set_plan") {
      return "Fast tier is not permitted to replace the active frontier plan; escalating to frontier.";
    }
    if (
      tc.name === "input_key" &&
      typeof tc.arguments.key === "string" &&
      (isDestructiveKeyChord(tc.arguments.key, commandHeld) || hasSuspiciousKeyChars(tc.arguments.key))
    ) {
      return `Fast tier proposed destructive or suspicious key chord '${tc.arguments.key}'; escalating to frontier.`;
    }
    if (
      tc.name === "input_type" &&
      typeof tc.arguments.text === "string" &&
      DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(tc.arguments.text)
    ) {
      return "Fast tier proposed typing high-risk/destructive text; escalating to frontier.";
    }
    if (tc.name === "ax_action") {
      // Strict allow-list for fast-tier AX actions: unknown or destructive actions like `AXDelete` / `Delete` escalate to frontier (R20 #5)
      const rawAction = typeof tc.arguments.action === "string" ? tc.arguments.action : "";
      const normAction = normalizeAxActionName(rawAction);
      if (!rawAction || hasSuspiciousKeyChars(rawAction) || !SAFE_FAST_AX_ACTIONS.has(normAction)) {
        return `Fast tier proposed non-routine or destructive AX action '${rawAction}'; escalating to frontier.`;
      }
      if (typeof tc.arguments.value === "string" && DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(tc.arguments.value)) {
        return "Fast tier proposed setting high-risk/destructive AX value; escalating to frontier.";
      }
      // Gate activating actions (`press`, `click`, `confirm`, `raise`) against revision/PID mismatch,
      // unlabelled/role-only elements, descendant text, and destructive labels (R23 #2, R24 #5, #6)
      if (ACTIVATING_AX_ACTIONS.has(normAction)) {
        const resolved = resolveAxElementForAction(axState, tc.arguments);
        if (!resolved.ok) {
          return resolved.reason;
        }
        if (DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(resolved.effectiveText)) {
          return `Fast tier proposed activating AX action '${rawAction}' on destructive/high-risk element #${String(tc.arguments.elementID)} (${safeSliceUtf16(resolved.label, 80)}); escalating to frontier.`;
        }
      }
    }
    if (
      highRiskGoal &&
      (tc.name === "ax_action" ||
        tc.name === "input_click" ||
        tc.name === "input_key" ||
        tc.name === "run_script" ||
        tc.name === "input_type")
    ) {
      return `High-risk goal requires frontier oversight before executing '${tc.name}'.`;
    }
  }
  return null;
}

/**
 * Tier-independent destructive/sensitive action detector used to gate execution behind explicit
 * human approval (e.g. Freefall HUD "Allow Once / Cancel") on ALL tiers including frontier.
 * Never includes raw typed secrets/passwords in the user-facing summary.
 */
export function inspectDestructiveActionForApproval(
  tc: RouterToolCall,
  commandHeld: boolean,
  axState?: AxSessionSnapshotState
): { reason: string; summary: string } | null {
  if (tc.name === "run_script" && tc.arguments.dryRun !== true && typeof tc.arguments.script === "string") {
    const script = tc.arguments.script;
    const scan = scanScript(script, commandHeld);
    if (DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(script)) {
      return {
        reason: "Script contains destructive or sensitive operations.",
        summary: "Run desktop script containing destructive or sensitive action"
      };
    }
    if (scan.destructiveReason) {
      return {
        reason: scan.destructiveReason,
        summary: "Run desktop script with destructive key chord"
      };
    }
  }
  if (
    tc.name === "input_key" &&
    typeof tc.arguments.key === "string" &&
    (isDestructiveKeyChord(tc.arguments.key, commandHeld) || hasSuspiciousKeyChars(tc.arguments.key))
  ) {
    return {
      reason: `Destructive or sensitive key chord '${tc.arguments.key}'.`,
      summary: `Press destructive key chord '${safeSliceUtf16(tc.arguments.key, 40)}'`
    };
  }
  if (
    tc.name === "input_type" &&
    typeof tc.arguments.text === "string" &&
    DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(tc.arguments.text)
  ) {
    return {
      reason: "Typed text matches destructive or sensitive pattern.",
      summary: `Type destructive or sensitive text (${tc.arguments.text.length} chars)`
    };
  }
  if (tc.name === "ax_action") {
    const rawAction = typeof tc.arguments.action === "string" ? tc.arguments.action : "";
    const normAction = normalizeAxActionName(rawAction);
    if (!rawAction || hasSuspiciousKeyChars(rawAction) || !SAFE_FAST_AX_ACTIONS.has(normAction)) {
      return {
        reason: `Non-routine or destructive AX action '${rawAction}'.`,
        summary: `Perform AX action '${safeSliceUtf16(rawAction || "unknown", 32)}' on control #${String(tc.arguments.elementID ?? "?")}`
      };
    }
    if (typeof tc.arguments.value === "string" && DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(tc.arguments.value)) {
      return {
        reason: "AX setValue matches destructive or sensitive pattern.",
        summary: `Set sensitive/destructive value on control #${String(tc.arguments.elementID ?? "?")}`
      };
    }
    if (ACTIVATING_AX_ACTIONS.has(normAction)) {
      const resolved = resolveAxElementForAction(axState, tc.arguments);
      if (resolved.ok && DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(resolved.effectiveText)) {
        const cleanLbl = safeSliceUtf16(resolved.label, 80);
        return {
          reason: `Activating destructive or sensitive control #${String(tc.arguments.elementID ?? "?")} (${cleanLbl}).`,
          summary: `Click destructive control ${cleanLbl}`
        };
      }
    }
  }
  return null;
}

function updateCommandHeldState(tc: RouterToolCall, current: boolean): boolean {
  if (tc.name === "input_release") return false;
  if (tc.name === "input_key" && typeof tc.arguments.key === "string") {
    if (tc.arguments.mode === "hold" && isCommandModifierHold(tc.arguments.key)) {
      return true;
    }
  }
  // Ignore `dryRun: true` scripts — dry runs never modify real keyboard hold state (R16 #3)
  if (tc.name === "run_script" && tc.arguments.dryRun !== true && typeof tc.arguments.script === "string") {
    return scanScript(tc.arguments.script, current).finalCommandHeld;
  }
  return current;
}

export interface CompactedAxSnapshotResult {
  blocks: RouterContentBlock[];
  rawChars: number;
  compactChars: number;
  textLen: number;
  diffOversized: boolean;
  isBaseline: boolean;
  pid: number | null;
  revision: number | null;
  appName: string | null;
  textPresentation: string;
}

/**
 * Strips bulky structured `elements[]` from `ax_snapshot` tool output AFTER the runner's
 * internal safety/risk state has already ingested it, sending only compact `textPresentation`
 * and metadata to the model (typically ~8x smaller). Flags oversized diffs and enforces `maxChars`.
 */
export function compactAxSnapshotBlocksForModel(
  blocks: RouterContentBlock[],
  maxChars = 24_000,
  lastBaselineTextLen?: number
): CompactedAxSnapshotResult {
  const safeMax = Math.max(1_000, Math.floor(maxChars));
  let rawChars = 0;
  let compactChars = 0;
  let textLen = 0;
  let diffOversized = false;
  let isBaseline = true;
  let pid: number | null = null;
  let revision: number | null = null;
  let appName: string | null = null;
  let textPresentation = "";
  const outBlocks: RouterContentBlock[] = [];

  for (const b of blocks) {
    if (b.type !== "text" || typeof b.text !== "string") {
      outBlocks.push(b);
      continue;
    }
    rawChars += b.text.length;
    try {
      const parsed = JSON.parse(b.text) as Record<string, unknown>;
      if (
        parsed &&
        typeof parsed === "object" &&
        !Array.isArray(parsed) &&
        typeof parsed.textPresentation === "string"
      ) {
        let presentation = parsed.textPresentation;
        textLen = presentation.length;
        const parsedIsBaseline = parsed.isBaseline !== false;
        isBaseline = parsedIsBaseline;
        pid = typeof parsed.pid === "number" && Number.isFinite(parsed.pid) ? parsed.pid : null;
        revision = typeof parsed.revision === "number" && Number.isFinite(parsed.revision) ? parsed.revision : null;
        appName = typeof parsed.appName === "string" && parsed.appName.trim() ? parsed.appName.trim() : null;

        let truncated = parsed.truncated === true;
        if (
          !parsedIsBaseline &&
          lastBaselineTextLen &&
          presentation.length > Math.max(lastBaselineTextLen * 1.15, 16_000)
        ) {
          diffOversized = true;
        }
        if (presentation.length > safeMax) {
          presentation = `${safeSliceUtf16(presentation, safeMax - 32)}\n...[ax text truncated]`;
          truncated = true;
        }
        textPresentation = presentation;

        const compactPayload: Record<string, unknown> = {
          ...(appName !== null ? { appName } : {}),
          ...(pid !== null ? { pid } : {}),
          ...(revision !== null ? { revision } : {}),
          ...(typeof parsed.baseRevision === "number" ? { baseRevision: parsed.baseRevision } : {}),
          isBaseline: parsedIsBaseline,
          ...(typeof parsed.elementCount === "number" ? { elementCount: parsed.elementCount } : {}),
          ...(Array.isArray(parsed.elements) && typeof parsed.elementCount !== "number"
            ? { elementCount: parsed.elements.length }
            : {}),
          ...(typeof parsed.removedElementCount === "number"
            ? { removedElementCount: parsed.removedElementCount }
            : {}),
          ...(truncated ? { truncated: true } : {}),
          ...(diffOversized ? { diffOversized: true } : {}),
          textPresentation: presentation
        };
        const serialized = JSON.stringify(compactPayload);
        compactChars += serialized.length;
        outBlocks.push({ type: "text", text: serialized });
        continue;
      }
    } catch {
      // Non-JSON or error text block — pass through unmodified
    }
    compactChars += b.text.length;
    outBlocks.push(b);
  }

  return {
    blocks: outBlocks,
    rawChars,
    compactChars,
    textLen,
    diffOversized,
    isBaseline,
    pid,
    revision,
    appName,
    textPresentation
  };
}

export function compactWindowListBlocksForModel(blocks: RouterContentBlock[]): RouterContentBlock[] {
  const out: RouterContentBlock[] = [];
  for (const b of blocks) {
    if (b.type !== "text" || typeof b.text !== "string") {
      out.push(b);
      continue;
    }
    try {
      const parsed = JSON.parse(b.text) as unknown;
      if (Array.isArray(parsed)) {
        const wins = parsed.filter((w): w is Record<string, unknown> => Boolean(w && typeof w === "object"));
        const anyTitled = wins.some((w) => typeof w.name === "string" && w.name.trim().length > 0);
        const filtered = wins.filter((w) => {
          const level = typeof w.level === "number" ? w.level : 0;
          if (level !== 0) return false;
          if (anyTitled) {
            return typeof w.name === "string" && w.name.trim().length > 0;
          }
          return true;
        });
        const lines = filtered.slice(0, 60).map((w) => {
          const pid = typeof w.ownerPID === "number" ? w.ownerPID : "?";
          const owner = typeof w.ownerName === "string" ? w.ownerName : "App";
          const title = typeof w.name === "string" && w.name.trim() ? ` "${safeSliceUtf16(w.name.trim(), 70)}"` : "";
          const bnd = w.bounds as { x?: number; y?: number; width?: number; height?: number } | undefined;
          const geom =
            bnd && typeof bnd.width === "number" && typeof bnd.height === "number"
              ? ` (${Math.round(bnd.x ?? 0)},${Math.round(bnd.y ?? 0)} ${Math.round(bnd.width)}x${Math.round(bnd.height)})`
              : "";
          return `pid=${pid} [${owner}]${title}${geom}`;
        });
        out.push({
          type: "text",
          text: JSON.stringify({
            totalWindows: wins.length,
            shown: lines.length,
            windows: lines.join("\n")
          })
        });
        continue;
      }
    } catch {
      // pass through non-array text
    }
    out.push(b);
  }
  return out;
}

export function summarizeToolCallForLog(tc: RouterToolCall): string {
  const a = tc.arguments ?? {};
  switch (tc.name) {
    case "input_click":
      return typeof a.x === "number" && typeof a.y === "number"
        ? `input_click(${Math.round(a.x)},${Math.round(a.y)})`
        : "input_click()";
    case "input_scroll":
      return `input_scroll(dy=${String(a.dy ?? 0)}${typeof a.x === "number" ? ` @${Math.round(a.x)},${Math.round(Number(a.y ?? 0))}` : ""})`;
    case "input_key":
      return `input_key(${safeSliceUtf16(String(a.key ?? ""), 24)})`;
    case "input_type":
      // Log only length of typed text, never raw secrets/payloads
      return `input_type(len=${typeof a.text === "string" ? a.text.length : 0})`;
    case "ax_snapshot":
      return `ax_snapshot(${typeof a.appName === "string" ? a.appName : a.pid !== undefined ? `pid=${a.pid}` : "front"}${a.diffOnly === true ? ",diff" : ""})`;
    case "ax_action":
      return `ax_action(#${String(a.elementID ?? "?")},${String(a.action ?? "")})`;
    case "app_activate":
      return `app_activate(${safeSliceUtf16(String(a.app ?? ""), 32)})`;
    case "open_url": {
      let host = "";
      try {
        host = new URL(String(a.url ?? "")).host;
      } catch {
        host = safeSliceUtf16(String(a.url ?? ""), 32);
      }
      return `open_url(${host})`;
    }
    case "run_script": {
      const lines = typeof a.script === "string" ? a.script.split(DSL_NEWLINE_REGEX).filter((l) => l.trim()).length : 0;
      return `run_script(${lines}L)`;
    }
    case "screen_capture":
      return `screen_capture(${a.maxWidth !== undefined ? `w=${a.maxWidth}` : "1440"}${a.waitMs ? `,wait=${a.waitMs}` : ""})`;
    default:
      return tc.name;
  }
}

/**
 * Prunes older screenshot image blocks from conversation history so at most `maxImages`
 * most recent images remain in context, preventing quadratic vision-token growth.
 */
export function pruneContextImages(messages: RouterMessage[], maxImages = 2): number {
  const limit = Math.max(0, Math.floor(maxImages));
  const imageLocations: Array<{ msgIdx: number; blockIdx: number }> = [];
  for (let m = 0; m < messages.length; m++) {
    const blocks = messages[m].content;
    for (let b = 0; b < blocks.length; b++) {
      if (blocks[b].type === "image") {
        imageLocations.push({ msgIdx: m, blockIdx: b });
      }
    }
  }
  const toPrune = imageLocations.length - limit;
  if (toPrune <= 0) return 0;
  for (let i = 0; i < toPrune; i++) {
    const loc = imageLocations[i];
    messages[loc.msgIdx].content[loc.blockIdx] = {
      type: "text",
      text: "[earlier screenshot pruned to conserve context tokens]"
    };
  }
  return toPrune;
}

/**
 * Tracks token usage across `fast` and `frontier` tiers and estimates frontier-equivalent savings.
 */
export class TierUsageTracker {
  private fastSteps = 0;
  private frontierSteps = 0;
  private escalations = 0;
  private compactions = 0;
  private prunedImages = 0;
  private fastInputTokens = 0;
  private fastOutputTokens = 0;
  private frontierInputTokens = 0;
  private frontierOutputTokens = 0;
  private readonly frontierWeightRatio: number;

  constructor(frontierWeightRatio = 5.0) {
    this.frontierWeightRatio =
      Number.isFinite(frontierWeightRatio) && frontierWeightRatio >= 1 ? frontierWeightRatio : 5.0;
  }

  recordStep(tier: ModelTier, inputTokens: number, outputTokens: number): void {
    const safeIn = Math.max(0, Math.floor(inputTokens));
    const safeOut = Math.max(0, Math.floor(outputTokens));
    if (tier === "fast") {
      this.fastSteps += 1;
      this.fastInputTokens += safeIn;
      this.fastOutputTokens += safeOut;
    } else {
      this.frontierSteps += 1;
      this.frontierInputTokens += safeIn;
      this.frontierOutputTokens += safeOut;
    }
  }

  recordEscalation(): void {
    this.escalations += 1;
  }

  recordCompaction(): void {
    this.compactions += 1;
  }

  recordPrunedImages(count: number): void {
    if (count > 0) this.prunedImages += count;
  }

  summary(): TierUsageSummary {
    const totalSteps = this.fastSteps + this.frontierSteps;
    const fastSharePct = totalSteps > 0 ? Math.round((this.fastSteps / totalSteps) * 1000) / 10 : 0;
    const fastWeighted = this.fastInputTokens + this.fastOutputTokens * 4;
    const frontierWeighted = this.frontierInputTokens + this.frontierOutputTokens * 4;
    const frontierOnlyEquiv = fastWeighted + frontierWeighted;
    const actualFrontierEquiv = Math.round(frontierWeighted + fastWeighted / this.frontierWeightRatio);
    const savingsPct =
      frontierOnlyEquiv > 0
        ? Math.max(0, Math.round(((frontierOnlyEquiv - actualFrontierEquiv) / frontierOnlyEquiv) * 1000) / 10)
        : 0;
    return {
      totalSteps,
      fastSteps: this.fastSteps,
      frontierSteps: this.frontierSteps,
      fastSharePct,
      escalations: this.escalations,
      compactions: this.compactions,
      prunedImages: this.prunedImages,
      fastInputTokens: this.fastInputTokens,
      fastOutputTokens: this.fastOutputTokens,
      frontierInputTokens: this.frontierInputTokens,
      frontierOutputTokens: this.frontierOutputTokens,
      estimatedFrontierOnlyEquivTokens: frontierOnlyEquiv,
      estimatedActualFrontierEquivTokens: actualFrontierEquiv,
      estimatedSavingsPct: savingsPct
    };
  }
}

function estimateMessagesInputTokens(
  systemPrompt: string,
  messages: RouterMessage[],
  tools: RouterToolSchema[],
  provider: ModelProvider
): number {
  let total = estimateTextTokens(systemPrompt) + estimateTextTokens(JSON.stringify(tools));
  for (const m of messages) {
    for (const block of m.content) {
      if (block.type === "text" && block.text) {
        total += estimateTextTokens(block.text);
      } else if (block.type === "image") {
        total += estimateImageTokens(block.width ?? 1024, block.height ?? 640, provider);
      }
    }
    if (m.toolCalls && m.toolCalls.length > 0) {
      total += estimateTextTokens(JSON.stringify(m.toolCalls));
    }
  }
  return total;
}

function normalizeAnthropicStopReason(raw: string | undefined): ModelStopReason {
  switch (raw) {
    case "end_turn":
    case "stop_sequence":
      return "end_turn";
    case "tool_use":
      return "tool_use";
    case "max_tokens":
    case "model_context_window_exceeded":
      return "max_tokens";
    case "refusal":
      return "refusal";
    case "pause_turn":
      return "pause_turn";
    default:
      return "other";
  }
}

function normalizeOpenAIStopReason(raw: string | undefined): ModelStopReason {
  switch (raw) {
    case "stop":
      return "end_turn";
    case "tool_calls":
      return "tool_use";
    case "length":
      return "max_tokens";
    case "content_filter":
      return "refusal";
    default:
      return "other";
  }
}

/**
 * Zero-dependency HTTP backend supporting Anthropic Messages API and OpenAI-compatible
 * Chat Completions APIs via Node's built-in `fetch`.
 */
export class HttpModelBackend implements ModelBackend {
  private readonly requestTimeoutMs: number;

  constructor(requestTimeoutMs = 60_000) {
    this.requestTimeoutMs = Math.max(1_000, Math.min(300_000, requestTimeoutMs));
  }

  async complete(
    tier: ModelTier,
    spec: TierModelSpec,
    request: ModelTurnRequest,
    signal?: AbortSignal
  ): Promise<ModelTurnResponse> {
    const apiKey =
      spec.apiKey || (spec.provider === "anthropic" ? process.env.ANTHROPIC_API_KEY : process.env.OPENAI_API_KEY);
    if (!apiKey) {
      const envVar = spec.provider === "anthropic" ? "ANTHROPIC_API_KEY" : "OPENAI_API_KEY";
      throw new Error(
        `Missing API key for ${tier} tier (${spec.provider}/${spec.model}). Set ${envVar} or configure apiKey.`
      );
    }

    const timeoutSignal = AbortSignal.timeout(this.requestTimeoutMs);
    const combinedSignal = signal ? AbortSignal.any([signal, timeoutSignal]) : timeoutSignal;

    if (spec.provider === "anthropic") {
      return this.callAnthropic(spec, apiKey, request, combinedSignal);
    }
    return this.callOpenAI(spec, apiKey, request, combinedSignal);
  }

  private async callAnthropic(
    spec: TierModelSpec,
    apiKey: string,
    request: ModelTurnRequest,
    signal: AbortSignal
  ): Promise<ModelTurnResponse> {
    const url = buildProviderEndpoint("anthropic", spec.baseUrl);

    const anthropicMessages: Array<{ role: "user" | "assistant"; content: unknown[] }> = [];
    for (const m of request.messages) {
      if (m.role === "tool") {
        const toolContent: unknown[] = [];
        for (const b of m.content) {
          if (b.type === "image" && b.data) {
            toolContent.push({
              type: "image",
              source: { type: "base64", media_type: b.mimeType || "image/jpeg", data: b.data }
            });
          } else if (b.text?.trim()) {
            toolContent.push({ type: "text", text: b.text });
          }
        }
        if (toolContent.length === 0) {
          toolContent.push({ type: "text", text: "(ok)" });
        }
        const resultBlock = {
          type: "tool_result",
          tool_use_id: m.toolCallId || "tool",
          content: toolContent
        };
        const prev = anthropicMessages[anthropicMessages.length - 1];
        if (prev && prev.role === "user") {
          prev.content.push(resultBlock);
        } else {
          anthropicMessages.push({ role: "user", content: [resultBlock] });
        }
        continue;
      }

      const contentBlocks: unknown[] = [];
      for (const b of m.content) {
        if (b.type === "image" && b.data) {
          contentBlocks.push({
            type: "image",
            source: { type: "base64", media_type: b.mimeType || "image/jpeg", data: b.data }
          });
        } else if (b.text?.trim()) {
          // Anthropic rejects whitespace-only text blocks with HTTP 400 (R19 #5)
          contentBlocks.push({ type: "text", text: b.text.trim() });
        }
      }
      if (m.role === "assistant" && m.toolCalls) {
        for (const tc of m.toolCalls) {
          contentBlocks.push({
            type: "tool_use",
            id: tc.id,
            name: tc.name,
            input: tc.arguments
          });
        }
      }
      if (contentBlocks.length === 0) {
        contentBlocks.push({ type: "text", text: "(empty)" });
      }
      if (contentBlocks.length > 0) {
        const prev = anthropicMessages[anthropicMessages.length - 1];
        if (prev && prev.role === m.role) {
          prev.content.push(...contentBlocks);
        } else {
          anthropicMessages.push({ role: m.role, content: contentBlocks });
        }
      }
    }

    const cachedTools = request.tools.map((t, idx) => ({
      name: t.name,
      description: t.description,
      input_schema: t.inputSchema,
      ...(idx === request.tools.length - 1 ? { cache_control: { type: "ephemeral" } } : {})
    }));

    // Add a rolling ephemeral cache breakpoint on the penultimate user turn so growing history hits cache
    if (anthropicMessages.length >= 2) {
      for (let i = anthropicMessages.length - 2; i >= 0; i--) {
        const msg = anthropicMessages[i];
        if (msg.role === "user" && msg.content.length > 0) {
          const lastIdx = msg.content.length - 1;
          const lastBlk = msg.content[lastIdx];
          if (lastBlk && typeof lastBlk === "object" && !Array.isArray(lastBlk)) {
            msg.content[lastIdx] = { ...(lastBlk as Record<string, unknown>), cache_control: { type: "ephemeral" } };
          }
          break;
        }
      }
    }

    const body = {
      model: spec.model,
      max_tokens: spec.maxTokens ?? request.maxTokens,
      system: [{ type: "text", text: request.systemPrompt, cache_control: { type: "ephemeral" } }],
      tools: cachedTools,
      messages: anthropicMessages
    };

    const res = await fetch(url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-api-key": apiKey,
        "anthropic-version": "2023-06-01"
      },
      body: JSON.stringify(body),
      redirect: "error",
      signal
    });
    if (!res.ok) {
      const errText = await res.text().catch(() => "");
      throw new Error(`Anthropic API HTTP ${res.status}: ${errText.slice(0, 300)}`);
    }
    const json = (await res.json()) as {
      stop_reason?: string;
      content?: Array<{ type: string; text?: string; id?: string; name?: string; input?: unknown }>;
      usage?: {
        input_tokens?: number;
        output_tokens?: number;
        cache_read_input_tokens?: number;
        cache_creation_input_tokens?: number;
      };
    };
    const textParts: string[] = [];
    const toolCalls: RouterToolCall[] = [];
    for (const block of json.content ?? []) {
      if (block.type === "text" && typeof block.text === "string") {
        textParts.push(block.text);
      } else if (block.type === "tool_use" && block.id && block.name) {
        if (block.input !== null && typeof block.input === "object" && !Array.isArray(block.input)) {
          toolCalls.push({
            id: block.id,
            name: block.name,
            arguments: block.input as Record<string, unknown>
          });
        } else {
          toolCalls.push({
            id: block.id,
            name: block.name,
            arguments: {},
            parseError: `Invalid non-object tool input for '${block.name}'.`
          });
        }
      }
    }
    const cacheRead =
      typeof json.usage?.cache_read_input_tokens === "number" ? json.usage.cache_read_input_tokens : undefined;
    const cacheCreate =
      typeof json.usage?.cache_creation_input_tokens === "number" ? json.usage.cache_creation_input_tokens : undefined;
    return {
      text: textParts.join("\n") || undefined,
      toolCalls,
      stopReason: normalizeAnthropicStopReason(json.stop_reason),
      rawStopReason: json.stop_reason,
      innerTurns: 1,
      usage:
        json.usage && typeof json.usage.input_tokens === "number" && typeof json.usage.output_tokens === "number"
          ? {
              inputTokens: json.usage.input_tokens + (cacheRead ?? 0) + (cacheCreate ?? 0),
              outputTokens: json.usage.output_tokens,
              ...(cacheRead !== undefined ? { cacheReadInputTokens: cacheRead } : {}),
              ...(cacheCreate !== undefined ? { cacheCreationInputTokens: cacheCreate } : {})
            }
          : undefined
    };
  }

  private async callOpenAI(
    spec: TierModelSpec,
    apiKey: string,
    request: ModelTurnRequest,
    signal: AbortSignal
  ): Promise<ModelTurnResponse> {
    const url = buildProviderEndpoint("openai", spec.baseUrl);

    const openaiMessages: Array<Record<string, unknown>> = [{ role: "system", content: request.systemPrompt }];
    // Defer screenshot user messages until AFTER all consecutive `role: "tool"` messages for a parallel batch (P2-1)
    let pendingToolImages: RouterContentBlock[] = [];
    const flushPendingToolImages = () => {
      if (pendingToolImages.length === 0) return;
      openaiMessages.push({
        role: "user",
        content: [
          { type: "text", text: "Screenshot(s) returned by preceding tool call(s):" },
          ...pendingToolImages.map((img) => ({
            type: "image_url",
            image_url: { url: `data:${img.mimeType || "image/jpeg"};base64,${img.data}` }
          }))
        ]
      });
      pendingToolImages = [];
    };

    for (const m of request.messages) {
      if (m.role === "tool") {
        const textOnly = m.content
          .filter((b) => b.type === "text" && b.text)
          .map((b) => b.text)
          .join("\n");
        openaiMessages.push({
          role: "tool",
          tool_call_id: m.toolCallId || "tool",
          content: textOnly || "(ok)"
        });
        for (const b of m.content) {
          if (b.type === "image" && b.data) {
            pendingToolImages.push(b);
          }
        }
        continue;
      }

      flushPendingToolImages();

      if (m.role === "assistant") {
        const text = m.content.map((b) => b.text || "").join("\n");
        const hasTools = !!(m.toolCalls && m.toolCalls.length > 0);
        // Never emit `content: null` when `tool_calls` is absent (OpenAI rejects empty assistant messages, P2-1)
        const msgObj: Record<string, unknown> = {
          role: "assistant",
          content: text || (hasTools ? null : "(empty)")
        };
        if (hasTools && m.toolCalls) {
          msgObj.tool_calls = m.toolCalls.map((tc) => ({
            id: tc.id,
            type: "function",
            function: { name: tc.name, arguments: JSON.stringify(tc.arguments) }
          }));
        }
        openaiMessages.push(msgObj);
        continue;
      }

      const parts = m.content.map((b) =>
        b.type === "image" && b.data
          ? { type: "image_url", image_url: { url: `data:${b.mimeType || "image/jpeg"};base64,${b.data}` } }
          : { type: "text", text: b.text || "" }
      );
      openaiMessages.push({ role: "user", content: parts });
    }
    flushPendingToolImages();

    const maxOut = spec.maxTokens ?? request.maxTokens;
    const body: Record<string, unknown> = {
      model: spec.model,
      messages: openaiMessages,
      tools: request.tools.map((t) => ({
        type: "function",
        function: {
          name: t.name,
          description: t.description,
          parameters: t.inputSchema
        }
      }))
    };
    // OpenAI reasoning models (e.g. gpt-5) require `max_completion_tokens`; legacy switch for older third-party servers (P1-5)
    if (spec.useLegacyMaxTokens) {
      body.max_tokens = maxOut;
    } else {
      body.max_completion_tokens = maxOut;
    }

    const res = await fetch(url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${apiKey}`
      },
      body: JSON.stringify(body),
      redirect: "error",
      signal
    });
    if (!res.ok) {
      const errText = await res.text().catch(() => "");
      throw new Error(`OpenAI API HTTP ${res.status}: ${errText.slice(0, 300)}`);
    }
    const json = (await res.json()) as {
      choices?: Array<{
        finish_reason?: string;
        message?: {
          content?: string | null;
          tool_calls?: Array<{ id: string; function?: { name?: string; arguments?: string } }>;
        };
      }>;
      usage?: { prompt_tokens?: number; completion_tokens?: number };
    };
    const choice = json.choices?.[0];
    const msg = choice?.message;
    const toolCalls: RouterToolCall[] = [];
    for (const tc of msg?.tool_calls ?? []) {
      const name = tc.function?.name;
      if (!name) continue;
      let parsedArgs: Record<string, unknown> = {};
      let parseError: string | undefined;
      const rawArgs = tc.function?.arguments;
      if (rawArgs === undefined || rawArgs.trim() === "") {
        parsedArgs = {};
      } else {
        try {
          const parsed = JSON.parse(rawArgs);
          if (parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)) {
            parsedArgs = parsed as Record<string, unknown>;
          } else {
            parseError = `Malformed non-object JSON arguments for tool '${name}'.`;
          }
        } catch {
          // NEVER silently substitute `{}` on truncated/invalid JSON — that would click at pointer or clear all overlays (P1-3)!
          parseError = `Truncated or malformed JSON arguments for tool '${name}'.`;
        }
      }
      toolCalls.push(
        parseError ? { id: tc.id, name, arguments: {}, parseError } : { id: tc.id, name, arguments: parsedArgs }
      );
    }
    return {
      text: msg?.content ?? undefined,
      toolCalls,
      stopReason: normalizeOpenAIStopReason(choice?.finish_reason),
      rawStopReason: choice?.finish_reason,
      usage:
        json.usage && typeof json.usage.prompt_tokens === "number" && typeof json.usage.completion_tokens === "number"
          ? { inputTokens: json.usage.prompt_tokens, outputTokens: json.usage.completion_tokens }
          : undefined
    };
  }
}

export const ROUTER_META_TOOLS: RouterToolSchema[] = [
  {
    name: "escalate_to_planner",
    description:
      "Hand control back to the frontier planner model when the UI state is unexpected, visually ambiguous, high-risk, or needs replanning.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        reason: { type: "string" },
        needsVisualGrounding: { type: "boolean" }
      },
      required: ["reason"]
    }
  },
  {
    name: "set_plan",
    description:
      "Explicitly record or replace the active step-by-step execution plan (frontier tier only; preserved across context compaction).",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        plan: { type: "string" }
      },
      required: ["plan"]
    }
  },
  {
    name: "finish_task",
    description: "Mark the desktop goal complete and return a concise summary of what was accomplished.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        summary: { type: "string" }
      },
      required: ["summary"]
    }
  }
];

export type ToolExecutorFn = (
  name: string,
  args: Record<string, unknown>,
  signal?: AbortSignal
) => Promise<RouterContentBlock[]>;

/**
 * Tiered desktop agent runner:
 * - Uses `frontier` for initial planning, visual ambiguity, high-risk steps, and failure recovery.
 * - Routes routine UI execution (`ax_snapshot(diffOnly:true)`, `ax_action`, `run_script`) to `fast`.
 * - Enforces stop-reason verification (only `finish_task` marks complete; truncation/refusal fails cleanly).
 * - Immediately halts a tool batch upon escalation, `outcomeUnknown`, interrupt, or tool failure, emitting
 *   skipped tool results for any trailing call IDs.
 * - Prunes old screenshots (`maxImagesInContext`) and compacts history with pinned plan text and intact
 *   tool-call boundaries into `TaskVFSStore` VFS.
 */
const ALWAYS_READ_ONLY_TOOLS = new Set([
  "ax_snapshot",
  "screen_capture",
  "screen_list_displays",
  "screen_list_windows",
  "overlay_list",
  "permissions_status",
  "set_plan",
  "route_step"
]);

function isReadOnlyToolCall(tc: RouterToolCall): boolean {
  if (ALWAYS_READ_ONLY_TOOLS.has(tc.name)) return true;
  if (tc.name === "safety_status") return tc.arguments.clearInterrupt !== true;
  if (tc.name === "task_store") {
    return typeof tc.arguments.op === "string" && TASK_STORE_READONLY_OPS.has(tc.arguments.op);
  }
  if (tc.name === "run_script") return tc.arguments.dryRun === true;
  return false;
}

export type ToolExecutedAuditHook = (info: {
  tier: ModelTier;
  name: string;
  arguments: Record<string, unknown>;
  commandKeyHeld: boolean;
}) => void;

export type HumanApprovalFn = (
  req: { tool: string; reason: string; summary: string },
  signal?: AbortSignal
) => Promise<{ approved: boolean; reason?: string }>;

export interface RunnerProgressEvent {
  type: "start" | "step_start" | "action" | "approval_needed" | "interrupted" | "done";
  step?: number;
  maxSteps?: number;
  maxDurationMs?: number;
  tier?: ModelTier;
  tool?: string;
  label: string;
  completed?: boolean;
  summary?: string;
}

function formatRunDurationLabel(ms: number): string {
  if (ms >= 60_000 && ms % 60_000 === 0) return `${ms / 60_000}m`;
  if (ms >= 60_000) {
    const mins = Math.floor(ms / 60_000);
    const secs = Math.round((ms % 60_000) / 1000);
    return secs > 0 ? `${mins}m ${secs}s` : `${mins}m`;
  }
  if (ms >= 1000 && ms % 1000 === 0) return `${ms / 1000}s`;
  return `${ms}ms`;
}

/**
 * Translates internal Freefall tool calls into calm, plain-English action descriptions
 * suitable for the floating macOS HUD (never exposing raw `#elementID` or internal RPC names).
 */
export function describeToolActionForHumans(
  name: string,
  args: Record<string, unknown>,
  resolvedAxLabel?: string
): string {
  const cleanLabel = (raw: string | undefined): string | null => {
    if (!raw) return null;
    const stripped = raw
      .replace(/^\[[^\]]+\]\s*/, "")
      .replace(/^"(.*)"$/, "$1")
      .trim();
    return stripped ? safeSliceUtf16(stripped, 42) : null;
  };
  switch (name) {
    case "app_activate":
      return typeof args.app === "string" && args.app.trim()
        ? `Switching to ${safeSliceUtf16(args.app.trim(), 32)}…`
        : "Switching apps…";
    case "open_url": {
      if (typeof args.url === "string") {
        try {
          return `Opening ${safeSliceUtf16(new URL(args.url).host, 36)}…`;
        } catch {
          return "Opening URL…";
        }
      }
      return "Opening URL…";
    }
    case "ax_snapshot":
      return typeof args.appName === "string" && args.appName.trim()
        ? `Inspecting ${safeSliceUtf16(args.appName.trim(), 32)}…`
        : "Reading window controls…";
    case "ax_action": {
      const target = cleanLabel(resolvedAxLabel);
      const act = typeof args.action === "string" ? normalizeAxActionName(args.action) : "press";
      if (act === "setvalue") return target ? `Updating "${target}"…` : "Updating field…";
      if (act === "focus") return target ? `Focusing "${target}"…` : "Focusing control…";
      if (act === "showmenu") return target ? `Opening "${target}" menu…` : "Opening menu…";
      return target ? `Clicking "${target}"…` : "Clicking control…";
    }
    case "screen_capture":
      return "Looking at the screen…";
    case "input_type": {
      const txt = typeof args.text === "string" ? args.text.replace(/\s+/g, " ").trim() : "";
      return txt ? `Typing "${safeSliceUtf16(txt, 28)}"…` : "Typing text…";
    }
    case "input_click": {
      const count = typeof args.count === "number" ? args.count : 1;
      const btn = typeof args.button === "string" ? args.button : "left";
      const verb =
        btn === "right"
          ? "Right-clicking"
          : count === 2
            ? "Double-clicking"
            : count === 3
              ? "Triple-clicking"
              : "Clicking";
      if (
        typeof args.x === "number" &&
        Number.isFinite(args.x) &&
        typeof args.y === "number" &&
        Number.isFinite(args.y)
      ) {
        return `${verb} at (${Math.round(args.x)}, ${Math.round(args.y)})…`;
      }
      return `${verb} on screen…`;
    }
    case "input_move":
      if (
        typeof args.x === "number" &&
        Number.isFinite(args.x) &&
        typeof args.y === "number" &&
        Number.isFinite(args.y)
      ) {
        return `Moving pointer to (${Math.round(args.x)}, ${Math.round(args.y)})…`;
      }
      return "Moving pointer…";
    case "input_drag":
      return "Dragging on screen…";
    case "input_scroll": {
      const dy = typeof args.dy === "number" && Number.isFinite(args.dy) ? Math.round(args.dy) : 0;
      const dx = typeof args.dx === "number" && Number.isFinite(args.dx) ? Math.round(args.dx) : 0;
      const dir = dy < 0 ? "down" : dy > 0 ? "up" : dx !== 0 ? (dx < 0 ? "right" : "left") : "";
      const mag = Math.abs(dy || dx);
      const at =
        typeof args.x === "number" && Number.isFinite(args.x) && typeof args.y === "number" && Number.isFinite(args.y)
          ? ` at (${Math.round(args.x)}, ${Math.round(args.y)})`
          : "";
      if (dir && mag > 0) {
        return `Scrolling ${dir} (${mag}px)${at}…`;
      }
      return `Scrolling${at}…`;
    }
    case "escalate_to_planner":
      return "Re-evaluating plan…";
    case "input_key":
    case "input_hotkey":
      return typeof args.key === "string" && args.key.trim()
        ? `Pressing ${safeSliceUtf16(args.key.trim(), 20)}…`
        : "Pressing shortcut…";
    case "run_script":
      return "Performing desktop actions…";
    case "overlay_draw":
      return "Highlighting target on screen…";
    case "overlay_clear":
      return "Clearing screen highlight…";
    case "set_plan":
      return "Planning steps…";
    case "finish_task":
      return "Finishing up…";
    default:
      return "Working…";
  }
}

export class TieredAgentRunner {
  private readonly config: Required<
    Pick<
      RouterConfig,
      | "maxFastRetries"
      | "maxImagesInContext"
      | "compactEveryTurns"
      | "frontierWeightRatio"
      | "verifyFinishWithFrontier"
      | "frontierOnly"
      | "autoObserveAfterAction"
      | "axMaxCharsForModel"
      | "requireHumanApprovalForDestructive"
    >
  > &
    Pick<RouterConfig, "fast" | "frontier" | "traceFilePath" | "maxSteps" | "maxDurationMs">;
  private readonly backend: ModelBackend;
  private readonly executeTool: ToolExecutorFn;
  private readonly tools: RouterToolSchema[];
  private readonly store?: TaskVFSStore;
  private readonly checkHeldKeys?: (signal?: AbortSignal) => Promise<boolean>;
  private readonly onToolExecuted?: ToolExecutedAuditHook;
  private readonly onProgress?: (event: RunnerProgressEvent) => void;
  private readonly requestHumanApproval?: HumanApprovalFn;

  constructor(opts: {
    config: RouterConfig;
    backend: ModelBackend;
    executeTool: ToolExecutorFn;
    tools: RouterToolSchema[];
    store?: TaskVFSStore;
    /** Optional probe returning whether any Command modifier key is currently held on the engine (R21 #5). */
    checkHeldKeys?: (signal?: AbortSignal) => Promise<boolean>;
    /** Optional audit hook called right before every non-meta tool executes (R21 #3). */
    onToolExecuted?: ToolExecutedAuditHook;
    /** Optional live plain-English progress callback for GUI/HUD status updates. */
    onProgress?: (event: RunnerProgressEvent) => void;
    /** Optional interactive human approval gate invoked for destructive/sensitive actions on all tiers. */
    requestHumanApproval?: HumanApprovalFn;
  }) {
    const resolvedMaxSteps =
      opts.config.maxSteps !== undefined && Number.isFinite(opts.config.maxSteps) && opts.config.maxSteps > 0
        ? Math.floor(opts.config.maxSteps)
        : undefined;
    const resolvedMaxDurationMs =
      opts.config.maxDurationMs === undefined
        ? DEFAULT_MAX_RUN_DURATION_MS
        : Number.isFinite(opts.config.maxDurationMs) && opts.config.maxDurationMs > 0
          ? Math.max(1, Math.floor(opts.config.maxDurationMs))
          : undefined;
    this.config = {
      fast: opts.config.fast,
      frontier: opts.config.frontier,
      maxFastRetries: Math.max(1, Math.min(10, Math.floor(opts.config.maxFastRetries ?? 2))),
      maxImagesInContext: Math.max(1, Math.min(4, Math.floor(opts.config.maxImagesInContext ?? 2))),
      compactEveryTurns: Math.max(5, Math.min(100, Math.floor(opts.config.compactEveryTurns ?? 20))),
      maxSteps: resolvedMaxSteps,
      maxDurationMs: resolvedMaxDurationMs,
      frontierWeightRatio:
        Number.isFinite(opts.config.frontierWeightRatio) && (opts.config.frontierWeightRatio ?? 0) >= 1
          ? (opts.config.frontierWeightRatio as number)
          : 5.0,
      verifyFinishWithFrontier: opts.config.verifyFinishWithFrontier === true,
      frontierOnly: opts.config.frontierOnly === true,
      autoObserveAfterAction: opts.config.autoObserveAfterAction === true,
      axMaxCharsForModel: Math.max(2_000, Math.min(100_000, Math.floor(opts.config.axMaxCharsForModel ?? 16_000))),
      requireHumanApprovalForDestructive: opts.config.requireHumanApprovalForDestructive === true,
      traceFilePath: opts.config.traceFilePath
    };
    this.backend = opts.backend;
    this.executeTool = opts.executeTool;
    this.tools = [...opts.tools, ...ROUTER_META_TOOLS];
    this.store = opts.store;
    this.checkHeldKeys = opts.checkHeldKeys;
    this.onToolExecuted = opts.onToolExecuted;
    this.onProgress = opts.onProgress;
    this.requestHumanApproval = opts.requestHumanApproval;
  }

  private appendTraceLine(record: Record<string, unknown>): void {
    const tracePath = this.config.traceFilePath;
    if (!tracePath) return;
    try {
      fs.mkdirSync(path.dirname(tracePath), { recursive: true, mode: 0o700 });
      fs.appendFileSync(tracePath, `${JSON.stringify(record)}\n`, { encoding: "utf8", mode: 0o600 });
    } catch {
      // Trace logging is best-effort and never interrupts a run
    }
  }

  private async updateTaskStateSafe(
    taskId: number | undefined,
    state: "active" | "queued" | "done",
    signal?: AbortSignal
  ): Promise<void> {
    if (!this.store || taskId === undefined) return;
    try {
      await runStoreWithRetry(() => this.store!.updateTaskState(taskId, state), signal);
    } catch {
      // Non-fatal: never discard a finished run's result/summary due to a transient DB lock (P2-4)
    }
  }

  async run(
    goal: string,
    opts: { startWithPlan?: boolean; signal?: AbortSignal; hasConfirmationHandler?: boolean } = {}
  ): Promise<TieredRunResult> {
    if (!goal?.trim()) {
      throw new Error("Goal must be a non-empty string.");
    }
    if (this.config.traceFilePath) {
      try {
        fs.mkdirSync(path.dirname(this.config.traceFilePath), { recursive: true, mode: 0o700 });
        fs.writeFileSync(
          this.config.traceFilePath,
          `${JSON.stringify({
            type: "run_start",
            ts: new Date().toISOString(),
            goal: safeSliceUtf16(goal.trim(), 240),
            frontierOnly: this.config.frontierOnly,
            autoObserveAfterAction: this.config.autoObserveAfterAction,
            fastModel: this.config.fast.model,
            frontierModel: this.config.frontier.model,
            effort: this.config.frontier.effort ?? this.config.fast.effort ?? null,
            maxSteps: this.config.maxSteps ?? null,
            maxDurationMs: this.config.maxDurationMs ?? null
          })}\n`,
          { encoding: "utf8", mode: 0o600 }
        );
      } catch {
        // non-fatal
      }
    }
    const runStartMs = Date.now();
    const maxDurationMs = this.config.maxDurationMs;
    const runDeadlineMs = maxDurationMs !== undefined ? runStartMs + maxDurationMs : undefined;
    const runAbortController = new AbortController();
    let timedOut = false;
    const onCallerAbort = () => {
      if (!runAbortController.signal.aborted) {
        runAbortController.abort();
      }
    };
    if (opts.signal) {
      if (opts.signal.aborted) {
        runAbortController.abort();
      } else {
        opts.signal.addEventListener("abort", onCallerAbort, { once: true });
      }
    }
    let deadlineTimer: NodeJS.Timeout | undefined;
    if (maxDurationMs !== undefined) {
      deadlineTimer = setTimeout(() => {
        timedOut = true;
        if (!runAbortController.signal.aborted) {
          runAbortController.abort();
        }
      }, maxDurationMs);
      deadlineTimer.unref();
    }
    const isTimeLimitReached = (): boolean => timedOut || (runDeadlineMs !== undefined && Date.now() >= runDeadlineMs);
    try {
      return await this.runInternal(goal, opts, {
        runStartMs,
        maxDurationMs,
        runSignal: runAbortController.signal,
        isTimeLimitReached
      });
    } finally {
      if (deadlineTimer) clearTimeout(deadlineTimer);
      opts.signal?.removeEventListener("abort", onCallerAbort);
      try {
        await this.backend.dispose?.();
      } catch {
        // Never mask run completion or error on cleanup
      }
    }
  }

  private async runInternal(
    goal: string,
    opts: { startWithPlan?: boolean; signal?: AbortSignal; hasConfirmationHandler?: boolean },
    deadlineCtx: {
      runStartMs: number;
      maxDurationMs: number | undefined;
      runSignal: AbortSignal;
      isTimeLimitReached: () => boolean;
    }
  ): Promise<TieredRunResult> {
    const { runStartMs, maxDurationMs, runSignal, isTimeLimitReached } = deadlineCtx;

    const tracker = new TierUsageTracker(this.config.frontierWeightRatio);
    const stepLogs: RunStepLog[] = [];
    let taskId: number | undefined;
    let lastAssistantNote = "";
    let lastExecutedToolsSummary = "";
    const buildHonestIncompleteSummary = (prefix: string): string => {
      const extras: string[] = [];
      if (lastAssistantNote) {
        extras.push(`Latest note: ${safeSliceUtf16(lastAssistantNote, 260)}`);
      }
      if (lastExecutedToolsSummary) {
        extras.push(`Last unverified action(s): ${lastExecutedToolsSummary}`);
      }
      return extras.length > 0 ? `${prefix} ${extras.join(" | ")}` : prefix;
    };

    const finishDueToTimeLimit = async (): Promise<TieredRunResult> => {
      const elapsedMs = Date.now() - runStartMs;
      await this.updateTaskStateSafe(taskId, "queued", opts.signal);
      this.appendTraceLine({
        type: "run_end",
        completed: false,
        totalSteps: stepLogs.length,
        reason: "time_limit",
        elapsedMs,
        maxDurationMs
      });
      return {
        completed: false,
        summary: buildHonestIncompleteSummary(
          `Reached time limit (${formatRunDurationLabel(maxDurationMs ?? elapsedMs)}) after ${stepLogs.length} step(s) without completion.`
        ),
        steps: stepLogs,
        usage: tracker.summary(),
        taskId
      };
    };

    if (this.store) {
      try {
        // Use surrogate-safe UTF-16 slice so emojis at char 120 never split surrogates (P3-1)
        const safeTitle = safeSliceUtf16(goal.trim(), 120);
        const created = await runStoreWithRetry(() => this.store!.createTask(safeTitle, goal, "active"), opts.signal);
        taskId = created.id;
      } catch {
        // Non-fatal if DB is temporarily locked at startup
      }
    }

    const messages: RouterMessage[] = [
      {
        role: "user",
        content: [{ type: "text", text: `Goal: ${goal}` }]
      }
    ];

    // Only genuinely destructive/sensitive goals lock every step of the run onto frontier;
    // single-step planning/recovery words still route that step via `classifyStep` without locking routine steps!
    const highRiskGoal = DESTRUCTIVE_OR_SENSITIVE_PATTERN.test(goal);
    let hasActivePlan = opts.startWithPlan === false;
    // `activePlan` is strictly owned by explicit `set_plan` calls (no fragile prose regex overwrites!).
    // Before `set_plan` is ever called, `fallbackProseNotes` non-destructively retains top substantive + recent notes (R19 #2, #3).
    let activePlan: { step: number; text: string } | null = null;
    const fallbackProseNotes: Array<{ step: number; text: string }> = [];
    const frontierRemarks: Array<{ step: number; text: string }> = [];
    const MAX_FRONTIER_REMARKS = 8;
    let commandKeyHeld = false;
    if (this.checkHeldKeys) {
      try {
        commandKeyHeld = await this.checkHeldKeys(runSignal);
      } catch {
        // Fail closed: if safety.status cannot be read, assume Command may be held so fast tier
        // escalates delete/backspace/q to frontier instead of risking an unintended shortcut (R22 #16)
        commandKeyHeld = true;
      }
    }
    const checkpointHistory: string[] = [];
    // Track revision- and PID-keyed AX element labels per sessionKey (R23 #2, R24 #5, #6)
    const axStateBySession = new Map<string, AxSessionSnapshotState>();
    const lastAxBaselineTextLenByPid = new Map<number, number>();
    let lastObservedAxSessionKey: string | undefined;
    let lastObservedAxPid: number | null = null;
    const getAxStateForSession = (sessionKey: unknown): AxSessionSnapshotState => {
      const k = typeof sessionKey === "string" ? sessionKey : "";
      let st = axStateBySession.get(k);
      if (!st) {
        st = createAxSessionSnapshotState();
        axStateBySession.set(k, st);
      }
      return st;
    };

    const AUTO_OBSERVE_ACTION_TOOLS = new Set([
      "ax_action",
      "input_click",
      "input_type",
      "input_key",
      "input_scroll",
      "input_drag",
      "run_script",
      "app_activate"
    ]);

    const sleepWithAbort = (ms: number, signal?: AbortSignal): Promise<void> =>
      new Promise((resolve) => {
        if (signal?.aborted || ms <= 0) {
          resolve();
          return;
        }
        const onAbort = () => {
          clearTimeout(timer);
          resolve();
        };
        const timer = setTimeout(() => {
          signal?.removeEventListener("abort", onAbort);
          resolve();
        }, ms);
        timer.unref();
        signal?.addEventListener("abort", onAbort, { once: true });
      });

    const runBoundedAxObserve = async (
      actedTool: RouterToolCall,
      signal?: AbortSignal
    ): Promise<RouterContentBlock | null> => {
      const budgetMs = 900;
      const obsStart = Date.now();
      const targetSessionKey =
        typeof actedTool.arguments.sessionKey === "string" ? actedTool.arguments.sessionKey : lastObservedAxSessionKey;
      const actedPid =
        typeof actedTool.arguments.pid === "number" && Number.isFinite(actedTool.arguments.pid)
          ? actedTool.arguments.pid
          : lastObservedAxPid;
      const isAppSwitch = actedTool.name === "app_activate";
      const axArgs: Record<string, unknown> = {
        diffOnly: !isAppSwitch,
        maxWidth: activeCoordSpace?.maxWidth ?? 1440,
        ...(targetSessionKey ? { sessionKey: targetSessionKey } : {}),
        ...(isAppSwitch && typeof actedTool.arguments.app === "string" && actedTool.arguments.app.trim()
          ? { appName: actedTool.arguments.app.trim() }
          : !isAppSwitch && actedPid !== null
            ? { pid: actedPid }
            : {})
      };

      const fetchOnce = async (callArgs: Record<string, unknown>, remainingMs: number) => {
        if (remainingMs <= 40 || signal?.aborted) return { timedOut: true as const };
        const obsController = new AbortController();
        const onParentAbort = () => obsController.abort();
        signal?.addEventListener("abort", onParentAbort, { once: true });
        let timedOut = false;
        const timer = setTimeout(() => {
          timedOut = true;
          obsController.abort();
        }, remainingMs);
        timer.unref();
        try {
          const blocks = await this.executeTool("ax_snapshot", callArgs, obsController.signal);
          return { timedOut: false as const, blocks };
        } catch (err) {
          return {
            timedOut,
            error: err instanceof Error ? err.message : String(err)
          };
        } finally {
          clearTimeout(timer);
          signal?.removeEventListener("abort", onParentAbort);
        }
      };

      // Brief settle pause so macOS commits focus/UI changes before the first read
      await sleepWithAbort(90, signal);
      const rem1 = budgetMs - (Date.now() - obsStart);
      const read1 = await fetchOnce(axArgs, rem1);
      if ("blocks" in read1 && read1.blocks) {
        const parsed1 = parseAxSnapshotBlocks(read1.blocks, axArgs.diffOnly === true);
        if (parsed1.parsedOk) {
          applyAxSnapshotToSessionState(getAxStateForSession(targetSessionKey), parsed1);
          if (parsed1.pid !== null) lastObservedAxPid = parsed1.pid;
          if (targetSessionKey !== undefined) lastObservedAxSessionKey = targetSessionKey;
        }
        const baselineLen1 = parsed1.pid !== null ? lastAxBaselineTextLenByPid.get(parsed1.pid) : undefined;
        let compacted = compactAxSnapshotBlocksForModel(read1.blocks, 14_000, baselineLen1);
        if (compacted.isBaseline && compacted.pid !== null) {
          lastAxBaselineTextLenByPid.set(compacted.pid, compacted.textLen);
        }
        let settled = true;
        // If the first read was fast (<280 ms) and we still have plenty of budget, check once more after 110 ms
        // so rapidly animating UIs settle cleanly without exceeding the 900 ms hard cap.
        const elapsedAfter1 = Date.now() - obsStart;
        if (elapsedAfter1 < 350 && budgetMs - elapsedAfter1 > 220 && !signal?.aborted) {
          await sleepWithAbort(110, signal);
          const read2 = await fetchOnce({ ...axArgs, diffOnly: true }, budgetMs - (Date.now() - obsStart));
          if ("blocks" in read2 && read2.blocks) {
            const parsed2 = parseAxSnapshotBlocks(read2.blocks, true);
            if (parsed2.parsedOk) {
              applyAxSnapshotToSessionState(getAxStateForSession(targetSessionKey), parsed2);
              if (parsed2.pid !== null) lastObservedAxPid = parsed2.pid;
            }
            const baselineLen2 = parsed2.pid !== null ? lastAxBaselineTextLenByPid.get(parsed2.pid) : undefined;
            const compacted2 = compactAxSnapshotBlocksForModel(read2.blocks, 14_000, baselineLen2);
            const changedBetweenReads =
              compacted2.textPresentation !== compacted.textPresentation &&
              parsed2.upsertedElements.size + parsed2.removedIds.size > 0;
            if (changedBetweenReads) {
              compacted = compacted2;
              settled = false;
            }
          }
        }
        const frontmostAppChanged =
          !isAppSwitch && actedPid !== null && compacted.pid !== null && compacted.pid !== actedPid;
        return {
          type: "text",
          text: JSON.stringify({
            postActionObservation: {
              settled,
              elapsedMs: Date.now() - obsStart,
              ...(frontmostAppChanged ? { frontmostAppChanged: true, previousPid: actedPid } : {}),
              appName: compacted.appName,
              pid: compacted.pid,
              revision: compacted.revision,
              isBaseline: compacted.isBaseline,
              ...(compacted.diffOversized ? { diffOversized: true } : {}),
              textPresentation: compacted.textPresentation
            }
          })
        };
      }
      return {
        type: "text",
        text: JSON.stringify({
          postActionObservation: {
            settled: false,
            timedOut: read1.timedOut === true,
            elapsedMs: Date.now() - obsStart,
            note: "Auto-observation skipped after budget/error; action itself succeeded. Call ax_snapshot or screen_capture explicitly if needed."
          }
        })
      };
    };
    let consecutiveFailures = 0;
    let consecutiveFrontierNoToolTurns = 0;
    let forceFrontierReason: string | null = null;
    // Latch holding routing on frontier during finish verification across read-only inspection turns (R21 #6)
    let pendingFinishVerification = false;
    let requiresVisualGrounding = false;
    let outcomeUnknown = false;
    let hasSafetyInterrupt = false;
    let turnsSinceCompact = 0;
    // Track active observation picture coordinate space so clicks/moves/drags/scrolls never silently
    // drift by ~29% when screen_capture(maxWidth:1024) is followed by input_click without maxWidth.
    let activeCoordSpace: { maxWidth: number; displayId?: number } | null = null;
    const applyObservedCoordSpace = (toolName: string, args: Record<string, unknown>): Record<string, unknown> => {
      if (!activeCoordSpace) {
        return args;
      }
      const needsWidthSync = activeCoordSpace.maxWidth !== 1440 && args.maxWidth === undefined;
      const needsDisplaySync = activeCoordSpace.displayId !== undefined && args.displayId === undefined;
      if (!needsWidthSync && !needsDisplaySync) {
        return args;
      }
      const needsCoordSpace =
        (toolName === "input_click" && typeof args.x === "number" && typeof args.y === "number") ||
        (toolName === "input_move" &&
          args.relative !== true &&
          typeof args.x === "number" &&
          typeof args.y === "number") ||
        toolName === "input_drag" ||
        (toolName === "input_scroll" && typeof args.x === "number" && typeof args.y === "number") ||
        toolName === "overlay_draw" ||
        (toolName === "run_script" && args.dryRun !== true);
      if (!needsCoordSpace) {
        return args;
      }
      const next: Record<string, unknown> = { ...args };
      if (needsWidthSync) {
        next.maxWidth = activeCoordSpace.maxWidth;
      }
      if (needsDisplaySync) {
        next.displayId = activeCoordSpace.displayId;
      }
      return next;
    };
    // Cross-step recent pointer click history (applies to BOTH fast and frontier tiers and survives
    // interleaved screen_capture / ax_snapshot turns so the agent NEVER gets stuck clicking the same dead spot!).
    const recentClickHistory: Array<{ step: number; bucket: string; x: number; y: number }> = [];
    const extractClickPointsFromTool = (
      toolName: string,
      args: Record<string, unknown>
    ): Array<{ x: number; y: number }> => {
      if (
        toolName === "input_click" &&
        typeof args.x === "number" &&
        Number.isFinite(args.x) &&
        typeof args.y === "number" &&
        Number.isFinite(args.y)
      ) {
        return [{ x: args.x, y: args.y }];
      }
      if (toolName === "run_script" && typeof args.script === "string" && args.dryRun !== true) {
        const pts: Array<{ x: number; y: number }> = [];
        for (const rawLine of args.script.split(DSL_NEWLINE_REGEX)) {
          const toks = tokenizeScriptLine(rawLine.trim());
          if (!toks || toks.length < 2) continue;
          const verb = toks[0].toLowerCase();
          if (
            verb === "click" ||
            verb === "left_click" ||
            verb === "right_click" ||
            verb === "double_click" ||
            verb === "triple_click" ||
            verb === "middle_click"
          ) {
            for (const tok of toks.slice(1)) {
              const m = /^(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)$/.exec(tok);
              if (m) {
                const px = Number(m[1]);
                const py = Number(m[2]);
                if (Number.isFinite(px) && Number.isFinite(py)) pts.push({ x: px, y: py });
              }
            }
          }
        }
        return pts;
      }
      return [];
    };
    const clickBucketKey = (x: number, y: number): string => `${Math.round(x / 18)},${Math.round(y / 18)}`;

    // Stall / no-progress loop detectors so fast tier never spins 15+ steps repeating clicks, scrolls, or screenshots.
    let lastScreenshotHash: string | null = null;
    let mutatedSinceLastScreenshot = false;
    let consecutiveUnchangedCapturesAfterAction = 0;
    let consecutiveReadOnlyFastSteps = 0;
    let consecutiveScreenCaptureOnlyFastSteps = 0;
    let lastFastSingleActionTool: string | null = null;
    let consecutiveSameFastActionSteps = 0;
    let lastFastClickBucket: string | null = null;
    let consecutiveSameFastClickSteps = 0;
    let consecutiveScrollStepsAnyTier = 0;
    let sentScrollNudgeForCurrentStreak = false;
    const resetFastStallCounters = () => {
      consecutiveUnchangedCapturesAfterAction = 0;
      consecutiveReadOnlyFastSteps = 0;
      consecutiveScreenCaptureOnlyFastSteps = 0;
      lastFastSingleActionTool = null;
      consecutiveSameFastActionSteps = 0;
      lastFastClickBucket = null;
      consecutiveSameFastClickSteps = 0;
    };

    for (let step = 1; this.config.maxSteps === undefined || step <= this.config.maxSteps; step++) {
      const stepStartMs = Date.now();
      if (opts.signal?.aborted) {
        await this.updateTaskStateSafe(taskId, "queued");
        return {
          completed: false,
          summary: "Run aborted by caller signal.",
          steps: stepLogs,
          usage: tracker.summary(),
          taskId
        };
      }
      if (isTimeLimitReached()) {
        return await finishDueToTimeLimit();
      }

      const pruned = pruneContextImages(messages, this.config.maxImagesInContext);
      tracker.recordPrunedImages(pruned);

      const decision = classifyStep({
        instruction: step === 1 ? goal : undefined,
        phase: !hasActivePlan
          ? "plan"
          : pendingFinishVerification
            ? "verify"
            : forceFrontierReason
              ? "recover"
              : "execute",
        consecutiveFailures,
        maxFastRetries: this.config.maxFastRetries,
        hasActivePlan,
        requiresVisualGrounding,
        hasSafetyInterrupt,
        outcomeUnknown,
        isDestructive: highRiskGoal
      });
      const tier: ModelTier =
        this.config.frontierOnly || pendingFinishVerification || forceFrontierReason ? "frontier" : decision.tier;
      const reasons = this.config.frontierOnly
        ? ["Frontier-only mode enabled.", ...decision.reasons]
        : pendingFinishVerification
          ? [forceFrontierReason ?? "Frontier finish-verification latch active.", ...decision.reasons]
          : forceFrontierReason
            ? [forceFrontierReason, ...decision.reasons]
            : decision.reasons;
      const spec = tier === "frontier" ? this.config.frontier : this.config.fast;
      this.onProgress?.({
        type: "step_start",
        step,
        maxSteps: this.config.maxSteps,
        tier,
        label: !hasActivePlan
          ? "Planning steps…"
          : pendingFinishVerification
            ? "Verifying result…"
            : forceFrontierReason
              ? "Re-evaluating plan…"
              : "Thinking…"
      });

      const systemPrompt =
        tier === "frontier"
          ? [
              "You are the FRONTIER planner/recovery model for Freefall macOS desktop automation.",
              "Start by inspecting the target app via ax_snapshot(appName:...) — macOS Accessibility works on both native and Electron/Chromium apps and exposes exact clickable #elementIDs and coordinates; take a screen_capture only when visual layout is needed.",
              "Prefer ax_action (press/focus/setValue) over raw coordinate clicks whenever an element exists in the AX tree. Use open_url to navigate to http/https URLs instead of cmd+l + typing.",
              "Before typing text, verify an editable input field is actually focused (typing into unfocused web views triggers app shortcuts). For short predictable sequences inside an already-focused field (such as type + key return), batch them in run_script; use waitMs on screen_capture when waiting for a page to load.",
              "Avoid repetitive small scroll loops: use cmd+f (Find), ax_snapshot text search, Page Down, or larger pixel dy (e.g. dy:-900) instead.",
              "Call set_plan to record or update the active step-by-step plan (preserved verbatim across context compaction; once set_plan is used, only set_plan updates the plan).",
              "For coordinate tools (input_click, input_move, input_drag, input_scroll), match the fullPictureWidth (maxWidth, default 1440) of your last capture. For input_scroll, pass x and y over the scrollable pane.",
              "Keep output concise for speed: set text to null on routine steps, and write one short sentence only when recording discovered state, changing plan, or reporting an error/unexpected side effect.",
              "ONLY call finish_task after verifying the goal is actually achieved."
            ].join(" ")
          : [
              "You are the FAST routine UI executor for Freefall macOS desktop automation.",
              "Execute concrete planned steps using ax_snapshot(diffOnly:true), ax_action, open_url, and short predictable run_script batches (use maxWidth:1024 if a screenshot is needed, and pass matching maxWidth on coordinate tools).",
              "Verify an editable input is focused before typing. For input_scroll, pass x and y over the scrollable pane and use large pixel deltas (e.g. dy:-700) or cmd+f instead of tiny incremental scrolls.",
              "Keep text null on routine steps for speed. Never repeat blind clicks, scrolls, or screenshots when the screen is not changing — inspect with ax_snapshot or call escalate_to_planner immediately if UI state is unexpected, ambiguous, destructive, interrupted, or fails. Call finish_task only once verified complete."
            ].join(" ");

      const estIn = estimateMessagesInputTokens(systemPrompt, messages, this.tools, spec.provider);
      let resp: ModelTurnResponse;
      const modelStartMs = Date.now();
      let modelMs = 0;
      try {
        resp = await this.backend.complete(
          tier,
          spec,
          {
            systemPrompt,
            messages,
            tools: this.tools,
            maxTokens: spec.maxTokens ?? (tier === "frontier" ? 4096 : 1536)
          },
          runSignal
        );
        modelMs = Date.now() - modelStartMs;
      } catch (err) {
        if (!opts.signal?.aborted && isTimeLimitReached()) {
          return await finishDueToTimeLimit();
        }
        modelMs = Date.now() - modelStartMs;
        const msg = err instanceof Error ? err.message : String(err);
        const errLog: RunStepLog = {
          step,
          tier,
          model: spec.model,
          reasons,
          toolCalls: [],
          error: msg,
          inputTokens: estIn,
          outputTokens: 0,
          wallMs: Date.now() - stepStartMs,
          modelMs,
          toolMs: 0
        };
        stepLogs.push(errLog);
        this.appendTraceLine({ type: "step", ...errLog });
        tracker.recordStep(tier, estIn, 0);
        if (tier === "fast") {
          consecutiveFailures += 1;
          forceFrontierReason = `Fast model backend error: ${msg}`;
          tracker.recordEscalation();
          continue;
        }
        await this.updateTaskStateSafe(taskId, "queued");
        return {
          completed: false,
          summary: `Frontier model error at step ${step}: ${msg}`,
          steps: stepLogs,
          usage: tracker.summary(),
          taskId
        };
      }

      const inTok = resp.usage?.inputTokens ?? estIn;
      const outTok = resp.usage?.outputTokens ?? estimateTextTokens((resp.text ?? "") + JSON.stringify(resp.toolCalls));
      tracker.recordStep(tier, inTok, outTok);

      const logEntry: RunStepLog = {
        step,
        tier,
        model: spec.model,
        reasons,
        toolCalls: resp.toolCalls.map((tc) => tc.name),
        argSummaries: resp.toolCalls.map((tc) => summarizeToolCallForLog(tc)),
        stopReason: resp.stopReason,
        inputTokens: inTok,
        outputTokens: outTok,
        textChars: resp.text ? resp.text.trim().length : 0,
        modelMs,
        toolMs: 0,
        ...(typeof resp.innerTurns === "number" ? { innerTurns: resp.innerTurns } : {}),
        ...(typeof resp.usage?.cacheReadInputTokens === "number"
          ? { cacheReadInputTokens: resp.usage.cacheReadInputTokens }
          : {}),
        ...(typeof resp.usage?.cacheCreationInputTokens === "number"
          ? { cacheCreationInputTokens: resp.usage.cacheCreationInputTokens }
          : {}),
        ...(resp.sessionRestartReason ? { sessionRestartReason: resp.sessionRestartReason } : {})
      };
      stepLogs.push(logEntry);

      // Handle refusal, truncation (including model_context_window_exceeded), pause_turn, or unknown
      // stop reasons BEFORE executing ANY tool calls or marking complete (P1-1, P1-3, R15 #8)!
      if (resp.stopReason === "refusal") {
        const refMsg = resp.text?.trim() || "Model refused to complete the request.";
        logEntry.error = `Refusal: ${refMsg}`;
        await this.updateTaskStateSafe(taskId, "queued");
        return {
          completed: false,
          summary: `Model refusal at step ${step}: ${refMsg}`,
          steps: stepLogs,
          usage: tracker.summary(),
          taskId
        };
      }

      const isNonExecutableStop =
        resp.stopReason === "max_tokens" || resp.stopReason === "pause_turn" || resp.stopReason === "other";
      if (isNonExecutableStop) {
        const label = resp.rawStopReason || resp.stopReason;
        logEntry.error = `Model reply stopped with '${label}'; discarding any partial tool calls.`;
        if (tier === "fast") {
          consecutiveFailures += 1;
          forceFrontierReason = `Fast model stopped with '${label}'; escalating to frontier.`;
          logEntry.escalated = forceFrontierReason;
          tracker.recordEscalation();
          messages.push({
            role: "user",
            content: [
              {
                type: "text",
                text: `Previous fast reply stopped with '${label}' and was discarded; please issue a concise valid next action.`
              }
            ]
          });
          continue;
        }
        await this.updateTaskStateSafe(taskId, "queued");
        return {
          completed: false,
          summary: `Frontier model stopped with '${label}' on step ${step}.`,
          steps: stepLogs,
          usage: tracker.summary(),
          taskId
        };
      }

      // Trim whitespace-only text before appending so Anthropic never receives invalid whitespace-only text blocks (R19 #5)
      const trimmedRespText = resp.text?.trim() ?? "";
      if (trimmedRespText) {
        lastAssistantNote = trimmedRespText;
      }
      messages.push({
        role: "assistant",
        content: trimmedRespText ? [{ type: "text", text: trimmedRespText }] : [],
        toolCalls: resp.toolCalls.length > 0 ? resp.toolCalls : undefined
      });

      // Non-destructive frontier note retention:
      // - Once `set_plan` has been called (`activePlan !== null`), prose NEVER overwrites `activePlan`; all prose goes to `frontierRemarks`.
      // - Before `set_plan` has ever been called, store prose non-destructively in `fallbackProseNotes` up to `MAX_PLAN_CHARS`
      //   (marking any truncation), ALWAYS pinning the first frontier note plus the 3 longest middle notes and 4 most recent notes
      //   so neither concise early plans nor substantive late plans are ever evicted (R19 #2/#3, R20 #1/#2).
      if (tier === "frontier") {
        if (trimmedRespText) {
          if (activePlan !== null) {
            const remarkText =
              trimmedRespText.length > 4000
                ? `${safeSliceUtf16(trimmedRespText, 3984)}\n...[truncated]`
                : trimmedRespText;
            frontierRemarks.push({ step, text: remarkText });
            if (frontierRemarks.length > MAX_FRONTIER_REMARKS) {
              frontierRemarks.shift();
            }
          } else {
            const boundedNote =
              trimmedRespText.length > MAX_PLAN_CHARS
                ? `${safeSliceUtf16(trimmedRespText, MAX_PLAN_CHARS - 16)}\n...[truncated]`
                : trimmedRespText;
            fallbackProseNotes.push({ step, text: boundedNote });
            if (fallbackProseNotes.length > 8) {
              const firstNote = fallbackProseNotes[0];
              const recentFour = fallbackProseNotes.slice(-4);
              const reservedSteps = new Set([firstNote.step, ...recentFour.map((n) => n.step)]);
              const topMiddle = fallbackProseNotes
                .slice(1, -4)
                .filter((n) => !reservedSteps.has(n.step))
                .sort((a, b) => b.text.length - a.text.length || b.step - a.step)
                .slice(0, 3);
              const keptByStep = new Map<number, { step: number; text: string }>();
              for (const n of [firstNote, ...topMiddle, ...recentFour]) {
                keptByStep.set(n.step, n);
              }
              const kept = Array.from(keptByStep.values()).sort((a, b) => a.step - b.step);
              fallbackProseNotes.length = 0;
              fallbackProseNotes.push(...kept);
            }
          }
        }
        hasActivePlan = true;
        forceFrontierReason = null;
        requiresVisualGrounding = false;
        outcomeUnknown = false;
        hasSafetyInterrupt = false;
      }

      // NEVER treat a text-only turn (no tool calls) as `completed: true` (P1-1)!
      // Completion requires an explicit `finish_task` tool call.
      if (resp.toolCalls.length === 0) {
        if (tier === "fast") {
          consecutiveFailures += 1;
          forceFrontierReason = "Fast executor returned no tool calls without calling finish_task.";
          logEntry.escalated = forceFrontierReason;
          tracker.recordEscalation();
          messages.push({
            role: "user",
            content: [{ type: "text", text: "No tool action was emitted; escalating to frontier planner." }]
          });
          continue;
        }
        // Frontier text-only turn: be truthful about whether the active plan changed AND always mention `finish_task` (R19 #2, R20 #3)
        if (trimmedRespText) {
          consecutiveFrontierNoToolTurns += 1;
          if (consecutiveFrontierNoToolTurns >= 2) {
            await this.updateTaskStateSafe(taskId, "queued");
            return {
              completed: false,
              summary: `Frontier stopped emitting tool actions without calling finish_task: ${trimmedRespText}`,
              steps: stepLogs,
              usage: tracker.summary(),
              taskId
            };
          }
          const followUpPrompt =
            activePlan !== null
              ? "Noted, but the active plan is unchanged; call set_plan to replace it, execute the next concrete step using tools, or call finish_task if the goal is already verified complete."
              : "Noted. Call set_plan to pin your step-by-step plan across compaction, execute the next concrete step using tools, or call finish_task if the goal is already verified complete.";
          messages.push({
            role: "user",
            content: [{ type: "text", text: followUpPrompt }]
          });
          continue;
        }
        await this.updateTaskStateSafe(taskId, "queued");
        return {
          completed: false,
          summary: `Frontier returned an empty response with no tool calls at step ${step}.`,
          steps: stepLogs,
          usage: tracker.summary(),
          taskId
        };
      }

      consecutiveFrontierNoToolTurns = 0;
      let stepHadFailure = false;
      let batchAbortedReason: string | null = null;
      let batchAbortAllowsTrailingCapture = false;
      let finishedSummary: string | null = null;
      const executedStepTools: RouterToolCall[] = [];
      let stepToolMs = 0;
      let lastMutatingActionTool: RouterToolCall | null = null;
      let lastMutatingToolMessageIdx = -1;
      let observedExplicitlyAfterMutation = false;
      let mutatedInThisBatch = false;

      for (const rawTc of resp.toolCalls) {
        // Canonicalize Skydive DSL aliases ONCE before risk inspection, repeat-click tracking, and execution
        const tc: RouterToolCall =
          rawTc.name === "run_script" && typeof rawTc.arguments.script === "string"
            ? { ...rawTc, arguments: { ...rawTc.arguments, script: canonicalizeSkydiveScript(rawTc.arguments.script) } }
            : rawTc;
        if (!opts.signal?.aborted && isTimeLimitReached()) {
          logEntry.toolMs = stepToolMs;
          logEntry.wallMs = Date.now() - stepStartMs;
          this.appendTraceLine({ type: "step", ...logEntry });
          return await finishDueToTimeLimit();
        }
        // Once any call in the batch signals escalation, error, interrupt, outcomeUnknown, or malformed args,
        // STOP executing remaining desktop actions and emit skipped tool results for valid history (P1-2)!
        // Exception: after an ordinary non-interrupt tool error, allow a trailing read-only `screen_capture`
        // so the model immediately sees current state instead of burning an extra screenshot-only turn.
        if (batchAbortedReason !== null && !(batchAbortAllowsTrailingCapture && tc.name === "screen_capture")) {
          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: [{ type: "text", text: JSON.stringify({ skipped: true, reason: batchAbortedReason }) }]
          });
          continue;
        }

        // Reject malformed/truncated tool call arguments without ever executing them (P1-3)
        if (tc.parseError) {
          stepHadFailure = true;
          logEntry.error = tc.parseError;
          batchAbortedReason = tc.parseError;
          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: [{ type: "text", text: JSON.stringify({ error: tc.parseError }) }]
          });
          continue;
        }

        if (tc.name === "finish_task") {
          // Use `trimmedRespText` so whitespace-only model text never becomes a blank completion summary (R20 #6)
          const proposedSummary =
            typeof tc.arguments.summary === "string" && tc.arguments.summary.trim()
              ? tc.arguments.summary.trim()
              : trimmedRespText || "Task completed.";
          if (tier === "fast" && this.config.verifyFinishWithFrontier) {
            pendingFinishVerification = true;
            forceFrontierReason = `Fast tier proposed completion ("${safeSliceUtf16(proposedSummary, 200)}"); frontier sign-off verification required.`;
            logEntry.escalated = forceFrontierReason;
            tracker.recordEscalation();
            batchAbortedReason = forceFrontierReason;
            messages.push({
              role: "tool",
              toolCallId: tc.id,
              toolName: tc.name,
              content: [
                {
                  type: "text",
                  text: JSON.stringify({
                    verified: false,
                    escalated: true,
                    reason: "Fast tier completion requires frontier verification before finishing.",
                    proposedSummary
                  })
                }
              ]
            });
            continue;
          }
          pendingFinishVerification = false;
          finishedSummary = proposedSummary;
          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: [{ type: "text", text: JSON.stringify({ ok: true, summary: finishedSummary }) }]
          });
          batchAbortedReason = "Task finished.";
          continue;
        }

        if (tc.name === "escalate_to_planner") {
          const reason =
            typeof tc.arguments.reason === "string" && tc.arguments.reason.trim()
              ? tc.arguments.reason.trim()
              : "Fast executor requested frontier planner assistance.";
          forceFrontierReason = reason;
          requiresVisualGrounding = tc.arguments.needsVisualGrounding === true;
          logEntry.escalated = reason;
          tracker.recordEscalation();
          batchAbortedReason = `Escalated to frontier: ${reason}`;
          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: [{ type: "text", text: JSON.stringify({ escalated: true, reason }) }]
          });
          continue;
        }

        if (tc.name === "set_plan" && tier === "frontier") {
          const planText = typeof tc.arguments.plan === "string" ? tc.arguments.plan.trim() : "";
          if (!planText) {
            stepHadFailure = true;
            logEntry.error = "set_plan requires a non-empty 'plan' string.";
            batchAbortedReason = logEntry.error;
            messages.push({
              role: "tool",
              toolCallId: tc.id,
              toolName: tc.name,
              content: [{ type: "text", text: JSON.stringify({ error: logEntry.error }) }]
            });
            continue;
          }
          if (planText.length > MAX_PLAN_CHARS) {
            stepHadFailure = true;
            logEntry.error = `set_plan rejected: plan length (${planText.length} chars) exceeds maximum of ${MAX_PLAN_CHARS} characters; condense the plan and retry.`;
            batchAbortedReason = logEntry.error;
            messages.push({
              role: "tool",
              toolCallId: tc.id,
              toolName: tc.name,
              content: [
                {
                  type: "text",
                  text: JSON.stringify({
                    error: logEntry.error,
                    maxChars: MAX_PLAN_CHARS,
                    receivedChars: planText.length
                  })
                }
              ]
            });
            continue;
          }
          activePlan = { step, text: planText };
          fallbackProseNotes.length = 0;
          hasActivePlan = true;
          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: [{ type: "text", text: JSON.stringify({ ok: true, step, chars: planText.length }) }]
          });
          continue;
        }

        // Pre-execution risk & safety gate: prevents fast tier from clearing interrupts, approving confirmations,
        // or running destructive actions / held-command chords / destructive AX button presses without frontier oversight (P2-2, P2-5, R15 #3, R23 #2, R24 #5, #6)!
        const sessionAxState = tc.name === "ax_action" ? getAxStateForSession(tc.arguments.sessionKey) : undefined;
        const riskReason = inspectToolCallRisk(
          tc,
          tier,
          highRiskGoal,
          opts.hasConfirmationHandler === true,
          commandKeyHeld,
          sessionAxState
        );
        if (riskReason) {
          if (tier === "fast") {
            forceFrontierReason = riskReason;
            logEntry.escalated = riskReason;
            tracker.recordEscalation();
          } else {
            stepHadFailure = true;
            logEntry.error = riskReason;
          }
          batchAbortedReason = riskReason;
          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: [{ type: "text", text: JSON.stringify({ blocked: true, reason: riskReason }) }]
          });
          continue;
        }

        // All-tier human approval gate for destructive/sensitive actions (protects frontier & --frontier-only HUD runs!)
        if (this.config.requireHumanApprovalForDestructive || this.requestHumanApproval) {
          const destructive = inspectDestructiveActionForApproval(tc, commandKeyHeld, sessionAxState);
          if (destructive) {
            if (!this.requestHumanApproval) {
              const denyMsg = `Blocked destructive/sensitive action (${destructive.summary}) — explicit human approval is required and no interactive approver is attached.`;
              stepHadFailure = true;
              logEntry.error = denyMsg;
              batchAbortedReason = denyMsg;
              batchAbortAllowsTrailingCapture = false;
              messages.push({
                role: "tool",
                toolCallId: tc.id,
                toolName: tc.name,
                content: [
                  {
                    type: "text",
                    text: JSON.stringify({ ok: false, blocked: true, humanApprovalRequired: true, reason: denyMsg })
                  }
                ]
              });
              continue;
            }
            this.onProgress?.({
              type: "approval_needed",
              step,
              maxSteps: this.config.maxSteps,
              tier,
              tool: tc.name,
              label: destructive.summary
            });
            let approval: { approved: boolean; reason?: string };
            try {
              approval = await this.requestHumanApproval(
                { tool: tc.name, reason: destructive.reason, summary: destructive.summary },
                runSignal
              );
            } catch (err) {
              approval = { approved: false, reason: err instanceof Error ? err.message : String(err) };
            }
            if (!approval.approved) {
              const denyMsg = `User denied destructive action (${destructive.summary}): ${approval.reason || "Cancelled"}. Do NOT retry or bypass without user permission.`;
              stepHadFailure = true;
              logEntry.error = denyMsg;
              batchAbortedReason = denyMsg;
              batchAbortAllowsTrailingCapture = false;
              messages.push({
                role: "tool",
                toolCallId: tc.id,
                toolName: tc.name,
                content: [
                  {
                    type: "text",
                    text: JSON.stringify({ ok: false, blocked: true, userDenied: true, reason: denyMsg })
                  }
                ]
              });
              continue;
            }
          }
        }

        try {
          let effectiveArgs = applyObservedCoordSpace(tc.name, tc.arguments);
          // Enforce typing focus guard during autonomous runs (unless caller explicitly sets allowUnfocused: true)
          if (
            (tc.name === "input_type" || (tc.name === "run_script" && effectiveArgs.dryRun !== true)) &&
            effectiveArgs.allowUnfocused !== true &&
            effectiveArgs.requireEditableFocus === undefined
          ) {
            effectiveArgs = { ...effectiveArgs, requireEditableFocus: true };
          }
          // When `screen_capture` follows a mutating tool in the same batch, pause 120ms and request
          // a fresh frame (maxFrameAgeMs: 100) so the screenshot never predates the action!
          if (tc.name === "screen_capture" && mutatedInThisBatch) {
            await sleepWithAbort(120, runSignal);
            if (effectiveArgs.maxFrameAgeMs === undefined) {
              effectiveArgs = { ...effectiveArgs, maxFrameAgeMs: 100 };
            }
          }

          // Cross-step repeat-click circuit breaker (BOTH fast and frontier tiers!):
          // Prune entries older than 6 steps so legitimately revisiting a spot much later is allowed,
          // while preventing stuck click -> screenshot -> same-click loops on dead coordinates.
          while (recentClickHistory.length > 0 && step - recentClickHistory[0].step > 6) {
            recentClickHistory.shift();
          }
          const plannedClicks = extractClickPointsFromTool(tc.name, effectiveArgs);
          let blockedRepeatClick: { x: number; y: number; priorCount: number } | null = null;
          let warnedRepeatClick: { x: number; y: number; totalCount: number } | null = null;
          for (const pt of plannedClicks) {
            const b = clickBucketKey(pt.x, pt.y);
            const priorCount = recentClickHistory.filter((h) => h.bucket === b).length;
            if (priorCount >= 2) {
              blockedRepeatClick = { x: Math.round(pt.x), y: Math.round(pt.y), priorCount };
              break;
            }
            if (priorCount === 1) {
              warnedRepeatClick = { x: Math.round(pt.x), y: Math.round(pt.y), totalCount: priorCount + 1 };
            }
          }
          if (blockedRepeatClick) {
            const blockMsg =
              `Blocked repeated click near (${blockedRepeatClick.x}, ${blockedRepeatClick.y}) — already clicked this exact area ${blockedRepeatClick.priorCount} times in the last 6 steps without progress. ` +
              "Do NOT click these coordinates again: inspect clickable controls with ax_snapshot and use ax_action, use keyboard navigation/shortcuts (e.g. cmd+f, cmd+k, tab, return), or pick a clearly different target.";
            this.onProgress?.({
              type: "action",
              step,
              maxSteps: this.config.maxSteps,
              tier,
              tool: "escalate_to_planner",
              label: "Blocked repeat click — switching approach…"
            });
            if (tier === "fast") {
              forceFrontierReason = blockMsg;
              logEntry.escalated = blockMsg;
              tracker.recordEscalation();
            } else {
              logEntry.error = blockMsg;
            }
            batchAbortedReason = blockMsg;
            messages.push({
              role: "tool",
              toolCallId: tc.id,
              toolName: tc.name,
              content: [
                {
                  type: "text",
                  text: JSON.stringify({ ok: false, blocked: true, repeatedClickBlocked: true, error: blockMsg })
                }
              ]
            });
            continue;
          }

          this.onToolExecuted?.({ tier, name: tc.name, arguments: effectiveArgs, commandKeyHeld });
          const resolvedForUi =
            tc.name === "ax_action" && sessionAxState
              ? (() => {
                  const r = resolveAxElementForAction(sessionAxState, effectiveArgs);
                  return r.ok ? r.label : undefined;
                })()
              : undefined;
          this.onProgress?.({
            type: "action",
            step,
            maxSteps: this.config.maxSteps,
            tier,
            tool: tc.name,
            label: describeToolActionForHumans(tc.name, effectiveArgs, resolvedForUi)
          });
          const toolCallStartMs = Date.now();
          const blocks = await this.executeTool(tc.name, effectiveArgs, runSignal);
          stepToolMs += Date.now() - toolCallStartMs;
          for (const pt of plannedClicks) {
            recentClickHistory.push({ step, bucket: clickBucketKey(pt.x, pt.y), x: pt.x, y: pt.y });
            if (recentClickHistory.length > 24) recentClickHistory.shift();
          }
          executedStepTools.push({ ...tc, arguments: effectiveArgs });
          commandKeyHeld = updateCommandHeldState({ ...tc, arguments: effectiveArgs }, commandKeyHeld);
          let toolMessageBlocks: RouterContentBlock[] = [...blocks];
          if (tc.name === "ax_snapshot") {
            const parsedSnap = parseAxSnapshotBlocks(blocks, effectiveArgs.diffOnly === true);
            if (parsedSnap.parsedOk) {
              applyAxSnapshotToSessionState(getAxStateForSession(effectiveArgs.sessionKey), parsedSnap);
              if (parsedSnap.pid !== null) lastObservedAxPid = parsedSnap.pid;
              if (typeof effectiveArgs.sessionKey === "string") lastObservedAxSessionKey = effectiveArgs.sessionKey;
            }
            const baselineLen = parsedSnap.pid !== null ? lastAxBaselineTextLenByPid.get(parsedSnap.pid) : undefined;
            const compacted = compactAxSnapshotBlocksForModel(blocks, this.config.axMaxCharsForModel, baselineLen);
            if (compacted.isBaseline && compacted.pid !== null) {
              lastAxBaselineTextLenByPid.set(compacted.pid, compacted.textLen);
            }
            toolMessageBlocks = [...compacted.blocks];
            const axMaxW =
              typeof effectiveArgs.maxWidth === "number" && Number.isFinite(effectiveArgs.maxWidth)
                ? effectiveArgs.maxWidth
                : 1440;
            activeCoordSpace = { maxWidth: axMaxW };
            observedExplicitlyAfterMutation = true;
          } else if (tc.name === "screen_list_windows") {
            toolMessageBlocks = compactWindowListBlocksForModel(blocks);
          } else if (tc.name === "screen_capture") {
            observedExplicitlyAfterMutation = true;
            let capturedWidth: number | undefined;
            let capturedDisplayId: number | undefined;
            for (const b of blocks) {
              if (b.type === "text" && b.text) {
                try {
                  const parsed = JSON.parse(b.text) as Record<string, unknown>;
                  if (typeof parsed.fullPictureWidth === "number" && Number.isFinite(parsed.fullPictureWidth)) {
                    capturedWidth = parsed.fullPictureWidth;
                  }
                  if (typeof parsed.displayId === "number" && Number.isFinite(parsed.displayId)) {
                    capturedDisplayId = parsed.displayId;
                  }
                  if (typeof parsed.frameAgeMs === "number" && Number.isFinite(parsed.frameAgeMs)) {
                    logEntry.frameAgeMs = parsed.frameAgeMs;
                  }
                } catch {
                  // ignore non-JSON text block
                }
              }
            }
            if (
              capturedWidth === undefined &&
              typeof effectiveArgs.maxWidth === "number" &&
              Number.isFinite(effectiveArgs.maxWidth)
            ) {
              capturedWidth = effectiveArgs.maxWidth;
            }
            if (capturedWidth !== undefined) {
              activeCoordSpace = {
                maxWidth: capturedWidth,
                ...(capturedDisplayId !== undefined ? { displayId: capturedDisplayId } : {})
              };
            }
          }

          // Detect visually identical real screenshots after a mutating action so the model doesn't blindly loop.
          if (warnedRepeatClick) {
            toolMessageBlocks.push({
              type: "text",
              text: JSON.stringify({
                repeatedClickWarning: true,
                warning: `You have now clicked near (${warnedRepeatClick.x}, ${warnedRepeatClick.y}) ${warnedRepeatClick.totalCount} times recently. A 3rd click at the same spot will be blocked — verify whether it had effect via ax_snapshot + ax_action or try a different target/shortcut.`
              })
            });
            if (tier === "fast" && !forceFrontierReason) {
              forceFrontierReason = `Fast executor clicked near (${warnedRepeatClick.x}, ${warnedRepeatClick.y}) ${warnedRepeatClick.totalCount} times within 6 steps; escalating to frontier.`;
              logEntry.escalated = forceFrontierReason;
              tracker.recordEscalation();
            }
          }
          if (tc.name === "screen_capture") {
            const imgBlock = blocks.find(
              (b) => b.type === "image" && typeof b.data === "string" && b.data.length >= 256
            );
            if (imgBlock?.data) {
              const hash = crypto.createHash("sha256").update(imgBlock.data).digest("hex");
              if (lastScreenshotHash !== null && hash === lastScreenshotHash && mutatedSinceLastScreenshot) {
                if (tier === "fast") {
                  consecutiveUnchangedCapturesAfterAction += 1;
                }
                toolMessageBlocks.push({
                  type: "text",
                  text: JSON.stringify({
                    visualChangeDetected: false,
                    warning:
                      "Screen image is pixel-identical to the previous capture; your last action(s) had no visible effect. Check target coordinates/maxWidth, pass x,y to input_scroll over the scrollable pane with pixel dy (e.g. -400), or use ax_snapshot + ax_action."
                  })
                });
              } else if (lastScreenshotHash !== null && hash !== lastScreenshotHash) {
                consecutiveUnchangedCapturesAfterAction = 0;
              }
              lastScreenshotHash = hash;
              mutatedSinceLastScreenshot = false;
            }
          }

          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: toolMessageBlocks
          });
          // Inspect structured JSON payload for outcomeUnknown, interrupted, or ANY desktop tool `ok === false` (P1-2, P2-2, R15 #4)
          let toolCallSucceeded = true;
          for (const b of blocks) {
            if (b.type === "text" && b.text) {
              try {
                const parsed = JSON.parse(b.text) as Record<string, unknown>;
                if (parsed && typeof parsed === "object") {
                  if (parsed.outcomeUnknown === true) {
                    toolCallSucceeded = false;
                    outcomeUnknown = true;
                    forceFrontierReason = `Tool '${tc.name}' returned outcomeUnknown.`;
                    logEntry.escalated = forceFrontierReason;
                    tracker.recordEscalation();
                    batchAbortedReason = forceFrontierReason;
                    break;
                  }
                  if (parsed.interrupted === true) {
                    toolCallSucceeded = false;
                    hasSafetyInterrupt = true;
                    commandKeyHeld = false;
                    forceFrontierReason = `InputGuard interrupt latched during '${tc.name}'.`;
                    logEntry.escalated = forceFrontierReason;
                    tracker.recordEscalation();
                    batchAbortedReason = forceFrontierReason;
                    break;
                  }
                  if (parsed.ok === false) {
                    toolCallSucceeded = false;
                    stepHadFailure = true;
                    const detail = typeof parsed.detail === "string" ? parsed.detail : "ok=false";
                    logEntry.error = `Tool '${tc.name}' returned ok=false (${detail})`;
                    batchAbortedReason = logEntry.error;
                    batchAbortAllowsTrailingCapture = true;
                    break;
                  }
                }
              } catch {
                // Non-JSON text block; ignore
              }
            }
          }
          if (toolCallSucceeded && !isReadOnlyToolCall(tc)) {
            mutatedSinceLastScreenshot = true;
            mutatedInThisBatch = true;
            lastExecutedToolsSummary = executedStepTools.map((t) => summarizeToolCallForLog(t)).join(", ");
            if (AUTO_OBSERVE_ACTION_TOOLS.has(tc.name)) {
              lastMutatingActionTool = { ...tc, arguments: effectiveArgs };
              lastMutatingToolMessageIdx = messages.length - 1;
              observedExplicitlyAfterMutation = false;
            }
          }
          // Release finish-verification latch ONLY after a SUCCESSFUL non-read-only mutation by frontier (R21 #6, R22 #8)
          if (tier === "frontier" && pendingFinishVerification && toolCallSucceeded && !isReadOnlyToolCall(tc)) {
            pendingFinishVerification = false;
          }
        } catch (err) {
          if (!opts.signal?.aborted && isTimeLimitReached()) {
            logEntry.toolMs = stepToolMs;
            logEntry.wallMs = Date.now() - stepStartMs;
            this.appendTraceLine({ type: "step", ...logEntry });
            return await finishDueToTimeLimit();
          }
          stepHadFailure = true;
          const errMsg = err instanceof Error ? err.message : String(err);
          logEntry.error = errMsg;
          // Detect InputGuard interruption via dedicated native RPC error code (-32010) OR anchored prefix
          // on interruptible tools (including `ax_action` and wrapped confirmation interrupts, R18 #6, R19 #1)!
          const isInterruptCode = (err as { rpcCode?: unknown })?.rpcCode === INPUT_GUARD_INTERRUPT_RPC_CODE;
          const isInterruptMsg =
            INPUT_GUARD_INTERRUPTIBLE_TOOLS.has(tc.name) && INPUT_GUARD_INTERRUPT_ERROR_REGEX.test(errMsg);
          if (isInterruptCode || isInterruptMsg) {
            hasSafetyInterrupt = true;
            commandKeyHeld = false;
            forceFrontierReason = `InputGuard safety interrupt: ${errMsg}`;
            logEntry.escalated = forceFrontierReason;
            tracker.recordEscalation();
            batchAbortedReason = forceFrontierReason;
          } else {
            batchAbortedReason = `Tool '${tc.name}' failed: ${errMsg}`;
            batchAbortAllowsTrailingCapture = true;
          }
          messages.push({
            role: "tool",
            toolCallId: tc.id,
            toolName: tc.name,
            content: [{ type: "text", text: JSON.stringify({ error: errMsg }) }]
          });
        }
      }

      // Optional bounded post-action AX observation (<=900 ms, non-fatal) to eliminate standalone observe round-trips
      if (
        this.config.autoObserveAfterAction &&
        finishedSummary === null &&
        !stepHadFailure &&
        batchAbortedReason === null &&
        lastMutatingActionTool !== null &&
        lastMutatingToolMessageIdx >= 0 &&
        !observedExplicitlyAfterMutation &&
        !runSignal.aborted
      ) {
        const obsStart = Date.now();
        const obsBlock = await runBoundedAxObserve(lastMutatingActionTool, runSignal);
        stepToolMs += Date.now() - obsStart;
        if (obsBlock && messages[lastMutatingToolMessageIdx]) {
          messages[lastMutatingToolMessageIdx].content.push(obsBlock);
        }
      }

      logEntry.toolMs = stepToolMs;
      logEntry.wallMs = Date.now() - stepStartMs;
      this.appendTraceLine({ type: "step", ...logEntry });

      if (finishedSummary !== null) {
        await this.updateTaskStateSafe(taskId, "done");
        this.appendTraceLine({ type: "run_end", completed: true, totalSteps: stepLogs.length });
        return {
          completed: true,
          summary: finishedSummary,
          steps: stepLogs,
          usage: tracker.summary(),
          taskId
        };
      }

      if (stepHadFailure) {
        consecutiveFailures += 1;
        if (tier === "fast" && !forceFrontierReason && consecutiveFailures >= this.config.maxFastRetries) {
          forceFrontierReason = `Fast executor failed ${consecutiveFailures} consecutive step(s); escalating for recovery.`;
          logEntry.escalated = forceFrontierReason;
          tracker.recordEscalation();
        }
      } else if (!forceFrontierReason) {
        consecutiveFailures = 0;
      }

      // Scroll-stall nudge across BOTH fast and frontier tiers: after 4 consecutive scroll-only steps,
      // add a one-time non-blocking tip suggesting cmd+f, ax_snapshot text search, Page Down, or larger dy.
      const stepHadScroll = executedStepTools.some((t) => t.name === "input_scroll");
      const stepHadNonScrollAction = executedStepTools.some((t) => !isReadOnlyToolCall(t) && t.name !== "input_scroll");
      if (stepHadScroll && !stepHadNonScrollAction) {
        consecutiveScrollStepsAnyTier += 1;
        if (consecutiveScrollStepsAnyTier === 4 && !sentScrollNudgeForCurrentStreak) {
          sentScrollNudgeForCurrentStreak = true;
          messages.push({
            role: "user",
            content: [
              {
                type: "text",
                text: "Tip: You have scrolled 4 consecutive steps without clicking/acting. Consider using cmd+f (Find), ax_snapshot text search, Page Down, or a larger pixel delta (e.g. dy:-900) to jump directly to the target."
              }
            ]
          });
        }
      } else if (stepHadNonScrollAction) {
        consecutiveScrollStepsAnyTier = 0;
        sentScrollNudgeForCurrentStreak = false;
      }

      if (tier === "frontier") {
        resetFastStallCounters();
      } else if (!stepHadFailure && !forceFrontierReason && executedStepTools.length > 0) {
        const allReadOnly = executedStepTools.every((t) => isReadOnlyToolCall(t));
        const screenCaptureOnly = executedStepTools.every((t) => t.name === "screen_capture");
        consecutiveScreenCaptureOnlyFastSteps = screenCaptureOnly ? consecutiveScreenCaptureOnlyFastSteps + 1 : 0;
        consecutiveReadOnlyFastSteps = allReadOnly ? consecutiveReadOnlyFastSteps + 1 : 0;

        if (!allReadOnly && executedStepTools.length === 1) {
          const singleTool = executedStepTools[0];
          const singleName = singleTool.name;
          // Track blind pointer/scroll repetition by tool name, and AX repetition by exact (elementID, action)
          // so clicking distinct AX checklist items (#101, #102, ...) is never mistaken for a stall.
          const stallKey =
            singleName === "input_scroll" || singleName === "input_click" || singleName === "input_move"
              ? singleName
              : singleName === "ax_action" && typeof singleTool.arguments.elementID === "number"
                ? `ax_action:${singleTool.arguments.elementID}:${String(singleTool.arguments.action ?? "")}`
                : null;
          if (stallKey !== null && stallKey === lastFastSingleActionTool) {
            consecutiveSameFastActionSteps += 1;
          } else {
            lastFastSingleActionTool = stallKey;
            consecutiveSameFastActionSteps = stallKey !== null ? 1 : 0;
          }
        } else {
          lastFastSingleActionTool = null;
          consecutiveSameFastActionSteps = 0;
        }

        if (
          executedStepTools.length === 1 &&
          executedStepTools[0].name === "input_click" &&
          typeof executedStepTools[0].arguments.x === "number" &&
          typeof executedStepTools[0].arguments.y === "number"
        ) {
          const bucket = `${Math.round(executedStepTools[0].arguments.x / 10)},${Math.round(executedStepTools[0].arguments.y / 10)}`;
          if (bucket === lastFastClickBucket) {
            consecutiveSameFastClickSteps += 1;
          } else {
            lastFastClickBucket = bucket;
            consecutiveSameFastClickSteps = 1;
          }
        } else {
          lastFastClickBucket = null;
          consecutiveSameFastClickSteps = 0;
        }

        let stallReason: string | null = null;
        if (consecutiveScreenCaptureOnlyFastSteps >= 2) {
          stallReason =
            "Fast executor called screen_capture 2 consecutive steps without taking action; escalating to frontier.";
        } else if (consecutiveReadOnlyFastSteps >= 3) {
          stallReason =
            "Fast executor spent 3 consecutive steps observing without taking action; escalating to frontier.";
        } else if (consecutiveSameFastClickSteps >= 3) {
          stallReason =
            "Fast executor clicked the same screen coordinates 3 consecutive times; escalating to frontier.";
        } else if (consecutiveSameFastActionSteps >= 4) {
          stallReason = `Fast executor repeated '${lastFastSingleActionTool}' 4 consecutive steps without observing progress; escalating to frontier.`;
        } else if (consecutiveUnchangedCapturesAfterAction >= 2) {
          stallReason = "Screen remained visually unchanged after consecutive fast actions; escalating to frontier.";
        }

        if (stallReason) {
          forceFrontierReason = stallReason;
          logEntry.escalated = stallReason;
          tracker.recordEscalation();
          resetFastStallCounters();
          this.onProgress?.({
            type: "action",
            step,
            maxSteps: this.config.maxSteps,
            tier: "frontier",
            tool: "escalate_to_planner",
            label: "Stall detected — re-evaluating plan…"
          });
          messages.push({
            role: "user",
            content: [
              {
                type: "text",
                text: `Escalating to frontier planner: ${stallReason} Re-observe the UI with ax_snapshot or screen_capture and switch to a different approach.`
              }
            ]
          });
        }
      }

      turnsSinceCompact += 1;
      if (turnsSinceCompact >= this.config.compactEveryTurns && messages.length > 6) {
        turnsSinceCompact = 0;
        logEntry.compacted = true;
        const windowSummary = stepLogs
          .slice(-this.config.compactEveryTurns)
          .map(
            (s) =>
              `step ${s.step} [${s.tier}]: ${(s.argSummaries?.length ? s.argSummaries : s.toolCalls).join(", ") || "(text)"}${s.error ? ` err=${s.error}` : ""}`
          )
          .join("\n");
        checkpointHistory.push(windowSummary);
        if (checkpointHistory.length > 10) {
          checkpointHistory.shift();
        }
        // Strictly enforce the combined 24K character budget across fallback prose notes at compaction:
        // protect the NEWEST note (`items.length - 1`) highest, trimming older middle notes first,
        // then the first note, and finally the newest only if it alone still exceeds the budget (R20 #1/#2, R21 #9).
        const formatBoundedFallbackNotes = (notes: Array<{ step: number; text: string }>): string => {
          const MAX_COMBINED_FALLBACK_CHARS = 24_000;
          const TRUNC_SUFFIX = "\n...[truncated]";
          const items = notes.map((n) => ({ step: n.step, text: n.text }));
          const trimItemTo = (idx: number, maxLen: number): void => {
            const cur = items[idx].text;
            if (cur.length <= maxLen) return;
            if (maxLen <= TRUNC_SUFFIX.length) {
              items[idx].text = safeSliceUtf16(cur, Math.max(1, maxLen));
            } else {
              items[idx].text = `${safeSliceUtf16(cur, maxLen - TRUNC_SUFFIX.length)}${TRUNC_SUFFIX}`;
            }
          };
          let total = items.reduce((s, n) => s + n.text.length, 0);
          if (total > MAX_COMBINED_FALLBACK_CHARS) {
            const lastIdx = items.length - 1;
            const minKeep = 120;
            // Phase 1: trim older middle notes (1 .. lastIdx - 1), oldest first, down to minKeep
            for (let idx = 1; idx < lastIdx && total > MAX_COMBINED_FALLBACK_CHARS; idx++) {
              const curLen = items[idx].text.length;
              if (curLen <= minKeep) continue;
              const target = Math.max(minKeep, curLen - (total - MAX_COMBINED_FALLBACK_CHARS));
              trimItemTo(idx, target);
              total -= curLen - items[idx].text.length;
            }
            // Phase 2: trim first note (index 0) down to minKeep (preserving newest note at lastIdx!)
            if (total > MAX_COMBINED_FALLBACK_CHARS && lastIdx > 0) {
              const curLen = items[0].text.length;
              if (curLen > minKeep) {
                const target = Math.max(minKeep, curLen - (total - MAX_COMBINED_FALLBACK_CHARS));
                trimItemTo(0, target);
                total -= curLen - items[0].text.length;
              }
            }
            // Phase 3: if STILL over 24K (e.g. many notes at minKeep or huge single note), trim oldest -> newest strictly down to <= 24K
            for (let idx = 0; idx < items.length && total > MAX_COMBINED_FALLBACK_CHARS; idx++) {
              const curLen = items[idx].text.length;
              const floor = idx === lastIdx ? 1 : 24;
              if (curLen <= floor) continue;
              const target = Math.max(floor, curLen - (total - MAX_COMBINED_FALLBACK_CHARS));
              trimItemTo(idx, target);
              total -= curLen - items[idx].text.length;
            }
          }
          return [
            "Frontier Notes (chronological; later notes supersede earlier ones — call set_plan to pin an explicit plan):",
            ...items.map((n) => `- [step ${n.step}]: ${n.text}`)
          ].join("\n");
        };

        const formattedPlan = activePlan
          ? `Active Plan (step ${activePlan.step}):\n${activePlan.text}`
          : fallbackProseNotes.length > 0
            ? formatBoundedFallbackNotes(fallbackProseNotes)
            : "";
        const formattedRemarks =
          frontierRemarks.length > 0
            ? [
                "Recent Frontier Notes (chronological):",
                ...frontierRemarks.map((r) => `- [step ${r.step}]: ${r.text}`)
              ].join("\n")
            : "";
        const fullCheckpoint = [
          `Goal: ${goal}`,
          formattedPlan,
          formattedRemarks,
          `Progress Checkpoints:\n${checkpointHistory.join("\n---\n")}`
        ]
          .filter(Boolean)
          .join("\n\n");

        if (this.store && taskId !== undefined) {
          try {
            await runStoreWithRetry(
              () => this.store!.vfsWrite(`router/task-${taskId}-checkpoint.md`, fullCheckpoint, taskId),
              opts.signal
            );
          } catch {
            // Non-fatal if VFS is full or temporarily locked (P2-4)
          }
        }

        // Preserve the entire last assistant turn + ALL of its tool results (even with 4+ parallel calls!) (P2-3)
        let lastAssistantIdx = -1;
        for (let idx = messages.length - 1; idx >= 1; idx--) {
          if (messages[idx].role === "assistant") {
            lastAssistantIdx = idx;
            break;
          }
        }
        const tail = lastAssistantIdx >= 1 ? messages.slice(lastAssistantIdx) : [];
        messages.length = 0;
        messages.push(
          {
            role: "user",
            content: [{ type: "text", text: fullCheckpoint }]
          },
          ...tail
        );
        tracker.recordCompaction();
        this.appendTraceLine({ type: "compaction", step, checkpointChars: fullCheckpoint.length });
        try {
          await this.backend.resetSession?.("compaction");
        } catch {
          // Non-fatal
        }
      }
    }

    await this.updateTaskStateSafe(taskId, "queued");
    this.appendTraceLine({ type: "run_end", completed: false, totalSteps: stepLogs.length, reason: "max_steps" });
    return {
      completed: false,
      summary: buildHonestIncompleteSummary(`Reached maxSteps (${this.config.maxSteps}) without completion.`),
      steps: stepLogs,
      usage: tracker.summary(),
      taskId
    };
  }
}

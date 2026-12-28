import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";

export type TaskState = "active" | "queued" | "done";

export interface TaskRecord {
  id: number;
  title: string;
  request: string;
  state: TaskState;
  createdAt: number;
  updatedAt: number;
}

export interface VFSFileEntry {
  path: string;
  taskId: number | null;
  bytes: number;
  updatedAt: number;
}

export interface VFSSearchHit {
  path: string;
  line: number;
  text: string;
}

export function defaultDbPath(): string {
  return process.env.FREEFALL_DB || path.join(os.homedir(), ".freefall", "freefall.sqlite3");
}

function isWellFormedUtf16(s: string): boolean {
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      if (i + 1 >= s.length) return false;
      const next = s.charCodeAt(i + 1);
      if (next < 0xdc00 || next > 0xdfff) return false;
      i += 1;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      return false;
    }
  }
  return true;
}

function assertWellFormedString(value: string, label: string): void {
  if (!isWellFormedUtf16(value)) {
    throw new Error(`${label} contains invalid unpaired UTF-16 surrogates.`);
  }
  if (value.includes("\0")) {
    throw new Error(`${label} cannot contain embedded NUL (\\0) characters.`);
  }
}

function validateTaskId(taskId: number | null): number | null {
  if (taskId === null) return null;
  if (typeof taskId !== "number" || !Number.isSafeInteger(taskId) || taskId <= 0) {
    throw new Error(`Invalid taskId '${String(taskId)}': must be a positive safe integer or null.`);
  }
  return taskId;
}

const MAX_VFS_PATH_LENGTH = 1024;
const CURRENT_VFS_SCHEMA_VERSION = 3;
export const MAX_TASK_TITLE_BYTES = 4 * 1024; // 4 KiB (#2)
export const MAX_TASK_REQUEST_BYTES = 256 * 1024; // 256 KiB (#2)
export const MAX_TASK_LIST_LIMIT = 200;
export const MAX_TASK_LIST_RESPONSE_BYTES = 4 * 1024 * 1024; // 4 MiB (#2)
export const MAX_VFS_FILE_BYTES = 2 * 1024 * 1024; // 2 MiB per scratchpad file (#17)
export const MAX_VFS_TOTAL_BYTES = 16 * 1024 * 1024; // 16 MiB total VFS storage (#17)
export const MAX_VFS_READ_CHARS = 512 * 1024; // 512K code units max per read (#17)
export const MAX_VFS_SEARCH_LIMIT = 200;

/** Shared read-only `task_store` operations (imported by both `mcpServer.ts` and `modelRouter.ts`, R23 #5). */
export const TASK_STORE_READONLY_OPS: ReadonlySet<string> = new Set([
  "task_get",
  "task_list",
  "vfs_list",
  "vfs_read",
  "vfs_search"
]);

function tightenPrivateDbPermissions(dbPath: string, tightenDir: boolean): void {
  if (tightenDir) {
    const dir = path.dirname(dbPath);
    try {
      fs.chmodSync(dir, 0o700);
    } catch {
      // ignore if not owner or unsupported fs
    }
  }
  for (const file of [dbPath, `${dbPath}-wal`, `${dbPath}-shm`]) {
    try {
      if (fs.existsSync(file)) {
        fs.chmodSync(file, 0o600);
      }
    } catch {
      // ignore
    }
  }
}

export function safeSliceUtf16(s: string, maxCodeUnits: number): string {
  if (s.length <= maxCodeUnits) return s;
  let end = maxCodeUnits;
  const lastCode = s.charCodeAt(end - 1);
  if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
    end -= 1;
  }
  return s.slice(0, end);
}

function isAsciiOrUnicodeSpace(ch: string): boolean {
  return ch.trim().length === 0;
}

/**
 * Strictly linear-time O(N), idempotent path canonicalization (#21):
 * - Enforces maximum length bound (1024 chars) before scanning
 * - Linear index scan strips leading whitespace & slashes and trailing whitespace (plus trailing `/` for file paths)
 * - Single linear forward pass collapses consecutive slashes (`//` -> `/`) with zero regex backtracking
 * - Rejects traversal segments (`.` or `..`, including whitespace-padded segments)
 */
function canonicalizeSegment(raw: string, label: string, allowEmpty: boolean): string {
  assertWellFormedString(raw, label);
  if (raw.length > MAX_VFS_PATH_LENGTH) {
    throw new Error(`Invalid ${label}: exceeds maximum length of ${MAX_VFS_PATH_LENGTH} characters.`);
  }

  let start = 0;
  let end = raw.length;
  // Strip leading whitespace and slashes in O(N)
  while (start < end && (raw[start] === "/" || isAsciiOrUnicodeSpace(raw[start]))) {
    start += 1;
  }
  // Strip trailing whitespace (and trailing slashes for non-prefix paths) in O(N)
  while (end > start && (isAsciiOrUnicodeSpace(raw[end - 1]) || (!allowEmpty && raw[end - 1] === "/"))) {
    end -= 1;
  }

  // Single linear pass collapsing consecutive slashes
  let collapsed = "";
  let prevSlash = false;
  for (let i = start; i < end; i++) {
    const ch = raw[i];
    if (ch === "/") {
      if (!prevSlash) {
        collapsed += ch;
        prevSlash = true;
      }
    } else {
      collapsed += ch;
      prevSlash = false;
    }
  }

  // Final O(N) trim check on boundaries (guaranteed fixed point)
  let cStart = 0;
  let cEnd = collapsed.length;
  while (cStart < cEnd && (collapsed[cStart] === "/" || isAsciiOrUnicodeSpace(collapsed[cStart]))) {
    cStart += 1;
  }
  while (
    cEnd > cStart &&
    (isAsciiOrUnicodeSpace(collapsed[cEnd - 1]) || (!allowEmpty && collapsed[cEnd - 1] === "/"))
  ) {
    cEnd -= 1;
  }
  const clean = collapsed.slice(cStart, cEnd);

  if (!allowEmpty && !clean) {
    throw new Error(`Invalid ${label}: '${raw}'`);
  }
  if (clean.length > 0) {
    const segments = clean.split("/");
    for (const seg of segments) {
      const trimmedSeg = seg.trim();
      if (trimmedSeg === ".." || trimmedSeg === ".") {
        throw new Error(`Invalid ${label}: '${raw}'`);
      }
    }
  }
  return clean;
}

function normalizeVfsPath(raw: string): string {
  return canonicalizeSegment(raw, "VFS path", false);
}

function normalizePrefix(raw: string): string {
  return canonicalizeSegment(raw, "VFS prefix", true);
}

/**
 * Local SQLite Task Queue & Virtual Filesystem Scratchpad.
 * - Uses WAL mode, `busy_timeout = 5000`, and cached prepared statements
 * - Atomic SQL append upsert and `BEGIN IMMEDIATE` transactional patch (multi-process safe)
 * - Validates safe positive integer task IDs, rejects embedded NUL characters,
 *   uses case-sensitive exact prefix matching (`substr(path, 1, length(?)) = ?`),
 *   and streams search rows via `.iterate()`
 */
export class TaskVFSStore {
  readonly dbPath: string;
  private db: DatabaseSync;
  private stmtCreateTask;
  private stmtUpdateTaskState;
  private stmtGetTask;
  private stmtListTasksByState;
  private stmtListTasksAll;
  private stmtVfsListPrefix;
  private stmtVfsListAll;
  private stmtVfsWrite;
  private stmtVfsAppend;
  private stmtVfsRead;
  private stmtVfsAll;
  private stmtBeginImmediate;
  private stmtCommit;
  private stmtRollback;

  constructor(dbPath: string = defaultDbPath()) {
    this.dbPath = dbPath;
    let shouldTightenDir = false;
    if (dbPath !== ":memory:") {
      const dir = path.dirname(dbPath);
      const resolvedDir = path.resolve(dir);
      const defaultFreefallDir = path.resolve(os.homedir(), ".freefall");
      const dirExistedBefore = fs.existsSync(dir);
      // Only chmod parent directory if Freefall just created it OR it is the default ~/.freefall dir (P2-2)!
      shouldTightenDir = !dirExistedBefore || resolvedDir === defaultFreefallDir;
      fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
      // Pre-create private 0600 file if missing so DB is NEVER world/group-readable under umask 022 (#7)
      if (!fs.existsSync(dbPath)) {
        const fd = fs.openSync(dbPath, fs.constants.O_CREAT | fs.constants.O_RDWR, 0o600);
        fs.closeSync(fd);
      }
      tightenPrivateDbPermissions(dbPath, shouldTightenDir);
    }
    this.db = new DatabaseSync(dbPath);
    this.db.exec(`
      PRAGMA busy_timeout = 5000;
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = NORMAL;
      PRAGMA wal_autocheckpoint = 4000;
      PRAGMA temp_store = MEMORY;
      CREATE TABLE IF NOT EXISTS tasks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        request TEXT NOT NULL,
        state TEXT NOT NULL CHECK(state IN ('active','queued','done')),
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS vfs_files (
        path TEXT PRIMARY KEY,
        task_id INTEGER,
        content TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_tasks_state ON tasks(state, updated_at DESC);
    `);
    if (dbPath !== ":memory:") {
      tightenPrivateDbPermissions(dbPath, shouldTightenDir);
    }
    this.stmtCreateTask = this.db.prepare(
      "INSERT INTO tasks (title, request, state, created_at, updated_at) VALUES (?, ?, ?, ?, ?)"
    );
    this.stmtUpdateTaskState = this.db.prepare("UPDATE tasks SET state = ?, updated_at = ? WHERE id = ?");
    this.stmtGetTask = this.db.prepare(
      "SELECT id, title, request, state, created_at, updated_at FROM tasks WHERE id = ?"
    );
    this.stmtListTasksByState = this.db.prepare(
      "SELECT id, title, request, state, created_at, updated_at FROM tasks WHERE state = ? ORDER BY updated_at DESC, id DESC LIMIT ? OFFSET ?"
    );
    this.stmtListTasksAll = this.db.prepare(
      "SELECT id, title, request, state, created_at, updated_at FROM tasks ORDER BY updated_at DESC, id DESC LIMIT ? OFFSET ?"
    );
    // Exact case-sensitive literal prefix comparison (no LIKE wildcard or ASCII case-folding mismatches!)
    this.stmtVfsListPrefix = this.db.prepare(
      "SELECT path, task_id, length(CAST(content AS BLOB)) AS bytes, updated_at FROM vfs_files WHERE substr(path, 1, length(?)) = ? ORDER BY path ASC"
    );
    this.stmtVfsListAll = this.db.prepare(
      "SELECT path, task_id, length(CAST(content AS BLOB)) AS bytes, updated_at FROM vfs_files ORDER BY path ASC"
    );
    this.stmtVfsWrite = this.db.prepare(
      `INSERT INTO vfs_files (path, task_id, content, updated_at) VALUES (?, ?, ?, ?)
       ON CONFLICT(path) DO UPDATE SET task_id = excluded.task_id, content = excluded.content, updated_at = excluded.updated_at`
    );
    this.stmtVfsAppend = this.db.prepare(
      `INSERT INTO vfs_files (path, task_id, content, updated_at) VALUES (?, ?, ?, ?)
       ON CONFLICT(path) DO UPDATE SET
         task_id = COALESCE(excluded.task_id, vfs_files.task_id),
         content = vfs_files.content || excluded.content,
         updated_at = excluded.updated_at
       RETURNING path, task_id, length(CAST(content AS BLOB)) AS bytes, updated_at`
    );
    this.stmtVfsRead = this.db.prepare("SELECT path, task_id, content FROM vfs_files WHERE path = ?");
    this.stmtVfsAll = this.db.prepare("SELECT path, content FROM vfs_files ORDER BY path ASC");
    this.stmtBeginImmediate = this.db.prepare("BEGIN IMMEDIATE");
    this.stmtCommit = this.db.prepare("COMMIT");
    this.stmtRollback = this.db.prepare("ROLLBACK");
    this.migrateVfsSchemaIfNeeded();
  }

  /**
   * Versioned transactional VFS path migration (#20, #10):
   * - Inspects raw SQLite `CAST(path AS BLOB)` bytes BEFORE JS text conversion so embedded NUL bytes
   *   and malformed UTF-8 are caught reliably instead of silently truncated by SQLite text bindings (#10).
   * - Detects canonical-key collisions or invalid legacy paths and aborts with actionable conflict details.
   * - Verifies every rename affects exactly one row before committing and advancing `PRAGMA user_version = 2`.
   */
  private migrateVfsSchemaIfNeeded(): void {
    const verRow = this.db.prepare("PRAGMA user_version").get() as { user_version: number } | undefined;
    const currentVersion = verRow?.user_version ?? 0;
    if (currentVersion >= CURRENT_VFS_SCHEMA_VERSION) {
      return;
    }

    // Use ignoreBOM: true so a valid leading UTF-8 BOM (U+FEFF) is preserved during raw-byte comparison
    // and normalized afterward by canonicalization (#10)!
    const utf8Decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
    this.stmtBeginImmediate.run();
    try {
      const existing = this.db
        .prepare("SELECT rowid, CAST(path AS BLOB) AS raw_bytes, path FROM vfs_files ORDER BY rowid ASC")
        .all() as Array<{ rowid: number; raw_bytes: Uint8Array; path: string }>;
      const targetOwners = new Map<string, string[]>();
      const invalidLegacyPaths: string[] = [];
      const renames: Array<{ rowid: number; newPath: string }> = [];

      for (const row of existing) {
        const rawBytes = row.raw_bytes instanceof Uint8Array ? row.raw_bytes : new Uint8Array(row.raw_bytes);
        // Reject embedded NUL bytes BEFORE JS string decoding! (#10)
        if (rawBytes.includes(0)) {
          invalidLegacyPaths.push(`rowid=${row.rowid} hex=${Buffer.from(rawBytes).toString("hex")} (embedded NUL)`);
          continue;
        }
        let decoded: string;
        try {
          decoded = utf8Decoder.decode(rawBytes);
        } catch {
          invalidLegacyPaths.push(`rowid=${row.rowid} hex=${Buffer.from(rawBytes).toString("hex")} (invalid UTF-8)`);
          continue;
        }
        if (decoded !== row.path || !isWellFormedUtf16(decoded)) {
          invalidLegacyPaths.push(`rowid=${row.rowid} hex=${Buffer.from(rawBytes).toString("hex")} (text mismatch)`);
          continue;
        }

        let canonical: string;
        try {
          canonical = normalizeVfsPath(decoded);
        } catch {
          invalidLegacyPaths.push(decoded);
          continue;
        }
        const owners = targetOwners.get(canonical) ?? [];
        owners.push(decoded);
        targetOwners.set(canonical, owners);
        if (decoded !== canonical) {
          renames.push({ rowid: row.rowid, newPath: canonical });
        }
      }

      const collisions = Array.from(targetOwners.entries()).filter(([, owners]) => owners.length > 1);
      if (collisions.length > 0 || invalidLegacyPaths.length > 0) {
        const parts: string[] = [];
        if (collisions.length > 0) {
          parts.push(
            "canonical-path collisions: " +
              collisions.map(([canon, owners]) => `${JSON.stringify(owners)} -> '${canon}'`).join("; ")
          );
        }
        if (invalidLegacyPaths.length > 0) {
          parts.push("invalid legacy paths: " + JSON.stringify(invalidLegacyPaths));
        }
        throw new Error(
          `VFS schema migration v${CURRENT_VFS_SCHEMA_VERSION} aborted to prevent silent data loss (${parts.join(" | ")}). Resolve or export conflicting rows before reopening.`
        );
      }

      if (renames.length > 0) {
        const stmtRename = this.db.prepare("UPDATE vfs_files SET path = ? WHERE rowid = ?");
        for (const r of renames) {
          const res = stmtRename.run(r.newPath, r.rowid);
          if (Number(res.changes) !== 1) {
            throw new Error(
              `VFS schema migration failed: expected 1 updated row for rowid=${r.rowid}, got ${String(res.changes)}.`
            );
          }
        }
      }
      this.db.exec(`PRAGMA user_version = ${CURRENT_VFS_SCHEMA_VERSION}`);
      this.stmtCommit.run();
    } catch (err) {
      try {
        this.stmtRollback.run();
      } catch {
        // already rolled back
      }
      this.db.close();
      throw err;
    }
  }

  setBusyTimeout(ms: number): void {
    const clamped = Math.max(0, Math.floor(ms));
    this.db.exec(`PRAGMA busy_timeout = ${clamped}`);
  }

  close(): void {
    this.db.close();
  }

  // MARK: - Tasks

  createTask(title: string, request: string, state: TaskState = "active"): TaskRecord {
    assertWellFormedString(title, "Task title");
    assertWellFormedString(request, "Task request");
    if (!title.trim()) throw new Error("Task title cannot be empty.");
    const titleBytes = Buffer.byteLength(title, "utf8");
    if (titleBytes > MAX_TASK_TITLE_BYTES) {
      throw new Error(`Task title (${titleBytes} bytes) exceeds maximum limit (${MAX_TASK_TITLE_BYTES} bytes).`);
    }
    const reqBytes = Buffer.byteLength(request, "utf8");
    if (reqBytes > MAX_TASK_REQUEST_BYTES) {
      throw new Error(`Task request (${reqBytes} bytes) exceeds maximum limit (${MAX_TASK_REQUEST_BYTES} bytes).`);
    }
    const now = Date.now();
    const info = this.stmtCreateTask.run(title, request, state, now, now);
    if (this.dbPath !== ":memory:") {
      tightenPrivateDbPermissions(this.dbPath, false);
    }
    return {
      id: Number(info.lastInsertRowid),
      title,
      request,
      state,
      createdAt: now,
      updatedAt: now
    };
  }

  updateTaskState(id: number, state: TaskState): TaskRecord | null {
    if (!Number.isSafeInteger(id) || id <= 0) throw new Error("Task id must be a positive safe integer.");
    const now = Date.now();
    this.stmtUpdateTaskState.run(state, now, id);
    return this.getTask(id);
  }

  getTask(id: number): TaskRecord | null {
    if (!Number.isSafeInteger(id) || id <= 0) throw new Error("Task id must be a positive safe integer.");
    const row = this.stmtGetTask.get(id) as
      | { id: number; title: string; request: string; state: TaskState; created_at: number; updated_at: number }
      | undefined;
    if (!row) return null;
    return {
      id: row.id,
      title: row.title,
      request: row.request,
      state: row.state,
      createdAt: row.created_at,
      updatedAt: row.updated_at
    };
  }

  listTasks(state?: TaskState, limit = 50, offset = 0): TaskRecord[] {
    return this.listTasksPage(state, limit, offset).tasks;
  }

  /**
   * Paginated, byte-bounded task listing reporting explicit `truncated` and `nextOffset` metadata
   * so callers can always tell when tasks were omitted and reach every older task (P3-2).
   */
  listTasksPage(
    state?: TaskState,
    limit = 50,
    offset = 0
  ): {
    tasks: TaskRecord[];
    totalCount: number;
    offset: number;
    limit: number;
    truncated: boolean;
    nextOffset?: number;
  } {
    if (!Number.isSafeInteger(limit) || limit < 0) throw new Error("limit must be a nonnegative safe integer.");
    if (!Number.isSafeInteger(offset) || offset < 0) throw new Error("offset must be a nonnegative safe integer.");

    const countRow = state
      ? (this.db.prepare("SELECT COUNT(*) AS cnt FROM tasks WHERE state = ?").get(state) as { cnt: number })
      : (this.db.prepare("SELECT COUNT(*) AS cnt FROM tasks").get() as { cnt: number });
    const totalCount = countRow?.cnt ?? 0;

    if (limit === 0) {
      return { tasks: [], totalCount, offset, limit: 0, truncated: offset < totalCount };
    }
    const effectiveLimit = Math.min(limit, MAX_TASK_LIST_LIMIT);
    const rows = (
      state
        ? this.stmtListTasksByState.all(state, effectiveLimit, offset)
        : this.stmtListTasksAll.all(effectiveLimit, offset)
    ) as Array<{
      id: number;
      title: string;
      request: string;
      state: TaskState;
      created_at: number;
      updated_at: number;
    }>;

    // Enforce bounded response size even against legacy pre-existing databases with oversized rows (#2, P3-2)
    const out: TaskRecord[] = [];
    let totalBytes = 0;
    let byteTruncated = false;
    for (const r of rows) {
      const safeTitle =
        Buffer.byteLength(r.title, "utf8") > MAX_TASK_TITLE_BYTES
          ? safeSliceUtf16(r.title, Math.floor(MAX_TASK_TITLE_BYTES / 2)) + "...[truncated]"
          : r.title;
      const safeRequest =
        Buffer.byteLength(r.request, "utf8") > MAX_TASK_REQUEST_BYTES
          ? safeSliceUtf16(r.request, Math.floor(MAX_TASK_REQUEST_BYTES / 2)) + "...[truncated]"
          : r.request;
      const rowBytes = Buffer.byteLength(safeTitle, "utf8") + Buffer.byteLength(safeRequest, "utf8") + 128;
      if (out.length > 0 && totalBytes + rowBytes > MAX_TASK_LIST_RESPONSE_BYTES) {
        byteTruncated = true;
        break;
      }
      totalBytes += rowBytes;
      out.push({
        id: r.id,
        title: safeTitle,
        request: safeRequest,
        state: r.state,
        createdAt: r.created_at,
        updatedAt: r.updated_at
      });
    }
    const hasMore = offset + out.length < totalCount;
    const truncated = byteTruncated || (limit > MAX_TASK_LIST_LIMIT && hasMore) || hasMore;
    return hasMore
      ? {
          tasks: out,
          totalCount,
          offset,
          limit: effectiveLimit,
          truncated,
          nextOffset: offset + out.length
        }
      : {
          tasks: out,
          totalCount,
          offset,
          limit: effectiveLimit,
          truncated: false
        };
  }

  // MARK: - VFS Scratchpad

  vfsList(prefix = ""): VFSFileEntry[] {
    const cleanPrefix = normalizePrefix(prefix);
    const rows = (
      cleanPrefix.length > 0 ? this.stmtVfsListPrefix.all(cleanPrefix, cleanPrefix) : this.stmtVfsListAll.all()
    ) as Array<{
      path: string;
      task_id: number | null;
      bytes: number;
      updated_at: number;
    }>;
    return rows.map((r) => ({
      path: r.path,
      taskId: r.task_id,
      bytes: r.bytes,
      updatedAt: r.updated_at
    }));
  }

  private totalVfsBytesExcluding(excludePath?: string): number {
    const row = excludePath
      ? (this.db
          .prepare(
            "SELECT COALESCE(SUM(octet_length(CAST(content AS BLOB))), 0) AS total FROM vfs_files WHERE path != ?"
          )
          .get(excludePath) as { total: number })
      : (this.db
          .prepare("SELECT COALESCE(SUM(octet_length(CAST(content AS BLOB))), 0) AS total FROM vfs_files")
          .get() as { total: number });
    return row?.total ?? 0;
  }

  vfsWrite(filePath: string, content: string, taskId: number | null = null): VFSFileEntry {
    const clean = normalizeVfsPath(filePath);
    assertWellFormedString(content, "VFS content");
    const validTid = validateTaskId(taskId);
    const bytes = Buffer.byteLength(content, "utf8");
    if (bytes > MAX_VFS_FILE_BYTES) {
      throw new Error(`VFS file size (${bytes} bytes) exceeds maximum limit (${MAX_VFS_FILE_BYTES} bytes).`);
    }
    this.stmtBeginImmediate.run();
    try {
      const otherBytes = this.totalVfsBytesExcluding(clean);
      if (otherBytes + bytes > MAX_VFS_TOTAL_BYTES) {
        this.stmtRollback.run();
        throw new Error(
          `Total VFS storage (${otherBytes + bytes} bytes) would exceed maximum limit (${MAX_VFS_TOTAL_BYTES} bytes).`
        );
      }
      const now = Date.now();
      this.stmtVfsWrite.run(clean, validTid, content, now);
      this.stmtCommit.run();
      return { path: clean, taskId: validTid, bytes, updatedAt: now };
    } catch (err) {
      try {
        this.stmtRollback.run();
      } catch {
        /* already rolled back */
      }
      throw err;
    }
  }

  vfsAppend(filePath: string, content: string, taskId: number | null = null): VFSFileEntry {
    const clean = normalizeVfsPath(filePath);
    assertWellFormedString(content, "VFS content");
    const validTid = validateTaskId(taskId);
    const appendBytes = Buffer.byteLength(content, "utf8");
    if (appendBytes > MAX_VFS_FILE_BYTES) {
      throw new Error(
        `VFS append size (${appendBytes} bytes) exceeds maximum file limit (${MAX_VFS_FILE_BYTES} bytes).`
      );
    }
    this.stmtBeginImmediate.run();
    try {
      const existing = this.db
        .prepare("SELECT octet_length(CAST(content AS BLOB)) AS bytes FROM vfs_files WHERE path = ?")
        .get(clean) as { bytes: number } | undefined;
      const newFileBytes = (existing?.bytes ?? 0) + appendBytes;
      if (newFileBytes > MAX_VFS_FILE_BYTES) {
        this.stmtRollback.run();
        throw new Error(`VFS file '${clean}' would exceed maximum limit (${MAX_VFS_FILE_BYTES} bytes).`);
      }
      const otherBytes = this.totalVfsBytesExcluding(clean);
      if (otherBytes + newFileBytes > MAX_VFS_TOTAL_BYTES) {
        this.stmtRollback.run();
        throw new Error(`Total VFS storage would exceed maximum limit (${MAX_VFS_TOTAL_BYTES} bytes).`);
      }
      const now = Date.now();
      const row = this.stmtVfsAppend.get(clean, validTid, content, now) as {
        path: string;
        task_id: number | null;
        bytes: number;
        updated_at: number;
      };
      this.stmtCommit.run();
      return {
        path: row.path,
        taskId: row.task_id,
        bytes: row.bytes,
        updatedAt: row.updated_at
      };
    } catch (err) {
      try {
        this.stmtRollback.run();
      } catch {
        /* already rolled back */
      }
      throw err;
    }
  }

  vfsRead(
    filePath: string,
    offset = 0,
    limit?: number,
    charOffset = 0
  ): {
    path: string;
    taskId: number | null;
    content: string;
    totalLines: number;
    totalChars: number;
    charOffset: number;
    truncated?: boolean;
    nextCharOffset?: number;
  } | null {
    const clean = normalizeVfsPath(filePath);
    if (!Number.isSafeInteger(offset) || offset < 0) throw new Error("offset must be a nonnegative safe integer.");
    if (limit !== undefined && (!Number.isSafeInteger(limit) || limit < 0)) {
      throw new Error("limit must be a nonnegative safe integer.");
    }
    if (!Number.isSafeInteger(charOffset) || charOffset < 0) {
      throw new Error("charOffset must be a nonnegative safe integer.");
    }
    const row = this.stmtVfsRead.get(clean) as { path: string; task_id: number | null; content: string } | undefined;
    if (!row) return null;
    const lines = row.content.split("\n");
    const lineSliced =
      offset > 0 || limit !== undefined
        ? lines.slice(offset, limit !== undefined ? offset + limit : undefined).join("\n")
        : row.content;
    const totalChars = lineSliced.length;
    let startIdx = Math.min(charOffset, totalChars);
    // Never start mid-surrogate pair if caller supplied a raw UTF-16 offset
    if (startIdx > 0 && startIdx < totalChars) {
      const code = lineSliced.charCodeAt(startIdx);
      if (code >= 0xdc00 && code <= 0xdfff) {
        const prev = lineSliced.charCodeAt(startIdx - 1);
        if (prev >= 0xd800 && prev <= 0xdbff) {
          startIdx += 1;
        }
      }
    }
    let sliced = startIdx > 0 ? lineSliced.slice(startIdx) : lineSliced;
    let truncated = false;
    let nextCharOffset: number | undefined;
    if (sliced.length > MAX_VFS_READ_CHARS) {
      sliced = safeSliceUtf16(sliced, MAX_VFS_READ_CHARS);
      truncated = true;
      nextCharOffset = startIdx + sliced.length;
    }
    return truncated
      ? {
          path: row.path,
          taskId: row.task_id,
          content: sliced,
          totalLines: lines.length,
          totalChars,
          charOffset: startIdx,
          truncated: true,
          nextCharOffset
        }
      : {
          path: row.path,
          taskId: row.task_id,
          content: sliced,
          totalLines: lines.length,
          totalChars,
          charOffset: startIdx
        };
  }

  vfsPatch(filePath: string, target: string, replacement: string): { ok: boolean; replacements: number } {
    const clean = normalizeVfsPath(filePath);
    assertWellFormedString(target, "VFS patch target");
    assertWellFormedString(replacement, "VFS patch replacement");
    if (!target) {
      throw new Error("VFS patch target must be a non-empty string.");
    }

    this.stmtBeginImmediate.run();
    try {
      const row = this.stmtVfsRead.get(clean) as { path: string; task_id: number | null; content: string } | undefined;
      if (!row) {
        this.stmtRollback.run();
        throw new Error(`VFS file not found: ${clean}`);
      }
      // Count occurrences BEFORE allocating patched string so adversarial target/replacement
      // expansion fails fast without unbounded memory/CPU allocation (#17)!
      let count = 0;
      let searchPos = 0;
      while (true) {
        const idx = row.content.indexOf(target, searchPos);
        if (idx === -1) break;
        count += 1;
        searchPos = idx + target.length;
      }
      if (count === 0) {
        this.stmtCommit.run();
        return { ok: false, replacements: 0 };
      }
      const origBytes = Buffer.byteLength(row.content, "utf8");
      const targetBytes = Buffer.byteLength(target, "utf8");
      const replBytes = Buffer.byteLength(replacement, "utf8");
      const resultBytes = origBytes + count * (replBytes - targetBytes);
      if (resultBytes > MAX_VFS_FILE_BYTES) {
        this.stmtRollback.run();
        throw new Error(
          `Patched VFS file '${clean}' (${resultBytes} bytes) would exceed maximum limit (${MAX_VFS_FILE_BYTES} bytes).`
        );
      }
      const otherBytes = this.totalVfsBytesExcluding(clean);
      if (otherBytes + resultBytes > MAX_VFS_TOTAL_BYTES) {
        this.stmtRollback.run();
        throw new Error(`Total VFS storage would exceed maximum limit (${MAX_VFS_TOTAL_BYTES} bytes).`);
      }
      const updated = row.content.split(target).join(replacement);
      this.stmtVfsWrite.run(clean, row.task_id, updated, Date.now());
      this.stmtCommit.run();
      return { ok: true, replacements: count };
    } catch (err) {
      try {
        this.stmtRollback.run();
      } catch {
        // already rolled back
      }
      throw err;
    }
  }

  vfsSearch(query: string, limit = 50): VFSSearchHit[] {
    assertWellFormedString(query, "VFS search query");
    if (!Number.isSafeInteger(limit) || limit < 0) throw new Error("limit must be a nonnegative safe integer.");
    if (limit === 0 || query.length === 0) return [];
    const effectiveLimit = Math.min(limit, MAX_VFS_SEARCH_LIMIT);

    const needle = query.toLowerCase();
    const hits: VFSSearchHit[] = [];
    // Stream line-by-line via indexOf("\n") instead of allocating a full `split("\n")` array (#17)
    for (const row of this.stmtVfsAll.iterate() as IterableIterator<{ path: string; content: string }>) {
      const content = row.content;
      let lineNum = 0;
      let pos = 0;
      while (pos <= content.length) {
        lineNum += 1;
        const nl = content.indexOf("\n", pos);
        const end = nl === -1 ? content.length : nl;
        const line = content.slice(pos, end);
        if (line.toLowerCase().includes(needle)) {
          hits.push({ path: row.path, line: lineNum, text: safeSliceUtf16(line, 200) });
          if (hits.length >= effectiveLimit) return hits;
        }
        if (nl === -1) break;
        pos = nl + 1;
      }
    }
    return hits;
  }
}

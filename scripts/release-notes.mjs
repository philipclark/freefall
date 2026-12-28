#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const versionPath = path.join(root, "version.json");
const defaultChangelogPath = path.join(root, "CHANGELOG.md");

const SEMVER_RE = /^(\d+)\.(\d+)\.(\d+)$/;
const CONVENTIONAL_RE = /^(feat|fix|perf|sec|security)(?:\(([^)]+)\))?(!)?:\s+(.+)$/;
const BREAKING_FOOTER_RE = /^BREAKING[ -]CHANGE:/m;
const CHANGELOG_HEADER = "# Changelog\n\nAll notable user-facing changes to Freefall are documented in this file.\n";

function readVersionJson() {
  const raw = JSON.parse(fs.readFileSync(versionPath, "utf8"));
  const version = typeof raw.version === "string" && SEMVER_RE.test(raw.version) ? raw.version : "0.1.0";
  const build = Number.isInteger(raw.build) && raw.build >= 1 ? raw.build : 1;
  return { version, build };
}

function computeNextVersion(currentVersion, bump) {
  const match = SEMVER_RE.exec(currentVersion);
  if (!match) {
    throw new Error(`Invalid semver '${currentVersion}' in version.json`);
  }
  let major = Number(match[1]);
  let minor = Number(match[2]);
  let patch = Number(match[3]);
  if (bump === "major") {
    major += 1;
    minor = 0;
    patch = 0;
  } else if (bump === "minor") {
    minor += 1;
    patch = 0;
  } else if (bump === "patch") {
    patch += 1;
  } else {
    return null;
  }
  return `${major}.${minor}.${patch}`;
}

function findLatestVersionTag() {
  try {
    const out = execFileSync("git", ["describe", "--tags", "--abbrev=0", "--match", "v[0-9]*"], {
      cwd: root,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"]
    }).trim();
    return out || null;
  } catch {
    return null;
  }
}

function readCommitsSince(sinceTag) {
  const range = sinceTag ? `${sinceTag}..HEAD` : "HEAD";
  const raw = execFileSync("git", ["log", "--no-merges", "--format=%H%x1f%s%x1f%b%x1e", range], {
    cwd: root,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"]
  });
  return raw
    .split("\x1e")
    .map((entry) => entry.trim())
    .filter(Boolean)
    .map((entry) => {
      const [sha = "", subject = "", body = ""] = entry.split("\x1f");
      return { sha: sha.trim(), subject: subject.trim(), body: body.trim() };
    });
}

function detectBumpFromCommits(commits, currentVersion) {
  const majorNum = Number(SEMVER_RE.exec(currentVersion)?.[1] ?? "0");
  let rank = 0; // 0 = none, 1 = patch, 2 = minor, 3 = major
  let includedCount = 0;

  for (const commit of commits) {
    if (commit.subject.startsWith("chore(release):")) continue;
    if (commit.subject.includes("[skip changelog]") || commit.body.includes("[skip changelog]")) continue;

    const match = CONVENTIONAL_RE.exec(commit.subject);
    if (!match) continue;

    const type = match[1];
    const hasBang = Boolean(match[3]);
    const isBreaking = hasBang || BREAKING_FOOTER_RE.test(commit.body);
    includedCount += 1;

    if (isBreaking) {
      // Standard 0.x semver: breaking changes bump minor until 1.0.0 is intentionally cut.
      rank = Math.max(rank, majorNum === 0 ? 2 : 3);
    } else if (type === "feat") {
      rank = Math.max(rank, 2);
    } else {
      rank = Math.max(rank, 1);
    }
  }

  const bump = rank === 3 ? "major" : rank === 2 ? "minor" : rank === 1 ? "patch" : "none";
  return { bump, includedCount };
}

function getFlag(args, name) {
  const idx = args.indexOf(name);
  if (idx === -1) return undefined;
  return args[idx + 1];
}

function normalizeSectionHeading(version, build, rawNotes) {
  const today = new Date().toISOString().slice(0, 10);
  const heading = `## [${version}] - ${today} (build ${build})`;
  const trimmed = rawNotes.trim();
  if (!trimmed) {
    return `${heading}\n\n### Highlights\n\n- Maintenance and stability release.\n`;
  }
  const lines = trimmed.split(/\r?\n/);
  if (lines[0].startsWith("## [")) {
    lines[0] = heading;
    return `${lines.join("\n").trim()}\n`;
  }
  return `${heading}\n\n${trimmed}\n`;
}

function stripVersionSection(body, version) {
  const prefix = `## [${version}]`;
  const lines = body.split(/\r?\n/);
  const out = [];
  let skipping = false;
  for (const line of lines) {
    if (line.startsWith("## [")) {
      skipping = line.startsWith(prefix);
    }
    if (!skipping) {
      out.push(line);
    }
  }
  return out.join("\n").trimStart();
}

function prependChangelog(changelogPath, version, build, rawNotes) {
  const section = normalizeSectionHeading(version, build, rawNotes);
  let existing = "";
  if (fs.existsSync(changelogPath)) {
    existing = fs.readFileSync(changelogPath, "utf8");
  }

  // Strip header if present so we can cleanly insert the new section right below it.
  const firstReleaseIdx = existing.search(/^## \[/m);
  const bodyRest =
    firstReleaseIdx === -1 ? "" : stripVersionSection(existing.slice(firstReleaseIdx).trimStart(), version);

  const header = firstReleaseIdx > 0 ? `${existing.slice(0, firstReleaseIdx).trimEnd()}\n\n` : `${CHANGELOG_HEADER}\n`;
  const combined = bodyRest ? `${header}${section}\n${bodyRest.trimEnd()}\n` : `${header}${section}`;
  fs.writeFileSync(changelogPath, combined, "utf8");
}

function extractReleaseNotes(changelogPath, version) {
  if (!fs.existsSync(changelogPath)) {
    throw new Error(`Changelog not found at ${changelogPath}`);
  }
  const content = fs.readFileSync(changelogPath, "utf8");
  const prefix = `## [${version}]`;
  const lines = content.split(/\r?\n/);
  const collected = [];
  let found = false;
  for (const line of lines) {
    if (line.startsWith("## [")) {
      if (found) break;
      if (line.startsWith(prefix)) {
        found = true;
      }
      continue;
    }
    if (found) {
      collected.push(line);
    }
  }
  if (!found) {
    throw new Error(`Version [${version}] section not found in ${changelogPath}`);
  }
  return collected.join("\n").trim();
}

function main() {
  const [cmd, ...args] = process.argv.slice(2);

  if (cmd === "detect-bump") {
    const override = getFlag(args, "--override") ?? "auto";
    const explicitSince = getFlag(args, "--since");
    const lastTag = explicitSince !== undefined ? explicitSince || null : findLatestVersionTag();
    const { version: currentVersion, build: currentBuild } = readVersionJson();
    const commits = readCommitsSince(lastTag);
    const detected = detectBumpFromCommits(commits, currentVersion);

    let bump = detected.bump;
    if (override === "patch" || override === "minor" || override === "major") {
      bump = override;
    } else if (override !== "auto") {
      throw new Error(`Unsupported --override '${override}'. Expected auto, patch, minor, or major.`);
    }

    const nextVersion = computeNextVersion(currentVersion, bump);
    const result = {
      bump,
      lastTag,
      totalCommits: commits.length,
      includedCommits: detected.includedCount,
      currentVersion,
      currentBuild,
      nextVersion,
      nextBuild: nextVersion ? currentBuild + 1 : currentBuild
    };
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return;
  }

  if (cmd === "prepend-changelog") {
    const version = getFlag(args, "--version");
    const buildRaw = getFlag(args, "--build");
    const notesFile = getFlag(args, "--notes-file");
    const changelogPath = path.resolve(getFlag(args, "--changelog") ?? defaultChangelogPath);
    if (!version || !SEMVER_RE.test(version)) {
      throw new Error("--version X.Y.Z is required.");
    }
    const build = Number(buildRaw);
    if (!Number.isInteger(build) || build < 1) {
      throw new Error("--build <positive integer> is required.");
    }
    const rawNotes = notesFile && fs.existsSync(notesFile) ? fs.readFileSync(notesFile, "utf8") : "";
    prependChangelog(changelogPath, version, build, rawNotes);
    return;
  }

  if (cmd === "extract-release") {
    const version = getFlag(args, "--version");
    const changelogPath = path.resolve(getFlag(args, "--changelog") ?? defaultChangelogPath);
    if (!version || !SEMVER_RE.test(version)) {
      throw new Error("--version X.Y.Z is required.");
    }
    const notes = extractReleaseNotes(changelogPath, version);
    process.stdout.write(`${notes}\n`);
    return;
  }

  throw new Error("Usage: node scripts/release-notes.mjs <detect-bump|prepend-changelog|extract-release> [options]");
}

main();

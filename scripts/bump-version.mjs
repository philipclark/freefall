#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const versionPath = path.join(root, "version.json");
const pkgPath = path.join(root, "package.json");
const lockPath = path.join(root, "package-lock.json");
const rpcServerPath = path.join(root, "swift", "FreefallEngine", "Sources", "FreefallEngineRuntime", "RPCServer.swift");

const SEMVER_RE = /^(\d+)\.(\d+)\.(\d+)$/;

function readCurrent() {
  let version = "0.1.0";
  let build = 1;
  if (fs.existsSync(versionPath)) {
    const data = JSON.parse(fs.readFileSync(versionPath, "utf8"));
    if (typeof data.version === "string" && SEMVER_RE.test(data.version)) {
      version = data.version;
    }
    if (Number.isInteger(data.build) && data.build >= 1) {
      build = data.build;
    }
  } else if (fs.existsSync(pkgPath)) {
    const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
    if (typeof pkg.version === "string" && SEMVER_RE.test(pkg.version)) {
      version = pkg.version;
    }
  }
  return { version, build };
}

function usage() {
  console.log(`Usage: node scripts/bump-version.mjs <patch|minor|major|build|X.Y.Z> [--tag]

Examples:
  npm run version:patch          # 0.1.0 -> 0.1.1 (build + 1)
  npm run version:minor          # 0.1.0 -> 0.2.0 (build + 1)
  npm run version:major          # 0.1.0 -> 1.0.0 (build + 1)
  npm run version:build          # keep semver, build + 1
  node scripts/bump-version.mjs 0.2.0 --tag
`);
}

const args = process.argv.slice(2);
const mode = args.find((a) => !a.startsWith("-"));
const shouldTag = args.includes("--tag");

if (args.includes("-h") || args.includes("--help")) {
  usage();
  process.exit(0);
}
if (!mode) {
  usage();
  process.exit(1);
}

const cur = readCurrent();
const match = SEMVER_RE.exec(cur.version);
if (!match) {
  throw new Error(`Current version '${cur.version}' is not valid X.Y.Z semver.`);
}
let [major, minor, patch] = [Number(match[1]), Number(match[2]), Number(match[3])];
let nextVersion = cur.version;
const nextBuild = cur.build + 1;

if (mode === "patch") {
  patch += 1;
  nextVersion = `${major}.${minor}.${patch}`;
} else if (mode === "minor") {
  minor += 1;
  patch = 0;
  nextVersion = `${major}.${minor}.${patch}`;
} else if (mode === "major") {
  major += 1;
  minor = 0;
  patch = 0;
  nextVersion = `${major}.${minor}.${patch}`;
} else if (mode === "build") {
  nextVersion = cur.version;
} else if (SEMVER_RE.test(mode)) {
  nextVersion = mode;
} else {
  console.error(`Unknown bump target '${mode}'. Expected patch, minor, major, build, or X.Y.Z.`);
  process.exit(1);
}

fs.writeFileSync(versionPath, `${JSON.stringify({ version: nextVersion, build: nextBuild }, null, 2)}\n`, "utf8");

if (fs.existsSync(pkgPath)) {
  const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
  pkg.version = nextVersion;
  fs.writeFileSync(pkgPath, `${JSON.stringify(pkg, null, 2)}\n`, "utf8");
}

if (fs.existsSync(lockPath)) {
  const lock = JSON.parse(fs.readFileSync(lockPath, "utf8"));
  lock.version = nextVersion;
  if (lock.packages?.[""]) {
    lock.packages[""].version = nextVersion;
  }
  fs.writeFileSync(lockPath, `${JSON.stringify(lock, null, 2)}\n`, "utf8");
}

if (fs.existsSync(rpcServerPath)) {
  const src = fs.readFileSync(rpcServerPath, "utf8");
  const updated = src.replace(/("engine":\s*"freefall-engine",\s*"version":\s*")[^"]+(")/, `$1${nextVersion}$2`);
  if (updated !== src) {
    fs.writeFileSync(rpcServerPath, updated, "utf8");
  }
}

console.log(`Freefall version: ${cur.version} (build ${cur.build}) -> ${nextVersion} (build ${nextBuild})`);

if (shouldTag) {
  const tagName = `v${nextVersion}`;
  execFileSync("git", ["tag", "-a", tagName, "-m", `Release ${tagName} (build ${nextBuild})`], {
    cwd: root,
    stdio: "inherit"
  });
  console.log(`Created git tag ${tagName}`);
}

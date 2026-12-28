import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export interface AppVersionInfo {
  version: string;
  build: number;
}

function loadAppVersion(): AppVersionInfo {
  const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
  const versionFile = path.join(repoRoot, "version.json");
  try {
    if (fs.existsSync(versionFile)) {
      const parsed = JSON.parse(fs.readFileSync(versionFile, "utf8")) as { version?: unknown; build?: unknown };
      const version = typeof parsed.version === "string" && parsed.version.trim() ? parsed.version.trim() : "0.1.0";
      const build =
        typeof parsed.build === "number" && Number.isInteger(parsed.build) && parsed.build >= 1 ? parsed.build : 1;
      return { version, build };
    }
  } catch {
    // Fall back to package.json
  }

  const pkgFile = path.join(repoRoot, "package.json");
  try {
    if (fs.existsSync(pkgFile)) {
      const parsed = JSON.parse(fs.readFileSync(pkgFile, "utf8")) as { version?: unknown };
      if (typeof parsed.version === "string" && parsed.version.trim()) {
        return { version: parsed.version.trim(), build: 1 };
      }
    }
  } catch {
    // Fall back to default
  }

  return { version: "0.1.0", build: 1 };
}

const INFO = loadAppVersion();

export const APP_VERSION: string = INFO.version;
export const APP_BUILD: number = INFO.build;
export const APP_VERSION_STRING: string = `${INFO.version} (build ${INFO.build})`;

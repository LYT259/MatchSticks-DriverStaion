#!/usr/bin/env node
// Cross-platform Linux Tauri `.deb` package & staged FHS root verifier.
//
// Audits either:
//   - a built Debian package (`--deb <file>`): verifies `!<arch>\n` magic, extracts payload
//     (`dpkg-deb -x`) and control archive (`dpkg-deb -e`) into a fresh temp dir (always cleaned up),
//     then audits the extracted FHS root; OR
//   - a staged FHS package root (`--root <dir>`): 100% offline macOS/Linux safe.
//
// Verification checks:
//   1. FHS layout & file hygiene: only `DEBIAN/` and `usr/` at root, zero symlinks,
//      executable `/usr/bin/matchsticks-driver-station` (0755), staged FFI lib directory & manifest,
//      `.desktop` entry, and hicolor PNG icons (32x32, 128x128, 256x256).
//   2. `DEBIAN/control` RFC-822 syntax, required fields, alignment with `tauri.conf.json` &
//      `tauri.linux.conf.json` (`Package`, `Version`, `Architecture`, `Maintainer`, `Section`,
//      `Priority`, `Homepage`, `Depends`, `Installed-Size`, `Description`), `Depends` parity
//      with WebKitGTK/GTK/AppIndicator/udev baseline or explicit `bundle.linux.deb.depends`,
//      and zero developer path / personal email privacy leaks.
//   3. Freedesktop `.desktop` schema validity (`[Desktop Entry]`, `Type=Application`, `Name`,
//      `Exec`, `Icon`, `Categories`, `StartupWMClass`, `Terminal=false`), alignment with config,
//      zero privacy leaks, plus optional `desktop-file-validate` execution when available on Linux.
//   4. Hicolor PNG icon presence, PNG magic signature, IHDR dimensions matching each size dir,
//      and IEND trailer integrity.
//   5. Full delegation to `app/scripts/verify-linux-bundle.mjs` (`verifyLinuxBundle`) on `<root>/usr`
//      to verify staged FFI + Swift runtime `.so` SHA-256 manifest, `$ORIGIN` DT_RUNPATH/RPATH,
//      and `LD_LIBRARY_PATH`-stripped `ldd` resolution on the binary and every bundled `.so`.
//
// Uses Node.js built-in modules only (zero third-party dependencies).

import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { loadRequiredBundleSpec, REPO_ROOT, SRC_TAURI_DIR } from "./stage-ffi-bundle.mjs";
import {
  detectLeakedDeveloperPath,
  EXIT_CODES as BUNDLE_EXIT_CODES,
  verifyLinuxBundle,
} from "./verify-linux-bundle.mjs";

const __filename = fileURLToPath(import.meta.url);

export const VERIFY_DEB_SCHEMA_VERSION = 1;

export const EXIT_CODES = Object.freeze({
  OK: 0,
  CLI_ERROR: 2,
  FFI_STAGING_FAILED: BUNDLE_EXIT_CODES.FFI_STAGING_FAILED,
  SHA256_MISMATCH: BUNDLE_EXIT_CODES.SHA256_MISMATCH,
  BINARY_INVALID: BUNDLE_EXIT_CODES.BINARY_INVALID,
  RPATH_INVALID: BUNDLE_EXIT_CODES.RPATH_INVALID,
  LEAKED_DEV_PATH: BUNDLE_EXIT_CODES.LEAKED_DEV_PATH,
  FFI_LINK_MISSING: BUNDLE_EXIT_CODES.FFI_LINK_MISSING,
  MISSING_SO_DEP: BUNDLE_EXIT_CODES.MISSING_SO_DEP,
  AUDIT_TOOL_ERROR: BUNDLE_EXIT_CODES.AUDIT_TOOL_ERROR,
  DEB_ARCHIVE_ERROR: 20,
  CONTROL_INVALID: 21,
  DEPENDS_DRIFT: 22,
  DESKTOP_INVALID: 24,
  ICON_INVALID: 25,
  FHS_LAYOUT_INVALID: 26,
});

const ERROR_PRIORITY = Object.freeze([
  EXIT_CODES.DEB_ARCHIVE_ERROR,
  EXIT_CODES.FHS_LAYOUT_INVALID,
  EXIT_CODES.LEAKED_DEV_PATH,
  EXIT_CODES.CONTROL_INVALID,
  EXIT_CODES.DEPENDS_DRIFT,
  EXIT_CODES.DESKTOP_INVALID,
  EXIT_CODES.ICON_INVALID,
  EXIT_CODES.SHA256_MISMATCH,
  EXIT_CODES.FFI_STAGING_FAILED,
  EXIT_CODES.BINARY_INVALID,
  EXIT_CODES.AUDIT_TOOL_ERROR,
  EXIT_CODES.RPATH_INVALID,
  EXIT_CODES.FFI_LINK_MISSING,
  EXIT_CODES.MISSING_SO_DEP,
]);

export const SUPPORTED_DEB_ARCHES = Object.freeze(["amd64", "arm64"]);

// Standard Tauri v2 Linux runtime Debian dependencies used when `tauri.linux.conf.json`
// does not declare an explicit `bundle.linux.deb.depends` override.
export const DEFAULT_LINUX_DEB_DEPENDS = Object.freeze([
  "libwebkit2gtk-4.1-0",
  "libgtk-3-0 | libgtk-3-0t64",
  "libayatana-appindicator3-1 | libappindicator3-1",
  "libudev1",
]);

export const REQUIRED_ICON_SIZES = Object.freeze([32, 128, 256]);

export const ICON_SOURCE_MAP = Object.freeze({
  32: "icons/32x32.png",
  128: "icons/128x128.png",
  256: "icons/128x128@2x.png",
});

// Mapping from Tauri v2 bundle.category values to Freedesktop Menu Specification Main Categories.
const TAURI_TO_FREEDESKTOP_CATEGORY = Object.freeze({
  Utility: "Utility",
  DeveloperTool: "Development",
  Education: "Education",
  Game: "Game",
  GraphicsAndDesign: "Graphics",
  Productivity: "Office",
  Music: "Audio",
  Video: "Video",
  SocialNetworking: "Network",
});

const DEB_AR_MAGIC = Buffer.from("!<arch>\n", "ascii");
const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
const PNG_IEND_CHUNK = Buffer.from([0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82]);

const DEB_PACKAGE_NAME_RE = /^[a-z0-9][a-z0-9+.-]+$/;
const DEB_VERSION_RE = /^(?:[0-9]+:)?[0-9][0-9A-Za-z.+~:-]*$/;
const VALID_PRIORITIES = new Set(["required", "important", "standard", "optional", "extra"]);
const EMAIL_LIKE_RE = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g;
const RETINA_ASSET_RE = /^\d+x\d+@\dx\.png$/i;

// Inline path leak patterns for scanning free-form metadata text (control / .desktop).
const INLINE_PATH_LEAK_PATTERNS = [
  { reason: "Linux home directory path", re: /(?:^|[\s"'=:(,]|file:\/\/)\/home(?:\/[^\s"'=:),;]*)?/ },
  { reason: "macOS user directory path", re: /(?:^|[\s"'=:(,]|file:\/\/)\/Users(?:\/[^\s"'=:),;]*)?/ },
  { reason: "root home directory path", re: /(?:^|[\s"'=:(,]|file:\/\/)\/root(?:\/[^\s"'=:),;]*)?/ },
  { reason: "Windows drive/user path", re: /(?:^|[\s"'=:(,])[A-Za-z]:\\Users\\/ },
  { reason: "macOS temporary folder path", re: /(?:^|[\s"'=:(,]|file:\/\/)\/(?:private\/)?var\/folders(?:\/[^\s"'=:),;]*)?/ },
  { reason: "macOS private tmp path", re: /(?:^|[\s"'=:(,]|file:\/\/)\/private\/tmp(?:\/[^\s"'=:),;]*)?/ },
  { reason: "temporary directory path", re: /(?:^|[\s"'=:(,]|file:\/\/)\/tmp(?:\/[^\s"'=:),;]*)?/ },
  { reason: "SwiftPM .build artifact path", re: /(?:^|[\s"'=:(,/])\.build(?:\/[^\s"'=:),;]*)?/ },
  { reason: "git worktree path", re: /(?:^|[\s"'=:(,/])worktrees(?:\/[^\s"'=:),;]*)?/ },
  { reason: "Cargo target cache path", re: /(?:^|[\s"'=:(,/])(?:matchsticks-cargo-target|cargo-target)(?:\/|$)/ },
];

function makeError(code, exitCode, message, detail = null) {
  return detail !== null && detail !== undefined
    ? { code, exitCode, message, detail }
    : { code, exitCode, message };
}

function lstatSafe(targetPath) {
  try {
    return lstatSync(targetPath);
  } catch (err) {
    if (err && (err.code === "ENOENT" || err.code === "ENOTDIR")) return null;
    throw err;
  }
}

function assertNoNullByte(value, label) {
  if (typeof value !== "string" || value.includes("\0")) {
    throw makeError("INVALID_PATH", EXIT_CODES.CLI_ERROR, `${label} contains an invalid path or NUL byte`);
  }
}

function selectExitCode(errors) {
  if (errors.length === 0) return EXIT_CODES.OK;
  const present = new Set(errors.map((e) => e.exitCode));
  for (const code of ERROR_PRIORITY) {
    if (present.has(code)) return code;
  }
  return errors[0].exitCode || 1;
}

function sha256File(filePath) {
  return createHash("sha256").update(readFileSync(filePath)).digest("hex");
}

function readRegularJsonFile(filePath, label) {
  assertNoNullByte(filePath, label);
  const st = lstatSafe(filePath);
  if (!st) {
    throw makeError("MISSING_CONFIG", EXIT_CODES.CONTROL_INVALID, `${label} not found: ${filePath}`);
  }
  if (st.isSymbolicLink()) {
    throw makeError("SYMLINK_CONFIG", EXIT_CODES.CONTROL_INVALID, `Refusing symbolic link for ${label}: ${filePath}`);
  }
  if (!st.isFile()) {
    throw makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, `${label} is not a regular file: ${filePath}`);
  }
  try {
    return JSON.parse(readFileSync(filePath, "utf8"));
  } catch (err) {
    throw makeError(
      "INVALID_CONFIG",
      EXIT_CODES.CONTROL_INVALID,
      `Failed to parse JSON ${label}: ${err instanceof Error ? err.message : String(err)}`,
    );
  }
}

function toPackageSlug(productName) {
  return String(productName ?? "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

/**
 * Loads deterministic `.deb` package expectations from `tauri.conf.json` and `tauri.linux.conf.json`.
 */
export function loadDebPackageExpectations(options = {}) {
  const baseConfigPath = options.baseConfigPath
    ? path.resolve(options.baseConfigPath)
    : path.join(SRC_TAURI_DIR, "tauri.conf.json");
  const linuxConfigPath = options.linuxConfigPath
    ? path.resolve(options.linuxConfigPath)
    : path.join(SRC_TAURI_DIR, "tauri.linux.conf.json");

  const baseConf = readRegularJsonFile(baseConfigPath, "tauri.conf.json");
  const linuxConf = readRegularJsonFile(linuxConfigPath, "tauri.linux.conf.json");
  const bundleSpec = loadRequiredBundleSpec("linux", {
    configPath: linuxConfigPath,
    repoRoot: options.repoRoot,
  });

  const productName = typeof baseConf?.productName === "string" ? baseConf.productName.trim() : "";
  if (!productName) {
    throw makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, "tauri.conf.json is missing productName");
  }
  const version = typeof baseConf?.version === "string" ? baseConf.version.trim() : "";
  if (!version || !DEB_VERSION_RE.test(version)) {
    throw makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, `tauri.conf.json has invalid version: ${version}`);
  }

  const packageName = toPackageSlug(productName);
  if (!DEB_PACKAGE_NAME_RE.test(packageName)) {
    throw makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, `Derived Debian package name is invalid: ${packageName}`);
  }

  const bundle = baseConf?.bundle ?? {};
  const maintainer = typeof bundle.publisher === "string" ? bundle.publisher.trim() : "";
  if (!maintainer) {
    throw makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, "tauri.conf.json is missing bundle.publisher");
  }
  const homepage = typeof bundle.homepage === "string" ? bundle.homepage.trim() : "";
  const shortDescription = typeof bundle.shortDescription === "string" ? bundle.shortDescription.trim() : "";
  const longDescription = typeof bundle.longDescription === "string" ? bundle.longDescription.trim() : "";
  if (!shortDescription || !longDescription) {
    throw makeError(
      "INVALID_CONFIG",
      EXIT_CODES.CONTROL_INVALID,
      "tauri.conf.json must define bundle.shortDescription and bundle.longDescription",
    );
  }

  const debConf = linuxConf?.bundle?.linux?.deb ?? {};
  const section = typeof debConf.section === "string" ? debConf.section.trim() : "";
  const priority = typeof debConf.priority === "string" ? debConf.priority.trim() : "";
  if (!section) {
    throw makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, "tauri.linux.conf.json is missing bundle.linux.deb.section");
  }
  if (!priority || !VALID_PRIORITIES.has(priority)) {
    throw makeError(
      "INVALID_CONFIG",
      EXIT_CODES.CONTROL_INVALID,
      `tauri.linux.conf.json has invalid bundle.linux.deb.priority: ${priority || "<empty>"}`,
    );
  }

  const tauriCategory =
    typeof linuxConf?.bundle?.category === "string" && linuxConf.bundle.category.trim() !== ""
      ? linuxConf.bundle.category.trim()
      : typeof bundle.category === "string"
        ? bundle.category.trim()
        : "";
  if (!tauriCategory) {
    throw makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, "Missing bundle.category in tauri config");
  }
  const freedesktopCategory = TAURI_TO_FREEDESKTOP_CATEGORY[tauriCategory] ?? tauriCategory;

  let expectedDepends;
  let dependsSource;
  if (debConf.depends !== undefined && debConf.depends !== null) {
    if (!Array.isArray(debConf.depends) || debConf.depends.length === 0) {
      throw makeError(
        "INVALID_CONFIG",
        EXIT_CODES.DEPENDS_DRIFT,
        "tauri.linux.conf.json bundle.linux.deb.depends must be a non-empty array of dependency strings",
      );
    }
    expectedDepends = [];
    for (const item of debConf.depends) {
      if (typeof item !== "string" || item.trim() === "") {
        throw makeError(
          "INVALID_CONFIG",
          EXIT_CODES.DEPENDS_DRIFT,
          "tauri.linux.conf.json bundle.linux.deb.depends contains an empty or non-string entry",
        );
      }
      expectedDepends.push(item.trim());
    }
    dependsSource = "tauri.linux.conf.json";
  } else {
    expectedDepends = [...DEFAULT_LINUX_DEB_DEPENDS];
    dependsSource = "tauri-v2-linux-baseline";
  }

  const primaryFfiEntry =
    bundleSpec.entries.find((e) => e.filename.toLowerCase().startsWith("libdscoreffi.so")) ??
    bundleSpec.entries[0];
  const ffiInstallDir = path.posix.dirname(primaryFfiEntry.bundleTarget);

  return {
    baseConfigPath,
    linuxConfigPath,
    packageName,
    productName,
    version,
    maintainer,
    homepage,
    section,
    priority,
    tauriCategory,
    freedesktopCategory,
    shortDescription,
    longDescription,
    expectedDepends,
    dependsSource,
    binaryInstallPath: `/usr/bin/${packageName}`,
    ffiInstallDir,
    primaryFfiFilename: primaryFfiEntry.filename,
    desktopInstallPath: `/usr/share/applications/${packageName}.desktop`,
    iconName: packageName,
    startupWMClass: packageName,
    iconPaths: REQUIRED_ICON_SIZES.map((size) => ({
      size,
      sourceRel: ICON_SOURCE_MAP[size],
      installPath: `/usr/share/icons/hicolor/${size}x${size}/apps/${packageName}.png`,
    })),
  };
}

/**
 * Renders deterministic `DEBIAN/control` content aligned with `tauri.conf.json` & `tauri.linux.conf.json`.
 */
export function renderDebianControl(expectations, { arch, installedSizeKb }) {
  if (!SUPPORTED_DEB_ARCHES.includes(arch)) {
    throw makeError(
      "INVALID_ARCH",
      EXIT_CODES.CLI_ERROR,
      `Unsupported Debian architecture '${arch}'. Expected one of: ${SUPPORTED_DEB_ARCHES.join(", ")}`,
    );
  }
  const sizeInt = Math.max(1, Math.floor(Number(installedSizeKb) || 0));
  const longLines = expectations.longDescription
    .split(/\r?\n/)
    .map((line) => line.trim())
    .map((line) => (line === "" ? " ." : ` ${line}`));

  const lines = [
    `Package: ${expectations.packageName}`,
    `Version: ${expectations.version}`,
    `Architecture: ${arch}`,
    `Maintainer: ${expectations.maintainer}`,
    `Section: ${expectations.section}`,
    `Priority: ${expectations.priority}`,
  ];
  if (expectations.homepage) {
    lines.push(`Homepage: ${expectations.homepage}`);
  }
  lines.push(`Depends: ${expectations.expectedDepends.join(", ")}`);
  lines.push(`Installed-Size: ${sizeInt}`);
  lines.push(`Description: ${expectations.shortDescription}`);
  for (const line of longLines) {
    lines.push(line);
  }
  return `${lines.join("\n")}\n`;
}

/**
 * Renders a deterministic Freedesktop `.desktop` file aligned with `tauri.conf.json` & `tauri.linux.conf.json`.
 */
export function renderDesktopEntry(expectations) {
  const lines = [
    "[Desktop Entry]",
    "Type=Application",
    `Name=${expectations.productName}`,
    `Comment=${expectations.shortDescription}`,
    `Exec=${expectations.binaryInstallPath}`,
    `Icon=${expectations.iconName}`,
    "Terminal=false",
    `Categories=${expectations.freedesktopCategory};`,
    `StartupWMClass=${expectations.startupWMClass}`,
    "StartupNotify=true",
  ];
  return `${lines.join("\n")}\n`;
}

/**
 * Scans metadata text (`DEBIAN/control` or `.desktop`) for developer path leaks or email addresses.
 */
export function detectMetadataPrivacyLeaks(text, sourceLabel) {
  const leaks = [];
  const raw = String(text ?? "");
  const lines = raw.split(/\r?\n/);

  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const lineNum = i + 1;

    for (const { reason, re } of INLINE_PATH_LEAK_PATTERNS) {
      const match = line.match(re);
      if (match) {
        const snippet = match[0].trim();
        leaks.push({
          code: "LEAKED_DEV_PATH",
          line: lineNum,
          reason,
          match: snippet,
          message: `${sourceLabel}:${lineNum} leaks ${reason}: ${snippet}`,
        });
      }
    }

    // Also run the canonical path leak detector against individual whitespace/delimited tokens.
    for (const token of line.split(/[\s,;=:"'()<>]+/)) {
      if (!token) continue;
      const check = detectLeakedDeveloperPath(token);
      if (check.leaked) {
        const already = leaks.some((l) => l.line === lineNum && l.code === "LEAKED_DEV_PATH" && l.match.includes(token));
        if (!already) {
          leaks.push({
            code: "LEAKED_DEV_PATH",
            line: lineNum,
            reason: check.reason,
            match: token,
            message: `${sourceLabel}:${lineNum} leaks ${check.reason}: ${token}`,
          });
        }
      }
    }

    const emailMatches = (line.match(EMAIL_LIKE_RE) ?? []).filter((m) => !RETINA_ASSET_RE.test(m));
    for (const email of emailMatches) {
      leaks.push({
        code: "LEAKED_EMAIL",
        line: lineNum,
        reason: "email address",
        match: email,
        message: `${sourceLabel}:${lineNum} leaks email address: ${email}`,
      });
    }
  }

  return leaks;
}

/**
 * Parses a Debian RFC-822 `DEBIAN/control` file.
 */
export function parseDebianControl(text) {
  const fields = new Map();
  const fieldNames = new Map();
  const parseErrors = [];

  if (typeof text !== "string" || text.length === 0) {
    parseErrors.push("DEBIAN/control is empty");
    return { fields, fieldNames, parseErrors };
  }
  if (text.includes("\0")) {
    parseErrors.push("DEBIAN/control contains NUL byte");
    return { fields, fieldNames, parseErrors };
  }
  if (!text.endsWith("\n")) {
    parseErrors.push("DEBIAN/control must end with a trailing newline");
  }

  const lines = text.replace(/\r\n/g, "\n").split("\n");
  // Drop the single trailing empty element produced by the terminating newline.
  if (lines.length > 0 && lines[lines.length - 1] === "") {
    lines.pop();
  }

  let currentKey = null;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const lineNum = i + 1;

    if (line.trim() === "") {
      parseErrors.push(`DEBIAN/control:${lineNum}: unexpected blank line inside control stanza`);
      continue;
    }

    if (line.startsWith(" ") || line.startsWith("\t")) {
      if (!currentKey) {
        parseErrors.push(`DEBIAN/control:${lineNum}: continuation line before any field header`);
        continue;
      }
      const prev = fields.get(currentKey) ?? "";
      fields.set(currentKey, `${prev}\n${line}`);
      continue;
    }

    const colonIdx = line.indexOf(":");
    if (colonIdx <= 0) {
      parseErrors.push(`DEBIAN/control:${lineNum}: malformed field line (missing ':')`);
      currentKey = null;
      continue;
    }

    const rawName = line.slice(0, colonIdx);
    if (!/^[A-Za-z0-9][A-Za-z0-9-]*$/.test(rawName)) {
      parseErrors.push(`DEBIAN/control:${lineNum}: invalid field name '${rawName}'`);
      currentKey = null;
      continue;
    }

    const key = rawName.toLowerCase();
    if (fields.has(key)) {
      parseErrors.push(`DEBIAN/control:${lineNum}: duplicate field '${rawName}'`);
      currentKey = null;
      continue;
    }

    const value = line.slice(colonIdx + 1).trim();
    fields.set(key, value);
    fieldNames.set(key, rawName);
    currentKey = key;
  }

  return { fields, fieldNames, parseErrors };
}

function parseSingleDependAlt(rawAlt) {
  const trimmed = rawAlt.trim();
  if (!trimmed) return { valid: false, raw: trimmed, name: "", constraint: null };
  const match = trimmed.match(/^([a-z0-9][a-z0-9+.-]+)(?::([a-z0-9-]+))?(?:\s*\(([^)]+)\))?$/);
  if (!match) {
    return { valid: false, raw: trimmed, name: "", constraint: null };
  }
  return {
    valid: true,
    raw: trimmed,
    name: match[1],
    archQual: match[2] ?? null,
    constraint: match[3] ? match[3].trim().replace(/\s+/g, " ") : null,
  };
}

/**
 * Parses a Debian `Depends` field value into structured dependency clauses.
 */
export function parseDebianDepends(rawDepends) {
  const clauses = [];
  const invalid = [];
  if (typeof rawDepends !== "string" || rawDepends.trim() === "") {
    return { clauses, invalid };
  }
  const rawClauses = rawDepends.split(",");
  for (const rawClause of rawClauses) {
    const trimmedClause = rawClause.trim();
    if (!trimmedClause) {
      invalid.push("<empty dependency clause>");
      continue;
    }
    const rawAlts = trimmedClause.split("|");
    const alternatives = [];
    let clauseValid = true;
    for (const rawAlt of rawAlts) {
      const parsed = parseSingleDependAlt(rawAlt);
      if (!parsed.valid) {
        clauseValid = false;
        invalid.push(rawAlt.trim() || "<empty alternative>");
      } else {
        alternatives.push(parsed);
      }
    }
    if (clauseValid && alternatives.length > 0) {
      clauses.push({ raw: trimmedClause, alternatives });
    }
  }
  return { clauses, invalid };
}

/**
 * Verifies that `actualDependsRaw` satisfies every required clause in `expectedDependsList`.
 */
export function auditDebianDependsParity(actualDependsRaw, expectedDependsList) {
  const parsedActual = parseDebianDepends(actualDependsRaw);
  const missing = [];
  const satisfied = [];

  for (const expectedRaw of expectedDependsList) {
    const parsedExpected = parseDebianDepends(expectedRaw);
    if (parsedExpected.clauses.length !== 1 || parsedExpected.invalid.length > 0) {
      missing.push({ expected: expectedRaw, reason: "invalid expected dependency specification" });
      continue;
    }
    const expClause = parsedExpected.clauses[0];
    const expNames = new Set(expClause.alternatives.map((a) => a.name));

    const matched = parsedActual.clauses.find((actClause) => {
      // Every alternative in the matching actual clause must be within the expected alternative set
      // (so a required dep cannot be weakened with an unrelated fallback), and at least one expected
      // package must be present (with matching version constraint when specified).
      if (actClause.alternatives.length === 0) return false;
      const allAllowed = actClause.alternatives.every((a) => expNames.has(a.name));
      if (!allAllowed) return false;
      return expClause.alternatives.some((expAlt) =>
        actClause.alternatives.some(
          (actAlt) =>
            actAlt.name === expAlt.name &&
            (!expAlt.constraint || actAlt.constraint === expAlt.constraint),
        ),
      );
    });

    if (matched) {
      satisfied.push({ expected: expectedRaw, matched: matched.raw });
    } else {
      missing.push({ expected: expectedRaw, reason: "missing or drifted from DEBIAN/control Depends" });
    }
  }

  return {
    ok: parsedActual.invalid.length === 0 && missing.length === 0 && parsedActual.clauses.length > 0,
    clauses: parsedActual.clauses,
    invalidTokens: parsedActual.invalid,
    satisfied,
    missing,
  };
}

/**
 * Parses a Freedesktop `.desktop` INI file.
 */
export function parseDesktopEntry(text) {
  const groups = new Map();
  const parseErrors = [];

  if (typeof text !== "string" || text.length === 0) {
    parseErrors.push("Desktop entry file is empty");
    return { groups, parseErrors };
  }
  if (text.includes("\0")) {
    parseErrors.push("Desktop entry file contains NUL byte");
    return { groups, parseErrors };
  }

  const lines = text.replace(/\r\n/g, "\n").split("\n");
  let currentGroup = null;
  let currentMap = null;

  for (let i = 0; i < lines.length; i += 1) {
    const rawLine = lines[i];
    const lineNum = i + 1;
    const trimmed = rawLine.trim();
    if (trimmed === "" || trimmed.startsWith("#")) continue;

    if (trimmed.startsWith("[")) {
      const groupMatch = trimmed.match(/^\[([^\[\]]+)\]$/);
      if (!groupMatch) {
        parseErrors.push(`.desktop:${lineNum}: malformed group header '${trimmed}'`);
        continue;
      }
      const groupName = groupMatch[1];
      if (groups.has(groupName)) {
        parseErrors.push(`.desktop:${lineNum}: duplicate group '[${groupName}]'`);
        continue;
      }
      currentGroup = groupName;
      currentMap = new Map();
      groups.set(groupName, currentMap);
      continue;
    }

    if (!currentGroup || !currentMap) {
      parseErrors.push(`.desktop:${lineNum}: key-value entry before any group header`);
      continue;
    }

    const eqIdx = rawLine.indexOf("=");
    if (eqIdx <= 0) {
      parseErrors.push(`.desktop:${lineNum}: malformed entry (missing '=')`);
      continue;
    }

    const key = rawLine.slice(0, eqIdx).trim();
    const value = rawLine.slice(eqIdx + 1).trim();
    if (!/^[A-Za-z0-9-]+(?:\[[A-Za-z0-9_@.-]+\])?$/.test(key)) {
      parseErrors.push(`.desktop:${lineNum}: invalid desktop entry key '${key}'`);
      continue;
    }
    if (currentMap.has(key)) {
      parseErrors.push(`.desktop:${lineNum}: duplicate key '${key}' in [${currentGroup}]`);
      continue;
    }
    currentMap.set(key, value);
  }

  return { groups, parseErrors };
}

/**
 * Inspects a single PNG icon file (regular file, PNG signature, IHDR width/height, IEND trailer).
 */
export function inspectPngIcon(filePath, expectedWidth, expectedHeight) {
  const st = lstatSafe(filePath);
  if (!st) {
    return {
      ok: false,
      error: makeError("ICON_MISSING", EXIT_CODES.ICON_INVALID, `Missing required icon: ${filePath}`, filePath),
    };
  }
  if (st.isSymbolicLink()) {
    return {
      ok: false,
      error: makeError("ICON_SYMLINK", EXIT_CODES.ICON_INVALID, `Refusing symbolic link icon: ${filePath}`, filePath),
    };
  }
  if (!st.isFile()) {
    return {
      ok: false,
      error: makeError("ICON_NOT_REGULAR_FILE", EXIT_CODES.ICON_INVALID, `Icon path is not a regular file: ${filePath}`, filePath),
    };
  }
  if (st.size < 33) {
    return {
      ok: false,
      error: makeError("ICON_TRUNCATED", EXIT_CODES.ICON_INVALID, `Icon file is too small to be a valid PNG (${st.size} bytes): ${filePath}`, filePath),
    };
  }

  const buf = readFileSync(filePath);
  if (!buf.subarray(0, 8).equals(PNG_SIGNATURE)) {
    return {
      ok: false,
      error: makeError("ICON_INVALID_PNG_MAGIC", EXIT_CODES.ICON_INVALID, `Invalid PNG signature in icon: ${filePath}`, filePath),
    };
  }
  const ihdrLen = buf.readUInt32BE(8);
  const ihdrTag = buf.subarray(12, 16).toString("ascii");
  if (ihdrLen !== 13 || ihdrTag !== "IHDR") {
    return {
      ok: false,
      error: makeError("ICON_INVALID_IHDR", EXIT_CODES.ICON_INVALID, `Invalid PNG IHDR chunk in icon: ${filePath}`, filePath),
    };
  }
  const width = buf.readUInt32BE(16);
  const height = buf.readUInt32BE(20);
  if (width !== expectedWidth || height !== expectedHeight) {
    return {
      ok: false,
      error: makeError(
        "ICON_DIMENSION_MISMATCH",
        EXIT_CODES.ICON_INVALID,
        `Icon ${filePath} has dimensions ${width}x${height}, expected ${expectedWidth}x${expectedHeight}`,
        `${width}x${height}`,
      ),
    };
  }
  if (buf.indexOf(PNG_IEND_CHUNK) === -1) {
    return {
      ok: false,
      error: makeError("ICON_MISSING_IEND", EXIT_CODES.ICON_INVALID, `PNG icon is missing IEND trailer: ${filePath}`, filePath),
    };
  }

  return {
    ok: true,
    width,
    height,
    bytes: st.size,
    sha256: createHash("sha256").update(buf).digest("hex"),
  };
}

function walkAndCheckSymlinks(dirPath, rootDir, errors, stats) {
  let entries;
  try {
    entries = readdirSync(dirPath).sort();
  } catch (err) {
    errors.push(
      makeError(
        "FHS_READ_FAILED",
        EXIT_CODES.FHS_LAYOUT_INVALID,
        `Failed to read directory ${path.relative(rootDir, dirPath) || "."}: ${err instanceof Error ? err.message : String(err)}`,
      ),
    );
    return;
  }

  for (const name of entries) {
    const full = path.join(dirPath, name);
    const rel = path.relative(rootDir, full).replace(/\\/g, "/");
    const st = lstatSafe(full);
    if (!st) continue;
    if (st.isSymbolicLink()) {
      errors.push(
        makeError(
          "FHS_SYMLINK_FORBIDDEN",
          EXIT_CODES.FHS_LAYOUT_INVALID,
          `Refusing symbolic link inside package tree: ${rel}`,
          rel,
        ),
      );
      continue;
    }
    if (st.isDirectory()) {
      stats.dirCount += 1;
      if (process.platform !== "win32" && (st.mode & 0o555) !== 0o555) {
        errors.push(
          makeError(
            "FHS_DIR_MODE_INVALID",
            EXIT_CODES.FHS_LAYOUT_INVALID,
            `Package directory ${rel} must be world-readable/traversable (expected 0755, got 0${(st.mode & 0o777).toString(8)})`,
            rel,
          ),
        );
      }
      walkAndCheckSymlinks(full, rootDir, errors, stats);
    } else if (st.isFile()) {
      stats.fileCount += 1;
      stats.totalBytes += st.size;
    } else {
      errors.push(
        makeError(
          "FHS_SPECIAL_FILE_FORBIDDEN",
          EXIT_CODES.FHS_LAYOUT_INVALID,
          `Refusing non-regular file inside package tree: ${rel}`,
          rel,
        ),
      );
    }
  }
}

function runOptionalDesktopFileValidate(desktopFilePath, binOverride = null) {
  const bin = binOverride || "desktop-file-validate";
  const proc = spawnSync(bin, [desktopFilePath], {
    encoding: "utf8",
    env: { ...process.env, LC_ALL: "C", LANG: "C" },
  });
  if (proc.error) {
    if (proc.error.code === "ENOENT" && !binOverride) {
      return { available: false, ran: false, ok: null, output: null };
    }
    return {
      available: false,
      ran: false,
      ok: false,
      output: `${bin}: ${proc.error.message}`,
    };
  }
  const combined = `${proc.stdout ?? ""}${proc.stderr ?? ""}`.trim();
  return {
    available: true,
    ran: true,
    ok: proc.status === 0,
    status: proc.status,
    output: combined || null,
  };
}

/**
 * Audits a staged FHS Debian package root directory (`<root>/DEBIAN` + `<root>/usr`).
 */
export function verifyLinuxDebRoot(options) {
  const {
    rootDir,
    baseConfigPath = null,
    linuxConfigPath = null,
    repoRoot = null,
    expectedArch = null,
    readelfBin = process.env.MDS_READELF_BIN || "readelf",
    lddBin = process.env.MDS_LDD_BIN || "ldd",
    readelfOutput = null,
    lddOutput = null,
    libReadelfOutputs = null,
    libLddOutputs = null,
    allowLdLibraryPath = false,
    desktopFileValidateBin = null,
    runDesktopFileValidate = process.platform === "linux" || Boolean(desktopFileValidateBin),
  } = options ?? {};

  const errors = [];

  // 1. Validate rootDir
  let resolvedRoot = null;
  if (!rootDir || typeof rootDir !== "string" || rootDir.trim() === "") {
    errors.push(makeError("MISSING_ROOT", EXIT_CODES.CLI_ERROR, "--root <dir> is required"));
  } else {
    try {
      assertNoNullByte(rootDir, "--root");
      resolvedRoot = path.resolve(rootDir);
      const st = lstatSafe(resolvedRoot);
      if (!st) {
        errors.push(makeError("ROOT_MISSING", EXIT_CODES.DEB_ARCHIVE_ERROR, `Package root directory not found: ${rootDir}`));
        resolvedRoot = null;
      } else if (st.isSymbolicLink()) {
        errors.push(makeError("ROOT_SYMLINK", EXIT_CODES.DEB_ARCHIVE_ERROR, `Refusing symbolic link package root: ${rootDir}`));
        resolvedRoot = null;
      } else if (!st.isDirectory()) {
        errors.push(makeError("ROOT_NOT_DIRECTORY", EXIT_CODES.DEB_ARCHIVE_ERROR, `Package root is not a directory: ${rootDir}`));
        resolvedRoot = null;
      }
    } catch (err) {
      errors.push(
        err?.exitCode
          ? err
          : makeError("ROOT_INVALID", EXIT_CODES.DEB_ARCHIVE_ERROR, err instanceof Error ? err.message : String(err)),
      );
      resolvedRoot = null;
    }
  }

  // 2. Load config expectations from tauri.conf.json & tauri.linux.conf.json
  let expectations = null;
  try {
    expectations = loadDebPackageExpectations({
      baseConfigPath,
      linuxConfigPath,
      repoRoot,
    });
  } catch (err) {
    errors.push(
      err?.exitCode
        ? err
        : makeError("INVALID_CONFIG", EXIT_CODES.CONTROL_INVALID, err instanceof Error ? err.message : String(err)),
    );
  }

  if (expectedArch !== null && expectedArch !== undefined && !SUPPORTED_DEB_ARCHES.includes(expectedArch)) {
    errors.push(
      makeError(
        "INVALID_ARCH",
        EXIT_CODES.CLI_ERROR,
        `Unsupported --arch '${expectedArch}'. Expected one of: ${SUPPORTED_DEB_ARCHES.join(", ")}`,
      ),
    );
  }

  // 3. Audit FHS root structure & directory permissions
  const fhsStats = { dirCount: 0, fileCount: 0, totalBytes: 0, topLevelEntries: [] };
  if (resolvedRoot) {
    const rootStat = lstatSafe(resolvedRoot);
    if (rootStat && process.platform !== "win32" && (rootStat.mode & 0o555) !== 0o555) {
      errors.push(
        makeError(
          "FHS_DIR_MODE_INVALID",
          EXIT_CODES.FHS_LAYOUT_INVALID,
          `Package root directory must be world-readable/traversable (expected 0755, got 0${(rootStat.mode & 0o777).toString(8)})`,
          `0${(rootStat.mode & 0o777).toString(8)}`,
        ),
      );
    }
    const topEntries = readdirSync(resolvedRoot).sort();
    fhsStats.topLevelEntries = topEntries;
    const allowedTop = new Set(["DEBIAN", "usr"]);
    for (const entry of topEntries) {
      if (!allowedTop.has(entry)) {
        errors.push(
          makeError(
            "FHS_UNEXPECTED_TOP_LEVEL",
            EXIT_CODES.FHS_LAYOUT_INVALID,
            `Unexpected top-level entry in package root (only DEBIAN and usr are allowed): ${entry}`,
            entry,
          ),
        );
      }
    }
    if (!topEntries.includes("DEBIAN")) {
      errors.push(makeError("FHS_MISSING_DEBIAN_DIR", EXIT_CODES.CONTROL_INVALID, "Package root is missing DEBIAN/ directory"));
    }
    if (!topEntries.includes("usr")) {
      errors.push(makeError("FHS_MISSING_USR_DIR", EXIT_CODES.FHS_LAYOUT_INVALID, "Package root is missing usr/ directory"));
    }
    walkAndCheckSymlinks(resolvedRoot, resolvedRoot, errors, fhsStats);
  }

  // 4. Audit DEBIAN/control
  let controlAudit = null;
  if (resolvedRoot && expectations) {
    const controlPath = path.join(resolvedRoot, "DEBIAN", "control");
    const st = lstatSafe(controlPath);
    if (!st) {
      errors.push(makeError("CONTROL_MISSING", EXIT_CODES.CONTROL_INVALID, "Missing DEBIAN/control file"));
    } else if (st.isSymbolicLink() || !st.isFile()) {
      errors.push(makeError("CONTROL_INVALID_FILE", EXIT_CODES.CONTROL_INVALID, "DEBIAN/control must be a regular file"));
    } else {
      const rawControl = readFileSync(controlPath, "utf8");
      const leaks = detectMetadataPrivacyLeaks(rawControl, "DEBIAN/control");
      for (const leak of leaks) {
        errors.push(makeError(leak.code, EXIT_CODES.LEAKED_DEV_PATH, leak.message, leak.match));
      }

      const parsed = parseDebianControl(rawControl);
      for (const parseMsg of parsed.parseErrors) {
        errors.push(makeError("CONTROL_SYNTAX_ERROR", EXIT_CODES.CONTROL_INVALID, parseMsg));
      }

      const getField = (name) => parsed.fields.get(name.toLowerCase()) ?? "";
      const requiredFields = [
        "Package",
        "Version",
        "Architecture",
        "Maintainer",
        "Section",
        "Priority",
        "Depends",
        "Installed-Size",
        "Description",
      ];
      for (const req of requiredFields) {
        if (!parsed.fields.has(req.toLowerCase()) || getField(req).trim() === "") {
          errors.push(
            makeError(
              "CONTROL_MISSING_FIELD",
              EXIT_CODES.CONTROL_INVALID,
              `DEBIAN/control is missing required field '${req}'`,
              req,
            ),
          );
        }
      }

      const pkgName = getField("Package");
      if (pkgName && pkgName !== expectations.packageName) {
        errors.push(
          makeError(
            "CONTROL_PACKAGE_MISMATCH",
            EXIT_CODES.CONTROL_INVALID,
            `DEBIAN/control Package '${pkgName}' does not match expected '${expectations.packageName}'`,
            pkgName,
          ),
        );
      }

      const pkgVersion = getField("Version");
      if (pkgVersion) {
        if (!DEB_VERSION_RE.test(pkgVersion)) {
          errors.push(
            makeError("CONTROL_VERSION_INVALID", EXIT_CODES.CONTROL_INVALID, `Invalid Debian Version: ${pkgVersion}`, pkgVersion),
          );
        } else if (pkgVersion !== expectations.version) {
          errors.push(
            makeError(
              "CONTROL_VERSION_MISMATCH",
              EXIT_CODES.CONTROL_INVALID,
              `DEBIAN/control Version '${pkgVersion}' does not match tauri.conf.json version '${expectations.version}'`,
              pkgVersion,
            ),
          );
        }
      }

      const pkgArch = getField("Architecture");
      if (pkgArch) {
        if (!SUPPORTED_DEB_ARCHES.includes(pkgArch)) {
          errors.push(
            makeError(
              "CONTROL_ARCH_INVALID",
              EXIT_CODES.CONTROL_INVALID,
              `DEBIAN/control Architecture '${pkgArch}' must be one of: ${SUPPORTED_DEB_ARCHES.join(", ")}`,
              pkgArch,
            ),
          );
        } else if (expectedArch && pkgArch !== expectedArch) {
          errors.push(
            makeError(
              "CONTROL_ARCH_MISMATCH",
              EXIT_CODES.CONTROL_INVALID,
              `DEBIAN/control Architecture '${pkgArch}' does not match expected '${expectedArch}'`,
              pkgArch,
            ),
          );
        }
      }

      const pkgMaintainer = getField("Maintainer");
      if (pkgMaintainer && pkgMaintainer !== expectations.maintainer) {
        errors.push(
          makeError(
            "CONTROL_MAINTAINER_MISMATCH",
            EXIT_CODES.CONTROL_INVALID,
            `DEBIAN/control Maintainer '${pkgMaintainer}' does not match tauri.conf.json publisher '${expectations.maintainer}'`,
            pkgMaintainer,
          ),
        );
      }

      const pkgSection = getField("Section");
      if (pkgSection && pkgSection !== expectations.section) {
        errors.push(
          makeError(
            "CONTROL_SECTION_MISMATCH",
            EXIT_CODES.CONTROL_INVALID,
            `DEBIAN/control Section '${pkgSection}' does not match tauri.linux.conf.json section '${expectations.section}'`,
            pkgSection,
          ),
        );
      }

      const pkgPriority = getField("Priority");
      if (pkgPriority && pkgPriority !== expectations.priority) {
        errors.push(
          makeError(
            "CONTROL_PRIORITY_MISMATCH",
            EXIT_CODES.CONTROL_INVALID,
            `DEBIAN/control Priority '${pkgPriority}' does not match tauri.linux.conf.json priority '${expectations.priority}'`,
            pkgPriority,
          ),
        );
      }

      const pkgHomepage = getField("Homepage");
      if (expectations.homepage && pkgHomepage && pkgHomepage !== expectations.homepage) {
        errors.push(
          makeError(
            "CONTROL_HOMEPAGE_MISMATCH",
            EXIT_CODES.CONTROL_INVALID,
            `DEBIAN/control Homepage '${pkgHomepage}' does not match tauri.conf.json homepage '${expectations.homepage}'`,
            pkgHomepage,
          ),
        );
      }

      const pkgInstalledSize = getField("Installed-Size");
      if (pkgInstalledSize) {
        if (!/^[1-9][0-9]*$/.test(pkgInstalledSize)) {
          errors.push(
            makeError(
              "CONTROL_INSTALLED_SIZE_INVALID",
              EXIT_CODES.CONTROL_INVALID,
              `DEBIAN/control Installed-Size must be a positive integer KiB value, got: ${pkgInstalledSize}`,
              pkgInstalledSize,
            ),
          );
        }
      }

      const pkgDesc = getField("Description");
      if (pkgDesc) {
        const descLines = pkgDesc.split("\n");
        const synopsis = descLines[0].trim();
        const extended = descLines.slice(1).join("\n").trim();
        if (synopsis !== expectations.shortDescription) {
          errors.push(
            makeError(
              "CONTROL_DESCRIPTION_MISMATCH",
              EXIT_CODES.CONTROL_INVALID,
              `DEBIAN/control Description synopsis '${synopsis}' does not match tauri.conf.json shortDescription`,
              synopsis,
            ),
          );
        }
        if (!extended) {
          errors.push(
            makeError(
              "CONTROL_DESCRIPTION_EXTENDED_MISSING",
              EXIT_CODES.CONTROL_INVALID,
              "DEBIAN/control Description must include an indented extended description line",
            ),
          );
        }
      }

      const pkgDepends = getField("Depends");
      const dependsParity = auditDebianDependsParity(pkgDepends, expectations.expectedDepends);
      if (pkgDepends) {
        for (const badTok of dependsParity.invalidTokens) {
          errors.push(
            makeError(
              "CONTROL_DEPENDS_SYNTAX",
              EXIT_CODES.DEPENDS_DRIFT,
              `Invalid Debian dependency syntax in DEBIAN/control Depends: ${badTok}`,
              badTok,
            ),
          );
        }
        for (const miss of dependsParity.missing) {
          errors.push(
            makeError(
              "CONTROL_DEPENDS_DRIFT",
              EXIT_CODES.DEPENDS_DRIFT,
              `DEBIAN/control Depends is missing required dependency '${miss.expected}' (source: ${expectations.dependsSource})`,
              miss.expected,
            ),
          );
        }
      }

      controlAudit = {
        package: pkgName || null,
        version: pkgVersion || null,
        architecture: pkgArch || null,
        maintainer: pkgMaintainer || null,
        section: pkgSection || null,
        priority: pkgPriority || null,
        homepage: pkgHomepage || null,
        installedSizeKb: /^[1-9][0-9]*$/.test(pkgInstalledSize) ? Number(pkgInstalledSize) : null,
        dependsSource: expectations.dependsSource,
        dependsOk: Boolean(pkgDepends && dependsParity.ok),
        dependsClauses: dependsParity.clauses.map((c) => c.raw),
        missingDepends: dependsParity.missing.map((m) => m.expected),
        privacyLeaks: leaks,
      };
    }
  }

  // 5. Audit Freedesktop .desktop entry
  let desktopAudit = null;
  if (resolvedRoot && expectations) {
    const desktopRel = expectations.desktopInstallPath.replace(/^\//, "");
    const desktopPath = path.join(resolvedRoot, desktopRel);
    const st = lstatSafe(desktopPath);
    if (!st) {
      errors.push(
        makeError(
          "DESKTOP_MISSING",
          EXIT_CODES.DESKTOP_INVALID,
          `Missing Freedesktop .desktop entry: ${expectations.desktopInstallPath}`,
          expectations.desktopInstallPath,
        ),
      );
    } else if (st.isSymbolicLink() || !st.isFile()) {
      errors.push(
        makeError(
          "DESKTOP_INVALID_FILE",
          EXIT_CODES.DESKTOP_INVALID,
          `.desktop entry must be a regular file: ${expectations.desktopInstallPath}`,
          expectations.desktopInstallPath,
        ),
      );
    } else {
      const rawDesktop = readFileSync(desktopPath, "utf8");
      const leaks = detectMetadataPrivacyLeaks(rawDesktop, desktopRel);
      for (const leak of leaks) {
        errors.push(makeError(leak.code, EXIT_CODES.LEAKED_DEV_PATH, leak.message, leak.match));
      }

      const parsed = parseDesktopEntry(rawDesktop);
      for (const parseMsg of parsed.parseErrors) {
        errors.push(makeError("DESKTOP_SYNTAX_ERROR", EXIT_CODES.DESKTOP_INVALID, parseMsg));
      }

      const entryGroup = parsed.groups.get("Desktop Entry") ?? null;
      if (!entryGroup) {
        errors.push(
          makeError("DESKTOP_MISSING_GROUP", EXIT_CODES.DESKTOP_INVALID, ".desktop file is missing [Desktop Entry] group"),
        );
      } else {
        const typeVal = entryGroup.get("Type") ?? "";
        const nameVal = entryGroup.get("Name") ?? "";
        const execVal = entryGroup.get("Exec") ?? "";
        const iconVal = entryGroup.get("Icon") ?? "";
        const categoriesVal = entryGroup.get("Categories") ?? "";
        const wmClassVal = entryGroup.get("StartupWMClass") ?? "";
        const terminalVal = entryGroup.get("Terminal") ?? "";

        if (typeVal !== "Application") {
          errors.push(
            makeError("DESKTOP_INVALID_TYPE", EXIT_CODES.DESKTOP_INVALID, `.desktop Type must be 'Application', got '${typeVal}'`, typeVal),
          );
        }
        if (nameVal !== expectations.productName) {
          errors.push(
            makeError(
              "DESKTOP_INVALID_NAME",
              EXIT_CODES.DESKTOP_INVALID,
              `.desktop Name '${nameVal}' does not match productName '${expectations.productName}'`,
              nameVal,
            ),
          );
        }
        if (execVal !== expectations.binaryInstallPath) {
          errors.push(
            makeError(
              "DESKTOP_EXEC_MISMATCH",
              EXIT_CODES.DESKTOP_INVALID,
              `.desktop Exec '${execVal}' must match '${expectations.binaryInstallPath}'`,
              execVal,
            ),
          );
        }
        if (iconVal !== expectations.iconName) {
          errors.push(
            makeError(
              "DESKTOP_ICON_MISMATCH",
              EXIT_CODES.DESKTOP_INVALID,
              `.desktop Icon '${iconVal}' must match '${expectations.iconName}'`,
              iconVal,
            ),
          );
        }
        if (!categoriesVal || !categoriesVal.endsWith(";")) {
          errors.push(
            makeError(
              "DESKTOP_INVALID_CATEGORIES",
              EXIT_CODES.DESKTOP_INVALID,
              `.desktop Categories must be a semicolon-terminated list (e.g. '${expectations.freedesktopCategory};'), got '${categoriesVal}'`,
              categoriesVal,
            ),
          );
        } else {
          const cats = categoriesVal.split(";").filter(Boolean);
          if (!cats.includes(expectations.freedesktopCategory)) {
            errors.push(
              makeError(
                "DESKTOP_CATEGORY_MISMATCH",
                EXIT_CODES.DESKTOP_INVALID,
                `.desktop Categories '${categoriesVal}' must include '${expectations.freedesktopCategory}'`,
                categoriesVal,
              ),
            );
          }
        }
        if (!wmClassVal || /[\s/\\]/.test(wmClassVal) || wmClassVal !== expectations.startupWMClass) {
          errors.push(
            makeError(
              "DESKTOP_INVALID_WMCLASS",
              EXIT_CODES.DESKTOP_INVALID,
              `.desktop StartupWMClass '${wmClassVal}' must match '${expectations.startupWMClass}'`,
              wmClassVal,
            ),
          );
        }
        if (terminalVal && terminalVal !== "false") {
          errors.push(
            makeError(
              "DESKTOP_INVALID_TERMINAL",
              EXIT_CODES.DESKTOP_INVALID,
              `.desktop Terminal must be 'false' for desktop GUI app, got '${terminalVal}'`,
              terminalVal,
            ),
          );
        }
      }

      let externalValidator = { available: false, ran: false, ok: null, output: null };
      if (runDesktopFileValidate) {
        externalValidator = runOptionalDesktopFileValidate(desktopPath, desktopFileValidateBin);
        if (externalValidator.ran && !externalValidator.ok) {
          errors.push(
            makeError(
              "DESKTOP_FILE_VALIDATE_FAILED",
              EXIT_CODES.DESKTOP_INVALID,
              `desktop-file-validate rejected ${desktopRel}: ${externalValidator.output || "non-zero exit"}`,
              externalValidator.output,
            ),
          );
        } else if (desktopFileValidateBin && !externalValidator.available) {
          errors.push(
            makeError(
              "DESKTOP_VALIDATOR_TOOL_ERROR",
              EXIT_CODES.AUDIT_TOOL_ERROR,
              externalValidator.output || `desktop-file-validate tool unavailable: ${desktopFileValidateBin}`,
            ),
          );
        }
      }

      desktopAudit = {
        path: expectations.desktopInstallPath,
        type: entryGroup?.get("Type") ?? null,
        name: entryGroup?.get("Name") ?? null,
        exec: entryGroup?.get("Exec") ?? null,
        icon: entryGroup?.get("Icon") ?? null,
        categories: entryGroup?.get("Categories") ?? null,
        startupWMClass: entryGroup?.get("StartupWMClass") ?? null,
        privacyLeaks: leaks,
        externalValidator,
      };
    }
  }

  // 6. Audit hicolor PNG icons (32x32, 128x128, 256x256)
  const iconsAudit = [];
  if (resolvedRoot && expectations) {
    for (const iconSpec of expectations.iconPaths) {
      const iconRel = iconSpec.installPath.replace(/^\//, "");
      const iconPath = path.join(resolvedRoot, iconRel);
      const res = inspectPngIcon(iconPath, iconSpec.size, iconSpec.size);
      if (!res.ok) {
        errors.push(res.error);
        iconsAudit.push({
          size: iconSpec.size,
          path: iconSpec.installPath,
          ok: false,
          errorCode: res.error.code,
        });
      } else {
        iconsAudit.push({
          size: iconSpec.size,
          path: iconSpec.installPath,
          ok: true,
          width: res.width,
          height: res.height,
          bytes: res.bytes,
          sha256: res.sha256,
        });
      }
    }
  }

  // 7. Audit binary mode + delegate FFI / ELF / rpath / ldd audit to verify-linux-bundle.mjs
  let bundleAudit = null;
  if (resolvedRoot && expectations) {
    const usrRoot = path.join(resolvedRoot, "usr");
    const binaryRel = expectations.binaryInstallPath.replace(/^\//, "");
    const binaryPath = path.join(resolvedRoot, binaryRel);
    const ffiDirRel = expectations.ffiInstallDir.replace(/^\//, "");
    const ffiOutDir = path.join(resolvedRoot, ffiDirRel);

    const binStat = lstatSafe(binaryPath);
    if (binStat && binStat.isFile() && !binStat.isSymbolicLink() && process.platform !== "win32") {
      if ((binStat.mode & 0o111) === 0) {
        errors.push(
          makeError(
            "BINARY_NOT_EXECUTABLE",
            EXIT_CODES.FHS_LAYOUT_INVALID,
            `Packaged binary ${expectations.binaryInstallPath} is not executable (mode 0${(binStat.mode & 0o777).toString(8)}, expected 0755)`,
            `0${(binStat.mode & 0o777).toString(8)}`,
          ),
        );
      }
    }

    bundleAudit = verifyLinuxBundle({
      binaryPath,
      ffiOutDir,
      configPath: expectations.linuxConfigPath,
      repoRoot: repoRoot ?? REPO_ROOT,
      bundleRoot: usrRoot,
      readelfBin,
      lddBin,
      readelfOutput,
      lddOutput,
      libReadelfOutputs,
      libLddOutputs,
      allowLdLibraryPath,
    });

    if (!bundleAudit.ok) {
      for (const err of bundleAudit.errors) {
        errors.push(err);
      }
    }
  }

  const exitCode = selectExitCode(errors);

  return {
    schemaVersion: VERIFY_DEB_SCHEMA_VERSION,
    ok: errors.length === 0,
    exitCode,
    mode: "root",
    rootDir: rootDir ?? null,
    fhs: fhsStats,
    control: controlAudit,
    desktop: desktopAudit,
    icons: iconsAudit,
    bundle: bundleAudit,
    errors,
  };
}

/**
 * Extracts a `.deb` archive using `dpkg-deb -x` and `dpkg-deb -e` into a fresh temporary directory,
 * audits the full extracted FHS tree + delegated `verifyLinuxBundle`, and always cleans up the temp dir.
 */
export function verifyLinuxDebArchive(options) {
  const {
    debPath,
    dpkgDebBin = process.env.MDS_DPKG_DEB_BIN || "dpkg-deb",
    ...rest
  } = options ?? {};

  const fail = (err, archiveMeta = null) => ({
    schemaVersion: VERIFY_DEB_SCHEMA_VERSION,
    ok: false,
    exitCode: err.exitCode || EXIT_CODES.DEB_ARCHIVE_ERROR,
    mode: "deb",
    deb: archiveMeta ?? { path: debPath ?? null },
    fhs: null,
    control: null,
    desktop: null,
    icons: [],
    bundle: null,
    errors: [err],
  });

  if (!debPath || typeof debPath !== "string" || debPath.trim() === "") {
    return fail(makeError("MISSING_DEB", EXIT_CODES.CLI_ERROR, "--deb <file> is required"));
  }
  try {
    assertNoNullByte(debPath, "--deb");
  } catch (err) {
    return fail(err);
  }

  const resolvedDeb = path.resolve(debPath);
  const st = lstatSafe(resolvedDeb);
  if (!st) {
    return fail(makeError("DEB_MISSING", EXIT_CODES.DEB_ARCHIVE_ERROR, `Debian package not found: ${debPath}`));
  }
  if (st.isSymbolicLink()) {
    return fail(makeError("DEB_SYMLINK", EXIT_CODES.DEB_ARCHIVE_ERROR, `Refusing symbolic link .deb archive: ${debPath}`));
  }
  if (!st.isFile()) {
    return fail(makeError("DEB_NOT_REGULAR_FILE", EXIT_CODES.DEB_ARCHIVE_ERROR, `.deb path is not a regular file: ${debPath}`));
  }
  if (st.size < DEB_AR_MAGIC.length) {
    return fail(makeError("DEB_EMPTY", EXIT_CODES.DEB_ARCHIVE_ERROR, `.deb archive is too small (${st.size} bytes): ${debPath}`));
  }

  const header = readFileSync(resolvedDeb).subarray(0, DEB_AR_MAGIC.length);
  if (!header.equals(DEB_AR_MAGIC)) {
    return fail(
      makeError(
        "DEB_INVALID_MAGIC",
        EXIT_CODES.DEB_ARCHIVE_ERROR,
        `Invalid .deb archive magic header (expected '!<arch>\\n'): ${debPath}`,
      ),
    );
  }

  const archiveMeta = {
    path: debPath,
    bytes: st.size,
    sha256: sha256File(resolvedDeb),
  };

  const tmpBase = mkdtempSync(path.join(os.tmpdir(), "mds-verify-deb-"));
  const extractRoot = path.join(tmpBase, "root");
  const controlDir = path.join(extractRoot, "DEBIAN");
  mkdirSync(extractRoot, { recursive: true });
  chmodSync(extractRoot, 0o755);

  const env = { ...process.env, LC_ALL: "C", LANG: "C" };
  try {
    const extractPayload = spawnSync(dpkgDebBin, ["-x", resolvedDeb, extractRoot], {
      encoding: "utf8",
      env,
    });
    if (extractPayload.error) {
      return fail(
        makeError("DPKG_DEB_FAILED", EXIT_CODES.DEB_ARCHIVE_ERROR, `${dpkgDebBin}: ${extractPayload.error.message}`),
        archiveMeta,
      );
    }
    if (extractPayload.status !== 0) {
      const detail = (extractPayload.stderr || extractPayload.stdout || "").trim();
      return fail(
        makeError(
          "DPKG_DEB_EXTRACT_FAILED",
          EXIT_CODES.DEB_ARCHIVE_ERROR,
          `${dpkgDebBin} -x exited with code ${extractPayload.status}: ${detail}`,
        ),
        archiveMeta,
      );
    }

    const extractControl = spawnSync(dpkgDebBin, ["-e", resolvedDeb, controlDir], {
      encoding: "utf8",
      env,
    });
    if (extractControl.error) {
      return fail(
        makeError("DPKG_DEB_FAILED", EXIT_CODES.DEB_ARCHIVE_ERROR, `${dpkgDebBin}: ${extractControl.error.message}`),
        archiveMeta,
      );
    }
    if (extractControl.status !== 0) {
      const detail = (extractControl.stderr || extractControl.stdout || "").trim();
      return fail(
        makeError(
          "DPKG_DEB_CONTROL_EXTRACT_FAILED",
          EXIT_CODES.DEB_ARCHIVE_ERROR,
          `${dpkgDebBin} -e exited with code ${extractControl.status}: ${detail}`,
        ),
        archiveMeta,
      );
    }

    const report = verifyLinuxDebRoot({
      ...rest,
      rootDir: extractRoot,
    });
    return {
      ...report,
      mode: "deb",
      deb: archiveMeta,
      rootDir: null,
    };
  } finally {
    rmSync(tmpBase, { recursive: true, force: true });
  }
}

export function parseCliArgs(argv) {
  const opts = {
    debPath: null,
    rootDir: null,
    baseConfigPath: null,
    linuxConfigPath: null,
    expectedArch: null,
    dpkgDebBin: null,
    readelfBin: null,
    lddBin: null,
    readelfOutputFile: null,
    lddOutputFile: null,
    desktopFileValidateBin: null,
    noDesktopFileValidate: false,
    allowLdLibraryPath: false,
    json: false,
    help: false,
  };

  const valueFlags = new Map([
    ["--deb", "debPath"],
    ["--root", "rootDir"],
    ["--base-config", "baseConfigPath"],
    ["--config", "linuxConfigPath"],
    ["--linux-config", "linuxConfigPath"],
    ["--arch", "expectedArch"],
    ["--dpkg-deb", "dpkgDebBin"],
    ["--readelf", "readelfBin"],
    ["--ldd", "lddBin"],
    ["--readelf-output", "readelfOutputFile"],
    ["--ldd-output", "lddOutputFile"],
    ["--desktop-file-validate", "desktopFileValidateBin"],
  ]);

  for (let i = 0; i < argv.length; i += 1) {
    const raw = argv[i];
    if (raw === "-h" || raw === "--help") {
      opts.help = true;
      continue;
    }
    if (raw === "--allow-ld-library-path") {
      opts.allowLdLibraryPath = true;
      continue;
    }
    if (raw === "--no-desktop-file-validate") {
      opts.noDesktopFileValidate = true;
      continue;
    }
    if (raw === "--json") {
      opts.json = true;
      continue;
    }

    let flag = raw;
    let inlineValue = null;
    const eqIdx = raw.indexOf("=");
    if (eqIdx !== -1) {
      flag = raw.slice(0, eqIdx);
      inlineValue = raw.slice(eqIdx + 1);
    }

    const field = valueFlags.get(flag);
    if (!field) {
      throw makeError("UNKNOWN_FLAG", EXIT_CODES.CLI_ERROR, `Unknown argument: ${raw}`);
    }

    let value = inlineValue;
    if (value === null) {
      if (i + 1 >= argv.length) {
        throw makeError("MISSING_FLAG_VALUE", EXIT_CODES.CLI_ERROR, `Flag ${flag} requires a value`);
      }
      value = argv[i + 1];
      i += 1;
    }
    if (typeof value !== "string" || value.trim() === "") {
      throw makeError("EMPTY_FLAG_VALUE", EXIT_CODES.CLI_ERROR, `Flag ${flag} requires a non-empty value`);
    }
    opts[field] = value;
  }

  return opts;
}

const USAGE_TEXT = `Usage:
  node app/scripts/verify-linux-deb.mjs (--deb <file> | --root <dir>) [options]

Options:
  --deb <file>                    Extract & audit a built .deb package via dpkg-deb -x / -e
  --root <dir>                    Audit a staged FHS package root (<root>/DEBIAN + <root>/usr)
  --base-config <file>            Override app/src-tauri/tauri.conf.json path
  --config <file>                 Override app/src-tauri/tauri.linux.conf.json path (--linux-config alias)
  --arch <amd64|arm64>            Assert DEBIAN/control Architecture matches this value
  --dpkg-deb <bin>                Override dpkg-deb executable (or env MDS_DPKG_DEB_BIN)
  --readelf <bin>                 Override readelf executable (or env MDS_READELF_BIN)
  --ldd <bin>                     Override ldd executable (or env MDS_LDD_BIN)
  --readelf-output <file>         Read captured readelf -d text instead of invoking readelf
  --ldd-output <file>             Read captured ldd text instead of invoking ldd
  --desktop-file-validate <bin>   Explicit desktop-file-validate binary to run on .desktop
  --no-desktop-file-validate      Skip optional external desktop-file-validate invocation
  --allow-ld-library-path         Do not strip LD_LIBRARY_PATH when invoking ldd
  --json                          Emit machine-readable JSON output
  -h, --help                      Show this help text

Exit codes:
  0      All package, metadata, icon, FHS, and delegated ELF/FFI checks passed
  2      CLI argument / usage error
  10-17  Delegated verify-linux-bundle.mjs & privacy/path leak codes (14 = developer path/email leak)
  20     .deb archive invalid or dpkg-deb extraction failed
  21     DEBIAN/control missing, malformed, or misaligned with tauri config
  22     DEBIAN/control Depends missing or drifted from tauri.linux.conf.json / baseline
  24     Freedesktop .desktop entry missing, invalid, or misaligned
  25     Hicolor PNG icon missing, invalid PNG magic/IHDR/IEND, or dimension mismatch
  26     FHS layout invalid, non-executable binary, or forbidden symlink
`;

export function runCli(
  argv,
  io = { stdout: (s) => process.stdout.write(s), stderr: (s) => process.stderr.write(s) },
) {
  let opts;
  try {
    opts = parseCliArgs(argv);
  } catch (err) {
    const errorObj = err?.exitCode
      ? err
      : makeError("CLI_ERROR", EXIT_CODES.CLI_ERROR, err instanceof Error ? err.message : String(err));
    if (argv.includes("--json")) {
      io.stdout(
        `${JSON.stringify({ schemaVersion: VERIFY_DEB_SCHEMA_VERSION, ok: false, exitCode: EXIT_CODES.CLI_ERROR, errors: [errorObj] }, null, 2)}\n`,
      );
    } else {
      io.stderr(`verify-linux-deb: ${errorObj.message}\n`);
    }
    return EXIT_CODES.CLI_ERROR;
  }

  if (opts.help) {
    io.stdout(USAGE_TEXT);
    return EXIT_CODES.OK;
  }

  if ((!opts.debPath && !opts.rootDir) || (opts.debPath && opts.rootDir)) {
    const msg = opts.debPath && opts.rootDir
      ? "Specify exactly one of --deb <file> or --root <dir>, not both"
      : "Either --deb <file> or --root <dir> is required";
    const errorObj = makeError("INVALID_TARGET_MODE", EXIT_CODES.CLI_ERROR, msg);
    if (opts.json) {
      io.stdout(
        `${JSON.stringify({ schemaVersion: VERIFY_DEB_SCHEMA_VERSION, ok: false, exitCode: EXIT_CODES.CLI_ERROR, errors: [errorObj] }, null, 2)}\n`,
      );
    } else {
      io.stderr(`verify-linux-deb: ${errorObj.message}\n`);
    }
    return EXIT_CODES.CLI_ERROR;
  }

  let readelfOutput = null;
  let lddOutput = null;
  try {
    if (opts.readelfOutputFile) {
      readelfOutput = readFileSync(path.resolve(opts.readelfOutputFile), "utf8");
    }
    if (opts.lddOutputFile) {
      lddOutput = readFileSync(path.resolve(opts.lddOutputFile), "utf8");
    }
  } catch (err) {
    const errorObj = makeError(
      "FIXTURE_READ_FAILED",
      EXIT_CODES.AUDIT_TOOL_ERROR,
      `Failed to read captured audit output: ${err instanceof Error ? err.message : String(err)}`,
    );
    if (opts.json) {
      io.stdout(
        `${JSON.stringify({ schemaVersion: VERIFY_DEB_SCHEMA_VERSION, ok: false, exitCode: EXIT_CODES.AUDIT_TOOL_ERROR, errors: [errorObj] }, null, 2)}\n`,
      );
    } else {
      io.stderr(`verify-linux-deb: ${errorObj.message}\n`);
    }
    return EXIT_CODES.AUDIT_TOOL_ERROR;
  }

  const sharedOptions = {
    baseConfigPath: opts.baseConfigPath,
    linuxConfigPath: opts.linuxConfigPath,
    expectedArch: opts.expectedArch,
    readelfBin: opts.readelfBin ?? (process.env.MDS_READELF_BIN || "readelf"),
    lddBin: opts.lddBin ?? (process.env.MDS_LDD_BIN || "ldd"),
    readelfOutput,
    lddOutput,
    desktopFileValidateBin: opts.desktopFileValidateBin,
    runDesktopFileValidate: opts.noDesktopFileValidate
      ? false
      : process.platform === "linux" || Boolean(opts.desktopFileValidateBin),
    allowLdLibraryPath: opts.allowLdLibraryPath,
  };

  const result = opts.debPath
    ? verifyLinuxDebArchive({
        debPath: opts.debPath,
        dpkgDebBin: opts.dpkgDebBin ?? (process.env.MDS_DPKG_DEB_BIN || "dpkg-deb"),
        ...sharedOptions,
      })
    : verifyLinuxDebRoot({
        rootDir: opts.rootDir,
        ...sharedOptions,
      });

  if (opts.json) {
    io.stdout(`${JSON.stringify(result, null, 2)}\n`);
  } else if (result.ok) {
    const targetLabel = opts.debPath ?? opts.rootDir;
    io.stdout(`[verify-linux-deb] PASS (${result.mode}): ${targetLabel}\n`);
    if (result.control) {
      io.stdout(
        `  - control: ${result.control.package} ${result.control.version} (${result.control.architecture}), Installed-Size=${result.control.installedSizeKb} KiB\n`,
      );
      io.stdout(`  - depends: ${result.control.dependsClauses.join(", ")}\n`);
    }
    if (result.desktop) {
      io.stdout(`  - desktop: ${result.desktop.path} (Exec=${result.desktop.exec}, Icon=${result.desktop.icon})\n`);
    }
    io.stdout(`  - icons: ${result.icons.map((i) => `${i.size}x${i.size}`).join(", ")} PNG verified\n`);
    if (result.bundle) {
      const libs = Array.isArray(result.bundle.libraries) ? result.bundle.libraries.length : 0;
      io.stdout(`  - delegated verify-linux-bundle: PASS (${libs} bundled .so audited, 0 missing deps, 0 leaked paths)\n`);
    }
  } else {
    io.stderr(`[verify-linux-deb] FAIL (exit ${result.exitCode}):\n`);
    for (const err of result.errors) {
      io.stderr(`  - [${err.code}] ${err.message}\n`);
    }
  }

  return result.exitCode;
}

const isDirectExecution = (() => {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(process.argv[1]) === realpathSync(__filename);
  } catch {
    return path.resolve(process.argv[1]) === __filename;
  }
})();

if (isDirectExecution) {
  process.exitCode = runCli(process.argv.slice(2));
}

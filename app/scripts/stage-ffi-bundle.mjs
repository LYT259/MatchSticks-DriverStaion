#!/usr/bin/env node
// Cross-platform FFI bundle staging & verification tool for Tauri Linux/Windows packaging.
//
// Dynamically reads required FFI & runtime filenames from:
//   - app/src-tauri/tauri.linux.conf.json  (bundle.linux.deb.files & bundle.linux.appimage.files)
//   - app/src-tauri/tauri.windows.conf.json (bundle.resources)
//
// Fail-closed on missing files, symlink sources/targets, empty files, path traversal,
// config drift, or SHA-256 / size mismatch against the generated bundle manifest.
// Uses Node.js built-in modules only (zero third-party dependencies).

import { createHash, randomBytes } from "node:crypto";
import {
  copyFileSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
export const APP_DIR = path.resolve(__dirname, "..");
export const SRC_TAURI_DIR = path.join(APP_DIR, "src-tauri");
export const REPO_ROOT = path.resolve(APP_DIR, "..");

export const MANIFEST_SCHEMA_VERSION = 1;
const SUPPORTED_PLATFORMS = new Set(["linux", "windows"]);
const SAFE_FILENAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
const WINDOWS_DRIVE_RE = /^[A-Za-z]:[\\/]/;

function makeError(code, message, file = null) {
  return file ? { code, file, message } : { code, message };
}

function assertNoNullByte(value, label) {
  if (typeof value !== "string" || value.includes("\0")) {
    throw makeError("INVALID_PATH", `${label} contains an invalid path or NUL byte`);
  }
}

function validateSafeFilename(name, label) {
  assertNoNullByte(name, label);
  if (
    name.length === 0 ||
    name === "." ||
    name === ".." ||
    name.includes("/") ||
    name.includes("\\") ||
    WINDOWS_DRIVE_RE.test(name) ||
    !SAFE_FILENAME_RE.test(name)
  ) {
    throw makeError("PATH_TRAVERSAL", `${label} is not a safe flat filename: ${name}`, name);
  }
}

function validateConfigSourcePath(rawSource, configDir, allowedRoot, label) {
  assertNoNullByte(rawSource, label);
  const trimmed = rawSource.trim();
  if (trimmed.length === 0 || trimmed !== rawSource) {
    throw makeError("INVALID_CONFIG", `${label} must be a non-empty trimmed path`);
  }
  if (path.isAbsolute(rawSource) || WINDOWS_DRIVE_RE.test(rawSource) || rawSource.startsWith("\\\\")) {
    throw makeError("PATH_TRAVERSAL", `${label} must be a relative path, got: ${rawSource}`);
  }
  const normalizedPosix = rawSource.replace(/\\/g, "/");
  const segments = normalizedPosix.split("/");
  const basename = segments[segments.length - 1];
  validateSafeFilename(basename, `${label} basename`);

  const resolved = path.resolve(configDir, ...segments);
  const relToRoot = path.relative(allowedRoot, resolved);
  if (
    relToRoot === "" ||
    relToRoot === ".." ||
    relToRoot.startsWith(`..${path.sep}`) ||
    path.isAbsolute(relToRoot)
  ) {
    throw makeError(
      "PATH_TRAVERSAL",
      `${label} escapes repository root: ${rawSource}`,
      basename,
    );
  }
  return { basename, resolved, configSource: normalizedPosix };
}

function validateLinuxInstalledPath(rawDest, label) {
  assertNoNullByte(rawDest, label);
  if (!rawDest.startsWith("/") || rawDest.includes("\\")) {
    throw makeError("PATH_TRAVERSAL", `${label} must be a POSIX absolute install path: ${rawDest}`);
  }
  const parts = rawDest.split("/");
  if (parts.some((seg) => seg === "..")) {
    throw makeError("PATH_TRAVERSAL", `${label} must not contain '..': ${rawDest}`);
  }
  const basename = parts[parts.length - 1];
  validateSafeFilename(basename, `${label} basename`);
  return basename;
}

function isPrimaryFfiFilename(platform, filename) {
  const lower = filename.toLowerCase();
  if (platform === "windows") {
    return lower === "dscoreffi.dll";
  }
  return lower === "libdscoreffi.so" || lower.startsWith("libdscoreffi.so.");
}

function sha256File(filePath) {
  const data = readFileSync(filePath);
  return createHash("sha256").update(data).digest("hex");
}

function lstatSafe(targetPath) {
  try {
    return lstatSync(targetPath);
  } catch (err) {
    if (err && (err.code === "ENOENT" || err.code === "ENOTDIR")) return null;
    throw err;
  }
}

function ensureRealDirectoryExists(dirPath, label) {
  assertNoNullByte(dirPath, label);
  const st = lstatSafe(dirPath);
  if (!st) {
    throw makeError("MISSING_DIR", `${label} does not exist: ${dirPath}`);
  }
  if (st.isSymbolicLink()) {
    throw makeError("SYMLINK_DIR", `${label} must not be a symbolic link: ${dirPath}`);
  }
  if (!st.isDirectory()) {
    throw makeError("NOT_A_DIRECTORY", `${label} is not a directory: ${dirPath}`);
  }
}

function ensureNoSymlinkBelowRoot(targetDir) {
  // Walk upward until we hit the deepest existing path; ensure the deepest existing path
  // itself is not a symlink or non-directory when creating nested output directories.
  const abs = path.resolve(targetDir);
  let cur = abs;
  const missingParts = [];
  while (true) {
    const st = lstatSafe(cur);
    if (st) {
      if (st.isSymbolicLink()) {
        throw makeError("SYMLINK_DIR", `Output directory path is a symbolic link: ${cur}`);
      }
      if (!st.isDirectory()) {
        throw makeError("NOT_A_DIRECTORY", `Output path component is not a directory: ${cur}`);
      }
      break;
    }
    const parent = path.dirname(cur);
    if (parent === cur) break;
    missingParts.push(path.basename(cur));
    cur = parent;
  }
  if (missingParts.length > 0) {
    mkdirSync(abs, { recursive: true });
  }
}

function validateRegularNonEmptyFile(filePath, filename, roleLabel) {
  const st = lstatSafe(filePath);
  if (!st) {
    throw makeError("MISSING_FILE", `Missing ${roleLabel} file: ${filename}`, filename);
  }
  if (st.isSymbolicLink()) {
    throw makeError("SYMLINK_FILE", `Refusing symbolic link for ${roleLabel} file: ${filename}`, filename);
  }
  if (!st.isFile()) {
    throw makeError("NOT_REGULAR_FILE", `Expected regular file for ${roleLabel}: ${filename}`, filename);
  }
  if (st.size <= 0) {
    throw makeError("EMPTY_FILE", `Refusing empty (0-byte) ${roleLabel} file: ${filename}`, filename);
  }
  return st;
}

function isSameFileStat(a, b, srcPath, dstPath) {
  if (!a || !b) return false;
  if (typeof a.ino === "number" && typeof b.ino === "number" && a.ino > 0 && b.ino > 0) {
    return a.dev === b.dev && a.ino === b.ino;
  }
  try {
    return realpathSync(srcPath) === realpathSync(dstPath);
  } catch {
    return path.resolve(srcPath) === path.resolve(dstPath);
  }
}

function copyFileAtomically(srcPath, dstPath, filename) {
  const existingDst = lstatSafe(dstPath);
  if (existingDst) {
    if (existingDst.isSymbolicLink()) {
      throw makeError("SYMLINK_TARGET", `Refusing to overwrite symbolic link destination: ${filename}`, filename);
    }
    if (!existingDst.isFile()) {
      throw makeError("NOT_REGULAR_FILE", `Destination exists and is not a regular file: ${filename}`, filename);
    }
  }
  const srcStat = lstatSync(srcPath);
  if (existingDst && isSameFileStat(srcStat, existingDst, srcPath, dstPath)) {
    return "inPlace";
  }

  const tmpPath = `${dstPath}.stage-${process.pid}-${randomBytes(6).toString("hex")}.tmp`;
  try {
    copyFileSync(srcPath, tmpPath);
    renameSync(tmpPath, dstPath);
  } catch (err) {
    try {
      if (lstatSafe(tmpPath)) unlinkSync(tmpPath);
    } catch {
      /* ignore cleanup errors */
    }
    throw makeError("COPY_FAILED", `Failed to stage ${filename}: ${err instanceof Error ? err.message : String(err)}`, filename);
  }
  return "copied";
}

function writeJsonAtomically(dstPath, payload, label) {
  const existing = lstatSafe(dstPath);
  if (existing) {
    if (existing.isSymbolicLink()) {
      throw makeError("SYMLINK_TARGET", `Refusing to overwrite symbolic link ${label}: ${path.basename(dstPath)}`);
    }
    if (!existing.isFile()) {
      throw makeError("NOT_REGULAR_FILE", `Destination ${label} is not a regular file: ${path.basename(dstPath)}`);
    }
  }
  const tmpPath = `${dstPath}.stage-${process.pid}-${randomBytes(6).toString("hex")}.tmp`;
  try {
    writeFileSync(tmpPath, `${JSON.stringify(payload, null, 2)}\n`, "utf8");
    renameSync(tmpPath, dstPath);
  } catch (err) {
    try {
      if (lstatSafe(tmpPath)) unlinkSync(tmpPath);
    } catch {
      /* ignore cleanup errors */
    }
    throw makeError("MANIFEST_WRITE_FAILED", `Failed to write ${label}: ${err instanceof Error ? err.message : String(err)}`);
  }
}

function computeCommonParentDir(paths) {
  if (paths.length === 0) return null;
  let common = path.dirname(paths[0]);
  for (let i = 1; i < paths.length; i += 1) {
    const dir = path.dirname(paths[i]);
    while (dir !== common && !dir.startsWith(`${common}${path.sep}`)) {
      const parent = path.dirname(common);
      if (parent === common) break;
      common = parent;
    }
  }
  return common;
}

/**
 * Dynamically reads the required FFI / runtime file specification from
 * `app/src-tauri/tauri.<platform>.conf.json` (or a custom `--config` fixture).
 */
export function loadRequiredBundleSpec(platform, options = {}) {
  if (!SUPPORTED_PLATFORMS.has(platform)) {
    throw makeError("INVALID_PLATFORM", `Unsupported platform '${platform}'. Expected 'linux' or 'windows'.`);
  }

  const configPath = options.configPath
    ? path.resolve(options.configPath)
    : path.join(SRC_TAURI_DIR, `tauri.${platform}.conf.json`);
  assertNoNullByte(configPath, "configPath");

  const configStat = lstatSafe(configPath);
  if (!configStat) {
    throw makeError("MISSING_CONFIG", `Tauri platform config not found: ${configPath}`);
  }
  if (configStat.isSymbolicLink()) {
    throw makeError("SYMLINK_CONFIG", `Refusing symbolic link config file: ${configPath}`);
  }
  if (!configStat.isFile()) {
    throw makeError("INVALID_CONFIG", `Tauri platform config is not a regular file: ${configPath}`);
  }

  let parsed;
  try {
    parsed = JSON.parse(readFileSync(configPath, "utf8"));
  } catch (err) {
    throw makeError("INVALID_CONFIG", `Failed to parse JSON config ${configPath}: ${err instanceof Error ? err.message : String(err)}`);
  }

  const configDir = path.dirname(configPath);
  const allowedRoot = options.repoRoot
    ? path.resolve(options.repoRoot)
    : options.configPath
      ? path.resolve(configDir, "..", "..")
      : REPO_ROOT;

  const entries = [];

  if (platform === "windows") {
    const resources = parsed?.bundle?.resources;
    if (!resources || typeof resources !== "object" || Array.isArray(resources)) {
      throw makeError("INVALID_CONFIG", "Windows Tauri config is missing bundle.resources map");
    }
    const pairs = Object.entries(resources);
    if (pairs.length === 0) {
      throw makeError("INVALID_CONFIG", "Windows Tauri config bundle.resources must not be empty");
    }
    const seenFilenames = new Set();
    let hasPrimaryFfi = false;

    for (const [rawSrc, rawTarget] of pairs) {
      if (typeof rawTarget !== "string") {
        throw makeError("INVALID_CONFIG", `Windows bundle.resources target must be a string for ${rawSrc}`);
      }
      validateSafeFilename(rawTarget, "Windows bundle.resources target");
      const srcInfo = validateConfigSourcePath(rawSrc, configDir, allowedRoot, "Windows bundle.resources source");
      if (srcInfo.basename !== rawTarget) {
        throw makeError(
          "CONFIG_MISMATCH",
          `Windows bundle.resources source basename (${srcInfo.basename}) does not match target (${rawTarget})`,
          rawTarget,
        );
      }
      if (seenFilenames.has(srcInfo.basename.toLowerCase())) {
        throw makeError("DUPLICATE_ENTRY", `Duplicate Windows resource entry: ${srcInfo.basename}`, srcInfo.basename);
      }
      seenFilenames.add(srcInfo.basename.toLowerCase());

      const isFfi = isPrimaryFfiFilename("windows", srcInfo.basename);
      if (isFfi) hasPrimaryFfi = true;
      entries.push({
        filename: srcInfo.basename,
        role: isFfi ? "ffi" : "crt",
        configSource: srcInfo.configSource,
        defaultTargetPath: srcInfo.resolved,
        bundleTarget: rawTarget,
      });
    }
    if (!hasPrimaryFfi) {
      throw makeError("INVALID_CONFIG", "Windows bundle.resources must include DSCoreFFI.dll");
    }
  } else {
    const debFiles = parsed?.bundle?.linux?.deb?.files;
    const appImageFiles = parsed?.bundle?.linux?.appimage?.files;
    if (!debFiles || typeof debFiles !== "object" || Array.isArray(debFiles)) {
      throw makeError("INVALID_CONFIG", "Linux Tauri config is missing bundle.linux.deb.files map");
    }
    if (!appImageFiles || typeof appImageFiles !== "object" || Array.isArray(appImageFiles)) {
      throw makeError("INVALID_CONFIG", "Linux Tauri config is missing bundle.linux.appimage.files map");
    }
    const debPairs = Object.entries(debFiles);
    const appImagePairs = Object.entries(appImageFiles);
    if (debPairs.length === 0 || appImagePairs.length === 0) {
      throw makeError("INVALID_CONFIG", "Linux deb.files and appimage.files must not be empty");
    }

    const parseLinuxMap = (pairs, sectionLabel) => {
      const map = new Map();
      for (const [installedDest, rawSrc] of pairs) {
        if (typeof rawSrc !== "string") {
          throw makeError("INVALID_CONFIG", `${sectionLabel} source must be a string for ${installedDest}`);
        }
        const destBasename = validateLinuxInstalledPath(installedDest, `${sectionLabel} destination`);
        const srcInfo = validateConfigSourcePath(rawSrc, configDir, allowedRoot, `${sectionLabel} source`);
        if (srcInfo.basename !== destBasename) {
          throw makeError(
            "CONFIG_MISMATCH",
            `${sectionLabel} destination basename (${destBasename}) does not match source (${srcInfo.basename})`,
            srcInfo.basename,
          );
        }
        map.set(installedDest, srcInfo);
      }
      return map;
    };

    const debMap = parseLinuxMap(debPairs, "bundle.linux.deb.files");
    const appImageMap = parseLinuxMap(appImagePairs, "bundle.linux.appimage.files");

    if (debMap.size !== appImageMap.size) {
      throw makeError("CONFIG_MISMATCH", "Linux deb.files and appimage.files have different entry counts");
    }
    for (const [dest, debSrc] of debMap.entries()) {
      const aiSrc = appImageMap.get(dest);
      if (!aiSrc || aiSrc.configSource !== debSrc.configSource) {
        throw makeError(
          "CONFIG_MISMATCH",
          `Linux deb.files and appimage.files diverge for ${dest}`,
          debSrc.basename,
        );
      }
    }

    const seenFilenames = new Set();
    let hasPrimaryFfi = false;
    for (const [installedDest, srcInfo] of debMap.entries()) {
      if (seenFilenames.has(srcInfo.basename)) {
        throw makeError("DUPLICATE_ENTRY", `Duplicate Linux bundle file: ${srcInfo.basename}`, srcInfo.basename);
      }
      seenFilenames.add(srcInfo.basename);
      if (isPrimaryFfiFilename("linux", srcInfo.basename)) hasPrimaryFfi = true;
      entries.push({
        filename: srcInfo.basename,
        role: "ffi",
        configSource: srcInfo.configSource,
        defaultTargetPath: srcInfo.resolved,
        bundleTarget: installedDest,
      });
    }
    if (!hasPrimaryFfi) {
      throw makeError("INVALID_CONFIG", "Linux bundle files must include libDSCoreFFI.so");
    }
  }

  entries.sort((a, b) => (a.filename < b.filename ? -1 : a.filename > b.filename ? 1 : 0));
  const defaultOutDir = computeCommonParentDir(entries.map((e) => e.defaultTargetPath));
  const configRel = path.relative(allowedRoot, configPath).replace(/\\/g, "/");

  return {
    platform,
    configPath,
    configFile: !configRel.startsWith("..") && !path.isAbsolute(configRel)
      ? configRel
      : path.basename(configPath),
    defaultOutDir,
    entries,
  };
}

function resolveTargetPaths(spec, outDirOpt, manifestOpt) {
  const customOutDir = outDirOpt ? path.resolve(outDirOpt) : null;
  if (customOutDir) assertNoNullByte(customOutDir, "--out-dir");
  const effectiveOutDir = customOutDir ?? spec.defaultOutDir;
  const manifestPath = manifestOpt
    ? path.resolve(manifestOpt)
    : path.join(effectiveOutDir, `ffi-bundle-manifest.${spec.platform}.json`);
  assertNoNullByte(manifestPath, "--manifest");

  const resolvedEntries = spec.entries.map((entry) => {
    const targetPath = customOutDir
      ? path.resolve(customOutDir, entry.filename)
      : entry.defaultTargetPath;
    if (customOutDir) {
      const rel = path.relative(customOutDir, targetPath);
      if (rel !== entry.filename) {
        throw makeError("PATH_TRAVERSAL", `Target path escapes --out-dir: ${entry.filename}`, entry.filename);
      }
    }
    return { ...entry, targetPath };
  });

  return { effectiveOutDir, manifestPath, resolvedEntries };
}

/**
 * Stages required FFI (and Windows VC++ CRT) binaries into the exact paths expected by
 * `tauri.<platform>.conf.json` (or `--out-dir`), and writes a deterministic SHA-256 manifest.
 */
export function stageFfiBundle(options) {
  const { platform, ffiDir, crtDir = null, outDir = null, configPath = null, manifestPath: manifestOpt = null, repoRoot = null } = options;
  const errors = [];

  if (!SUPPORTED_PLATFORMS.has(platform)) {
    return {
      ok: false,
      mode: "stage",
      platform: platform ?? null,
      errors: [makeError("INVALID_PLATFORM", `Unsupported platform '${platform}'. Expected 'linux' or 'windows'.`)],
      files: [],
    };
  }
  if (!ffiDir || typeof ffiDir !== "string" || ffiDir.trim() === "") {
    return {
      ok: false,
      mode: "stage",
      platform,
      errors: [makeError("MISSING_ARG", "--ffi-dir is required when staging files")],
      files: [],
    };
  }
  if (platform === "linux" && crtDir) {
    return {
      ok: false,
      mode: "stage",
      platform,
      errors: [makeError("INVALID_ARG", "--crt-dir is only valid with --platform windows")],
      files: [],
    };
  }

  let spec;
  try {
    spec = loadRequiredBundleSpec(platform, { configPath, repoRoot });
  } catch (err) {
    return { ok: false, mode: "stage", platform, errors: [normalizeThrownError(err)], files: [] };
  }

  const ffiDirAbs = path.resolve(ffiDir);
  const crtDirAbs = crtDir ? path.resolve(crtDir) : null;

  try {
    ensureRealDirectoryExists(ffiDirAbs, "--ffi-dir");
    if (crtDirAbs) ensureRealDirectoryExists(crtDirAbs, "--crt-dir");
  } catch (err) {
    return {
      ok: false,
      mode: "stage",
      platform,
      configFile: spec.configFile,
      errors: [normalizeThrownError(err)],
      files: [],
    };
  }

  let targets;
  try {
    targets = resolveTargetPaths(spec, outDir, manifestOpt);
  } catch (err) {
    return {
      ok: false,
      mode: "stage",
      platform,
      configFile: spec.configFile,
      errors: [normalizeThrownError(err)],
      files: [],
    };
  }

  // Phase 1 (fail-closed pre-validation): validate ALL sources AND existing destinations BEFORE copying any file.
  const validatedSources = [];
  for (const entry of targets.resolvedEntries) {
    const sourceBaseDir = entry.role === "crt" && crtDirAbs ? crtDirAbs : ffiDirAbs;
    const srcPath = path.resolve(sourceBaseDir, entry.filename);
    const relSrc = path.relative(sourceBaseDir, srcPath);
    if (relSrc !== entry.filename) {
      errors.push(makeError("PATH_TRAVERSAL", `Source path escapes source directory: ${entry.filename}`, entry.filename));
      continue;
    }
    try {
      const st = validateRegularNonEmptyFile(srcPath, entry.filename, entry.role === "crt" ? "VC++ CRT source" : "FFI source");
      const existingDst = lstatSafe(entry.targetPath);
      if (existingDst) {
        if (existingDst.isSymbolicLink()) {
          throw makeError("SYMLINK_TARGET", `Refusing to overwrite symbolic link destination: ${entry.filename}`, entry.filename);
        }
        if (!existingDst.isFile()) {
          throw makeError("NOT_REGULAR_FILE", `Destination exists and is not a regular file: ${entry.filename}`, entry.filename);
        }
      }
      validatedSources.push({ entry, srcPath, size: st.size });
    } catch (err) {
      errors.push(normalizeThrownError(err));
    }
  }
  const existingManifest = lstatSafe(targets.manifestPath);
  if (existingManifest) {
    if (existingManifest.isSymbolicLink()) {
      errors.push(makeError("SYMLINK_TARGET", `Refusing to overwrite symbolic link bundle manifest: ${path.basename(targets.manifestPath)}`));
    } else if (!existingManifest.isFile()) {
      errors.push(makeError("NOT_REGULAR_FILE", `Destination bundle manifest is not a regular file: ${path.basename(targets.manifestPath)}`));
    }
  }

  if (errors.length > 0) {
    return {
      ok: false,
      mode: "stage",
      platform,
      configFile: spec.configFile,
      outDir: targets.effectiveOutDir,
      manifestPath: targets.manifestPath,
      files: [],
      errors,
    };
  }

  // Phase 2: ensure output directories exist without following symlinks, then copy atomically.
  try {
    ensureNoSymlinkBelowRoot(targets.effectiveOutDir);
    ensureNoSymlinkBelowRoot(path.dirname(targets.manifestPath));
    for (const { entry } of validatedSources) {
      ensureNoSymlinkBelowRoot(path.dirname(entry.targetPath));
    }
  } catch (err) {
    return {
      ok: false,
      mode: "stage",
      platform,
      configFile: spec.configFile,
      outDir: targets.effectiveOutDir,
      manifestPath: targets.manifestPath,
      files: [],
      errors: [normalizeThrownError(err)],
    };
  }

  const stagedFiles = [];
  const manifestFiles = [];
  for (const { entry, srcPath } of validatedSources) {
    try {
      const action = copyFileAtomically(srcPath, entry.targetPath, entry.filename);
      const dstStat = validateRegularNonEmptyFile(entry.targetPath, entry.filename, "staged");
      const sha256 = sha256File(entry.targetPath);
      manifestFiles.push({
        filename: entry.filename,
        role: entry.role,
        configSource: entry.configSource,
        bundleTarget: entry.bundleTarget,
        size: dstStat.size,
        sha256,
      });
      stagedFiles.push({
        filename: entry.filename,
        role: entry.role,
        bundleTarget: entry.bundleTarget,
        size: dstStat.size,
        sha256,
        action,
      });
    } catch (err) {
      errors.push(normalizeThrownError(err));
    }
  }

  if (errors.length > 0) {
    return {
      ok: false,
      mode: "stage",
      platform,
      configFile: spec.configFile,
      outDir: targets.effectiveOutDir,
      manifestPath: targets.manifestPath,
      files: stagedFiles,
      errors,
    };
  }

  const manifest = {
    schemaVersion: MANIFEST_SCHEMA_VERSION,
    platform,
    configFile: spec.configFile,
    files: manifestFiles,
  };

  try {
    writeJsonAtomically(targets.manifestPath, manifest, "bundle manifest");
  } catch (err) {
    return {
      ok: false,
      mode: "stage",
      platform,
      configFile: spec.configFile,
      outDir: targets.effectiveOutDir,
      manifestPath: targets.manifestPath,
      files: stagedFiles,
      errors: [normalizeThrownError(err)],
    };
  }

  return {
    ok: true,
    mode: "stage",
    platform,
    configFile: spec.configFile,
    outDir: targets.effectiveOutDir,
    manifestPath: targets.manifestPath,
    files: stagedFiles,
    errors: [],
  };
}

/**
 * Verifies staged FFI (and Windows VC++ CRT) binaries:
 * - all required files from `tauri.<platform>.conf.json` exist
 * - every staged file is a non-empty regular file (not a symlink)
 * - manifest exists, is a regular non-symlink JSON file matching schema & platform
 * - manifest entry set matches required config files exactly (no missing/extra/traversal entries)
 * - every file's byte size and SHA-256 digest match the manifest
 */
export function checkFfiBundle(options) {
  const { platform, outDir = null, configPath = null, manifestPath: manifestOpt = null, repoRoot = null } = options;

  if (!SUPPORTED_PLATFORMS.has(platform)) {
    return {
      ok: false,
      mode: "check",
      platform: platform ?? null,
      files: [],
      errors: [makeError("INVALID_PLATFORM", `Unsupported platform '${platform}'. Expected 'linux' or 'windows'.`)],
    };
  }

  let spec;
  try {
    spec = loadRequiredBundleSpec(platform, { configPath, repoRoot });
  } catch (err) {
    return { ok: false, mode: "check", platform, files: [], errors: [normalizeThrownError(err)] };
  }

  let targets;
  try {
    targets = resolveTargetPaths(spec, outDir, manifestOpt);
  } catch (err) {
    return { ok: false, mode: "check", platform, configFile: spec.configFile, files: [], errors: [normalizeThrownError(err)] };
  }

  const errors = [];
  const verifiedFiles = [];

  try {
    ensureRealDirectoryExists(targets.effectiveOutDir, "staged output directory");
  } catch (err) {
    errors.push(normalizeThrownError(err));
  }

  // Validate manifest file itself (regular file, not symlink, valid JSON & schema).
  let manifest = null;
  try {
    validateRegularNonEmptyFile(targets.manifestPath, path.basename(targets.manifestPath), "manifest");
    manifest = JSON.parse(readFileSync(targets.manifestPath, "utf8"));
  } catch (err) {
    if (err && typeof err === "object" && "code" in err && "message" in err) {
      errors.push(err);
    } else {
      errors.push(makeError("INVALID_MANIFEST", `Failed to read/parse manifest: ${err instanceof Error ? err.message : String(err)}`));
    }
  }

  const manifestByFilename = new Map();
  if (manifest !== null) {
    if (typeof manifest !== "object" || Array.isArray(manifest)) {
      errors.push(makeError("INVALID_MANIFEST", "Manifest root must be a JSON object"));
    } else {
      if (manifest.schemaVersion !== MANIFEST_SCHEMA_VERSION) {
        errors.push(makeError("INVALID_MANIFEST", `Unsupported manifest schemaVersion: ${String(manifest.schemaVersion)}`));
      }
      if (manifest.platform !== platform) {
        errors.push(makeError("MANIFEST_PLATFORM_MISMATCH", `Manifest platform '${String(manifest.platform)}' does not match '${platform}'`));
      }
      if (!Array.isArray(manifest.files)) {
        errors.push(makeError("INVALID_MANIFEST", "Manifest 'files' must be an array"));
      } else {
        for (const item of manifest.files) {
          if (!item || typeof item !== "object") {
            errors.push(makeError("INVALID_MANIFEST", "Manifest contains a non-object file entry"));
            continue;
          }
          try {
            validateSafeFilename(item.filename, "manifest entry filename");
          } catch (err) {
            errors.push(normalizeThrownError(err));
            continue;
          }
          if (manifestByFilename.has(item.filename)) {
            errors.push(makeError("DUPLICATE_MANIFEST_ENTRY", `Duplicate manifest entry: ${item.filename}`, item.filename));
            continue;
          }
          if (typeof item.sha256 !== "string" || !SHA256_HEX_RE.test(item.sha256)) {
            errors.push(makeError("INVALID_MANIFEST_HASH", `Invalid SHA-256 hex in manifest for ${item.filename}`, item.filename));
          }
          if (!Number.isInteger(item.size) || item.size <= 0) {
            errors.push(makeError("INVALID_MANIFEST_SIZE", `Invalid file size in manifest for ${item.filename}`, item.filename));
          }
          manifestByFilename.set(item.filename, item);
        }
      }
    }
  }

  const requiredNames = new Set(targets.resolvedEntries.map((e) => e.filename));
  for (const name of manifestByFilename.keys()) {
    if (!requiredNames.has(name)) {
      errors.push(makeError("UNEXPECTED_MANIFEST_ENTRY", `Manifest contains unexpected file not in Tauri config: ${name}`, name));
    }
  }

  for (const entry of targets.resolvedEntries) {
    const manifestEntry = manifestByFilename.get(entry.filename);
    if (!manifestEntry) {
      errors.push(makeError("MISSING_MANIFEST_ENTRY", `Manifest is missing required file: ${entry.filename}`, entry.filename));
    }
    let st;
    try {
      st = validateRegularNonEmptyFile(entry.targetPath, entry.filename, "staged");
    } catch (err) {
      errors.push(normalizeThrownError(err));
      continue;
    }

    const actualSha256 = sha256File(entry.targetPath);
    if (manifestEntry) {
      if (st.size !== manifestEntry.size) {
        errors.push(
          makeError(
            "SIZE_MISMATCH",
            `Staged file size mismatch for ${entry.filename}: expected ${manifestEntry.size}, got ${st.size}`,
            entry.filename,
          ),
        );
      }
      if (actualSha256 !== manifestEntry.sha256) {
        errors.push(
          makeError(
            "SHA256_MISMATCH",
            `SHA-256 mismatch for ${entry.filename}: expected ${manifestEntry.sha256}, got ${actualSha256}`,
            entry.filename,
          ),
        );
      }
    }

    verifiedFiles.push({
      filename: entry.filename,
      role: entry.role,
      bundleTarget: entry.bundleTarget,
      size: st.size,
      sha256: actualSha256,
      action: "verified",
    });
  }

  return {
    ok: errors.length === 0,
    mode: "check",
    platform,
    configFile: spec.configFile,
    outDir: targets.effectiveOutDir,
    manifestPath: targets.manifestPath,
    files: verifiedFiles,
    errors,
  };
}

function normalizeThrownError(err) {
  if (err && typeof err === "object" && typeof err.code === "string" && typeof err.message === "string") {
    return err;
  }
  return makeError("UNEXPECTED_ERROR", err instanceof Error ? err.message : String(err));
}

export function parseCliArgs(argv) {
  const opts = {
    platform: null,
    ffiDir: null,
    crtDir: null,
    outDir: null,
    configPath: null,
    manifestPath: null,
    check: false,
    json: false,
    help: false,
  };

  const valueFlags = new Map([
    ["--platform", "platform"],
    ["--ffi-dir", "ffiDir"],
    ["--crt-dir", "crtDir"],
    ["--out-dir", "outDir"],
    ["--config", "configPath"],
    ["--manifest", "manifestPath"],
  ]);

  for (let i = 0; i < argv.length; i += 1) {
    const raw = argv[i];
    if (raw === "-h" || raw === "--help") {
      opts.help = true;
      continue;
    }
    if (raw === "--check") {
      opts.check = true;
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
      throw makeError("UNKNOWN_FLAG", `Unknown argument: ${raw}`);
    }

    let value = inlineValue;
    if (value === null) {
      if (i + 1 >= argv.length) {
        throw makeError("MISSING_FLAG_VALUE", `Flag ${flag} requires a value`);
      }
      value = argv[i + 1];
      i += 1;
    }
    if (typeof value !== "string" || value.trim() === "") {
      throw makeError("EMPTY_FLAG_VALUE", `Flag ${flag} requires a non-empty value`);
    }
    opts[field] = value;
  }

  return opts;
}

const USAGE_TEXT = `Usage:
  node app/scripts/stage-ffi-bundle.mjs --platform <linux|windows> --ffi-dir <dir> [--crt-dir <dir>] [--out-dir <dir>] [--manifest <file>] [--config <file>] [--json]
  node app/scripts/stage-ffi-bundle.mjs --check --platform <linux|windows> [--out-dir <dir>] [--manifest <file>] [--config <file>] [--json]

Options:
  --platform <linux|windows>  Target packaging platform (reads tauri.<platform>.conf.json)
  --ffi-dir <dir>             Directory containing built DSCoreFFI library (.so / .dll)
  --crt-dir <dir>             Directory containing Windows VC++ CRT redistributable DLLs
  --out-dir <dir>             Override output directory (defaults to paths in Tauri config)
  --manifest <file>           Override manifest JSON path
  --config <file>             Override Tauri platform overlay config path
  --check                     Verify staged files against Tauri config & manifest SHA-256
  --json                      Emit machine-readable JSON result
  -h, --help                  Show this help text
`;

export function runCli(argv, io = { stdout: (s) => process.stdout.write(s), stderr: (s) => process.stderr.write(s) }) {
  let opts;
  try {
    opts = parseCliArgs(argv);
  } catch (err) {
    const errorObj = normalizeThrownError(err);
    if (argv.includes("--json")) {
      io.stdout(`${JSON.stringify({ ok: false, mode: "cli", errors: [errorObj], files: [] }, null, 2)}\n`);
    } else {
      io.stderr(`stage-ffi-bundle: ${errorObj.message}\n`);
    }
    return 2;
  }

  if (opts.help) {
    io.stdout(USAGE_TEXT);
    return 0;
  }

  if (!opts.platform) {
    const errorObj = makeError("MISSING_ARG", "--platform <linux|windows> is required");
    if (opts.json) {
      io.stdout(`${JSON.stringify({ ok: false, mode: opts.check ? "check" : "stage", errors: [errorObj], files: [] }, null, 2)}\n`);
    } else {
      io.stderr(`stage-ffi-bundle: ${errorObj.message}\n`);
    }
    return 2;
  }

  const result = opts.check ? checkFfiBundle(opts) : stageFfiBundle(opts);

  if (opts.json) {
    io.stdout(`${JSON.stringify(result, null, 2)}\n`);
  } else if (result.ok) {
    const verb = result.mode === "check" ? "verified" : "staged";
    io.stdout(`[stage-ffi-bundle] ${verb} ${result.files.length} file(s) for ${result.platform}\n`);
    for (const f of result.files) {
      io.stdout(`  - ${f.filename} (${f.size} bytes, sha256:${f.sha256.slice(0, 12)}…, ${f.action})\n`);
    }
  } else {
    io.stderr(`[stage-ffi-bundle] ${result.mode} failed for ${result.platform ?? "unknown"}:\n`);
    for (const e of result.errors) {
      io.stderr(`  - [${e.code}] ${e.message}\n`);
    }
  }

  return result.ok ? 0 : 1;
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

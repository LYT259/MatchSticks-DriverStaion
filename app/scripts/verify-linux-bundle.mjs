#!/usr/bin/env node
// Cross-platform Linux Tauri bundle link, rpath, and staged FFI integrity verifier.
//
// Audits a Linux Tauri desktop assembly:
//   1. Staged FFI + Swift runtime `.so` & SHA-256 manifest verification via stage-ffi-bundle.mjs (`checkFfiBundle`),
//      plus rejecting unmanifested `.so` files in the staged bundle library directory.
//   2. Target ELF binary existence / regular-file / non-symlink / non-empty checks.
//   3. Dynamic section (`readelf -d`) audit on BOTH the Tauri binary AND every bundled `.so`
//      (`libDSCoreFFI.so` + every bundled Swift runtime `.so`):
//        - binary: `libDSCoreFFI.so` declared in DT_NEEDED; `$ORIGIN` and `$ORIGIN/../lib/matchsticks-driver-station` in RPATH/RUNPATH
//        - bundled `.so`s: `$ORIGIN` in RPATH/RUNPATH for `libDSCoreFFI.so` and any runtime `.so` with non-system DT_NEEDED deps;
//          every non-system DT_NEEDED dep present in the verified bundle manifest
//        - all ELF targets: zero empty rpath elements (`::`), zero non-`$ORIGIN` entries, zero leaked developer paths
//   4. Runtime resolution (`ldd`) audit (with LD_LIBRARY_PATH and LD_PRELOAD stripped by default)
//      on BOTH the Tauri binary AND every bundled `.so`:
//        - `libDSCoreFFI.so` and all bundled Swift runtime `.so`s resolved cleanly from the staged `$ORIGIN` directory
//        - zero missing shared library dependencies (`=> not found`)
//        - zero leaked absolute developer/build paths outside the staged bundle root
//
// Uses Node.js built-in modules only (zero third-party dependencies).
// Injectable/mockable `readelf` and `ldd` binaries (--readelf/--ldd or MDS_READELF_BIN/MDS_LDD_BIN)
// or captured fixture outputs (--readelf-output/--ldd-output) allow full offline testing on macOS & Linux.

import { spawnSync } from "node:child_process";
import { lstatSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { checkFfiBundle, isLinuxSystemBaseLib, loadRequiredBundleSpec } from "./stage-ffi-bundle.mjs";

const __filename = fileURLToPath(import.meta.url);

export const VERIFY_SCHEMA_VERSION = 1;

export const EXIT_CODES = Object.freeze({
  OK: 0,
  CLI_ERROR: 2,
  FFI_STAGING_FAILED: 10,
  SHA256_MISMATCH: 11,
  BINARY_INVALID: 12,
  RPATH_INVALID: 13,
  LEAKED_DEV_PATH: 14,
  FFI_LINK_MISSING: 15,
  MISSING_SO_DEP: 16,
  AUDIT_TOOL_ERROR: 17,
});

const ERROR_PRIORITY = Object.freeze([
  EXIT_CODES.SHA256_MISMATCH,
  EXIT_CODES.FFI_STAGING_FAILED,
  EXIT_CODES.BINARY_INVALID,
  EXIT_CODES.AUDIT_TOOL_ERROR,
  EXIT_CODES.LEAKED_DEV_PATH,
  EXIT_CODES.RPATH_INVALID,
  EXIT_CODES.FFI_LINK_MISSING,
  EXIT_CODES.MISSING_SO_DEP,
]);

const LEAKED_DEV_PATTERNS = [
  { reason: "Linux home directory path", re: /^\/home(?:\/|$)/ },
  { reason: "macOS user directory path", re: /^\/Users(?:\/|$)/ },
  { reason: "root home directory path", re: /^\/root(?:\/|$)/ },
  { reason: "Windows drive/user path", re: /^[A-Za-z]:[\\/]/ },
  { reason: "UNC network path", re: /^\\\\/ },
  { reason: "macOS temporary folder path", re: /^\/(?:private\/)?var\/folders(?:\/|$)/ },
  { reason: "macOS private tmp path", re: /^\/private\/tmp(?:\/|$)/ },
  { reason: "temporary directory path", re: /^\/tmp(?:\/|$)/ },
  { reason: "SwiftPM .build artifact path", re: /(?:^|\/)\.build(?:\/|$)/ },
  { reason: "git worktree path", re: /(?:^|\/)worktrees(?:\/|$)/ },
  { reason: "Cargo target cache path", re: /(?:^|\/)(?:matchsticks-cargo-target|cargo-target)(?:\/|$)/ },
  { reason: "Cargo target build path", re: /(?:^|\/)target\/(?:debug|release)(?:\/|$)/ },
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

function normalizePathForCompare(rawPath) {
  try {
    return realpathSync(rawPath);
  } catch {
    return path.resolve(rawPath);
  }
}

function isPathInsideDir(candidatePath, rootDir) {
  if (!candidatePath || !rootDir) return false;
  const resolvedCandidate = normalizePathForCompare(candidatePath);
  const resolvedRoot = normalizePathForCompare(rootDir);
  const rel = path.relative(resolvedRoot, resolvedCandidate);
  return rel !== "" && rel !== ".." && !rel.startsWith(`..${path.sep}`) && !path.isAbsolute(rel);
}

/**
 * Checks whether a path string leaks an absolute developer, home, temp, or build artifact path.
 * Returns `{ leaked: boolean, reason: string | null }`.
 */
export function detectLeakedDeveloperPath(value) {
  if (typeof value !== "string") return { leaked: false, reason: null };
  const trimmed = value.trim();
  if (trimmed === "") return { leaked: false, reason: null };
  for (const { reason, re } of LEAKED_DEV_PATTERNS) {
    if (re.test(trimmed)) {
      return { leaked: true, reason };
    }
  }
  return { leaked: false, reason: null };
}

/**
 * Derives required `$ORIGIN` relative rpath entries from `tauri.linux.conf.json`.
 * For `/usr/lib/matchsticks-driver-station/libDSCoreFFI.so`, returns:
 *   ["$ORIGIN", "$ORIGIN/../lib/matchsticks-driver-station"]
 */
export function deriveExpectedLinuxRpaths(spec) {
  const required = ["$ORIGIN"];
  for (const entry of spec.entries) {
    if (typeof entry.bundleTarget !== "string" || !entry.bundleTarget.startsWith("/")) continue;
    const installDir = path.posix.dirname(entry.bundleTarget);
    const relFromBin = path.posix.relative("/usr/bin", installDir);
    if (relFromBin && relFromBin !== ".") {
      const originEntry = `$ORIGIN/${relFromBin}`;
      if (!required.includes(originEntry)) {
        required.push(originEntry);
      }
    }
  }
  return required;
}

/**
 * Parses `readelf -d` / `llvm-readelf -d` output for DT_NEEDED, DT_RPATH, and DT_RUNPATH entries.
 */
export function parseReadelfDynamic(output) {
  const needed = [];
  const rpaths = [];
  const runpaths = [];
  const allRpathEntries = [];
  let hasEmptyRpathEntry = false;
  let rawTagCount = 0;

  const lines = String(output ?? "").split(/\r?\n/);
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) continue;

    if (/^0x[0-9a-fA-F]+\s+\([A-Z0-9_]+\)/.test(line)) {
      rawTagCount += 1;
    }

    const neededMatch = line.match(/\(NEEDED\)\s+[^\[\n]*\[([^\]]*)\]/);
    if (neededMatch) {
      needed.push(neededMatch[1]);
      continue;
    }

    const rpathMatch = line.match(/\((RPATH|RUNPATH)\)\s+[^\[\n]*\[([^\]]*)\]/i);
    if (rpathMatch) {
      const tag = rpathMatch[1].toUpperCase();
      const rawValue = rpathMatch[2];
      const parts = rawValue.split(":");
      for (const part of parts) {
        if (part === "") {
          hasEmptyRpathEntry = true;
          continue;
        }
        if (tag === "RPATH") {
          rpaths.push(part);
        } else {
          runpaths.push(part);
        }
        if (!allRpathEntries.includes(part)) {
          allRpathEntries.push(part);
        }
      }
    }
  }

  return {
    needed,
    rpaths,
    runpaths,
    allRpathEntries,
    hasEmptyRpathEntry,
    rawTagCount,
  };
}

/**
 * Parses `ldd` output into structured library resolution records.
 */
export function parseLddOutput(output) {
  const entries = [];
  const missing = [];
  let notDynamic = false;

  const lines = String(output ?? "").split(/\r?\n/);
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) continue;
    if (/not a dynamic executable|statically linked/i.test(line)) {
      notDynamic = true;
      continue;
    }

    const arrowIdx = line.indexOf("=>");
    if (arrowIdx !== -1) {
      const name = line.slice(0, arrowIdx).trim();
      const rhs = line.slice(arrowIdx + 2).trim();
      if (/^not found(?:\s|$)/i.test(rhs)) {
        entries.push({ name, resolvedPath: null, notFound: true, virtual: false, raw: line });
        missing.push(name);
      } else {
        const cleaned = rhs.replace(/\s*\(0x[0-9a-fA-F]+\)\s*$/, "").trim();
        if (cleaned === "") {
          entries.push({ name, resolvedPath: null, notFound: false, virtual: true, raw: line });
        } else {
          entries.push({ name, resolvedPath: cleaned, notFound: false, virtual: false, raw: line });
        }
      }
      continue;
    }

    // Lines without `=>`, e.g. `linux-vdso.so.1 (0x00007fff...)` or `/lib64/ld-linux-x86-64.so.2 (0x00007f...)`
    const noArrowMatch = line.match(/^(\S+)\s+\(0x[0-9a-fA-F]+\)$/);
    if (noArrowMatch) {
      const token = noArrowMatch[1];
      const isAbs = token.startsWith("/");
      entries.push({
        name: path.posix.basename(token),
        resolvedPath: isAbs ? token : null,
        notFound: false,
        virtual: !isAbs,
        raw: line,
      });
    }
  }

  return { entries, missing, notDynamic };
}

function normalizeOriginToken(entry) {
  return entry.replace(/^\$\{ORIGIN\}(?=\/|$)/, "$ORIGIN");
}

function isPrimaryFfiName(name, primaryFfiFilename) {
  if (typeof name !== "string") return false;
  return name === primaryFfiFilename || name.startsWith(`${primaryFfiFilename}.`);
}

function runAuditTool(bin, args, options = {}) {
  const env = { ...process.env, LC_ALL: "C", LANG: "C" };
  if (options.stripLdLibraryPath) {
    delete env.LD_LIBRARY_PATH;
    delete env.LD_PRELOAD;
  }
  const proc = spawnSync(bin, args, {
    encoding: "utf8",
    env,
  });
  if (proc.error) {
    return {
      ok: false,
      status: null,
      stdout: proc.stdout ?? "",
      stderr: proc.stderr ?? "",
      errorMessage: `${bin}: ${proc.error.message}`,
    };
  }
  if (proc.status !== 0) {
    return {
      ok: false,
      status: proc.status,
      stdout: proc.stdout ?? "",
      stderr: proc.stderr ?? "",
      errorMessage: `${bin} ${args.join(" ")} exited with code ${proc.status}: ${(proc.stderr || proc.stdout || "").trim()}`,
    };
  }
  return {
    ok: true,
    status: 0,
    stdout: proc.stdout ?? "",
    stderr: proc.stderr ?? "",
    errorMessage: null,
  };
}

function mapFfiBundleError(err) {
  if (err.code === "SHA256_MISMATCH" || err.code === "SIZE_MISMATCH") {
    return makeError(err.code, EXIT_CODES.SHA256_MISMATCH, err.message, err.file ?? null);
  }
  return makeError(err.code || "FFI_STAGING_FAILED", EXIT_CODES.FFI_STAGING_FAILED, err.message, err.file ?? null);
}

function selectExitCode(errors) {
  if (errors.length === 0) return EXIT_CODES.OK;
  const present = new Set(errors.map((e) => e.exitCode));
  for (const code of ERROR_PRIORITY) {
    if (present.has(code)) return code;
  }
  return errors[0].exitCode || 1;
}

const SHARED_LIB_FILE_RE = /\.so(?:\.[0-9A-Za-z._-]+)*$/;

function isAllowedStagedLddPath(resolvedPath, bundleRoot, ffiOutDir) {
  const checkRoot = (root) => {
    if (!root || !isPathInsideDir(resolvedPath, root)) return false;
    const rel = path.relative(normalizePathForCompare(root), normalizePathForCompare(resolvedPath)).replace(/\\/g, "/");
    if (/(?:^|\/)(?:\.build|worktrees|target\/(?:debug|release)|cargo-target|matchsticks-cargo-target)(?:\/|$)/.test(rel)) {
      return false;
    }
    return true;
  };
  return checkRoot(bundleRoot) || checkRoot(ffiOutDir);
}

function auditBundledLibrary(libEntry, libPath, options) {
  const {
    bundleRoot,
    stagedLibDir,
    manifestFilenames,
    readelfBin,
    lddBin,
    libReadelfOutputs,
    libLddOutputs,
    allowLdLibraryPath,
  } = options;

  const errors = [];
  let rawReadelf = null;
  let rawLdd = null;

  if (libReadelfOutputs !== null && libReadelfOutputs !== undefined) {
    if (Object.prototype.hasOwnProperty.call(libReadelfOutputs, libEntry.filename)) {
      rawReadelf = libReadelfOutputs[libEntry.filename];
    } else {
      errors.push(
        makeError(
          "READELF_FAILED",
          EXIT_CODES.AUDIT_TOOL_ERROR,
          `Missing readelf fixture output for bundled library ${libEntry.filename}`,
          libEntry.filename,
        ),
      );
    }
  } else {
    const res = runAuditTool(readelfBin, ["-d", libPath]);
    if (!res.ok) {
      errors.push(makeError("READELF_FAILED", EXIT_CODES.AUDIT_TOOL_ERROR, res.errorMessage, libEntry.filename));
    } else {
      rawReadelf = res.stdout;
    }
  }

  if (libLddOutputs !== null && libLddOutputs !== undefined) {
    if (Object.prototype.hasOwnProperty.call(libLddOutputs, libEntry.filename)) {
      rawLdd = libLddOutputs[libEntry.filename];
    } else {
      errors.push(
        makeError(
          "LDD_FAILED",
          EXIT_CODES.AUDIT_TOOL_ERROR,
          `Missing ldd fixture output for bundled library ${libEntry.filename}`,
          libEntry.filename,
        ),
      );
    }
  } else {
    const res = runAuditTool(lddBin, [libPath], {
      stripLdLibraryPath: !allowLdLibraryPath,
    });
    if (!res.ok) {
      errors.push(makeError("LDD_FAILED", EXIT_CODES.AUDIT_TOOL_ERROR, res.errorMessage, libEntry.filename));
    } else {
      rawLdd = res.stdout;
    }
  }

  let dynamicAudit = null;
  if (rawReadelf !== null) {
    const parsed = parseReadelfDynamic(rawReadelf);
    const normalizedRpaths = parsed.allRpathEntries.map(normalizeOriginToken);
    const leakedRpaths = [];
    const nonRelativeRpaths = [];
    const leakedNeeded = [];
    const missingBundledDeps = [];

    if (parsed.rawTagCount === 0 && parsed.needed.length === 0 && parsed.allRpathEntries.length === 0) {
      errors.push(
        makeError(
          "READELF_UNPARSEABLE",
          EXIT_CODES.AUDIT_TOOL_ERROR,
          `readelf -d returned no ELF dynamic section tags for ${libEntry.filename}`,
          libEntry.filename,
        ),
      );
    } else {
      if (parsed.hasEmptyRpathEntry) {
        errors.push(
          makeError(
            "RPATH_EMPTY_ENTRY",
            EXIT_CODES.RPATH_INVALID,
            `ELF RPATH/RUNPATH of ${libEntry.filename} contains an empty segment (equivalent to current working directory '.')`,
            libEntry.filename,
          ),
        );
      }

      for (const entry of parsed.allRpathEntries) {
        const norm = normalizeOriginToken(entry);
        const leak = detectLeakedDeveloperPath(entry);
        if (leak.leaked) {
          leakedRpaths.push(entry);
          errors.push(
            makeError(
              "LEAKED_DEV_PATH",
              EXIT_CODES.LEAKED_DEV_PATH,
              `ELF RPATH/RUNPATH of ${libEntry.filename} leaks ${leak.reason}: ${entry}`,
              entry,
            ),
          );
        } else if (!norm.startsWith("$ORIGIN")) {
          nonRelativeRpaths.push(entry);
          errors.push(
            makeError(
              "RPATH_NON_RELATIVE",
              EXIT_CODES.RPATH_INVALID,
              `ELF RPATH/RUNPATH of ${libEntry.filename} must be relative to $ORIGIN, got: ${entry}`,
              entry,
            ),
          );
        }
      }

      for (const dep of parsed.needed) {
        const leak = detectLeakedDeveloperPath(dep);
        if (leak.leaked) {
          leakedNeeded.push(dep);
          errors.push(
            makeError(
              "LEAKED_DEV_PATH",
              EXIT_CODES.LEAKED_DEV_PATH,
              `ELF DT_NEEDED of ${libEntry.filename} leaks ${leak.reason}: ${dep}`,
              dep,
            ),
          );
        }
      }

      const nonSystemNeeded = parsed.needed.filter(
        (dep) => dep !== libEntry.filename && !isLinuxSystemBaseLib(dep),
      );
      const requiresOrigin = libEntry.role === "ffi" || nonSystemNeeded.length > 0;
      const hasOrigin = normalizedRpaths.includes("$ORIGIN");

      if (requiresOrigin && !hasOrigin) {
        errors.push(
          makeError(
            "RPATH_MISSING_ORIGIN",
            EXIT_CODES.RPATH_INVALID,
            `ELF RPATH/RUNPATH of ${libEntry.filename} is missing required '$ORIGIN' entry (actual: ${parsed.allRpathEntries.join(":") || "<none>"})`,
            libEntry.filename,
          ),
        );
      }

      for (const dep of nonSystemNeeded) {
        if (!manifestFilenames.has(dep)) {
          missingBundledDeps.push(dep);
          errors.push(
            makeError(
              "MISSING_BUNDLED_RUNTIME_SO",
              EXIT_CODES.MISSING_SO_DEP,
              `${libEntry.filename} requires non-system library '${dep}' which is not bundled in staged FFI manifest`,
              dep,
            ),
          );
        }
      }

      dynamicAudit = {
        needed: parsed.needed,
        rpath: parsed.rpaths,
        runpath: parsed.runpaths,
        requiresOrigin,
        hasOrigin,
        leakedRpaths,
        nonRelativeRpaths,
        leakedNeeded,
        missingBundledDeps,
      };
    }
  }

  let lddAudit = null;
  if (rawLdd !== null) {
    const parsed = parseLddOutput(rawLdd);
    const leakedPaths = [];
    const outsideOriginNonSystem = [];
    let resolvedInOrigin = 0;

    if (parsed.notDynamic) {
      errors.push(
        makeError(
          "LDD_NOT_DYNAMIC",
          EXIT_CODES.FFI_LINK_MISSING,
          `Bundled library ${libEntry.filename} is not a dynamic shared object according to ldd`,
          libEntry.filename,
        ),
      );
    } else if (parsed.entries.length === 0) {
      errors.push(
        makeError(
          "LDD_UNPARSEABLE",
          EXIT_CODES.AUDIT_TOOL_ERROR,
          `ldd returned no dynamic library entries for ${libEntry.filename}`,
          libEntry.filename,
        ),
      );
    } else {
      for (const missingLib of parsed.missing) {
        errors.push(
          makeError(
            "MISSING_SO_DEP",
            EXIT_CODES.MISSING_SO_DEP,
            `Missing shared library dependency reported by ldd for ${libEntry.filename}: ${missingLib}`,
            missingLib,
          ),
        );
      }

      for (const entry of parsed.entries) {
        if (!entry.resolvedPath) continue;
        const inAllowedStaged = isAllowedStagedLddPath(entry.resolvedPath, bundleRoot, stagedLibDir);
        const inStagedLibDir = stagedLibDir ? isPathInsideDir(entry.resolvedPath, stagedLibDir) : false;

        let flaggedLeak = false;
        if (!inAllowedStaged) {
          const leak = detectLeakedDeveloperPath(entry.resolvedPath);
          if (leak.leaked) {
            flaggedLeak = true;
            leakedPaths.push({ name: entry.name, resolvedPath: entry.resolvedPath, reason: leak.reason });
            errors.push(
              makeError(
                "LEAKED_DEV_PATH",
                EXIT_CODES.LEAKED_DEV_PATH,
                `ldd for ${libEntry.filename} resolved ${entry.name} to leaked ${leak.reason}: ${entry.resolvedPath}`,
                entry.resolvedPath,
              ),
            );
          }
        }

        if (inStagedLibDir) {
          resolvedInOrigin += 1;
          if (!manifestFilenames.has(entry.name)) {
            errors.push(
              makeError(
                "UNMANIFESTED_SO_DEP",
                EXIT_CODES.FFI_STAGING_FAILED,
                `ldd for ${libEntry.filename} resolved unmanifested library inside staged directory: ${entry.name}`,
                entry.name,
              ),
            );
          }
        } else if (!flaggedLeak && entry.name !== libEntry.filename && !isLinuxSystemBaseLib(entry.name)) {
          outsideOriginNonSystem.push({ name: entry.name, resolvedPath: entry.resolvedPath });
          if (!manifestFilenames.has(entry.name)) {
            errors.push(
              makeError(
                "MISSING_BUNDLED_RUNTIME_SO",
                EXIT_CODES.MISSING_SO_DEP,
                `ldd for ${libEntry.filename} resolved non-system dependency '${entry.name}' outside staged $ORIGIN directory (${entry.resolvedPath}) and it is not in the bundle manifest`,
                entry.name,
              ),
            );
          } else {
            errors.push(
              makeError(
                "RUNTIME_SO_OUTSIDE_ORIGIN",
                EXIT_CODES.RPATH_INVALID,
                `ldd for ${libEntry.filename} resolved bundled dependency '${entry.name}' outside staged $ORIGIN directory: ${entry.resolvedPath}`,
                entry.resolvedPath,
              ),
            );
          }
        }
      }

      lddAudit = {
        totalEntries: parsed.entries.length,
        missingDeps: parsed.missing,
        leakedPaths,
        resolvedInOrigin,
        outsideOriginNonSystem,
      };
    }
  }

  return {
    report: {
      filename: libEntry.filename,
      role: libEntry.role,
      path: libPath,
      ok: errors.length === 0,
      dynamic: dynamicAudit,
      ldd: lddAudit,
    },
    errors,
  };
}

/**
 * Verifies a Linux Tauri bundle assembly (FFI + Swift runtime manifest + ELF binary + bundled .so readelf -d + ldd).
 */
export function verifyLinuxBundle(options) {
  const {
    binaryPath = null,
    ffiOutDir = null,
    manifestPath = null,
    configPath = null,
    repoRoot = null,
    bundleRoot = null,
    readelfBin = process.env.MDS_READELF_BIN || "readelf",
    lddBin = process.env.MDS_LDD_BIN || "ldd",
    readelfOutput = null,
    lddOutput = null,
    libReadelfOutputs = null,
    libLddOutputs = null,
    expectedRpaths = null,
    skipFfiCheck = false,
    allowLdLibraryPath = false,
  } = options ?? {};

  const errors = [];

  // 1. Load Linux bundle spec from tauri.linux.conf.json
  let spec = null;
  try {
    spec = loadRequiredBundleSpec("linux", { configPath, repoRoot });
  } catch (err) {
    errors.push(
      makeError(
        err?.code || "INVALID_CONFIG",
        EXIT_CODES.FFI_STAGING_FAILED,
        err?.message || String(err),
      ),
    );
  }

  const primaryFfiFilename =
    spec?.entries.find((e) => e.filename.toLowerCase().startsWith("libdscoreffi.so"))?.filename ?? "libDSCoreFFI.so";
  const requiredRpaths = Array.isArray(expectedRpaths) && expectedRpaths.length > 0
    ? expectedRpaths
    : spec
      ? deriveExpectedLinuxRpaths(spec)
      : ["$ORIGIN", "$ORIGIN/../lib/matchsticks-driver-station"];

  // 2. Verify staged FFI + Swift runtime files + manifest SHA-256 via stage-ffi-bundle.mjs
  let ffiCheck = null;
  const effectiveStagedLibDir = ffiOutDir
    ? path.resolve(ffiOutDir)
    : (spec?.defaultOutDir ?? null);
  const manifestFilenames = new Set();

  if (!skipFfiCheck) {
    ffiCheck = checkFfiBundle({
      platform: "linux",
      outDir: ffiOutDir,
      manifestPath,
      configPath,
      repoRoot,
    });
    if (!ffiCheck.ok) {
      for (const err of ffiCheck.errors) {
        errors.push(mapFfiBundleError(err));
      }
    }
    for (const file of ffiCheck.files ?? []) {
      manifestFilenames.add(file.filename);
    }

    // Reject stray unmanifested `.so` files (or symlinks) inside a staged bundle library dir.
    if (effectiveStagedLibDir && bundleRoot && isPathInsideDir(effectiveStagedLibDir, bundleRoot)) {
      const stagedDirStat = lstatSafe(effectiveStagedLibDir);
      if (stagedDirStat && !stagedDirStat.isSymbolicLink() && stagedDirStat.isDirectory()) {
        for (const name of readdirSync(effectiveStagedLibDir).sort()) {
          if (!SHARED_LIB_FILE_RE.test(name)) continue;
          if (!manifestFilenames.has(name)) {
            errors.push(
              makeError(
                "UNMANIFESTED_SO_FILE",
                EXIT_CODES.FFI_STAGING_FAILED,
                `Staged bundle library directory contains unmanifested shared library: ${name}`,
                name,
              ),
            );
          }
        }
      }
    }
  }

  // 3. Validate target executable exists, is a non-empty regular file (not symlink)
  let resolvedBinaryPath = null;
  let binarySize = null;
  if (!binaryPath || typeof binaryPath !== "string" || binaryPath.trim() === "") {
    errors.push(makeError("BINARY_MISSING", EXIT_CODES.BINARY_INVALID, "--binary <path> is required"));
  } else {
    try {
      assertNoNullByte(binaryPath, "--binary");
      resolvedBinaryPath = path.resolve(binaryPath);
      const st = lstatSafe(resolvedBinaryPath);
      if (!st) {
        errors.push(makeError("BINARY_MISSING", EXIT_CODES.BINARY_INVALID, `Target Linux binary not found: ${binaryPath}`));
      } else if (st.isSymbolicLink()) {
        errors.push(makeError("BINARY_SYMLINK", EXIT_CODES.BINARY_INVALID, `Refusing symbolic link binary: ${binaryPath}`));
      } else if (!st.isFile()) {
        errors.push(makeError("BINARY_NOT_REGULAR_FILE", EXIT_CODES.BINARY_INVALID, `Target binary is not a regular file: ${binaryPath}`));
      } else if (st.size <= 0) {
        errors.push(makeError("BINARY_EMPTY", EXIT_CODES.BINARY_INVALID, `Refusing empty (0-byte) target binary: ${binaryPath}`));
      } else {
        binarySize = st.size;
      }
    } catch (err) {
      errors.push(
        err?.exitCode
          ? err
          : makeError("BINARY_INVALID", EXIT_CODES.BINARY_INVALID, err instanceof Error ? err.message : String(err)),
      );
    }
  }

  const binaryValid = resolvedBinaryPath !== null && binarySize !== null;

  // 4. Obtain readelf -d and ldd outputs (from fixture text or tool execution)
  let rawReadelf = typeof readelfOutput === "string" ? readelfOutput : null;
  let rawLdd = typeof lddOutput === "string" ? lddOutput : null;

  if (rawReadelf === null && binaryValid) {
    const res = runAuditTool(readelfBin, ["-d", resolvedBinaryPath]);
    if (!res.ok) {
      errors.push(makeError("READELF_FAILED", EXIT_CODES.AUDIT_TOOL_ERROR, res.errorMessage));
    } else {
      rawReadelf = res.stdout;
    }
  }

  if (rawLdd === null && binaryValid) {
    const res = runAuditTool(lddBin, [resolvedBinaryPath], {
      stripLdLibraryPath: !allowLdLibraryPath,
    });
    if (!res.ok) {
      errors.push(makeError("LDD_FAILED", EXIT_CODES.AUDIT_TOOL_ERROR, res.errorMessage));
    } else {
      rawLdd = res.stdout;
    }
  }

  // 5. Audit ELF dynamic section (readelf -d)
  let dynamicAudit = null;
  if (rawReadelf !== null) {
    const parsed = parseReadelfDynamic(rawReadelf);
    const normalizedRpaths = parsed.allRpathEntries.map(normalizeOriginToken);
    const leakedRpaths = [];
    const nonRelativeRpaths = [];
    const leakedNeeded = [];

    if (parsed.rawTagCount === 0 && parsed.needed.length === 0 && parsed.allRpathEntries.length === 0) {
      errors.push(
        makeError(
          "READELF_UNPARSEABLE",
          EXIT_CODES.AUDIT_TOOL_ERROR,
          "readelf -d returned no ELF dynamic section tags",
        ),
      );
    } else {
      if (parsed.hasEmptyRpathEntry) {
        errors.push(
          makeError(
            "RPATH_EMPTY_ENTRY",
            EXIT_CODES.RPATH_INVALID,
            "ELF RPATH/RUNPATH contains an empty segment (equivalent to current working directory '.')",
          ),
        );
      }

      for (const entry of parsed.allRpathEntries) {
        const norm = normalizeOriginToken(entry);
        const leak = detectLeakedDeveloperPath(entry);
        if (leak.leaked) {
          leakedRpaths.push(entry);
          errors.push(
            makeError(
              "LEAKED_DEV_PATH",
              EXIT_CODES.LEAKED_DEV_PATH,
              `ELF RPATH/RUNPATH leaks ${leak.reason}: ${entry}`,
              entry,
            ),
          );
        } else if (!norm.startsWith("$ORIGIN")) {
          nonRelativeRpaths.push(entry);
          errors.push(
            makeError(
              "RPATH_NON_RELATIVE",
              EXIT_CODES.RPATH_INVALID,
              `ELF RPATH/RUNPATH entry must be relative to $ORIGIN, got: ${entry}`,
              entry,
            ),
          );
        }
      }

      for (const req of requiredRpaths) {
        const normReq = normalizeOriginToken(req);
        if (!normalizedRpaths.includes(normReq)) {
          errors.push(
            makeError(
              "RPATH_MISSING_ORIGIN",
              EXIT_CODES.RPATH_INVALID,
              `ELF RPATH/RUNPATH is missing required relative entry '${req}' (actual: ${parsed.allRpathEntries.join(":") || "<none>"})`,
              req,
            ),
          );
        }
      }

      for (const lib of parsed.needed) {
        const leak = detectLeakedDeveloperPath(lib);
        if (leak.leaked) {
          leakedNeeded.push(lib);
          errors.push(
            makeError(
              "LEAKED_DEV_PATH",
              EXIT_CODES.LEAKED_DEV_PATH,
              `ELF DT_NEEDED leaks ${leak.reason}: ${lib}`,
              lib,
            ),
          );
        }
      }

      const hasFfiNeeded = parsed.needed.some((lib) => isPrimaryFfiName(lib, primaryFfiFilename));
      if (!hasFfiNeeded) {
        errors.push(
          makeError(
            "FFI_NOT_NEEDED",
            EXIT_CODES.FFI_LINK_MISSING,
            `ELF DT_NEEDED does not declare ${primaryFfiFilename}`,
            primaryFfiFilename,
          ),
        );
      }

      dynamicAudit = {
        needed: parsed.needed,
        rpath: parsed.rpaths,
        runpath: parsed.runpaths,
        requiredRpaths,
        hasFfiNeeded,
        leakedRpaths,
        nonRelativeRpaths,
        leakedNeeded,
      };
    }
  }

  // 6. Audit runtime dynamic resolution (ldd)
  let lddAudit = null;
  if (rawLdd !== null) {
    const parsed = parseLddOutput(rawLdd);
    const leakedLddPaths = [];

    if (parsed.notDynamic) {
      errors.push(
        makeError(
          "LDD_NOT_DYNAMIC",
          EXIT_CODES.FFI_LINK_MISSING,
          "Target binary is not a dynamic executable according to ldd",
        ),
      );
    } else if (parsed.entries.length === 0) {
      errors.push(
        makeError(
          "LDD_UNPARSEABLE",
          EXIT_CODES.AUDIT_TOOL_ERROR,
          "ldd returned no dynamic library entries",
        ),
      );
    } else {
      const ffiEntry = parsed.entries.find((e) => isPrimaryFfiName(e.name, primaryFfiFilename)) ?? null;
      if (!ffiEntry) {
        errors.push(
          makeError(
            "FFI_LDD_MISSING",
            EXIT_CODES.FFI_LINK_MISSING,
            `ldd output does not contain ${primaryFfiFilename}`,
            primaryFfiFilename,
          ),
        );
      } else if (ffiEntry.notFound || !ffiEntry.resolvedPath) {
        errors.push(
          makeError(
            "FFI_LDD_NOT_FOUND",
            EXIT_CODES.FFI_LINK_MISSING,
            `ldd could not resolve ${primaryFfiFilename} (not found)`,
            primaryFfiFilename,
          ),
        );
      }

      for (const missingLib of parsed.missing) {
        if (isPrimaryFfiName(missingLib, primaryFfiFilename)) continue;
        errors.push(
          makeError(
            "MISSING_SO_DEP",
            EXIT_CODES.MISSING_SO_DEP,
            `Missing shared library dependency reported by ldd: ${missingLib}`,
            missingLib,
          ),
        );
      }

      const isBinaryInsideBundle = Boolean(
        bundleRoot && resolvedBinaryPath && isPathInsideDir(resolvedBinaryPath, bundleRoot),
      );

      for (const entry of parsed.entries) {
        if (!entry.resolvedPath) continue;
        const inAllowedStaged = isAllowedStagedLddPath(entry.resolvedPath, bundleRoot, effectiveStagedLibDir);
        const inStagedLibDir = effectiveStagedLibDir ? isPathInsideDir(entry.resolvedPath, effectiveStagedLibDir) : false;

        let flaggedLeak = false;
        if (!inAllowedStaged) {
          const leak = detectLeakedDeveloperPath(entry.resolvedPath);
          if (leak.leaked) {
            flaggedLeak = true;
            leakedLddPaths.push({ name: entry.name, resolvedPath: entry.resolvedPath, reason: leak.reason });
            errors.push(
              makeError(
                "LEAKED_DEV_PATH",
                EXIT_CODES.LEAKED_DEV_PATH,
                `ldd resolved ${entry.name} to leaked ${leak.reason}: ${entry.resolvedPath}`,
                entry.resolvedPath,
              ),
            );
          }
        }

        if (inStagedLibDir && !skipFfiCheck && !manifestFilenames.has(entry.name)) {
          errors.push(
            makeError(
              "UNMANIFESTED_SO_DEP",
              EXIT_CODES.FFI_STAGING_FAILED,
              `ldd resolved unmanifested library inside staged directory: ${entry.name}`,
              entry.name,
            ),
          );
        }

        if (isBinaryInsideBundle && effectiveStagedLibDir && !flaggedLeak) {
          if (isPrimaryFfiName(entry.name, primaryFfiFilename) && !inStagedLibDir) {
            errors.push(
              makeError(
                "FFI_OUTSIDE_ORIGIN",
                EXIT_CODES.RPATH_INVALID,
                `ldd resolved ${entry.name} outside staged $ORIGIN directory: ${entry.resolvedPath}`,
                entry.resolvedPath,
              ),
            );
          } else if (manifestFilenames.has(entry.name) && !inStagedLibDir) {
            errors.push(
              makeError(
                "RUNTIME_SO_OUTSIDE_ORIGIN",
                EXIT_CODES.RPATH_INVALID,
                `ldd resolved bundled runtime library ${entry.name} outside staged $ORIGIN directory: ${entry.resolvedPath}`,
                entry.resolvedPath,
              ),
            );
          }
        }
      }

      lddAudit = {
        totalEntries: parsed.entries.length,
        ffiResolved: Boolean(ffiEntry && !ffiEntry.notFound && ffiEntry.resolvedPath),
        ffiResolvedPath: ffiEntry?.resolvedPath ?? null,
        missingDeps: parsed.missing,
        leakedPaths: leakedLddPaths,
      };
    }
  }

  // 7. Audit staged libDSCoreFFI.so and every bundled Swift runtime .so (readelf -d + ldd)
  const hasPerLibFixtures = libReadelfOutputs !== null || libLddOutputs !== null;
  const singleBinaryFixtureOnly =
    (typeof readelfOutput === "string" || typeof lddOutput === "string") && !hasPerLibFixtures;
  const librariesAudit = [];

  if (!singleBinaryFixtureOnly && !skipFfiCheck && effectiveStagedLibDir && ffiCheck && Array.isArray(ffiCheck.files)) {
    for (const libEntry of ffiCheck.files) {
      const libPath = path.resolve(effectiveStagedLibDir, libEntry.filename);
      const st = lstatSafe(libPath);
      if (!st || st.isSymbolicLink() || !st.isFile() || st.size <= 0) {
        continue;
      }
      const libResult = auditBundledLibrary(libEntry, libPath, {
        bundleRoot,
        stagedLibDir: effectiveStagedLibDir,
        manifestFilenames,
        readelfBin,
        lddBin,
        libReadelfOutputs,
        libLddOutputs,
        allowLdLibraryPath,
      });
      librariesAudit.push(libResult.report);
      for (const err of libResult.errors) {
        errors.push(err);
      }
    }
  }

  const exitCode = selectExitCode(errors);

  return {
    schemaVersion: VERIFY_SCHEMA_VERSION,
    ok: errors.length === 0,
    exitCode,
    binary: {
      path: binaryPath,
      size: binarySize,
      valid: binaryValid,
    },
    ffi: ffiCheck
      ? {
          ok: ffiCheck.ok,
          configFile: ffiCheck.configFile ?? null,
          files: ffiCheck.files ?? [],
        }
      : { skipped: true },
    dynamic: dynamicAudit,
    ldd: lddAudit,
    libraries: librariesAudit,
    errors,
  };
}

export function parseCliArgs(argv) {
  const opts = {
    binaryPath: null,
    ffiOutDir: null,
    manifestPath: null,
    configPath: null,
    bundleRoot: null,
    readelfBin: null,
    lddBin: null,
    readelfOutputFile: null,
    lddOutputFile: null,
    expectedRpaths: null,
    skipFfiCheck: false,
    allowLdLibraryPath: false,
    json: false,
    help: false,
  };

  const valueFlags = new Map([
    ["--binary", "binaryPath"],
    ["--ffi-out-dir", "ffiOutDir"],
    ["--out-dir", "ffiOutDir"],
    ["--manifest", "manifestPath"],
    ["--config", "configPath"],
    ["--bundle-root", "bundleRoot"],
    ["--readelf", "readelfBin"],
    ["--ldd", "lddBin"],
    ["--readelf-output", "readelfOutputFile"],
    ["--ldd-output", "lddOutputFile"],
    ["--expected-rpath", "expectedRpathsRaw"],
  ]);

  for (let i = 0; i < argv.length; i += 1) {
    const raw = argv[i];
    if (raw === "-h" || raw === "--help") {
      opts.help = true;
      continue;
    }
    if (raw === "--skip-ffi-check") {
      opts.skipFfiCheck = true;
      continue;
    }
    if (raw === "--allow-ld-library-path") {
      opts.allowLdLibraryPath = true;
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

  if (opts.expectedRpathsRaw) {
    opts.expectedRpaths = opts.expectedRpathsRaw
      .split(/[:,]/)
      .map((s) => s.trim())
      .filter(Boolean);
    if (opts.expectedRpaths.length === 0) {
      throw makeError("EMPTY_FLAG_VALUE", EXIT_CODES.CLI_ERROR, "--expected-rpath must specify at least one rpath entry");
    }
  }
  delete opts.expectedRpathsRaw;

  return opts;
}

const USAGE_TEXT = `Usage:
  node app/scripts/verify-linux-bundle.mjs --binary <path> [options]

Options:
  --binary <path>             Path to the Linux Tauri executable to audit (required)
  --ffi-out-dir <dir>         Directory containing staged libDSCoreFFI.so & manifest (--out-dir alias)
  --manifest <file>           Override ffi-bundle-manifest.linux.json path
  --config <file>             Override app/src-tauri/tauri.linux.conf.json path
  --bundle-root <dir>         Staged Linux bundle root (<root>/bin, <root>/lib/...) for ldd checks
  --readelf <bin>             Override readelf executable (or env MDS_READELF_BIN)
  --ldd <bin>                 Override ldd executable (or env MDS_LDD_BIN)
  --readelf-output <file>     Read captured readelf -d text from file instead of invoking readelf
  --ldd-output <file>         Read captured ldd text from file instead of invoking ldd
  --expected-rpath <list>     Colon- or comma-separated required $ORIGIN rpath entries
  --skip-ffi-check            Skip staged FFI manifest / SHA-256 verification
  --allow-ld-library-path     Do not strip LD_LIBRARY_PATH when invoking ldd
  --json                      Emit machine-readable JSON output
  -h, --help                  Show this help text

Exit codes:
  0   All verification checks passed
  2   CLI argument / usage error
  10  Staged FFI missing, symlinked, empty, or manifest/config invalid
  11  Staged FFI SHA-256 or byte-size mismatch
  12  Target binary missing, symlinked, non-regular, or empty
  13  Missing/invalid $ORIGIN RPATH or RUNPATH
  14  Leaked absolute developer/build path in RPATH, RUNPATH, NEEDED, or ldd
  15  libDSCoreFFI.so missing from DT_NEEDED or unresolved in ldd
  16  One or more shared library dependencies reported as 'not found' by ldd
  17  readelf/ldd tool invocation or output parse failure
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
        `${JSON.stringify({ schemaVersion: VERIFY_SCHEMA_VERSION, ok: false, exitCode: EXIT_CODES.CLI_ERROR, errors: [errorObj] }, null, 2)}\n`,
      );
    } else {
      io.stderr(`verify-linux-bundle: ${errorObj.message}\n`);
    }
    return EXIT_CODES.CLI_ERROR;
  }

  if (opts.help) {
    io.stdout(USAGE_TEXT);
    return EXIT_CODES.OK;
  }

  if (!opts.binaryPath) {
    const errorObj = makeError("MISSING_ARG", EXIT_CODES.CLI_ERROR, "--binary <path> is required");
    if (opts.json) {
      io.stdout(
        `${JSON.stringify({ schemaVersion: VERIFY_SCHEMA_VERSION, ok: false, exitCode: EXIT_CODES.CLI_ERROR, errors: [errorObj] }, null, 2)}\n`,
      );
    } else {
      io.stderr(`verify-linux-bundle: ${errorObj.message}\n`);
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
        `${JSON.stringify({ schemaVersion: VERIFY_SCHEMA_VERSION, ok: false, exitCode: EXIT_CODES.AUDIT_TOOL_ERROR, errors: [errorObj] }, null, 2)}\n`,
      );
    } else {
      io.stderr(`verify-linux-bundle: ${errorObj.message}\n`);
    }
    return EXIT_CODES.AUDIT_TOOL_ERROR;
  }

  const result = verifyLinuxBundle({
    binaryPath: opts.binaryPath,
    ffiOutDir: opts.ffiOutDir,
    manifestPath: opts.manifestPath,
    configPath: opts.configPath,
    bundleRoot: opts.bundleRoot,
    readelfBin: opts.readelfBin ?? (process.env.MDS_READELF_BIN || "readelf"),
    lddBin: opts.lddBin ?? (process.env.MDS_LDD_BIN || "ldd"),
    readelfOutput,
    lddOutput,
    expectedRpaths: opts.expectedRpaths,
    skipFfiCheck: opts.skipFfiCheck,
    allowLdLibraryPath: opts.allowLdLibraryPath,
  });

  if (opts.json) {
    io.stdout(`${JSON.stringify(result, null, 2)}\n`);
  } else if (result.ok) {
    io.stdout(`[verify-linux-bundle] PASS: ${opts.binaryPath}\n`);
    if (result.dynamic) {
      const rpathList = [...result.dynamic.runpath, ...result.dynamic.rpath].join(":");
      io.stdout(`  - rpath/runpath: ${rpathList}\n`);
    }
    if (result.ldd) {
      io.stdout(`  - libDSCoreFFI.so: ${result.ldd.ffiResolvedPath}\n`);
      io.stdout(`  - ldd entries: ${result.ldd.totalEntries}, missing: 0\n`);
    }
    if (Array.isArray(result.libraries) && result.libraries.length > 0) {
      const runtimeCount = result.libraries.filter((l) => l.role === "runtime").length;
      const ffiCount = result.libraries.length - runtimeCount;
      io.stdout(`  - bundled .so audited: ${result.libraries.length} (${ffiCount} ffi + ${runtimeCount} runtime), leaked paths: 0, missing deps: 0\n`);
    }
  } else {
    io.stderr(`[verify-linux-bundle] FAIL (exit ${result.exitCode}):\n`);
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

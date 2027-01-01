#!/usr/bin/env node
// Cross-platform Windows Tauri bundle PE32/PE32+ import, RSDS PDB path, and staged FFI integrity verifier.
//
// Audits a Windows Tauri desktop assembly with ZERO external tools (pure-Node PE32/PE32+ parser,
// works identically on macOS, Linux, and Windows):
//   1. Staged FFI + VC++ CRT + Swift/ICU runtime `.dll` & SHA-256 manifest verification via
//      stage-ffi-bundle.mjs (`checkFfiBundle`), plus rejecting unmanifested `.dll` files in the
//      bundle directory and rejecting leaked developer paths in `ffi-bundle-manifest.windows.json`.
//   2. Target Windows `.exe` binary existence / regular-file / non-symlink / non-empty / PE32+
//      header checks (must not have `IMAGE_FILE_DLL` set).
//   3. Pure-Node PE32/PE32+ Import Directory (+ Delay-Load Import Directory) audit on BOTH the
//      Windows Tauri `.exe` AND `DSCoreFFI.dll` + EVERY bundled `.dll`:
//        - `.exe`: declares `DSCoreFFI.dll` in imports (case-insensitive)
//        - `.exe` + every bundled `.dll`: every non-system imported DLL resolves inside the verified
//          bundle manifest and exists as a regular non-symlink file in the bundle directory
//        - architecture (`machine` & `PE32`/`PE32+`) matches across `.exe` and every bundled `.dll`
//        - every bundled `.dll` has `IMAGE_FILE_DLL` set
//   4. Pure-Node PE Debug Directory (CodeView `RSDS` / `NB10`) & import-string privacy audit:
//        - zero leaked developer/build paths (`C:\Users\`, `/Users/`, `/home/`, UNC, temp/build dirs)
//          in PE PDB paths, PE import strings, or bundle manifest JSON.
//
// Uses Node.js built-in modules only (zero third-party dependencies).

import { lstatSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  checkFfiBundle,
  isWindowsSystemDll,
  loadRequiredBundleSpec,
  parsePeBinary,
} from "./stage-ffi-bundle.mjs";

const __filename = fileURLToPath(import.meta.url);

export const VERIFY_SCHEMA_VERSION = 1;

export const EXIT_CODES = Object.freeze({
  OK: 0,
  CLI_ERROR: 2,
  FFI_STAGING_FAILED: 10,
  SHA256_MISMATCH: 11,
  BINARY_INVALID: 12,
  PE_FORMAT_INVALID: 13,
  LEAKED_DEV_PATH: 14,
  FFI_LINK_MISSING: 15,
  MISSING_DLL_DEP: 16,
  AUDIT_TOOL_ERROR: 17,
});

const ERROR_PRIORITY = Object.freeze([
  EXIT_CODES.SHA256_MISMATCH,
  EXIT_CODES.FFI_STAGING_FAILED,
  EXIT_CODES.BINARY_INVALID,
  EXIT_CODES.AUDIT_TOOL_ERROR,
  EXIT_CODES.LEAKED_DEV_PATH,
  EXIT_CODES.PE_FORMAT_INVALID,
  EXIT_CODES.FFI_LINK_MISSING,
  EXIT_CODES.MISSING_DLL_DEP,
]);

const LEAKED_DEV_PATTERNS = [
  { reason: "Windows user directory path", re: /(?:^|[\s"'=:(])[A-Za-z]:[\\/]Users(?:[\\/]|$)/i },
  { reason: "Windows absolute drive path", re: /(?:^|[\s"'=:(])[A-Za-z]:[\\/]/ },
  { reason: "UNC network path", re: /(?:^|[\s"'=:(])\\\\[^\\]+\\/ },
  { reason: "macOS user directory path", re: /(?:^|[\s"'=:(])\/Users(?:\/|$)/ },
  { reason: "Linux home directory path", re: /(?:^|[\s"'=:(])\/home(?:\/|$)/ },
  { reason: "root home directory path", re: /(?:^|[\s"'=:(])\/root(?:\/|$)/ },
  { reason: "macOS temporary folder path", re: /(?:^|[\s"'=:(])\/(?:private\/)?var\/folders(?:\/|$)/ },
  { reason: "macOS private tmp path", re: /(?:^|[\s"'=:(])\/private\/tmp(?:\/|$)/ },
  { reason: "temporary directory path", re: /(?:^|[\s"'=:(])\/tmp(?:\/|$)/ },
  { reason: "SwiftPM .build artifact path", re: /(?:^|[\\/])\.build(?:[\\/]|$)/ },
  { reason: "git worktree path", re: /(?:^|[\\/])worktrees(?:[\\/]|$)/ },
  { reason: "Cargo target cache path", re: /(?:^|[\\/])(?:matchsticks-cargo-target|cargo-target)(?:[\\/]|$)/ },
  { reason: "Cargo target build path", re: /(?:^|[\\/])target[\\/](?:debug|release)(?:[\\/]|$)/ },
];

// Manifest-level patterns exclude the standard relative configSource (`../../.build/release/<dll>`),
// which is validated separately against ALLOWED_MANIFEST_CONFIG_SOURCE_RE.
const LEAKED_MANIFEST_PATTERNS = LEAKED_DEV_PATTERNS.filter(
  ({ reason }) => reason !== "SwiftPM .build artifact path",
);
const ALLOWED_MANIFEST_CONFIG_SOURCE_RE = /^(?:\.\.\/)+\.build\/(?:debug|release)\/[A-Za-z0-9_][A-Za-z0-9._-]*\.dll$/i;

const PE_HEADER_ERROR_CODES = new Set([
  "PE_INVALID_INPUT",
  "PE_TRUNCATED",
  "PE_INVALID_MAGIC",
  "PE_INVALID_SIGNATURE",
  "PE_INVALID_OPTIONAL_HEADER",
  "PE_UNSUPPORTED_MAGIC",
]);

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

/**
 * Checks whether a path string (e.g. PE RSDS PDB path, import string, or manifest field)
 * leaks a developer, home, drive, UNC, temp, or build artifact path.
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

function detectLeakedManifestString(value, fieldPath) {
  if (typeof value !== "string") return { leaked: false, reason: null };
  const trimmed = value.trim();
  if (trimmed === "") return { leaked: false, reason: null };

  for (const { reason, re } of LEAKED_MANIFEST_PATTERNS) {
    if (re.test(trimmed)) {
      return { leaked: true, reason };
    }
  }
  if (/(?:^|[\\/])\.build(?:[\\/]|$)/.test(trimmed)) {
    const isExpectedConfigSource =
      fieldPath.endsWith(".configSource") && ALLOWED_MANIFEST_CONFIG_SOURCE_RE.test(trimmed);
    if (!isExpectedConfigSource) {
      return { leaked: true, reason: "SwiftPM .build artifact path" };
    }
  }
  return { leaked: false, reason: null };
}

function collectManifestLeakErrors(manifestPath) {
  const errors = [];
  const leakedFields = [];
  const st = lstatSafe(manifestPath);
  if (!st || st.isSymbolicLink() || !st.isFile() || st.size <= 0) {
    return { errors, leakedFields };
  }

  let parsed;
  try {
    parsed = JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch {
    return { errors, leakedFields };
  }

  const walk = (node, fieldPath) => {
    if (typeof node === "string") {
      const leak = detectLeakedManifestString(node, fieldPath);
      if (leak.leaked) {
        leakedFields.push({ field: fieldPath, value: node, reason: leak.reason });
        errors.push(
          makeError(
            "LEAKED_MANIFEST_PATH",
            EXIT_CODES.LEAKED_DEV_PATH,
            `Bundle manifest field '${fieldPath}' leaks ${leak.reason}: ${node}`,
            node,
          ),
        );
      }
      return;
    }
    if (Array.isArray(node)) {
      for (let i = 0; i < node.length; i += 1) {
        walk(node[i], `${fieldPath}[${i}]`);
      }
      return;
    }
    if (node && typeof node === "object") {
      for (const [k, v] of Object.entries(node)) {
        const keyLeak = detectLeakedManifestString(k, `${fieldPath}.<key>`);
        if (keyLeak.leaked) {
          leakedFields.push({ field: `${fieldPath}.${k}`, value: k, reason: keyLeak.reason });
          errors.push(
            makeError(
              "LEAKED_MANIFEST_PATH",
              EXIT_CODES.LEAKED_DEV_PATH,
              `Bundle manifest key '${k}' leaks ${keyLeak.reason}`,
              k,
            ),
          );
        }
        walk(v, fieldPath ? `${fieldPath}.${k}` : k);
      }
    }
  };

  walk(parsed, "manifest");
  return { errors, leakedFields };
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

function isPrimaryFfiName(name, primaryFfiFilename) {
  if (typeof name !== "string") return false;
  return name.toLowerCase() === primaryFfiFilename.toLowerCase();
}

function indexBundleDirDlls(bundleDir) {
  const byLower = new Map();
  const allDllEntries = [];
  if (!bundleDir) return { byLower, allDllEntries };
  const dirStat = lstatSafe(bundleDir);
  if (!dirStat || dirStat.isSymbolicLink() || !dirStat.isDirectory()) {
    return { byLower, allDllEntries };
  }
  for (const name of readdirSync(bundleDir).sort()) {
    if (!/\.dll$/i.test(name)) continue;
    const fullPath = path.resolve(bundleDir, name);
    const st = lstatSafe(fullPath);
    allDllEntries.push({ filename: name, filePath: fullPath, stat: st });
    const lower = name.toLowerCase();
    if (!byLower.has(lower)) {
      byLower.set(lower, { filename: name, filePath: fullPath, stat: st });
    }
  }
  return { byLower, allDllEntries };
}

function combineUniqueImports(parsed) {
  const combined = [];
  const seen = new Set();
  for (const dep of [...parsed.imports, ...parsed.delayImports]) {
    const lower = dep.toLowerCase();
    if (!seen.has(lower)) {
      seen.add(lower);
      combined.push(dep);
    }
  }
  return combined;
}

function auditPeTargetImportsAndPdb({
  filename,
  parsed,
  isPrimaryExe,
  primaryFfiFilename,
  manifestLowerSet,
  diskDllByLower,
  skipFfiCheck,
}) {
  const errors = [];
  const combinedImports = combineUniqueImports(parsed);
  const leakedImports = [];
  const leakedPdbPaths = [];
  const missingBundledDeps = [];
  const resolvedInBundle = [];
  const systemImports = [];

  for (const dep of combinedImports) {
    const leak = detectLeakedDeveloperPath(dep);
    if (leak.leaked) {
      leakedImports.push({ name: dep, reason: leak.reason });
      errors.push(
        makeError(
          "LEAKED_DEV_PATH",
          EXIT_CODES.LEAKED_DEV_PATH,
          `PE import of ${filename} leaks ${leak.reason}: ${dep}`,
          dep,
        ),
      );
      continue;
    }

    const lower = dep.toLowerCase();
    if (!isPrimaryExe && lower === filename.toLowerCase()) {
      continue;
    }

    const onDisk = diskDllByLower.get(lower) ?? null;
    const diskRegular = Boolean(onDisk && onDisk.stat && !onDisk.stat.isSymbolicLink() && onDisk.stat.isFile() && onDisk.stat.size > 0);
    const inManifest = manifestLowerSet.has(lower);

    if (isWindowsSystemDll(dep)) {
      if (inManifest && diskRegular) {
        resolvedInBundle.push(dep);
      } else {
        systemImports.push(dep);
      }
      continue;
    }

    // Non-system DLL: MUST resolve inside the verified bundle manifest & exist on disk in the bundle dir.
    const resolved = skipFfiCheck ? diskRegular : (inManifest && diskRegular);
    if (resolved) {
      resolvedInBundle.push(dep);
    } else {
      missingBundledDeps.push(dep);
      if (isPrimaryExe && isPrimaryFfiName(dep, primaryFfiFilename)) {
        errors.push(
          makeError(
            "FFI_NOT_BUNDLED",
            EXIT_CODES.FFI_LINK_MISSING,
            `${filename} imports ${dep}, which is not bundled in the staged Windows bundle directory`,
            dep,
          ),
        );
      } else {
        errors.push(
          makeError(
            "MISSING_BUNDLED_DLL",
            EXIT_CODES.MISSING_DLL_DEP,
            `${filename} imports non-system DLL '${dep}' which is not bundled in the staged Windows bundle directory`,
            dep,
          ),
        );
      }
    }
  }

  for (const pdbPath of parsed.pdbPaths) {
    const leak = detectLeakedDeveloperPath(pdbPath);
    if (leak.leaked) {
      leakedPdbPaths.push({ pdbPath, reason: leak.reason });
      errors.push(
        makeError(
          "LEAKED_PDB_PATH",
          EXIT_CODES.LEAKED_DEV_PATH,
          `PE CodeView debug directory of ${filename} leaks ${leak.reason}: ${pdbPath}`,
          pdbPath,
        ),
      );
    }
  }

  return {
    errors,
    audit: {
      format: parsed.format,
      machine: parsed.machine,
      machineName: parsed.machineName,
      isDll: parsed.isDll,
      imports: parsed.imports,
      delayImports: parsed.delayImports,
      systemImports,
      resolvedInBundle,
      missingBundledDeps,
      pdbPaths: parsed.pdbPaths,
      leakedImports,
      leakedPdbPaths,
    },
  };
}

/**
 * Verifies a Windows Tauri bundle assembly (FFI + CRT + Swift/ICU runtime SHA-256 manifest,
 * zero unmanifested `.dll`s, pure-Node PE32/PE32+ import closure on `.exe` + `DSCoreFFI.dll` +
 * all bundled DLLs, architecture consistency, and zero leaked developer paths in manifest or RSDS PDB).
 */
export function verifyWindowsBundle(options) {
  const {
    binaryPath = null,
    bundleDir = null,
    ffiOutDir = null,
    manifestPath = null,
    configPath = null,
    repoRoot = null,
    skipFfiCheck = false,
  } = options ?? {};

  const errors = [];

  // 1. Load Windows bundle spec from tauri.windows.conf.json
  let spec = null;
  try {
    spec = loadRequiredBundleSpec("windows", { configPath, repoRoot });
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
    spec?.entries.find((e) => e.filename.toLowerCase() === "dscoreffi.dll")?.filename ?? "DSCoreFFI.dll";

  // 2. Validate target Windows `.exe` file existence / regular-file / non-symlink / non-empty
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
        errors.push(makeError("BINARY_MISSING", EXIT_CODES.BINARY_INVALID, `Target Windows binary not found: ${binaryPath}`));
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

  const rawBundleDir = bundleDir ?? ffiOutDir ?? null;
  if (rawBundleDir !== null) {
    try {
      assertNoNullByte(rawBundleDir, "--bundle-dir");
    } catch (err) {
      errors.push(err);
    }
  }

  const effectiveBundleDir = rawBundleDir
    ? path.resolve(rawBundleDir)
    : resolvedBinaryPath
      ? path.dirname(resolvedBinaryPath)
      : (spec?.defaultOutDir ?? null);

  // 3. Verify staged FFI + VC++ CRT + Swift/ICU runtime DLLs + manifest SHA-256 via stage-ffi-bundle.mjs
  let ffiCheck = null;
  const manifestLowerSet = new Set();
  const manifestLeaks = [];

  if (!skipFfiCheck) {
    ffiCheck = checkFfiBundle({
      platform: "windows",
      outDir: effectiveBundleDir,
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
      manifestLowerSet.add(file.filename.toLowerCase());
    }

    const effectiveManifestPath = manifestPath
      ? path.resolve(manifestPath)
      : ffiCheck.manifestPath ?? (effectiveBundleDir ? path.join(effectiveBundleDir, "ffi-bundle-manifest.windows.json") : null);

    if (effectiveManifestPath) {
      const leakScan = collectManifestLeakErrors(effectiveManifestPath);
      for (const err of leakScan.errors) {
        errors.push(err);
      }
      for (const item of leakScan.leakedFields) {
        manifestLeaks.push(item);
      }
    }
  }

  // 4. Index all `.dll` files on disk in effectiveBundleDir and reject unmanifested `.dll`s
  const { byLower: diskDllByLower, allDllEntries } = indexBundleDirDlls(effectiveBundleDir);
  const unmanifestedDlls = [];
  if (!skipFfiCheck && effectiveBundleDir) {
    for (const dll of allDllEntries) {
      if (!manifestLowerSet.has(dll.filename.toLowerCase())) {
        unmanifestedDlls.push(dll.filename);
        errors.push(
          makeError(
            "UNMANIFESTED_DLL_FILE",
            EXIT_CODES.FFI_STAGING_FAILED,
            `Windows bundle directory contains unmanifested DLL: ${dll.filename}`,
            dll.filename,
          ),
        );
      }
    }
  }

  // 5. Parse & audit target Windows `.exe` PE header, imports, and RSDS debug directory
  const binaryValid = resolvedBinaryPath !== null && binarySize !== null;
  let exePe = null;
  let binaryPeAudit = null;

  if (binaryValid) {
    const exeName = path.basename(resolvedBinaryPath);
    try {
      const exeBuf = readFileSync(resolvedBinaryPath);
      exePe = parsePeBinary(exeBuf, exeName);
    } catch (err) {
      const code = err?.code || "PE_PARSE_FAILED";
      const exitCode = PE_HEADER_ERROR_CODES.has(code)
        ? EXIT_CODES.BINARY_INVALID
        : EXIT_CODES.AUDIT_TOOL_ERROR;
      errors.push(makeError(code, exitCode, err?.message || String(err), exeName));
    }

    if (exePe) {
      if (exePe.isDll) {
        errors.push(
          makeError(
            "PE_EXE_IS_DLL",
            EXIT_CODES.PE_FORMAT_INVALID,
            `Target Windows executable '${exeName}' has IMAGE_FILE_DLL flag set (expected executable, not DLL)`,
            exeName,
          ),
        );
      }

      const combinedExeImports = combineUniqueImports(exePe);
      const hasFfiImport = combinedExeImports.some((dep) => isPrimaryFfiName(dep, primaryFfiFilename));
      if (!hasFfiImport) {
        errors.push(
          makeError(
            "FFI_NOT_IMPORTED",
            EXIT_CODES.FFI_LINK_MISSING,
            `Target Windows executable '${exeName}' does not import ${primaryFfiFilename}`,
            primaryFfiFilename,
          ),
        );
      }

      const auditRes = auditPeTargetImportsAndPdb({
        filename: exeName,
        parsed: exePe,
        isPrimaryExe: true,
        primaryFfiFilename,
        manifestLowerSet,
        diskDllByLower,
        skipFfiCheck,
      });
      for (const err of auditRes.errors) {
        errors.push(err);
      }
      binaryPeAudit = {
        ...auditRes.audit,
        hasFfiImport,
      };
    }
  }

  // 6. Audit DSCoreFFI.dll and EVERY bundled DLL (`role: "ffi"`, `"crt"`, `"runtime"`)
  const librariesAudit = [];
  const dllTargetsToAudit = [];
  if (!skipFfiCheck && effectiveBundleDir && ffiCheck && Array.isArray(ffiCheck.files)) {
    for (const file of ffiCheck.files) {
      dllTargetsToAudit.push({
        filename: file.filename,
        role: file.role,
        filePath: path.resolve(effectiveBundleDir, file.filename),
      });
    }
  } else if (skipFfiCheck && effectiveBundleDir) {
    for (const dll of allDllEntries) {
      const isFfi = isPrimaryFfiName(dll.filename, primaryFfiFilename);
      dllTargetsToAudit.push({
        filename: dll.filename,
        role: isFfi ? "ffi" : "runtime",
        filePath: dll.filePath,
      });
    }
  }

  for (const libTarget of dllTargetsToAudit) {
    const st = lstatSafe(libTarget.filePath);
    if (!st || st.isSymbolicLink() || !st.isFile() || st.size <= 0) {
      continue;
    }

    const libErrors = [];
    let parsedLib = null;
    try {
      const buf = readFileSync(libTarget.filePath);
      parsedLib = parsePeBinary(buf, libTarget.filename);
    } catch (err) {
      const code = err?.code || "PE_PARSE_FAILED";
      const exitCode = PE_HEADER_ERROR_CODES.has(code)
        ? EXIT_CODES.PE_FORMAT_INVALID
        : EXIT_CODES.AUDIT_TOOL_ERROR;
      libErrors.push(makeError(code, exitCode, err?.message || String(err), libTarget.filename));
    }

    let peReport = null;
    if (parsedLib) {
      if (!parsedLib.isDll) {
        libErrors.push(
          makeError(
            "DLL_NOT_A_DLL",
            EXIT_CODES.PE_FORMAT_INVALID,
            `Bundled Windows DLL '${libTarget.filename}' is missing IMAGE_FILE_DLL characteristic`,
            libTarget.filename,
          ),
        );
      }

      if (exePe && (parsedLib.machine !== exePe.machine || parsedLib.format !== exePe.format)) {
        libErrors.push(
          makeError(
            "PE_ARCH_MISMATCH",
            EXIT_CODES.PE_FORMAT_INVALID,
            `Architecture mismatch for '${libTarget.filename}' (${parsedLib.format}/${parsedLib.machineName}) vs target executable (${exePe.format}/${exePe.machineName})`,
            libTarget.filename,
          ),
        );
      }

      const auditRes = auditPeTargetImportsAndPdb({
        filename: libTarget.filename,
        parsed: parsedLib,
        isPrimaryExe: false,
        primaryFfiFilename,
        manifestLowerSet,
        diskDllByLower,
        skipFfiCheck,
      });
      for (const err of auditRes.errors) {
        libErrors.push(err);
      }
      peReport = auditRes.audit;
    }

    for (const err of libErrors) {
      errors.push(err);
    }

    librariesAudit.push({
      filename: libTarget.filename,
      role: libTarget.role,
      path: libTarget.filePath,
      ok: libErrors.length === 0,
      pe: peReport,
    });
  }

  const exitCode = selectExitCode(errors);

  return {
    schemaVersion: VERIFY_SCHEMA_VERSION,
    ok: errors.length === 0,
    exitCode,
    binary: {
      path: binaryPath,
      size: binarySize,
      valid: binaryValid && exePe !== null,
    },
    ffi: ffiCheck
      ? {
          ok: ffiCheck.ok && unmanifestedDlls.length === 0 && manifestLeaks.length === 0,
          configFile: ffiCheck.configFile ?? null,
          files: ffiCheck.files ?? [],
          unmanifestedDlls,
          manifestLeaks,
        }
      : { skipped: true },
    pe: binaryPeAudit,
    libraries: librariesAudit,
    errors,
  };
}

export function parseCliArgs(argv) {
  const opts = {
    binaryPath: null,
    bundleDir: null,
    manifestPath: null,
    configPath: null,
    skipFfiCheck: false,
    json: false,
    help: false,
  };

  const valueFlags = new Map([
    ["--binary", "binaryPath"],
    ["--bundle-dir", "bundleDir"],
    ["--ffi-out-dir", "bundleDir"],
    ["--out-dir", "bundleDir"],
    ["--manifest", "manifestPath"],
    ["--config", "configPath"],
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
  node app/scripts/verify-windows-bundle.mjs --binary <path> [options]

Options:
  --binary <path>        Path to the Windows Tauri .exe to audit (required)
  --bundle-dir <dir>     Directory containing staged DLLs & manifest (--ffi-out-dir / --out-dir aliases; defaults to binary directory)
  --manifest <file>      Override ffi-bundle-manifest.windows.json path
  --config <file>        Override app/src-tauri/tauri.windows.conf.json path
  --skip-ffi-check       Skip staged FFI manifest / SHA-256 verification
  --json                 Emit machine-readable JSON output
  -h, --help             Show this help text

Exit codes:
  0   All verification checks passed
  2   CLI argument / usage error
  10  Staged FFI/CRT/runtime missing, symlinked, empty, unmanifested .dll, or manifest/config invalid
  11  Staged DLL SHA-256 or byte-size mismatch
  12  Target .exe missing, symlinked, non-regular, empty, or invalid PE header
  13  PE format/characteristics/architecture invalid or mismatched
  14  Leaked developer/build path in manifest, PE RSDS/NB10 PDB path, or PE import string
  15  DSCoreFFI.dll missing from target .exe PE imports or not bundled
  16  One or more non-system imported DLLs missing from bundle directory / manifest
  17  Corrupt PE section, import, delay-import, or debug table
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
      io.stderr(`verify-windows-bundle: ${errorObj.message}\n`);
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
      io.stderr(`verify-windows-bundle: ${errorObj.message}\n`);
    }
    return EXIT_CODES.CLI_ERROR;
  }

  const result = verifyWindowsBundle({
    binaryPath: opts.binaryPath,
    bundleDir: opts.bundleDir,
    manifestPath: opts.manifestPath,
    configPath: opts.configPath,
    skipFfiCheck: opts.skipFfiCheck,
  });

  if (opts.json) {
    io.stdout(`${JSON.stringify(result, null, 2)}\n`);
  } else if (result.ok) {
    io.stdout(`[verify-windows-bundle] PASS: ${opts.binaryPath}\n`);
    if (result.pe) {
      io.stdout(`  - executable PE: ${result.pe.format}/${result.pe.machineName}, imports: ${result.pe.imports.length}, delayImports: ${result.pe.delayImports.length}\n`);
    }
    if (Array.isArray(result.libraries) && result.libraries.length > 0) {
      const runtimeCount = result.libraries.filter((l) => l.role === "runtime").length;
      const crtCount = result.libraries.filter((l) => l.role === "crt").length;
      const ffiCount = result.libraries.length - runtimeCount - crtCount;
      io.stdout(`  - bundled .dll audited: ${result.libraries.length} (${ffiCount} ffi + ${crtCount} crt + ${runtimeCount} runtime), leaked paths: 0, missing deps: 0\n`);
    }
  } else {
    io.stderr(`[verify-windows-bundle] FAIL (exit ${result.exitCode}):\n`);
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

#!/usr/bin/env node
// Cross-platform FFI bundle staging & verification tool for Tauri Linux/Windows packaging.
//
// Dynamically reads required FFI & runtime filenames from:
//   - app/src-tauri/tauri.linux.conf.json  (bundle.linux.deb.files & bundle.linux.appimage.files)
//   - app/src-tauri/tauri.windows.conf.json (bundle.resources)
//
// On Linux and Windows, when `--runtime-lib-dir` (or `--swift-lib-dir`) is supplied, also discovers
// and stages the transitive non-system Swift/ICU/runtime dependencies of the primary FFI library:
//   - Linux:   `libDSCoreFFI.so` via `readelf -d` (excluding glibc/libgcc/libstdc++/kernel base libs)
//   - Windows: `DSCoreFFI.dll` via pure-Node PE32/PE32+ import directory parsing (zero external tools,
//              works identically on macOS, Linux, and Windows; excludes Windows OS/UCRT/API-set/CRT libs)
// and records them with `role: "runtime"` and SHA-256 digests in the bundle manifest.
//
// Fail-closed on missing files, symlink sources/targets, empty files, path traversal,
// config drift, or SHA-256 / size mismatch against the generated bundle manifest.
// Uses Node.js built-in modules only (zero third-party dependencies).

import { spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import {
  copyFileSync,
  lstatSync,
  mkdirSync,
  readdirSync,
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
const SAFE_FILENAME_RE = /^[A-Za-z0-9_][A-Za-z0-9._-]*$/;
const SAFE_SONAME_RE = /^[A-Za-z0-9_][A-Za-z0-9._+-]*$/;
const SAFE_SHARED_LIB_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*\.so(?:\.[0-9A-Za-z._-]+)*$/;
const SAFE_WINDOWS_DLL_RE = /^[A-Za-z0-9_][A-Za-z0-9._-]*\.dll$/i;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
const WINDOWS_DRIVE_RE = /^[A-Za-z]:[\\/]/;

// Linux system base shared libraries provided by the target OS (glibc / libgcc / libstdc++ / loader).
// These MUST NOT be bundled into the app's `$ORIGIN` library directory.
export const LINUX_SYSTEM_BASE_LIB_PATTERNS = Object.freeze([
  /^libc\.so(?:\.[0-9]+)*$/,
  /^libm\.so(?:\.[0-9]+)*$/,
  /^libpthread\.so(?:\.[0-9]+)*$/,
  /^libdl\.so(?:\.[0-9]+)*$/,
  /^librt\.so(?:\.[0-9]+)*$/,
  /^libresolv\.so(?:\.[0-9]+)*$/,
  /^libutil\.so(?:\.[0-9]+)*$/,
  /^libnsl\.so(?:\.[0-9]+)*$/,
  /^libanl\.so(?:\.[0-9]+)*$/,
  /^libcrypt\.so(?:\.[0-9]+)*$/,
  /^libgcc_s\.so(?:\.[0-9]+)*$/,
  /^libstdc\+\+\.so(?:\.[0-9]+)*$/,
  /^libatomic\.so(?:\.[0-9]+)*$/,
  /^ld-linux(?:-[A-Za-z0-9_]+)*\.so(?:\.[0-9]+)*$/,
  /^ld-musl-[A-Za-z0-9_]+\.so(?:\.[0-9]+)*$/,
  /^linux-vdso\.so(?:\.[0-9]+)*$/,
  /^linux-gate\.so(?:\.[0-9]+)*$/,
]);

/**
 * Returns true if `filename` is a standard Linux base system library (glibc, libm, libstdc++,
 * libgcc_s, dynamic loader, or kernel vDSO) that must come from the target OS rather than the bundle.
 */
export function isLinuxSystemBaseLib(filename) {
  if (typeof filename !== "string") return false;
  const trimmed = filename.trim();
  if (trimmed.length === 0) return false;
  return LINUX_SYSTEM_BASE_LIB_PATTERNS.some((re) => re.test(trimmed));
}

/**
 * Parses `DT_NEEDED` shared library names from `readelf -d` / `llvm-readelf -d` output
 * (supports both English and localized `readelf` labels).
 */
export function parseElfNeededLibs(output) {
  const needed = [];
  let rawTagCount = 0;
  const lines = String(output ?? "").split(/\r?\n/);
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) continue;
    if (/^0x[0-9a-fA-F]+\s+\([A-Z0-9_]+\)/.test(line)) {
      rawTagCount += 1;
    }
    const match = line.match(/\(NEEDED\)\s+[^\[\n]*\[([^\]]*)\]/);
    if (match) {
      needed.push(match[1]);
    }
  }
  return { needed, rawTagCount };
}

function validateSafeSoname(name, label) {
  assertNoNullByte(name, label);
  if (
    name.length === 0 ||
    name === "." ||
    name === ".." ||
    name.includes("/") ||
    name.includes("\\") ||
    WINDOWS_DRIVE_RE.test(name) ||
    !SAFE_SONAME_RE.test(name)
  ) {
    throw makeError("PATH_TRAVERSAL", `${label} is not a safe flat library soname: ${name}`, name);
  }
}

function runReadelfDynamic(readelfBin, targetPath) {
  const env = { ...process.env, LC_ALL: "C", LANG: "C" };
  const proc = spawnSync(readelfBin, ["-d", targetPath], {
    encoding: "utf8",
    env,
  });
  if (proc.error) {
    throw makeError("READELF_FAILED", `${readelfBin}: ${proc.error.message}`, path.basename(targetPath));
  }
  if (proc.status !== 0) {
    const detail = (proc.stderr || proc.stdout || "").trim();
    throw makeError(
      "READELF_FAILED",
      `${readelfBin} -d ${path.basename(targetPath)} exited with code ${proc.status}: ${detail}`,
      path.basename(targetPath),
    );
  }
  return proc.stdout ?? "";
}

function normalizeDirList(value) {
  if (!value) return [];
  if (Array.isArray(value)) {
    return value.filter((v) => typeof v === "string" && v.trim() !== "");
  }
  if (typeof value === "string" && value.trim() !== "") {
    return [value];
  }
  return [];
}

/**
 * Discovers the transitive closure of non-system Linux shared library dependencies
 * (e.g. Swift runtime `.so` files) required by `primaryFfiPath` using `readelf -d`.
 */
export function collectLinuxRuntimeDeps(options) {
  const {
    primaryFfiPath,
    primaryFfiFilename = path.basename(primaryFfiPath),
    primaryInstallDir = "/usr/lib/matchsticks-driver-station",
    runtimeLibDirs = [],
    ffiDir = null,
    outDir = null,
    readelfBin = process.env.MDS_READELF_BIN || "readelf",
  } = options ?? {};

  const searchDirs = [];
  for (const dir of [...runtimeLibDirs, ...(ffiDir ? [ffiDir] : [])]) {
    const resolved = path.resolve(dir);
    if (!searchDirs.includes(resolved)) {
      searchDirs.push(resolved);
    }
  }

  const visited = new Set([primaryFfiFilename]);
  const queue = [{ filename: primaryFfiFilename, filePath: primaryFfiPath }];
  const discovered = [];
  const errors = [];

  while (queue.length > 0) {
    const current = queue.shift();
    let stdout;
    try {
      stdout = runReadelfDynamic(readelfBin, current.filePath);
    } catch (err) {
      errors.push(normalizeThrownError(err));
      continue;
    }

    const parsed = parseElfNeededLibs(stdout);
    if (parsed.rawTagCount === 0 && parsed.needed.length === 0) {
      errors.push(
        makeError(
          "READELF_UNPARSEABLE",
          `readelf -d returned no ELF dynamic section tags for ${current.filename}`,
          current.filename,
        ),
      );
      continue;
    }

    for (const rawDep of parsed.needed) {
      try {
        validateSafeSoname(rawDep, `DT_NEEDED of ${current.filename}`);
      } catch (err) {
        errors.push(normalizeThrownError(err));
        continue;
      }

      if (visited.has(rawDep)) continue;
      if (isLinuxSystemBaseLib(rawDep)) continue;
      visited.add(rawDep);

      try {
        validateSafeFilename(rawDep, `Linux runtime dependency of ${current.filename}`);
        if (!SAFE_SHARED_LIB_RE.test(rawDep)) {
          throw makeError(
            "INVALID_RUNTIME_DEP",
            `Non-system DT_NEEDED entry is not a valid shared library filename: ${rawDep}`,
            rawDep,
          );
        }
      } catch (err) {
        errors.push(normalizeThrownError(err));
        continue;
      }

      let foundPath = null;
      for (const dir of searchDirs) {
        const candidate = path.resolve(dir, rawDep);
        const rel = path.relative(dir, candidate);
        if (rel !== rawDep) continue;
        if (lstatSafe(candidate)) {
          foundPath = candidate;
          break;
        }
      }

      if (!foundPath) {
        errors.push(
          makeError(
            "MISSING_RUNTIME_DEP",
            `Required non-system shared library '${rawDep}' (needed by ${current.filename}) not found in runtime library search path(s)`,
            rawDep,
          ),
        );
        continue;
      }

      try {
        const st = validateRegularNonEmptyFile(foundPath, rawDep, "Linux runtime dependency source");
        const targetPath = outDir ? path.resolve(outDir, rawDep) : null;
        if (outDir && targetPath) {
          const relTarget = path.relative(outDir, targetPath);
          if (relTarget !== rawDep) {
            throw makeError("PATH_TRAVERSAL", `Target path escapes --out-dir: ${rawDep}`, rawDep);
          }
          const existingDst = lstatSafe(targetPath);
          if (existingDst) {
            if (existingDst.isSymbolicLink()) {
              throw makeError("SYMLINK_TARGET", `Refusing to overwrite symbolic link destination: ${rawDep}`, rawDep);
            }
            if (!existingDst.isFile()) {
              throw makeError("NOT_REGULAR_FILE", `Destination exists and is not a regular file: ${rawDep}`, rawDep);
            }
          }
        }

        const bundleTarget = path.posix.join(primaryInstallDir, rawDep);
        discovered.push({
          entry: {
            filename: rawDep,
            role: "runtime",
            configSource: null,
            defaultTargetPath: targetPath,
            bundleTarget,
            targetPath,
          },
          srcPath: foundPath,
          size: st.size,
        });
        queue.push({ filename: rawDep, filePath: foundPath });
      } catch (err) {
        errors.push(normalizeThrownError(err));
      }
    }
  }

  discovered.sort((a, b) => (a.entry.filename < b.entry.filename ? -1 : a.entry.filename > b.entry.filename ? 1 : 0));
  return { entries: discovered, errors };
}

// Windows OS / Win32 / UCRT / API-set / MSVC CRT system DLLs (case-insensitive).
// These MUST NOT be forged as `role: "runtime"` entries or searched in `--swift-lib-dir`.
// Note: VC++ CRT DLLs explicitly declared in `tauri.windows.conf.json` (`bundle.resources`)
// are still staged and verified under `role: "crt"`.
export const WINDOWS_SYSTEM_DLL_PATTERNS = Object.freeze([
  /^kernel32\.dll$/i,
  /^kernelbase\.dll$/i,
  /^ntdll\.dll$/i,
  /^advapi32\.dll$/i,
  /^user32\.dll$/i,
  /^gdi32\.dll$/i,
  /^gdiplus\.dll$/i,
  /^shell32\.dll$/i,
  /^shlwapi\.dll$/i,
  /^shcore\.dll$/i,
  /^comctl32\.dll$/i,
  /^comdlg32\.dll$/i,
  /^ole32\.dll$/i,
  /^oleaut32\.dll$/i,
  /^combase\.dll$/i,
  /^propsys\.dll$/i,
  /^uxtheme\.dll$/i,
  /^dwmapi\.dll$/i,
  /^imm32\.dll$/i,
  /^version\.dll$/i,
  /^psapi\.dll$/i,
  /^userenv\.dll$/i,
  /^wtsapi32\.dll$/i,
  /^powrprof\.dll$/i,
  /^cfgmgr32\.dll$/i,
  /^devobj\.dll$/i,
  /^winspool\.drv$/i,
  /^ws2_32\.dll$/i,
  /^iphlpapi\.dll$/i,
  /^dnsapi\.dll$/i,
  /^winhttp\.dll$/i,
  /^wininet\.dll$/i,
  /^netapi32\.dll$/i,
  /^mswsock\.dll$/i,
  /^dhcpcsvc\.dll$/i,
  /^wlanapi\.dll$/i,
  /^bcrypt\.dll$/i,
  /^bcryptprimitives\.dll$/i,
  /^ncrypt\.dll$/i,
  /^crypt32\.dll$/i,
  /^secur32\.dll$/i,
  /^sspicli\.dll$/i,
  /^wintrust\.dll$/i,
  /^schannel\.dll$/i,
  /^credui\.dll$/i,
  /^rpcrt4\.dll$/i,
  /^rtworkq\.dll$/i,
  /^setupapi\.dll$/i,
  /^hid\.dll$/i,
  /^xinput1_4\.dll$/i,
  /^xinput1_3\.dll$/i,
  /^xinput9_1_0\.dll$/i,
  /^dinput8\.dll$/i,
  /^winmm\.dll$/i,
  /^mmdevapi\.dll$/i,
  /^avrt\.dll$/i,
  /^ksuser\.dll$/i,
  /^bluetoothapis\.dll$/i,
  /^dbghelp\.dll$/i,
  /^imagehlp\.dll$/i,
  /^pdh\.dll$/i,
  /^wevtapi\.dll$/i,
  /^d3d11\.dll$/i,
  /^d3d12\.dll$/i,
  /^dxgi\.dll$/i,
  /^d2d1\.dll$/i,
  /^dwrite\.dll$/i,
  /^opengl32\.dll$/i,
  /^normaliz\.dll$/i,
  /^synchronization\.dll$/i,
  /^ucrtbase\.dll$/i,
  /^msvcrt\.dll$/i,
  /^vcruntime140(?:_[a-z0-9_]+)?\.dll$/i,
  /^msvcp140(?:_[a-z0-9_]+)?\.dll$/i,
  /^concrt140\.dll$/i,
  /^vcomp140\.dll$/i,
  /^api-ms-win-[a-z0-9-]+\.dll$/i,
  /^ext-ms-win-[a-z0-9-]+\.dll$/i,
]);

/**
 * Returns true if `filename` is a Windows OS, API-set, UCRT, or MSVC CRT system DLL
 * (case-insensitive). Non-system Swift/ICU/runtime DLLs (e.g. `swiftCore.dll`,
 * `Foundation.dll`, `_FoundationICU.dll`, `BlocksRuntime.dll`, `DSCoreFFI.dll`) return false.
 */
export function isWindowsSystemDll(filename) {
  if (typeof filename !== "string") return false;
  const trimmed = filename.trim();
  if (trimmed.length === 0) return false;
  return WINDOWS_SYSTEM_DLL_PATTERNS.some((re) => re.test(trimmed));
}

const PE_MACHINE_NAMES = Object.freeze({
  0x014c: "i386",
  0x8664: "amd64",
  0xaa64: "arm64",
  0x01c4: "armnt",
});

/**
 * Pure-Node PE32 / PE32+ binary parser (zero external tools; works identically on macOS, Linux, Windows).
 *
 * Parses MS-DOS header (`MZ`), PE signature (`PE\0\0`), COFF file header, Optional Header
 * (PE32 `0x10b` / PE32+ `0x20b`), Section Table, Import Directory Table (Data Directory 1),
 * Delay-Load Import Directory (Data Directory 13), and CodeView RSDS / NB10 Debug Directory
 * entries (Data Directory 6) for PDB path auditing.
 */
export function parsePeBinary(input, label = "PE binary") {
  const buf = Buffer.isBuffer(input)
    ? input
    : input instanceof Uint8Array
      ? Buffer.from(input.buffer, input.byteOffset, input.byteLength)
      : null;
  if (!buf) {
    throw makeError("PE_INVALID_INPUT", `${label}: expected Buffer or Uint8Array`, label);
  }
  if (buf.length < 64) {
    throw makeError("PE_TRUNCATED", `${label}: file too small for MS-DOS header (${buf.length} bytes)`, label);
  }
  if (buf.readUInt16LE(0) !== 0x5a4d) {
    throw makeError("PE_INVALID_MAGIC", `${label}: missing MS-DOS 'MZ' header magic`, label);
  }

  const peOffset = buf.readUInt32LE(0x3c);
  if (peOffset < 4 || peOffset + 24 > buf.length) {
    throw makeError("PE_TRUNCATED", `${label}: PE header offset (e_lfanew=0x${peOffset.toString(16)}) is out of bounds`, label);
  }
  if (
    buf[peOffset] !== 0x50 ||
    buf[peOffset + 1] !== 0x45 ||
    buf[peOffset + 2] !== 0x00 ||
    buf[peOffset + 3] !== 0x00
  ) {
    throw makeError("PE_INVALID_SIGNATURE", `${label}: missing 'PE\\0\\0' signature at 0x${peOffset.toString(16)}`, label);
  }

  const coffOffset = peOffset + 4;
  const machine = buf.readUInt16LE(coffOffset);
  const numberOfSections = buf.readUInt16LE(coffOffset + 2);
  const sizeOfOptionalHeader = buf.readUInt16LE(coffOffset + 16);
  const characteristics = buf.readUInt16LE(coffOffset + 18);
  const isDll = (characteristics & 0x2000) !== 0;
  const isExecutable = (characteristics & 0x0002) !== 0;

  const optOffset = coffOffset + 20;
  if (sizeOfOptionalHeader < 96 || optOffset + sizeOfOptionalHeader > buf.length) {
    throw makeError(
      "PE_INVALID_OPTIONAL_HEADER",
      `${label}: Optional Header size (${sizeOfOptionalHeader}) is invalid or truncated`,
      label,
    );
  }

  const optMagic = buf.readUInt16LE(optOffset);
  let format;
  let numRvaOffset;
  let dataDirRelOffset;
  let imageBase;
  if (optMagic === 0x010b) {
    format = "PE32";
    numRvaOffset = 92;
    dataDirRelOffset = 96;
    imageBase = BigInt(buf.readUInt32LE(optOffset + 28));
  } else if (optMagic === 0x020b) {
    format = "PE32+";
    numRvaOffset = 108;
    dataDirRelOffset = 112;
    if (sizeOfOptionalHeader < 112) {
      throw makeError(
        "PE_INVALID_OPTIONAL_HEADER",
        `${label}: PE32+ Optional Header too small (${sizeOfOptionalHeader} bytes)`,
        label,
      );
    }
    imageBase = buf.readBigUInt64LE(optOffset + 24);
  } else {
    throw makeError(
      "PE_UNSUPPORTED_MAGIC",
      `${label}: unsupported PE Optional Header magic 0x${optMagic.toString(16)}`,
      label,
    );
  }

  const sizeOfHeaders = buf.readUInt32LE(optOffset + 60);
  const numberOfRvaAndSizes = buf.readUInt32LE(optOffset + numRvaOffset);
  const maxDataDirs = Math.floor((sizeOfOptionalHeader - dataDirRelOffset) / 8);
  const dataDirCount = Math.min(numberOfRvaAndSizes, maxDataDirs, 16);
  const dataDirectories = [];
  for (let i = 0; i < dataDirCount; i += 1) {
    const dirOff = optOffset + dataDirRelOffset + i * 8;
    dataDirectories.push({
      virtualAddress: buf.readUInt32LE(dirOff),
      size: buf.readUInt32LE(dirOff + 4),
    });
  }

  const secTableOffset = optOffset + sizeOfOptionalHeader;
  if (numberOfSections > 96 || secTableOffset + numberOfSections * 40 > buf.length) {
    throw makeError(
      "PE_CORRUPT_SECTIONS",
      `${label}: section table (${numberOfSections} section(s)) is invalid or truncated`,
      label,
    );
  }

  const sections = [];
  for (let i = 0; i < numberOfSections; i += 1) {
    const sOff = secTableOffset + i * 40;
    const rawName = buf.subarray(sOff, sOff + 8);
    const nulIdx = rawName.indexOf(0);
    const name = (nulIdx === -1 ? rawName : rawName.subarray(0, nulIdx)).toString("ascii");
    sections.push({
      name,
      virtualSize: buf.readUInt32LE(sOff + 8),
      virtualAddress: buf.readUInt32LE(sOff + 12),
      sizeOfRawData: buf.readUInt32LE(sOff + 16),
      pointerToRawData: buf.readUInt32LE(sOff + 20),
    });
  }

  const rvaToFileOffset = (rva) => {
    for (const sec of sections) {
      const span = Math.max(sec.virtualSize, sec.sizeOfRawData);
      if (span === 0) continue;
      if (rva >= sec.virtualAddress && rva < sec.virtualAddress + span) {
        const delta = rva - sec.virtualAddress;
        if (delta < sec.sizeOfRawData && sec.pointerToRawData + delta < buf.length) {
          return sec.pointerToRawData + delta;
        }
        return null;
      }
    }
    if (rva < sizeOfHeaders && rva < buf.length) {
      return rva;
    }
    return null;
  };

  const readCString = (offset, contextLabel, maxLen = 4096) => {
    if (offset === null || offset < 0 || offset >= buf.length) {
      throw makeError("PE_CORRUPT_STRING", `${label}: out-of-bounds string offset for ${contextLabel}`, label);
    }
    const limit = Math.min(buf.length, offset + maxLen);
    let end = offset;
    while (end < limit && buf[end] !== 0x00) {
      end += 1;
    }
    if (end >= limit || buf[end] !== 0x00) {
      throw makeError("PE_CORRUPT_STRING", `${label}: unterminated string in ${contextLabel}`, label);
    }
    return buf.subarray(offset, end).toString("utf8");
  };

  // Data Directory 1: Import Directory Table (IMAGE_IMPORT_DESCRIPTOR, 20 bytes each)
  const imports = [];
  const seenImportsLower = new Set();
  if (dataDirectories.length > 1 && dataDirectories[1].virtualAddress !== 0) {
    const impDir = dataDirectories[1];
    const impOffset = rvaToFileOffset(impDir.virtualAddress);
    if (impOffset === null) {
      throw makeError(
        "PE_CORRUPT_IMPORT_DIR",
        `${label}: Import Directory RVA 0x${impDir.virtualAddress.toString(16)} is unmapped`,
        label,
      );
    }
    for (let i = 0; i < 4096; i += 1) {
      if (impDir.size > 0 && i * 20 >= impDir.size) break;
      const off = impOffset + i * 20;
      if (off + 20 > buf.length) {
        throw makeError("PE_CORRUPT_IMPORT_DIR", `${label}: truncated IMAGE_IMPORT_DESCRIPTOR entry`, label);
      }
      const origFirstThunk = buf.readUInt32LE(off);
      const timeDateStamp = buf.readUInt32LE(off + 4);
      const forwarderChain = buf.readUInt32LE(off + 8);
      const nameRva = buf.readUInt32LE(off + 12);
      const firstThunk = buf.readUInt32LE(off + 16);
      if (
        origFirstThunk === 0 &&
        timeDateStamp === 0 &&
        forwarderChain === 0 &&
        nameRva === 0 &&
        firstThunk === 0
      ) {
        break;
      }
      if (nameRva === 0) {
        throw makeError("PE_CORRUPT_IMPORT_DIR", `${label}: import descriptor has zero Name RVA`, label);
      }
      const nameOff = rvaToFileOffset(nameRva);
      if (nameOff === null) {
        throw makeError(
          "PE_CORRUPT_IMPORT_DIR",
          `${label}: import DLL Name RVA 0x${nameRva.toString(16)} is unmapped`,
          label,
        );
      }
      const dllName = readCString(nameOff, "Import Directory DLL name");
      if (dllName.length === 0) {
        throw makeError("PE_CORRUPT_IMPORT_DIR", `${label}: import descriptor contains empty DLL name`, label);
      }
      const lower = dllName.toLowerCase();
      if (!seenImportsLower.has(lower)) {
        seenImportsLower.add(lower);
        imports.push(dllName);
      }
    }
  }

  // Data Directory 13: Delay-Load Import Directory (ImgDelayDescr, 32 bytes each)
  const delayImports = [];
  const seenDelayLower = new Set();
  if (dataDirectories.length > 13 && dataDirectories[13].virtualAddress !== 0) {
    const delayDir = dataDirectories[13];
    const delayOffset = rvaToFileOffset(delayDir.virtualAddress);
    if (delayOffset === null) {
      throw makeError(
        "PE_CORRUPT_DELAY_IMPORT_DIR",
        `${label}: Delay-Load Import Directory RVA 0x${delayDir.virtualAddress.toString(16)} is unmapped`,
        label,
      );
    }
    for (let i = 0; i < 4096; i += 1) {
      if (delayDir.size > 0 && i * 32 >= delayDir.size) break;
      const off = delayOffset + i * 32;
      if (off + 32 > buf.length) {
        throw makeError("PE_CORRUPT_DELAY_IMPORT_DIR", `${label}: truncated ImgDelayDescr entry`, label);
      }
      let allZero = true;
      for (let j = 0; j < 8; j += 1) {
        if (buf.readUInt32LE(off + j * 4) !== 0) {
          allZero = false;
          break;
        }
      }
      if (allZero) break;
      const grAttrs = buf.readUInt32LE(off);
      const rawName = buf.readUInt32LE(off + 4);
      if (rawName === 0) {
        throw makeError("PE_CORRUPT_DELAY_IMPORT_DIR", `${label}: delay-load descriptor has zero DLL name address`, label);
      }
      let nameRva;
      if ((grAttrs & 1) !== 0) {
        nameRva = rawName;
      } else {
        const diff = BigInt(rawName) - imageBase;
        if (diff < 0n || diff > 0xffffffffn) {
          throw makeError(
            "PE_CORRUPT_DELAY_IMPORT_DIR",
            `${label}: legacy delay-load VA 0x${rawName.toString(16)} is below ImageBase`,
            label,
          );
        }
        nameRva = Number(diff);
      }
      const nameOff = rvaToFileOffset(nameRva);
      if (nameOff === null) {
        throw makeError(
          "PE_CORRUPT_DELAY_IMPORT_DIR",
          `${label}: delay-load DLL Name RVA 0x${nameRva.toString(16)} is unmapped`,
          label,
        );
      }
      const dllName = readCString(nameOff, "Delay-Load Import DLL name");
      if (dllName.length === 0) {
        throw makeError("PE_CORRUPT_DELAY_IMPORT_DIR", `${label}: delay-load descriptor contains empty DLL name`, label);
      }
      const lower = dllName.toLowerCase();
      if (!seenDelayLower.has(lower)) {
        seenDelayLower.add(lower);
        delayImports.push(dllName);
      }
    }
  }

  // Data Directory 6: Debug Directory (IMAGE_DEBUG_DIRECTORY, 28 bytes each; Type 2 = CodeView RSDS/NB10)
  const debugEntries = [];
  const pdbPaths = [];
  if (dataDirectories.length > 6 && dataDirectories[6].virtualAddress !== 0 && dataDirectories[6].size > 0) {
    const dbgDir = dataDirectories[6];
    const dbgOffset = rvaToFileOffset(dbgDir.virtualAddress);
    if (dbgOffset === null) {
      throw makeError(
        "PE_CORRUPT_DEBUG_DIR",
        `${label}: Debug Directory RVA 0x${dbgDir.virtualAddress.toString(16)} is unmapped`,
        label,
      );
    }
    const entryCount = Math.floor(dbgDir.size / 28);
    if (entryCount > 256 || dbgOffset + entryCount * 28 > buf.length) {
      throw makeError("PE_CORRUPT_DEBUG_DIR", `${label}: truncated IMAGE_DEBUG_DIRECTORY table`, label);
    }
    for (let i = 0; i < entryCount; i += 1) {
      const off = dbgOffset + i * 28;
      const type = buf.readUInt32LE(off + 12);
      const sizeOfData = buf.readUInt32LE(off + 16);
      const addressOfRawData = buf.readUInt32LE(off + 20);
      const pointerToRawData = buf.readUInt32LE(off + 24);
      if (type !== 2 || sizeOfData === 0) {
        debugEntries.push({ type, codeViewSignature: null, pdbPath: null });
        continue;
      }
      const rawOff = pointerToRawData !== 0
        ? pointerToRawData
        : addressOfRawData !== 0
          ? rvaToFileOffset(addressOfRawData)
          : null;
      if (rawOff === null || rawOff + sizeOfData > buf.length) {
        throw makeError("PE_CORRUPT_DEBUG_DIR", `${label}: CodeView debug entry raw data is out of bounds`, label);
      }
      if (sizeOfData < 4) {
        debugEntries.push({ type, codeViewSignature: null, pdbPath: null });
        continue;
      }
      const sig = buf.subarray(rawOff, rawOff + 4).toString("ascii");
      let pdbPath = null;
      if (sig === "RSDS" && sizeOfData >= 25) {
        const slice = buf.subarray(rawOff + 24, rawOff + sizeOfData);
        const nul = slice.indexOf(0);
        pdbPath = (nul === -1 ? slice : slice.subarray(0, nul)).toString("utf8");
      } else if (sig === "NB10" && sizeOfData >= 17) {
        const slice = buf.subarray(rawOff + 16, rawOff + sizeOfData);
        const nul = slice.indexOf(0);
        pdbPath = (nul === -1 ? slice : slice.subarray(0, nul)).toString("utf8");
      }
      debugEntries.push({ type, codeViewSignature: sig, pdbPath });
      if (pdbPath !== null && pdbPath.length > 0) {
        pdbPaths.push(pdbPath);
      }
    }
  }

  return {
    format,
    machine,
    machineName: PE_MACHINE_NAMES[machine] ?? `0x${machine.toString(16)}`,
    isDll,
    isExecutable,
    characteristics,
    sections,
    imports,
    delayImports,
    debugEntries,
    pdbPaths,
  };
}

/**
 * Convenience wrapper returning PE import names (`imports` + `delayImports`) from a PE32/PE32+ buffer.
 */
export function parsePeImports(input, label = "PE binary") {
  const parsed = parsePeBinary(input, label);
  return {
    format: parsed.format,
    machine: parsed.machine,
    machineName: parsed.machineName,
    isDll: parsed.isDll,
    imports: parsed.imports,
    delayImports: parsed.delayImports,
  };
}

function findFileCaseInsensitive(dir, targetName) {
  const exactPath = path.resolve(dir, targetName);
  const relExact = path.relative(dir, exactPath);
  if (relExact === targetName && lstatSafe(exactPath)) {
    return { filename: targetName, filePath: exactPath };
  }
  const targetLower = targetName.toLowerCase();
  const matches = [];
  for (const name of readdirSync(dir).sort()) {
    if (name.toLowerCase() === targetLower) {
      matches.push(name);
    }
  }
  if (matches.length > 1) {
    throw makeError(
      "AMBIGUOUS_RUNTIME_DEP",
      `Ambiguous case-colliding Windows runtime DLL entries for '${targetName}': ${matches.join(", ")}`,
      targetName,
    );
  }
  if (matches.length === 1) {
    const actualName = matches[0];
    const candidate = path.resolve(dir, actualName);
    if (path.relative(dir, candidate) === actualName) {
      return { filename: actualName, filePath: candidate };
    }
  }
  return null;
}

/**
 * Discovers the transitive closure of non-system Windows DLL dependencies
 * (e.g. Swift / ICU runtime DLLs) required by `DSCoreFFI.dll` using the pure-Node
 * PE32/PE32+ import directory parser (zero external tools; works on macOS, Linux, and Windows).
 */
export function collectWindowsRuntimeDeps(options) {
  const {
    primaryFfiPath,
    primaryFfiFilename = path.basename(primaryFfiPath),
    knownBundledNamesLower = new Set(),
    runtimeLibDirs = [],
    ffiDir = null,
    outDir = null,
  } = options ?? {};

  const searchDirs = [];
  for (const dir of [...runtimeLibDirs, ...(ffiDir ? [ffiDir] : [])]) {
    const resolved = path.resolve(dir);
    if (!searchDirs.includes(resolved)) {
      searchDirs.push(resolved);
    }
  }

  const visitedLower = new Set([primaryFfiFilename.toLowerCase()]);
  for (const name of knownBundledNamesLower) {
    visitedLower.add(String(name).toLowerCase());
  }
  const queue = [{ filename: primaryFfiFilename, filePath: primaryFfiPath }];
  const discovered = [];
  const errors = [];

  while (queue.length > 0) {
    const current = queue.shift();
    let parsed;
    try {
      const data = readFileSync(current.filePath);
      parsed = parsePeBinary(data, current.filename);
    } catch (err) {
      errors.push(normalizeThrownError(err));
      continue;
    }

    const combinedImports = [];
    const seenLocal = new Set();
    for (const dep of [...parsed.imports, ...parsed.delayImports]) {
      const lower = dep.toLowerCase();
      if (!seenLocal.has(lower)) {
        seenLocal.add(lower);
        combinedImports.push(dep);
      }
    }

    for (const rawDep of combinedImports) {
      try {
        validateSafeFilename(rawDep, `PE import of ${current.filename}`);
      } catch (err) {
        errors.push(normalizeThrownError(err));
        continue;
      }

      const lowerDep = rawDep.toLowerCase();
      if (visitedLower.has(lowerDep)) continue;
      if (isWindowsSystemDll(rawDep)) continue;
      visitedLower.add(lowerDep);

      if (!SAFE_WINDOWS_DLL_RE.test(rawDep)) {
        errors.push(
          makeError(
            "INVALID_RUNTIME_DEP",
            `Non-system PE import is not a valid Windows DLL filename: ${rawDep}`,
            rawDep,
          ),
        );
        continue;
      }

      let found = null;
      try {
        for (const dir of searchDirs) {
          const hit = findFileCaseInsensitive(dir, rawDep);
          if (hit) {
            found = hit;
            break;
          }
        }
      } catch (err) {
        errors.push(normalizeThrownError(err));
        continue;
      }

      if (!found) {
        errors.push(
          makeError(
            "MISSING_RUNTIME_DEP",
            `Required non-system Windows DLL '${rawDep}' (imported by ${current.filename}) not found in runtime library search path(s)`,
            rawDep,
          ),
        );
        continue;
      }

      try {
        validateSafeFilename(found.filename, `Windows runtime dependency of ${current.filename}`);
        const st = validateRegularNonEmptyFile(found.filePath, found.filename, "Windows runtime dependency source");
        const targetPath = outDir ? path.resolve(outDir, found.filename) : null;
        if (outDir && targetPath) {
          const relTarget = path.relative(outDir, targetPath);
          if (relTarget !== found.filename) {
            throw makeError("PATH_TRAVERSAL", `Target path escapes --out-dir: ${found.filename}`, found.filename);
          }
          const existingDst = lstatSafe(targetPath);
          if (existingDst) {
            if (existingDst.isSymbolicLink()) {
              throw makeError("SYMLINK_TARGET", `Refusing to overwrite symbolic link destination: ${found.filename}`, found.filename);
            }
            if (!existingDst.isFile()) {
              throw makeError("NOT_REGULAR_FILE", `Destination exists and is not a regular file: ${found.filename}`, found.filename);
            }
          }
        }

        discovered.push({
          entry: {
            filename: found.filename,
            role: "runtime",
            configSource: null,
            defaultTargetPath: targetPath,
            bundleTarget: found.filename,
            targetPath,
          },
          srcPath: found.filePath,
          size: st.size,
        });
        queue.push({ filename: found.filename, filePath: found.filePath });
      } catch (err) {
        errors.push(normalizeThrownError(err));
      }
    }
  }

  discovered.sort((a, b) => (a.entry.filename < b.entry.filename ? -1 : a.entry.filename > b.entry.filename ? 1 : 0));
  return { entries: discovered, errors };
}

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
  const {
    platform,
    ffiDir,
    crtDir = null,
    runtimeLibDir = null,
    readelfBin = process.env.MDS_READELF_BIN || "readelf",
    outDir = null,
    configPath = null,
    manifestPath: manifestOpt = null,
    repoRoot = null,
  } = options;
  const errors = [];
  const rawRuntimeLibDirs = normalizeDirList(runtimeLibDir);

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
  const runtimeLibDirsAbs = rawRuntimeLibDirs.map((dir) => path.resolve(dir));

  try {
    ensureRealDirectoryExists(ffiDirAbs, "--ffi-dir");
    if (crtDirAbs) ensureRealDirectoryExists(crtDirAbs, "--crt-dir");
    for (const dir of runtimeLibDirsAbs) {
      ensureRealDirectoryExists(dir, "--runtime-lib-dir");
    }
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
  if (platform === "linux" && runtimeLibDirsAbs.length > 0 && errors.length === 0) {
    const primaryValidated = validatedSources.find(({ entry }) => isPrimaryFfiFilename("linux", entry.filename));
    if (primaryValidated) {
      const primaryInstallDir = path.posix.dirname(primaryValidated.entry.bundleTarget);
      const collected = collectLinuxRuntimeDeps({
        primaryFfiPath: primaryValidated.srcPath,
        primaryFfiFilename: primaryValidated.entry.filename,
        primaryInstallDir,
        runtimeLibDirs: runtimeLibDirsAbs,
        ffiDir: ffiDirAbs,
        outDir: targets.effectiveOutDir,
        readelfBin,
      });
      for (const err of collected.errors) {
        errors.push(err);
      }
      const existingNames = new Set(validatedSources.map(({ entry }) => entry.filename));
      for (const runtimeItem of collected.entries) {
        if (!existingNames.has(runtimeItem.entry.filename)) {
          existingNames.add(runtimeItem.entry.filename);
          validatedSources.push(runtimeItem);
        }
      }
      validatedSources.sort((a, b) => (a.entry.filename < b.entry.filename ? -1 : a.entry.filename > b.entry.filename ? 1 : 0));
    }
  } else if (platform === "windows" && runtimeLibDirsAbs.length > 0 && errors.length === 0) {
    const primaryValidated = validatedSources.find(({ entry }) => isPrimaryFfiFilename("windows", entry.filename));
    if (primaryValidated) {
      const existingNamesLower = new Set(validatedSources.map(({ entry }) => entry.filename.toLowerCase()));
      const collected = collectWindowsRuntimeDeps({
        primaryFfiPath: primaryValidated.srcPath,
        primaryFfiFilename: primaryValidated.entry.filename,
        knownBundledNamesLower: existingNamesLower,
        runtimeLibDirs: runtimeLibDirsAbs,
        ffiDir: ffiDirAbs,
        outDir: targets.effectiveOutDir,
      });
      for (const err of collected.errors) {
        errors.push(err);
      }
      for (const runtimeItem of collected.entries) {
        const lower = runtimeItem.entry.filename.toLowerCase();
        if (!existingNamesLower.has(lower)) {
          existingNamesLower.add(lower);
          validatedSources.push(runtimeItem);
        }
      }
      validatedSources.sort((a, b) => (a.entry.filename < b.entry.filename ? -1 : a.entry.filename > b.entry.filename ? 1 : 0));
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
  const seenManifestLower = new Set();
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
          const lowerName = item.filename.toLowerCase();
          if (manifestByFilename.has(item.filename) || (platform === "windows" && seenManifestLower.has(lowerName))) {
            errors.push(makeError("DUPLICATE_MANIFEST_ENTRY", `Duplicate manifest entry: ${item.filename}`, item.filename));
            continue;
          }
          seenManifestLower.add(lowerName);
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
  const primaryLinuxEntry = platform === "linux"
    ? targets.resolvedEntries.find((e) => isPrimaryFfiFilename("linux", e.filename)) ?? null
    : null;
  const primaryLinuxInstallDir = primaryLinuxEntry
    ? path.posix.dirname(primaryLinuxEntry.bundleTarget)
    : null;
  const extraRuntimeEntries = [];

  for (const [name, item] of manifestByFilename.entries()) {
    if (requiredNames.has(name)) continue;
    if (platform === "linux" && item.role === "runtime") {
      if (!SAFE_SHARED_LIB_RE.test(name)) {
        errors.push(
          makeError(
            "INVALID_RUNTIME_ENTRY",
            `Manifest Linux runtime entry is not a valid shared library filename: ${name}`,
            name,
          ),
        );
        continue;
      }
      if (isLinuxSystemBaseLib(name)) {
        errors.push(
          makeError(
            "INVALID_RUNTIME_ENTRY",
            `Manifest Linux runtime entry must not bundle system base library: ${name}`,
            name,
          ),
        );
        continue;
      }
      const expectedTarget = primaryLinuxInstallDir ? path.posix.join(primaryLinuxInstallDir, name) : null;
      if (typeof item.bundleTarget !== "string" || (expectedTarget && item.bundleTarget !== expectedTarget)) {
        errors.push(
          makeError(
            "INVALID_MANIFEST_TARGET",
            `Manifest Linux runtime entry '${name}' has invalid bundleTarget '${String(item.bundleTarget)}' (expected '${expectedTarget}')`,
            name,
          ),
        );
        continue;
      }
      const targetPath = path.resolve(targets.effectiveOutDir, name);
      if (path.relative(targets.effectiveOutDir, targetPath) !== name) {
        errors.push(makeError("PATH_TRAVERSAL", `Target path escapes staged directory: ${name}`, name));
        continue;
      }
      extraRuntimeEntries.push({
        filename: name,
        role: "runtime",
        configSource: null,
        bundleTarget: item.bundleTarget,
        targetPath,
      });
    } else if (platform === "windows" && item.role === "runtime") {
      if (!SAFE_WINDOWS_DLL_RE.test(name)) {
        errors.push(
          makeError(
            "INVALID_RUNTIME_ENTRY",
            `Manifest Windows runtime entry is not a valid DLL filename: ${name}`,
            name,
          ),
        );
        continue;
      }
      if (isWindowsSystemDll(name)) {
        errors.push(
          makeError(
            "INVALID_RUNTIME_ENTRY",
            `Manifest Windows runtime entry must not bundle system/CRT library: ${name}`,
            name,
          ),
        );
        continue;
      }
      if (typeof item.bundleTarget !== "string" || item.bundleTarget !== name) {
        errors.push(
          makeError(
            "INVALID_MANIFEST_TARGET",
            `Manifest Windows runtime entry '${name}' has invalid bundleTarget '${String(item.bundleTarget)}' (expected '${name}')`,
            name,
          ),
        );
        continue;
      }
      if (item.configSource !== null && item.configSource !== undefined) {
        errors.push(
          makeError(
            "INVALID_RUNTIME_ENTRY",
            `Manifest Windows runtime entry '${name}' must not set configSource`,
            name,
          ),
        );
        continue;
      }
      const targetPath = path.resolve(targets.effectiveOutDir, name);
      if (path.relative(targets.effectiveOutDir, targetPath) !== name) {
        errors.push(makeError("PATH_TRAVERSAL", `Target path escapes staged directory: ${name}`, name));
        continue;
      }
      extraRuntimeEntries.push({
        filename: name,
        role: "runtime",
        configSource: null,
        bundleTarget: item.bundleTarget,
        targetPath,
      });
    } else {
      errors.push(makeError("UNEXPECTED_MANIFEST_ENTRY", `Manifest contains unexpected file not in Tauri config: ${name}`, name));
    }
  }

  const allEntriesToVerify = [...targets.resolvedEntries, ...extraRuntimeEntries].sort((a, b) =>
    a.filename < b.filename ? -1 : a.filename > b.filename ? 1 : 0,
  );

  for (const entry of allEntriesToVerify) {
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
    runtimeLibDir: [],
    readelfBin: null,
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
    ["--readelf", "readelfBin"],
    ["--out-dir", "outDir"],
    ["--config", "configPath"],
    ["--manifest", "manifestPath"],
  ]);
  const multiValueFlags = new Map([
    ["--runtime-lib-dir", "runtimeLibDir"],
    ["--swift-lib-dir", "runtimeLibDir"],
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
    const multiField = multiValueFlags.get(flag);
    if (!field && !multiField) {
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
    if (multiField) {
      opts[multiField].push(value);
    } else {
      opts[field] = value;
    }
  }

  return opts;
}

const USAGE_TEXT = `Usage:
  node app/scripts/stage-ffi-bundle.mjs --platform <linux|windows> --ffi-dir <dir> [--crt-dir <dir>] [--runtime-lib-dir <dir>] [--readelf <bin>] [--out-dir <dir>] [--manifest <file>] [--config <file>] [--json]
  node app/scripts/stage-ffi-bundle.mjs --check --platform <linux|windows> [--out-dir <dir>] [--manifest <file>] [--config <file>] [--json]

Options:
  --platform <linux|windows>  Target packaging platform (reads tauri.<platform>.conf.json)
  --ffi-dir <dir>             Directory containing built DSCoreFFI library (.so / .dll)
  --crt-dir <dir>             Directory containing Windows VC++ CRT redistributable DLLs
  --runtime-lib-dir <dir>     Directory containing Swift/runtime deps (.so on Linux, .dll on Windows; --swift-lib-dir alias; repeatable)
  --readelf <bin>             Override readelf executable for Linux runtime dependency discovery (or env MDS_READELF_BIN)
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

  const result = opts.check
    ? checkFfiBundle(opts)
    : stageFfiBundle({
        ...opts,
        readelfBin: opts.readelfBin ?? (process.env.MDS_READELF_BIN || "readelf"),
      });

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

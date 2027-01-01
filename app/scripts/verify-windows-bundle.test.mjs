// app/scripts/verify-windows-bundle.test.mjs — Windows Tauri 打包 PE32/PE32+ 审计、RSDS 隐私与传递运行库离线单元测试。
//
// 仅使用 Node 内置模块，100% 离线、零外部工具（无需 dumpbin/objdump），在 macOS / Linux / Windows 行为一致。
// 运行：node --test app/scripts/verify-windows-bundle.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  checkFfiBundle,
  isWindowsSystemDll,
  parsePeBinary,
  parsePeImports,
  stageFfiBundle,
} from "./stage-ffi-bundle.mjs";
import {
  EXIT_CODES,
  VERIFY_SCHEMA_VERSION,
  detectLeakedDeveloperPath,
  parseCliArgs,
  verifyWindowsBundle,
} from "./verify-windows-bundle.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const VERIFY_SCRIPT = path.join(__dirname, "verify-windows-bundle.mjs");

const WINDOWS_CRT_DLLS = [
  "msvcp140.dll",
  "msvcp140_1.dll",
  "msvcp140_2.dll",
  "msvcp140_atomic_wait.dll",
  "concrt140.dll",
  "vcruntime140.dll",
  "vcruntime140_1.dll",
];

function withTempDir(fn) {
  const dir = mkdtempSync(path.join(os.tmpdir(), "mds-verify-windows-bundle-"));
  try {
    return fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/**
 * 构造符合 Microsoft PE/COFF 规范的最小 PE32+ / PE32 二进制缓冲，支持：
 * - Import Directory Table (Data Directory 1)
 * - Delay-Load Import Directory (Data Directory 13)
 * - CodeView Debug Directory (Data Directory 6: RSDS / NB10 PDB 路径)
 */
function buildSyntheticPeBinary({
  pe32Plus = true,
  isDll = false,
  machine = pe32Plus ? 0x8664 : 0x014c,
  imports = [],
  delayImports = [],
  pdbPath = null,
  codeViewSignature = "RSDS",
  padSalt = "",
} = {}) {
  const sectionVa = 0x1000;
  const rawOffset = 0x200;
  const chunks = [];
  let cursor = 0;

  const align4 = () => {
    const rem = cursor % 4;
    if (rem !== 0) {
      const pad = 4 - rem;
      chunks.push(Buffer.alloc(pad));
      cursor += pad;
    }
  };
  const pushBuf = (b) => {
    const off = cursor;
    chunks.push(b);
    cursor += b.length;
    return off;
  };
  const pushCString = (s) => pushBuf(Buffer.from(`${s}\0`, "utf8"));

  // 1. Import Directory Table (Data Directory 1)
  let importDirVa = 0;
  let importDirSize = 0;
  if (imports.length > 0) {
    align4();
    const tableOffset = cursor;
    const tableLen = (imports.length + 1) * 20;
    const tableBuf = Buffer.alloc(tableLen);
    pushBuf(tableBuf);
    for (let i = 0; i < imports.length; i += 1) {
      const nameOff = pushCString(imports[i]);
      // Name RVA at descriptor + 12, non-zero FirstThunk at +16
      tableBuf.writeUInt32LE(sectionVa + nameOff, i * 20 + 12);
      tableBuf.writeUInt32LE(sectionVa + 0x800 + i * 8, i * 20 + 16);
    }
    importDirVa = sectionVa + tableOffset;
    importDirSize = tableLen;
  }

  // 2. Delay-Load Import Directory (Data Directory 13)
  let delayDirVa = 0;
  let delayDirSize = 0;
  if (delayImports.length > 0) {
    align4();
    const tableOffset = cursor;
    const tableLen = (delayImports.length + 1) * 32;
    const tableBuf = Buffer.alloc(tableLen);
    pushBuf(tableBuf);
    for (let i = 0; i < delayImports.length; i += 1) {
      const nameOff = pushCString(delayImports[i]);
      // grAttrs = 1 (dlattrRva), rvaDLLName at +4
      tableBuf.writeUInt32LE(1, i * 32);
      tableBuf.writeUInt32LE(sectionVa + nameOff, i * 32 + 4);
    }
    delayDirVa = sectionVa + tableOffset;
    delayDirSize = tableLen;
  }

  // 3. Debug Directory (Data Directory 6, Type = 2 CodeView RSDS/NB10)
  let debugDirVa = 0;
  let debugDirSize = 0;
  if (typeof pdbPath === "string") {
    align4();
    const dbgTableOffset = cursor;
    const dbgEntry = Buffer.alloc(28);
    pushBuf(dbgEntry);

    align4();
    const cvOffset = cursor;
    let cvRecord;
    const pdbBytes = Buffer.from(`${pdbPath}\0`, "utf8");
    if (codeViewSignature === "NB10") {
      cvRecord = Buffer.alloc(16 + pdbBytes.length);
      cvRecord.write("NB10", 0, "ascii");
      cvRecord.writeUInt32LE(1, 12); // Age
      pdbBytes.copy(cvRecord, 16);
    } else {
      cvRecord = Buffer.alloc(24 + pdbBytes.length);
      cvRecord.write("RSDS", 0, "ascii");
      cvRecord.writeUInt32LE(0x11223344, 4); // GUID bytes
      cvRecord.writeUInt32LE(1, 20); // Age
      pdbBytes.copy(cvRecord, 24);
    }
    pushBuf(cvRecord);

    dbgEntry.writeUInt32LE(2, 12); // IMAGE_DEBUG_TYPE_CODEVIEW
    dbgEntry.writeUInt32LE(cvRecord.length, 16); // SizeOfData
    dbgEntry.writeUInt32LE(sectionVa + cvOffset, 20); // AddressOfRawData
    dbgEntry.writeUInt32LE(rawOffset + cvOffset, 24); // PointerToRawData

    debugDirVa = sectionVa + dbgTableOffset;
    debugDirSize = 28;
  }

  if (padSalt) {
    pushCString(padSalt);
  }

  const rdataRaw = Buffer.concat(chunks);
  const virtualSize = Math.max(rdataRaw.length, 16);
  const alignedRawSize = Math.max(0x200, Math.ceil(rdataRaw.length / 0x200) * 0x200);
  const totalSize = rawOffset + alignedRawSize;
  const pe = Buffer.alloc(totalSize);

  // MS-DOS Header
  pe.write("MZ", 0, "ascii");
  const peOffset = 0x40;
  pe.writeUInt32LE(peOffset, 0x3c);

  // PE\0\0 Signature
  pe.write("PE\0\0", peOffset, "ascii");

  // COFF File Header (20 bytes)
  const coffOffset = peOffset + 4;
  const optSize = pe32Plus ? 240 : 224;
  pe.writeUInt16LE(machine, coffOffset);
  pe.writeUInt16LE(1, coffOffset + 2); // NumberOfSections
  pe.writeUInt16LE(optSize, coffOffset + 16);
  pe.writeUInt16LE(isDll ? 0x2022 : 0x0022, coffOffset + 18); // IMAGE_FILE_DLL | EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE

  // Optional Header
  const optOffset = coffOffset + 20;
  pe.writeUInt16LE(pe32Plus ? 0x020b : 0x010b, optOffset);
  if (pe32Plus) {
    pe.writeBigUInt64LE(0x140000000n, optOffset + 24);
  } else {
    pe.writeUInt32LE(0x00400000, optOffset + 28);
  }
  pe.writeUInt32LE(0x1000, optOffset + 32); // SectionAlignment
  pe.writeUInt32LE(0x200, optOffset + 36); // FileAlignment
  pe.writeUInt32LE(0x2000, optOffset + 56); // SizeOfImage
  pe.writeUInt32LE(rawOffset, optOffset + 60); // SizeOfHeaders

  const numRvaOff = optOffset + (pe32Plus ? 108 : 92);
  const dataDirBase = optOffset + (pe32Plus ? 112 : 96);
  pe.writeUInt32LE(16, numRvaOff);

  if (importDirVa !== 0) {
    pe.writeUInt32LE(importDirVa, dataDirBase + 1 * 8);
    pe.writeUInt32LE(importDirSize, dataDirBase + 1 * 8 + 4);
  }
  if (debugDirVa !== 0) {
    pe.writeUInt32LE(debugDirVa, dataDirBase + 6 * 8);
    pe.writeUInt32LE(debugDirSize, dataDirBase + 6 * 8 + 4);
  }
  if (delayDirVa !== 0) {
    pe.writeUInt32LE(delayDirVa, dataDirBase + 13 * 8);
    pe.writeUInt32LE(delayDirSize, dataDirBase + 13 * 8 + 4);
  }

  // Section Header (.rdata)
  const secOffset = optOffset + optSize;
  pe.write(".rdata", secOffset, "ascii");
  pe.writeUInt32LE(virtualSize, secOffset + 8);
  pe.writeUInt32LE(sectionVa, secOffset + 12);
  pe.writeUInt32LE(alignedRawSize, secOffset + 16);
  pe.writeUInt32LE(rawOffset, secOffset + 20);
  pe.writeUInt32LE(0x40000040, secOffset + 36);

  rdataRaw.copy(pe, rawOffset);
  return pe;
}

function createWindowsRuntimeBundleFixture(root, overrides = {}) {
  const ffiSrc = path.join(root, "ffi-src");
  const crtSrc = path.join(root, "crt-src");
  const swiftSrc = path.join(root, "swift-runtime-src");
  const bundleDir = path.join(root, "bundle");

  mkdirSync(ffiSrc, { recursive: true });
  mkdirSync(crtSrc, { recursive: true });
  mkdirSync(swiftSrc, { recursive: true });

  // DSCoreFFI.dll -> swiftCore.dll, Foundation.dll, BlocksRuntime.dll + VC++ CRT + Windows OS DLLs
  writeFileSync(
    path.join(ffiSrc, "DSCoreFFI.dll"),
    buildSyntheticPeBinary({
      isDll: true,
      imports: overrides.ffiImports ?? [
        "swiftCore.dll",
        "Foundation.dll",
        "BlocksRuntime.dll",
        "MSVCP140.dll",
        "VCRUNTIME140.dll",
        "KERNEL32.dll",
        "WS2_32.dll",
        "api-ms-win-crt-runtime-l1-1-0.dll",
      ],
      pdbPath: overrides.ffiPdbPath ?? "DSCoreFFI.pdb",
      padSalt: "ffi-v1",
    }),
  );

  // 7 VC++ CRT DLLs from tauri.windows.conf.json
  for (const crtName of WINDOWS_CRT_DLLS) {
    writeFileSync(
      path.join(crtSrc, crtName),
      buildSyntheticPeBinary({
        isDll: true,
        imports: ["KERNEL32.dll", "api-ms-win-crt-runtime-l1-1-0.dll"],
        pdbPath: `${crtName.replace(/\.dll$/i, "")}.pdb`,
        padSalt: `crt-${crtName}`,
      }),
    );
  }

  // Transitive Swift / ICU runtime DLLs (Foundation.dll -> _FoundationICU.dll + swiftCore.dll)
  writeFileSync(
    path.join(swiftSrc, "swiftCore.dll"),
    buildSyntheticPeBinary({
      isDll: true,
      imports: ["KERNEL32.dll", "bcrypt.dll", "ucrtbase.dll", "VCRUNTIME140.dll"],
      pdbPath: "swiftCore.pdb",
      padSalt: "swiftCore-v1",
    }),
  );
  writeFileSync(
    path.join(swiftSrc, "Foundation.dll"),
    buildSyntheticPeBinary({
      isDll: true,
      imports: ["SWIFTCORE.DLL", "_FoundationICU.dll", "BlocksRuntime.dll", "KERNEL32.dll", "ole32.dll"],
      pdbPath: "Foundation.pdb",
      padSalt: "Foundation-v1",
    }),
  );
  writeFileSync(
    path.join(swiftSrc, "_FoundationICU.dll"),
    buildSyntheticPeBinary({
      isDll: true,
      imports: ["KERNEL32.dll", "MSVCP140.dll", "api-ms-win-crt-heap-l1-1-0.dll"],
      pdbPath: "_FoundationICU.pdb",
      padSalt: "icu-v1",
    }),
  );
  writeFileSync(
    path.join(swiftSrc, "BlocksRuntime.dll"),
    buildSyntheticPeBinary({
      isDll: true,
      imports: ["KERNEL32.dll"],
      padSalt: "blocks-v1",
    }),
  );
  // Unused DLL in Swift runtime dir must NOT be bundled
  writeFileSync(
    path.join(swiftSrc, "XCTest.dll"),
    buildSyntheticPeBinary({ isDll: true, imports: ["KERNEL32.dll"], padSalt: "unused-xctest" }),
  );

  const staged = stageFfiBundle({
    platform: "windows",
    ffiDir: ffiSrc,
    crtDir: crtSrc,
    runtimeLibDir: swiftSrc,
    outDir: bundleDir,
  });
  assert.equal(staged.ok, true, JSON.stringify(staged.errors));

  const binaryPath = path.join(bundleDir, "matchsticks-driver-station.exe");
  writeFileSync(
    binaryPath,
    buildSyntheticPeBinary({
      isDll: false,
      imports: overrides.exeImports ?? [
        "DSCoreFFI.dll",
        "VCRUNTIME140.dll",
        "KERNEL32.dll",
        "USER32.dll",
        "ADVAPI32.dll",
        "SHELL32.dll",
        "ole32.dll",
        "hid.dll",
        "setupapi.dll",
        "winmm.dll",
        "ws2_32.dll",
        "bcrypt.dll",
        "api-ms-win-crt-runtime-l1-1-0.dll",
      ],
      delayImports: overrides.exeDelayImports ?? ["dbghelp.dll"],
      pdbPath: overrides.exePdbPath ?? "matchsticks-driver-station.pdb",
      padSalt: "exe-v1",
    }),
  );

  return {
    ffiSrc,
    crtSrc,
    swiftSrc,
    bundleDir,
    binaryPath,
    manifestPath: path.join(bundleDir, "ffi-bundle-manifest.windows.json"),
    staged,
  };
}

// ============================================================================
// 1. 纯 Node PE32 / PE32+ 解析器与 Windows 系统 DLL 白名单单元测试
// ============================================================================

test("isWindowsSystemDll 大小写不敏感匹配 Windows OS/API-set/CRT 且绝不误放行 Swift/ICU/FFI DLL", () => {
  for (const sysDll of [
    "kernel32.dll",
    "KERNEL32.DLL",
    "ntdll.dll",
    "WS2_32.dll",
    "ADVAPI32.dll",
    "USER32.dll",
    "bcrypt.dll",
    "crypt32.dll",
    "ole32.dll",
    "shell32.dll",
    "shlwapi.dll",
    "secur32.dll",
    "iphlpapi.dll",
    "setupapi.dll",
    "hid.dll",
    "winmm.dll",
    "gdi32.dll",
    "comctl32.dll",
    "rpcrt4.dll",
    "ucrtbase.dll",
    "vcruntime140.dll",
    "VCRUNTIME140_1.dll",
    "msvcp140.dll",
    "MSVCP140_ATOMIC_WAIT.dll",
    "concrt140.dll",
    "api-ms-win-crt-runtime-l1-1-0.dll",
    "API-MS-WIN-CORE-SYNCH-L1-2-0.DLL",
    "ext-ms-win-ntuser-window-l1-1-0.dll",
  ]) {
    assert.equal(isWindowsSystemDll(sysDll), true, `应判定为 Windows 系统/CRT DLL：${sysDll}`);
  }

  for (const appDll of [
    "DSCoreFFI.dll",
    "swiftCore.dll",
    "Foundation.dll",
    "FoundationEssentials.dll",
    "_FoundationICU.dll",
    "icudt74.dll",
    "icuuc74.dll",
    "BlocksRuntime.dll",
    "dispatch.dll",
    "swift_Concurrency.dll",
    "WebView2Loader.dll",
    "rogue.dll",
  ]) {
    assert.equal(isWindowsSystemDll(appDll), false, `不应将非系统运行库误判为系统 DLL：${appDll}`);
  }
});

test("parsePeBinary 同时正确解析 PE32+ (x64) 与 PE32 (x86) 的导入表、延迟导入表与 RSDS/NB10 调试路径", () => {
  const pe64 = buildSyntheticPeBinary({
    pe32Plus: true,
    isDll: false,
    imports: ["DSCoreFFI.dll", "KERNEL32.dll", "WS2_32.dll"],
    delayImports: ["dbghelp.dll", "swiftExtra.dll"],
    pdbPath: "C:\\Users\\builder\\repo\\target\\release\\matchsticks-driver-station.pdb",
  });
  const parsed64 = parsePeBinary(pe64, "app.exe");
  assert.equal(parsed64.format, "PE32+");
  assert.equal(parsed64.machine, 0x8664);
  assert.equal(parsed64.machineName, "amd64");
  assert.equal(parsed64.isDll, false);
  assert.deepEqual(parsed64.imports, ["DSCoreFFI.dll", "KERNEL32.dll", "WS2_32.dll"]);
  assert.deepEqual(parsed64.delayImports, ["dbghelp.dll", "swiftExtra.dll"]);
  assert.deepEqual(parsed64.pdbPaths, [
    "C:\\Users\\builder\\repo\\target\\release\\matchsticks-driver-station.pdb",
  ]);

  const pe32 = buildSyntheticPeBinary({
    pe32Plus: false,
    isDll: true,
    imports: ["swiftCore.dll", "KERNEL32.dll"],
    pdbPath: "DSCoreFFI.pdb",
    codeViewSignature: "NB10",
  });
  const parsed32 = parsePeBinary(pe32, "lib32.dll");
  assert.equal(parsed32.format, "PE32");
  assert.equal(parsed32.machine, 0x014c);
  assert.equal(parsed32.machineName, "i386");
  assert.equal(parsed32.isDll, true);
  assert.deepEqual(parsed32.imports, ["swiftCore.dll", "KERNEL32.dll"]);
  assert.deepEqual(parsed32.pdbPaths, ["DSCoreFFI.pdb"]);

  const impOnly = parsePeImports(pe32, "lib32.dll");
  assert.deepEqual(impOnly.imports, ["swiftCore.dll", "KERNEL32.dll"]);

  // 畸形/非 PE 缓冲必须 fail-closed 抛明确错误码而不崩溃
  assert.throws(() => parsePeBinary(Buffer.from("not-a-pe"), "bad.dll"), (e) => e.code === "PE_TRUNCATED");
  assert.throws(
    () => parsePeBinary(Buffer.concat([Buffer.from("\x7fELF"), Buffer.alloc(128)]), "elf.so"),
    (e) => e.code === "PE_INVALID_MAGIC",
  );
  const badSig = Buffer.alloc(128);
  badSig.write("MZ", 0, "ascii");
  badSig.writeUInt32LE(0x40, 0x3c);
  badSig.write("BAD!", 0x40, "ascii");
  assert.throws(() => parsePeBinary(badSig, "bad-sig.exe"), (e) => e.code === "PE_INVALID_SIGNATURE");
});

test("detectLeakedDeveloperPath 识别 Windows/macOS/Linux 开发者与构建路径，放行相对 PDB 文件名", () => {
  for (const leaked of [
    "C:\\Users\\builder\\repo\\target\\release\\app.pdb",
    "D:\\worktrees\\feat\\DSCoreFFI.pdb",
    "\\\\fileserver\\share\\DSCoreFFI.dll",
    "/Users/builder/repo/.build/release/DSCoreFFI.pdb",
    "/home/builder/project/DSCoreFFI.pdb",
    "/tmp/mds-build/app.pdb",
    "/var/folders/ab/cd/T/app.pdb",
  ]) {
    assert.equal(detectLeakedDeveloperPath(leaked).leaked, true, `应拦截泄漏路径：${leaked}`);
  }

  for (const safe of [
    "matchsticks-driver-station.pdb",
    "DSCoreFFI.pdb",
    "swiftCore.dll",
    "KERNEL32.dll",
  ]) {
    assert.equal(detectLeakedDeveloperPath(safe).leaked, false, `不应误报安全路径：${safe}`);
  }
});

// ============================================================================
// 2. 正向闭环：传递 Swift/ICU DLL 暂存 + SHA-256 清单 + 全量 PE32+ 审计 + 跨目录重定位
// ============================================================================

test("Windows 传递运行库收集 + SHA-256 清单 + 全量 PE32+ 审计与跨目录重定位正向通过", () => {
  withTempDir((tmp) => {
    const fx = createWindowsRuntimeBundleFixture(tmp);

    // 1 FFI + 7 VC++ CRT + 4 传递 Swift/ICU 运行库 = 12 个 DLL，排除未引用的 XCTest.dll
    assert.equal(fx.staged.files.length, 12);
    assert.equal(fx.staged.files.filter((f) => f.role === "ffi").length, 1);
    assert.equal(fx.staged.files.filter((f) => f.role === "crt").length, 7);
    assert.deepEqual(
      fx.staged.files.filter((f) => f.role === "runtime").map((f) => f.filename),
      ["BlocksRuntime.dll", "Foundation.dll", "_FoundationICU.dll", "swiftCore.dll"],
    );
    assert.equal(existsSync(path.join(fx.bundleDir, "XCTest.dll")), false);

    // 清单文本不含任何宿主绝对路径
    const manifestRaw = readFileSync(fx.manifestPath, "utf8");
    assert.doesNotMatch(manifestRaw, /[A-Za-z]:\\|\/Users\/|\/home\/|\/tmp\/|\/var\//);

    // checkFfiBundle 校验通过
    const checked = checkFfiBundle({ platform: "windows", outDir: fx.bundleDir });
    assert.equal(checked.ok, true, JSON.stringify(checked.errors));
    assert.equal(checked.files.length, 12);

    // verifyWindowsBundle 审计 .exe + 全部 12 个打包 .dll 全部通过
    const verified = verifyWindowsBundle({
      binaryPath: fx.binaryPath,
      bundleDir: fx.bundleDir,
    });
    assert.equal(verified.ok, true, JSON.stringify(verified.errors));
    assert.equal(verified.exitCode, EXIT_CODES.OK);
    assert.equal(verified.schemaVersion, VERIFY_SCHEMA_VERSION);
    assert.equal(verified.pe.hasFfiImport, true);
    assert.equal(verified.libraries.length, 12);
    assert.ok(verified.libraries.every((lib) => lib.ok));

    // 跨目录复制到全新路径（重定位）后无需额外参数仍 100% 通过
    const relocatedDir = path.join(tmp, "relocated-win-bundle");
    cpSync(fx.bundleDir, relocatedDir, { recursive: true });
    const relocRes = verifyWindowsBundle({
      binaryPath: path.join(relocatedDir, "matchsticks-driver-station.exe"),
    });
    assert.equal(relocRes.ok, true, JSON.stringify(relocRes.errors));
    assert.equal(relocRes.exitCode, EXIT_CODES.OK);
    assert.equal(relocRes.libraries.length, 12);
  });
});

// ============================================================================
// 3. Fail-Closed 反向对照：全部精确退出码（2 / 10–17）
// ============================================================================

test("反向对照：缺失运行库 DLL、未登记 DLL、篡改 SHA-256 与符号链接分别返回 10 / 11 / 12 / 16", () => {
  withTempDir((tmp) => {
    const fx = createWindowsRuntimeBundleFixture(tmp);

    // 1. 混入未登记 rogue.dll -> exit 10 (UNMANIFESTED_DLL_FILE)
    const rogueDll = path.join(fx.bundleDir, "rogue.dll");
    writeFileSync(rogueDll, buildSyntheticPeBinary({ isDll: true, imports: ["KERNEL32.dll"] }));
    const rUnmanifested = verifyWindowsBundle({ binaryPath: fx.binaryPath, bundleDir: fx.bundleDir });
    assert.equal(rUnmanifested.ok, false);
    assert.equal(rUnmanifested.exitCode, EXIT_CODES.FFI_STAGING_FAILED);
    assert.ok(rUnmanifested.errors.some((e) => e.code === "UNMANIFESTED_DLL_FILE" && e.detail === "rogue.dll"));
    unlinkSync(rogueDll);

    // 2. 篡改打包运行库 swiftCore.dll 字节 -> exit 11 (SHA256_MISMATCH)
    const swiftCorePath = path.join(fx.bundleDir, "swiftCore.dll");
    const origSwiftCore = readFileSync(swiftCorePath);
    const mutatedSwiftCore = Buffer.from(origSwiftCore);
    mutatedSwiftCore[mutatedSwiftCore.length - 1] ^= 0xff;
    writeFileSync(swiftCorePath, mutatedSwiftCore);
    const rTampered = verifyWindowsBundle({ binaryPath: fx.binaryPath, bundleDir: fx.bundleDir });
    assert.equal(rTampered.ok, false);
    assert.equal(rTampered.exitCode, EXIT_CODES.SHA256_MISMATCH);
    assert.ok(rTampered.errors.some((e) => e.code === "SHA256_MISMATCH" && e.detail === "swiftCore.dll"));
    writeFileSync(swiftCorePath, origSwiftCore);

    // 3. 删除打包运行库 _FoundationICU.dll -> exit 10 (MISSING_FILE) + 16 (MISSING_BUNDLED_DLL)
    const icuPath = path.join(fx.bundleDir, "_FoundationICU.dll");
    const origIcu = readFileSync(icuPath);
    unlinkSync(icuPath);
    const rDeleted = verifyWindowsBundle({ binaryPath: fx.binaryPath, bundleDir: fx.bundleDir });
    assert.equal(rDeleted.ok, false);
    assert.equal(rDeleted.exitCode, EXIT_CODES.FFI_STAGING_FAILED);
    assert.ok(rDeleted.errors.some((e) => e.code === "MISSING_FILE" && e.detail === "_FoundationICU.dll"));
    assert.ok(rDeleted.errors.some((e) => e.code === "MISSING_BUNDLED_DLL" && e.detail === "_FoundationICU.dll"));
    writeFileSync(icuPath, origIcu);

    // 4. .exe 引用未打包的 swiftDispatch.dll -> exit 16 (MISSING_DLL_DEP)
    const origExe = readFileSync(fx.binaryPath);
    writeFileSync(
      fx.binaryPath,
      buildSyntheticPeBinary({
        isDll: false,
        imports: ["DSCoreFFI.dll", "swiftDispatch.dll", "KERNEL32.dll"],
        pdbPath: "matchsticks-driver-station.pdb",
      }),
    );
    const rMissingDep = verifyWindowsBundle({ binaryPath: fx.binaryPath, bundleDir: fx.bundleDir });
    assert.equal(rMissingDep.ok, false);
    assert.equal(rMissingDep.exitCode, EXIT_CODES.MISSING_DLL_DEP);
    assert.ok(rMissingDep.errors.some((e) => e.code === "MISSING_BUNDLED_DLL" && e.detail === "swiftDispatch.dll"));
    writeFileSync(fx.binaryPath, origExe);

    // 5. 符号链接目标 .exe -> exit 12 (BINARY_INVALID)
    const symExe = path.join(tmp, "sym-app.exe");
    symlinkSync(fx.binaryPath, symExe);
    const rSymExe = verifyWindowsBundle({ binaryPath: symExe, bundleDir: fx.bundleDir });
    assert.equal(rSymExe.ok, false);
    assert.equal(rSymExe.exitCode, EXIT_CODES.BINARY_INVALID);
    assert.ok(rSymExe.errors.some((e) => e.code === "BINARY_SYMLINK"));
  });
});

test("反向对照：RSDS/NB10 调试路径与 manifest 泄漏开发者路径返回 14，缺失 DSCoreFFI 导入返回 15，架构/格式不符返回 13，损坏导入表返回 17", () => {
  withTempDir((tmp) => {
    // 1. DSCoreFFI.dll RSDS 泄漏 C:\Users\... -> exit 14
    const fxLeakDll = createWindowsRuntimeBundleFixture(path.join(tmp, "leak-dll"), {
      ffiPdbPath: "C:\\Users\\builder\\project\\.build\\release\\DSCoreFFI.pdb",
    });
    const rLeakDll = verifyWindowsBundle({ binaryPath: fxLeakDll.binaryPath, bundleDir: fxLeakDll.bundleDir });
    assert.equal(rLeakDll.ok, false);
    assert.equal(rLeakDll.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(rLeakDll.errors.some((e) => e.code === "LEAKED_PDB_PATH"));

    // 2. .exe RSDS 泄漏 /Users/... 或 /home/... -> exit 14
    const fxLeakExe = createWindowsRuntimeBundleFixture(path.join(tmp, "leak-exe"), {
      exePdbPath: "/Users/builder/project/target/release/app.pdb",
    });
    const rLeakExe = verifyWindowsBundle({ binaryPath: fxLeakExe.binaryPath, bundleDir: fxLeakExe.bundleDir });
    assert.equal(rLeakExe.ok, false);
    assert.equal(rLeakExe.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(rLeakExe.errors.some((e) => e.code === "LEAKED_PDB_PATH"));

    // 3. manifest 字段泄漏 C:\Users\... -> exit 14
    const fxLeakManifest = createWindowsRuntimeBundleFixture(path.join(tmp, "leak-manifest"));
    const manifestObj = JSON.parse(readFileSync(fxLeakManifest.manifestPath, "utf8"));
    manifestObj.configFile = "C:\\Users\\builder\\repo\\app\\src-tauri\\tauri.windows.conf.json";
    writeFileSync(fxLeakManifest.manifestPath, JSON.stringify(manifestObj, null, 2));
    const rLeakManifest = verifyWindowsBundle({
      binaryPath: fxLeakManifest.binaryPath,
      bundleDir: fxLeakManifest.bundleDir,
    });
    assert.equal(rLeakManifest.ok, false);
    assert.equal(rLeakManifest.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(rLeakManifest.errors.some((e) => e.code === "LEAKED_MANIFEST_PATH"));

    // 4. .exe 未导入 DSCoreFFI.dll -> exit 15
    const fxNoFfi = createWindowsRuntimeBundleFixture(path.join(tmp, "no-ffi"), {
      exeImports: ["KERNEL32.dll", "USER32.dll"],
    });
    const rNoFfi = verifyWindowsBundle({ binaryPath: fxNoFfi.binaryPath, bundleDir: fxNoFfi.bundleDir });
    assert.equal(rNoFfi.ok, false);
    assert.equal(rNoFfi.exitCode, EXIT_CODES.FFI_LINK_MISSING);
    assert.ok(rNoFfi.errors.some((e) => e.code === "FFI_NOT_IMPORTED"));

    // 5. 架构不匹配（32 位 PE32 swiftCore.dll 混入 64 位 PE32+ .exe）-> exit 13
    const fxArch = createWindowsRuntimeBundleFixture(path.join(tmp, "arch-mismatch"));
    writeFileSync(
      path.join(fxArch.swiftSrc, "swiftCore.dll"),
      buildSyntheticPeBinary({
        pe32Plus: false,
        isDll: true,
        imports: ["KERNEL32.dll"],
      }),
    );
    const restagedArch = stageFfiBundle({
      platform: "windows",
      ffiDir: fxArch.ffiSrc,
      crtDir: fxArch.crtSrc,
      runtimeLibDir: fxArch.swiftSrc,
      outDir: fxArch.bundleDir,
    });
    assert.equal(restagedArch.ok, true);
    const rArch = verifyWindowsBundle({ binaryPath: fxArch.binaryPath, bundleDir: fxArch.bundleDir });
    assert.equal(rArch.ok, false);
    assert.equal(rArch.exitCode, EXIT_CODES.PE_FORMAT_INVALID);
    assert.ok(rArch.errors.some((e) => e.code === "PE_ARCH_MISMATCH" && e.detail === "swiftCore.dll"));

    // 6. .exe 损坏 Import Directory RVA -> exit 17 (AUDIT_TOOL_ERROR)
    const fxCorrupt = createWindowsRuntimeBundleFixture(path.join(tmp, "corrupt-imp"));
    const corruptExe = buildSyntheticPeBinary({ isDll: false, imports: ["DSCoreFFI.dll"] });
    // Data Directory 1 VirtualAddress at peOffset(0x40) + 4 + 20 + 112 + 8 = 0xD0 -> point outside sections
    corruptExe.writeUInt32LE(0x99990000, 0x40 + 4 + 20 + 112 + 8);
    writeFileSync(fxCorrupt.binaryPath, corruptExe);
    const rCorrupt = verifyWindowsBundle({ binaryPath: fxCorrupt.binaryPath, bundleDir: fxCorrupt.bundleDir });
    assert.equal(rCorrupt.ok, false);
    assert.equal(rCorrupt.exitCode, EXIT_CODES.AUDIT_TOOL_ERROR);
    assert.ok(rCorrupt.errors.some((e) => e.code === "PE_CORRUPT_IMPORT_DIR"));
  });
});

test("反向对照：checkFfiBundle 拒绝伪造 Windows 系统/CRT DLL 为 runtime 条目，stageFfiBundle 拒绝缺失传递 DLL 与符号链接源", () => {
  withTempDir((tmp) => {
    // 1. 伪造 kernel32.dll 与 api-ms-win-* 为 runtime 条目 -> 拒绝
    const fx = createWindowsRuntimeBundleFixture(path.join(tmp, "forged-sys"));
    const manifest = JSON.parse(readFileSync(fx.manifestPath, "utf8"));
    manifest.files.push({
      filename: "kernel32.dll",
      role: "runtime",
      configSource: null,
      bundleTarget: "kernel32.dll",
      size: 16,
      sha256: "a".repeat(64),
    });
    manifest.files.push({
      filename: "api-ms-win-crt-runtime-l1-1-0.dll",
      role: "runtime",
      configSource: null,
      bundleTarget: "api-ms-win-crt-runtime-l1-1-0.dll",
      size: 16,
      sha256: "b".repeat(64),
    });
    writeFileSync(fx.manifestPath, JSON.stringify(manifest, null, 2));
    const checkForged = checkFfiBundle({ platform: "windows", outDir: fx.bundleDir });
    assert.equal(checkForged.ok, false);
    assert.ok(checkForged.errors.some((e) => e.code === "INVALID_RUNTIME_ENTRY" && e.file === "kernel32.dll"));
    assert.ok(
      checkForged.errors.some(
        (e) => e.code === "INVALID_RUNTIME_ENTRY" && e.file === "api-ms-win-crt-runtime-l1-1-0.dll",
      ),
    );

    // 2. 缺少传递依赖 _FoundationICU.dll -> stageFfiBundle 拒绝且不产出半成品目录
    const missRoot = path.join(tmp, "miss-dep");
    const ffiSrc = path.join(missRoot, "ffi");
    const crtSrc = path.join(missRoot, "crt");
    const swiftSrc = path.join(missRoot, "swift");
    const outMissing = path.join(missRoot, "out-missing");
    mkdirSync(ffiSrc, { recursive: true });
    mkdirSync(crtSrc, { recursive: true });
    mkdirSync(swiftSrc, { recursive: true });
    writeFileSync(
      path.join(ffiSrc, "DSCoreFFI.dll"),
      buildSyntheticPeBinary({ isDll: true, imports: ["Foundation.dll", "KERNEL32.dll"] }),
    );
    for (const crtName of WINDOWS_CRT_DLLS) {
      writeFileSync(path.join(crtSrc, crtName), buildSyntheticPeBinary({ isDll: true, imports: ["KERNEL32.dll"] }));
    }
    writeFileSync(
      path.join(swiftSrc, "Foundation.dll"),
      buildSyntheticPeBinary({ isDll: true, imports: ["_FoundationICU.dll", "KERNEL32.dll"] }),
    );

    const rMiss = stageFfiBundle({
      platform: "windows",
      ffiDir: ffiSrc,
      crtDir: crtSrc,
      runtimeLibDir: swiftSrc,
      outDir: outMissing,
    });
    assert.equal(rMiss.ok, false);
    assert.ok(rMiss.errors.some((e) => e.code === "MISSING_RUNTIME_DEP" && e.file === "_FoundationICU.dll"));
    assert.equal(existsSync(outMissing), false, "缺失传递 Windows 运行库时不得创建半成品输出目录");

    // 3. 符号链接运行库 DLL 源 -> 拒绝
    const realIcu = path.join(missRoot, "real-icu.dll");
    writeFileSync(realIcu, buildSyntheticPeBinary({ isDll: true, imports: ["KERNEL32.dll"] }));
    symlinkSync(realIcu, path.join(swiftSrc, "_FoundationICU.dll"));
    const outSym = path.join(missRoot, "out-sym");
    const rSym = stageFfiBundle({
      platform: "windows",
      ffiDir: ffiSrc,
      crtDir: crtSrc,
      runtimeLibDir: swiftSrc,
      outDir: outSym,
    });
    assert.equal(rSym.ok, false);
    assert.ok(rSym.errors.some((e) => e.code === "SYMLINK_FILE" && e.file === "_FoundationICU.dll"));
    assert.equal(existsSync(outSym), false);
  });
});

test("CLI 端到端：verify-windows-bundle.mjs --json / --help / 非法参数退出码 2", () => {
  withTempDir((tmp) => {
    const fx = createWindowsRuntimeBundleFixture(tmp);

    const helpProc = spawnSync(process.execPath, [VERIFY_SCRIPT, "--help"], { encoding: "utf8" });
    assert.equal(helpProc.status, 0);
    assert.match(helpProc.stdout, /--binary/);
    assert.match(helpProc.stdout, /--bundle-dir/);

    const okProc = spawnSync(
      process.execPath,
      [VERIFY_SCRIPT, "--binary", fx.binaryPath, "--bundle-dir", fx.bundleDir, "--json"],
      { encoding: "utf8" },
    );
    assert.equal(okProc.status, 0, okProc.stderr);
    const parsed = JSON.parse(okProc.stdout);
    assert.equal(parsed.ok, true);
    assert.equal(parsed.exitCode, 0);
    assert.equal(parsed.libraries.length, 12);

    const badFlag = spawnSync(process.execPath, [VERIFY_SCRIPT, "--unknown-flag", "--json"], {
      encoding: "utf8",
    });
    assert.equal(badFlag.status, EXIT_CODES.CLI_ERROR);
    const badJson = JSON.parse(badFlag.stdout);
    assert.equal(badJson.ok, false);
    assert.equal(badJson.exitCode, EXIT_CODES.CLI_ERROR);

    assert.throws(() => parseCliArgs(["--binary"]), (err) => err.code === "MISSING_FLAG_VALUE");
  });
});

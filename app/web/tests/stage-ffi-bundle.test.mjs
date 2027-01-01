// app/web/tests/stage-ffi-bundle.test.mjs — 跨平台 FFI 打包暂存与校验工具离线单元测试。
//
// 仅使用 Node 内置模块（node:test / node:assert / node:fs / node:os / node:path / node:child_process），
// 100% 离线、零网络请求、不触碰仓库真实 .build 目录，全部在临时目录完成并自动清理。
//
// 运行：node --test app/web/tests/stage-ffi-bundle.test.mjs 或 npm --prefix app test
import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  existsSync,
  lstatSync,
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
  APP_DIR,
  MANIFEST_SCHEMA_VERSION,
  REPO_ROOT,
  SRC_TAURI_DIR,
  checkFfiBundle,
  isWindowsSystemDll,
  loadRequiredBundleSpec,
  parseCliArgs,
  parsePeBinary,
  stageFfiBundle,
} from "../../scripts/stage-ffi-bundle.mjs";

const __filename = fileURLToPath(import.meta.url);
const SCRIPT_PATH = path.join(APP_DIR, "scripts", "stage-ffi-bundle.mjs");

function withTempDir(fn) {
  const dir = mkdtempSync(path.join(os.tmpdir(), "mds-stage-ffi-test-"));
  try {
    return fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function sha256Of(text) {
  return createHash("sha256").update(Buffer.from(text)).digest("hex");
}

function runCliSubprocess(args, cwd = APP_DIR) {
  return spawnSync(process.execPath, [SCRIPT_PATH, ...args], {
    cwd,
    encoding: "utf8",
  });
}

function writeFiles(dir, filesMap) {
  mkdirSync(dir, { recursive: true });
  for (const [name, content] of Object.entries(filesMap)) {
    writeFileSync(path.join(dir, name), content);
  }
}

const WINDOWS_CRT_DLLS = [
  "msvcp140.dll",
  "msvcp140_1.dll",
  "msvcp140_2.dll",
  "msvcp140_atomic_wait.dll",
  "concrt140.dll",
  "vcruntime140.dll",
  "vcruntime140_1.dll",
];

function buildMinimalPe64Dll(imports = []) {
  const sectionVa = 0x1000;
  const rawOffset = 0x200;
  const chunks = [];
  let cursor = 0;
  const pushBuf = (b) => {
    const off = cursor;
    chunks.push(b);
    cursor += b.length;
    return off;
  };

  let importDirVa = 0;
  let importDirSize = 0;
  if (imports.length > 0) {
    const tableOffset = cursor;
    const tableLen = (imports.length + 1) * 20;
    const tableBuf = Buffer.alloc(tableLen);
    pushBuf(tableBuf);
    for (let i = 0; i < imports.length; i += 1) {
      const nameOff = pushBuf(Buffer.from(`${imports[i]}\0`, "utf8"));
      tableBuf.writeUInt32LE(sectionVa + nameOff, i * 20 + 12);
      tableBuf.writeUInt32LE(sectionVa + 0x800 + i * 8, i * 20 + 16);
    }
    importDirVa = sectionVa + tableOffset;
    importDirSize = tableLen;
  }

  const rdataRaw = Buffer.concat(chunks);
  const alignedRawSize = Math.max(0x200, Math.ceil(rdataRaw.length / 0x200) * 0x200);
  const pe = Buffer.alloc(rawOffset + alignedRawSize);
  pe.write("MZ", 0, "ascii");
  pe.writeUInt32LE(0x40, 0x3c);
  pe.write("PE\0\0", 0x40, "ascii");
  pe.writeUInt16LE(0x8664, 0x44); // AMD64
  pe.writeUInt16LE(1, 0x46); // NumberOfSections
  pe.writeUInt16LE(240, 0x54); // SizeOfOptionalHeader (PE32+)
  pe.writeUInt16LE(0x2022, 0x56); // IMAGE_FILE_DLL | EXECUTABLE_IMAGE
  pe.writeUInt16LE(0x020b, 0x58); // PE32+
  pe.writeUInt32LE(rawOffset, 0x58 + 60); // SizeOfHeaders
  pe.writeUInt32LE(16, 0x58 + 108); // NumberOfRvaAndSizes
  if (importDirVa !== 0) {
    pe.writeUInt32LE(importDirVa, 0x58 + 112 + 8);
    pe.writeUInt32LE(importDirSize, 0x58 + 112 + 12);
  }
  const secOff = 0x58 + 240;
  pe.write(".rdata", secOff, "ascii");
  pe.writeUInt32LE(Math.max(rdataRaw.length, 16), secOff + 8);
  pe.writeUInt32LE(sectionVa, secOff + 12);
  pe.writeUInt32LE(alignedRawSize, secOff + 16);
  pe.writeUInt32LE(rawOffset, secOff + 20);
  rdataRaw.copy(pe, rawOffset);
  return pe;
}

// ============================================================================
// 1. 动态读取 Tauri 平台叠层配置（与真实配置文件严格同步，不硬编码）
// ============================================================================

test("动态读取 tauri.linux.conf.json 与 tauri.windows.conf.json 的目标文件与默认输出目录", () => {
  const linuxSpec = loadRequiredBundleSpec("linux");
  const linuxRaw = JSON.parse(readFileSync(path.join(SRC_TAURI_DIR, "tauri.linux.conf.json"), "utf8"));
  const expectedLinuxFiles = Object.values(linuxRaw.bundle.linux.deb.files)
    .map((rel) => path.posix.basename(rel))
    .sort();

  assert.equal(linuxSpec.platform, "linux");
  assert.equal(linuxSpec.configFile, "app/src-tauri/tauri.linux.conf.json");
  assert.equal(linuxSpec.defaultOutDir, path.join(REPO_ROOT, ".build", "release"));
  assert.deepEqual(linuxSpec.entries.map((e) => e.filename), expectedLinuxFiles);
  assert.ok(linuxSpec.entries.every((e) => e.role === "ffi"));

  const winSpec = loadRequiredBundleSpec("windows");
  const winRaw = JSON.parse(readFileSync(path.join(SRC_TAURI_DIR, "tauri.windows.conf.json"), "utf8"));
  const expectedWinFiles = Object.values(winRaw.bundle.resources).sort();

  assert.equal(winSpec.platform, "windows");
  assert.equal(winSpec.configFile, "app/src-tauri/tauri.windows.conf.json");
  assert.equal(winSpec.defaultOutDir, path.join(REPO_ROOT, ".build", "release"));
  assert.deepEqual(winSpec.entries.map((e) => e.filename), expectedWinFiles);
  assert.deepEqual(
    winSpec.entries.filter((e) => e.role === "ffi").map((e) => e.filename),
    ["DSCoreFFI.dll"],
  );
  assert.deepEqual(
    winSpec.entries.filter((e) => e.role === "crt").map((e) => e.filename),
    [...WINDOWS_CRT_DLLS].sort(),
  );
});

test("配置漂移自动感知：修改自定义 Windows/Linux 叠层新增运行库后自动纳入暂存与校验", () => {
  withTempDir((tmp) => {
    const fakeRepo = path.join(tmp, "repo");
    const fakeTauriDir = path.join(fakeRepo, "app", "src-tauri");
    mkdirSync(fakeTauriDir, { recursive: true });

    const customWinConf = path.join(fakeTauriDir, "tauri.windows.conf.json");
    writeFileSync(
      customWinConf,
      JSON.stringify({
        bundle: {
          resources: {
            "../../.build/release/DSCoreFFI.dll": "DSCoreFFI.dll",
            "../../.build/release/vcruntime140.dll": "vcruntime140.dll",
            "../../.build/release/vcruntime140_threads.dll": "vcruntime140_threads.dll",
          },
        },
      }),
    );

    const spec = loadRequiredBundleSpec("windows", { configPath: customWinConf });
    assert.deepEqual(
      spec.entries.map((e) => e.filename),
      ["DSCoreFFI.dll", "vcruntime140.dll", "vcruntime140_threads.dll"],
    );
    assert.equal(spec.defaultOutDir, path.join(fakeRepo, ".build", "release"));

    const ffiDir = path.join(tmp, "ffi");
    const crtDir = path.join(tmp, "crt");
    writeFiles(ffiDir, { "DSCoreFFI.dll": "MZ-ffi-custom" });
    writeFiles(crtDir, {
      "vcruntime140.dll": "MZ-crt-1",
      "vcruntime140_threads.dll": "MZ-crt-threads",
    });

    // 不传 --out-dir 时应落入自定义配置引用的精确默认路径 (<fakeRepo>/.build/release)
    const staged = stageFfiBundle({
      platform: "windows",
      ffiDir,
      crtDir,
      configPath: customWinConf,
    });
    assert.equal(staged.ok, true);
    assert.equal(staged.outDir, path.join(fakeRepo, ".build", "release"));
    assert.equal(existsSync(path.join(fakeRepo, ".build", "release", "vcruntime140_threads.dll")), true);

    const checked = checkFfiBundle({
      platform: "windows",
      configPath: customWinConf,
    });
    assert.equal(checked.ok, true);
    assert.equal(checked.files.length, 3);
  });
});

// ============================================================================
// 2. Linux / Windows 正常暂存、原地暂存、--check 与 --json CLI 端到端
// ============================================================================

test("Linux CLI 暂存 + --check + --json 完整闭环，且 manifest 不泄漏绝对路径", () => {
  withTempDir((tmp) => {
    const ffiDir = path.join(tmp, "ffi");
    const outDir = path.join(tmp, "staged-linux");
    const soContent = "ELF-synthetic-libDSCoreFFI-payload-v1";
    writeFiles(ffiDir, { "libDSCoreFFI.so": soContent });

    const stageRes = runCliSubprocess([
      "--platform", "linux",
      "--ffi-dir", ffiDir,
      "--out-dir", outDir,
      "--json",
    ]);
    assert.equal(stageRes.status, 0, stageRes.stderr);
    const stageJson = JSON.parse(stageRes.stdout);
    assert.equal(stageJson.ok, true);
    assert.equal(stageJson.mode, "stage");
    assert.equal(stageJson.platform, "linux");
    assert.equal(stageJson.files.length, 1);
    assert.equal(stageJson.files[0].filename, "libDSCoreFFI.so");
    assert.equal(stageJson.files[0].action, "copied");
    assert.equal(stageJson.files[0].sha256, sha256Of(soContent));

    // manifest JSON 不含任何本机绝对路径
    const manifestPath = path.join(outDir, "ffi-bundle-manifest.linux.json");
    const manifestRaw = readFileSync(manifestPath, "utf8");
    assert.doesNotMatch(manifestRaw, /\/Users\/|\/home\/|[A-Za-z]:\\Users\\|\/var\/|\/tmp\//);
    const manifest = JSON.parse(manifestRaw);
    assert.equal(manifest.schemaVersion, MANIFEST_SCHEMA_VERSION);
    assert.equal(manifest.platform, "linux");
    assert.equal(manifest.configFile, "app/src-tauri/tauri.linux.conf.json");
    assert.equal(manifest.files[0].sha256, sha256Of(soContent));
    assert.equal(manifest.files[0].bundleTarget, "/usr/lib/matchsticks-driver-station/libDSCoreFFI.so");

    // --check --json 校验通过
    const checkRes = runCliSubprocess([
      "--check",
      "--platform=linux",
      `--out-dir=${outDir}`,
      "--json",
    ]);
    assert.equal(checkRes.status, 0, checkRes.stderr);
    const checkJson = JSON.parse(checkRes.stdout);
    assert.equal(checkJson.ok, true);
    assert.equal(checkJson.mode, "check");
    assert.equal(checkJson.files.length, 1);
    assert.equal(checkJson.files[0].action, "verified");
    assert.deepEqual(checkJson.errors, []);
  });
});

test("Windows CLI 暂存（分离 --ffi-dir 与 --crt-dir）+ 原地 DSCoreFFI.dll + 单目录模式", () => {
  withTempDir((tmp) => {
    const ffiDir = path.join(tmp, "win-ffi");
    const crtDir = path.join(tmp, "win-crt");
    const outDir = path.join(tmp, "win-out");

    writeFiles(ffiDir, { "DSCoreFFI.dll": "MZ-dscoreffi-release-bytes" });
    const crtFiles = Object.fromEntries(WINDOWS_CRT_DLLS.map((name, i) => [name, `MZ-crt-${i}-${name}`]));
    writeFiles(crtDir, crtFiles);

    // A. 分离 --ffi-dir 与 --crt-dir 暂存到 --out-dir
    const stageRes = runCliSubprocess([
      "--platform", "windows",
      "--ffi-dir", ffiDir,
      "--crt-dir", crtDir,
      "--out-dir", outDir,
      "--json",
    ]);
    assert.equal(stageRes.status, 0, stageRes.stderr);
    const stageJson = JSON.parse(stageRes.stdout);
    assert.equal(stageJson.ok, true);
    assert.equal(stageJson.files.length, 8);
    assert.ok(stageJson.files.every((f) => f.action === "copied"));

    const checkRes = runCliSubprocess([
      "--check",
      "--platform", "windows",
      "--out-dir", outDir,
      "--json",
    ]);
    assert.equal(checkRes.status, 0, checkRes.stderr);
    assert.equal(JSON.parse(checkRes.stdout).ok, true);

    // B. 原地暂存（模拟 Windows CI：DSCoreFFI.dll 已在 outDir 内，仅补齐 CRT DLL，不截断原地 DLL）
    const inPlaceRes = stageFfiBundle({
      platform: "windows",
      ffiDir: outDir,
      crtDir,
      outDir,
    });
    assert.equal(inPlaceRes.ok, true);
    assert.equal(inPlaceRes.files.find((f) => f.filename === "DSCoreFFI.dll").action, "inPlace");
    assert.equal(readFileSync(path.join(outDir, "DSCoreFFI.dll"), "utf8"), "MZ-dscoreffi-release-bytes");
    assert.equal(checkFfiBundle({ platform: "windows", outDir }).ok, true);

    // C. 省略 --crt-dir 时允许全量 8 个 DLL 都在 --ffi-dir；但显式给 --crt-dir 时绝不回退偷读 --ffi-dir
    const allInOneDir = path.join(tmp, "all-in-one");
    const singleOut = path.join(tmp, "single-out");
    writeFiles(allInOneDir, { "DSCoreFFI.dll": "MZ-ffi-all", ...crtFiles });
    assert.equal(stageFfiBundle({ platform: "windows", ffiDir: allInOneDir, outDir: singleOut }).ok, true);
    assert.equal(checkFfiBundle({ platform: "windows", outDir: singleOut }).ok, true);

    const emptyCrtDir = path.join(tmp, "empty-crt");
    mkdirSync(emptyCrtDir, { recursive: true });
    const strictCrtFail = stageFfiBundle({
      platform: "windows",
      ffiDir: allInOneDir,
      crtDir: emptyCrtDir,
      outDir: path.join(tmp, "strict-out"),
    });
    assert.equal(strictCrtFail.ok, false);
    assert.equal(strictCrtFail.errors.length, 7);
    assert.ok(strictCrtFail.errors.every((e) => e.code === "MISSING_FILE"));
    assert.equal(existsSync(path.join(tmp, "strict-out")), false, "源校验失败前不得创建半成品输出目录");
  });
});

test("Windows 传递运行库 DLL 暂存（--swift-lib-dir + 纯 Node PE32+ 导入表解析）与 fail-closed 校验", () => {
  withTempDir((tmp) => {
    const ffiDir = path.join(tmp, "win-ffi");
    const crtDir = path.join(tmp, "win-crt");
    const swiftDir = path.join(tmp, "win-swift");
    const outDir = path.join(tmp, "win-reloc-out");
    mkdirSync(ffiDir, { recursive: true });
    mkdirSync(crtDir, { recursive: true });
    mkdirSync(swiftDir, { recursive: true });

    const ffiBytes = buildMinimalPe64Dll([
      "swiftCore.dll",
      "Foundation.dll",
      "MSVCP140.dll",
      "KERNEL32.dll",
      "api-ms-win-crt-runtime-l1-1-0.dll",
    ]);
    assert.equal(parsePeBinary(ffiBytes, "DSCoreFFI.dll").format, "PE32+");
    assert.equal(isWindowsSystemDll("KERNEL32.dll"), true);
    assert.equal(isWindowsSystemDll("swiftCore.dll"), false);

    writeFileSync(path.join(ffiDir, "DSCoreFFI.dll"), ffiBytes);
    for (const crtName of WINDOWS_CRT_DLLS) {
      writeFileSync(path.join(crtDir, crtName), buildMinimalPe64Dll(["KERNEL32.dll"]));
    }
    writeFileSync(path.join(swiftDir, "swiftCore.dll"), buildMinimalPe64Dll(["KERNEL32.dll", "ucrtbase.dll"]));
    writeFileSync(
      path.join(swiftDir, "Foundation.dll"),
      buildMinimalPe64Dll(["SWIFTCORE.DLL", "_FoundationICU.dll", "KERNEL32.dll"]),
    );
    writeFileSync(path.join(swiftDir, "_FoundationICU.dll"), buildMinimalPe64Dll(["KERNEL32.dll"]));
    writeFileSync(path.join(swiftDir, "UnusedExtra.dll"), buildMinimalPe64Dll(["KERNEL32.dll"]));

    const stageRes = runCliSubprocess([
      "--platform", "windows",
      "--ffi-dir", ffiDir,
      "--crt-dir", crtDir,
      "--swift-lib-dir", swiftDir,
      "--out-dir", outDir,
      "--json",
    ]);
    assert.equal(stageRes.status, 0, stageRes.stderr);
    const stageJson = JSON.parse(stageRes.stdout);
    assert.equal(stageJson.ok, true);
    assert.equal(stageJson.files.length, 11); // 1 ffi + 7 crt + 3 runtime
    assert.deepEqual(
      stageJson.files.filter((f) => f.role === "runtime").map((f) => f.filename),
      ["Foundation.dll", "_FoundationICU.dll", "swiftCore.dll"],
    );
    assert.equal(existsSync(path.join(outDir, "UnusedExtra.dll")), false);

    const checkRes = runCliSubprocess([
      "--check",
      "--platform", "windows",
      "--out-dir", outDir,
      "--json",
    ]);
    assert.equal(checkRes.status, 0, checkRes.stderr);
    assert.equal(JSON.parse(checkRes.stdout).files.length, 11);

    // 篡改 runtime DLL SHA-256 必须被 --check 拦截
    const targetSwiftCore = path.join(outDir, "swiftCore.dll");
    const tamperedBytes = Buffer.from(readFileSync(targetSwiftCore));
    tamperedBytes[tamperedBytes.length - 1] ^= 0xaa;
    writeFileSync(targetSwiftCore, tamperedBytes);
    const tamperedCheck = checkFfiBundle({ platform: "windows", outDir });
    assert.equal(tamperedCheck.ok, false);
    assert.ok(tamperedCheck.errors.some((e) => e.code === "SHA256_MISMATCH" && e.file === "swiftCore.dll"));

    // 伪造 Windows 系统 DLL 为 runtime 条目必须被 --check 拦截
    const manifestPath = path.join(outDir, "ffi-bundle-manifest.windows.json");
    const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
    manifest.files.push({
      filename: "ntdll.dll",
      role: "runtime",
      configSource: null,
      bundleTarget: "ntdll.dll",
      size: 16,
      sha256: "c".repeat(64),
    });
    writeFileSync(manifestPath, JSON.stringify(manifest, null, 2));
    const forgedCheck = checkFfiBundle({ platform: "windows", outDir });
    assert.equal(forgedCheck.ok, false);
    assert.ok(forgedCheck.errors.some((e) => e.code === "INVALID_RUNTIME_ENTRY" && e.file === "ntdll.dll"));
  });
});

// ============================================================================
// 3. Fail-Closed 反向对照：缺失、空文件、符号链接、篡改、清单漂移与路径穿越
// ============================================================================

test("Fail-Closed：缺失源文件、0 字节空文件、目录冒充文件均在复制前拦截且不产出半成品", () => {
  withTempDir((tmp) => {
    const ffiDir = path.join(tmp, "ffi");
    const crtDir = path.join(tmp, "crt");
    const outDir = path.join(tmp, "out");

    // 1. Linux 缺失 .so
    mkdirSync(ffiDir, { recursive: true });
    const missLinux = stageFfiBundle({ platform: "linux", ffiDir, outDir });
    assert.equal(missLinux.ok, false);
    assert.equal(missLinux.errors[0].code, "MISSING_FILE");
    assert.equal(existsSync(outDir), false);

    // 2. Linux 空文件 (0 bytes)
    writeFiles(ffiDir, { "libDSCoreFFI.so": "" });
    const emptyLinux = stageFfiBundle({ platform: "linux", ffiDir, outDir });
    assert.equal(emptyLinux.ok, false);
    assert.equal(emptyLinux.errors[0].code, "EMPTY_FILE");
    assert.equal(existsSync(outDir), false);

    // 3. Windows 缺 1 个 CRT DLL 且另 1 个为 0 字节
    writeFiles(ffiDir, { "DSCoreFFI.dll": "MZ-ok" });
    const partialCrt = Object.fromEntries(WINDOWS_CRT_DLLS.slice(0, 6).map((n) => [n, `MZ-${n}`]));
    partialCrt[WINDOWS_CRT_DLLS[0]] = "";
    writeFiles(crtDir, partialCrt);
    const partialWin = stageFfiBundle({ platform: "windows", ffiDir, crtDir, outDir });
    assert.equal(partialWin.ok, false);
    assert.ok(partialWin.errors.some((e) => e.code === "EMPTY_FILE" && e.file === WINDOWS_CRT_DLLS[0]));
    assert.ok(partialWin.errors.some((e) => e.code === "MISSING_FILE" && e.file === WINDOWS_CRT_DLLS[6]));
    assert.equal(existsSync(outDir), false, "任一文件失败时不得复制其余文件");

    // 4. 目录冒充普通文件
    const dirFakeFfi = path.join(tmp, "dir-fake");
    mkdirSync(path.join(dirFakeFfi, "libDSCoreFFI.so"), { recursive: true });
    const notFile = stageFfiBundle({ platform: "linux", ffiDir: dirFakeFfi, outDir });
    assert.equal(notFile.ok, false);
    assert.equal(notFile.errors[0].code, "NOT_REGULAR_FILE");
  });
});

test("Fail-Closed：符号链接源文件、符号链接目录、符号链接目标及符号链接 manifest 一律拒绝", () => {
  withTempDir((tmp) => {
    const realDir = path.join(tmp, "real");
    const ffiDir = path.join(tmp, "ffi-sym");
    const outDir = path.join(tmp, "out");
    writeFiles(realDir, { "real.so": "ELF-real-content" });
    mkdirSync(ffiDir, { recursive: true });
    symlinkSync(path.join(realDir, "real.so"), path.join(ffiDir, "libDSCoreFFI.so"));

    // 1. 符号链接源文件
    const symSrc = stageFfiBundle({ platform: "linux", ffiDir, outDir });
    assert.equal(symSrc.ok, false);
    assert.equal(symSrc.errors[0].code, "SYMLINK_FILE");
    assert.equal(existsSync(outDir), false);

    // 2. 符号链接源目录
    const realFfi = path.join(tmp, "real-ffi");
    writeFiles(realFfi, { "libDSCoreFFI.so": "ELF-good" });
    const linkFfiDir = path.join(tmp, "link-ffi-dir");
    symlinkSync(realFfi, linkFfiDir);
    const symDir = stageFfiBundle({ platform: "linux", ffiDir: linkFfiDir, outDir });
    assert.equal(symDir.ok, false);
    assert.equal(symDir.errors[0].code, "SYMLINK_DIR");

    // 3. 符号链接目标文件（暂存阶段拒绝覆盖符号链接）
    mkdirSync(outDir, { recursive: true });
    symlinkSync(path.join(realDir, "real.so"), path.join(outDir, "libDSCoreFFI.so"));
    const symTarget = stageFfiBundle({ platform: "linux", ffiDir: realFfi, outDir });
    assert.equal(symTarget.ok, false);
    assert.equal(symTarget.errors[0].code, "SYMLINK_TARGET");
    assert.equal(lstatSync(path.join(outDir, "libDSCoreFFI.so")).isSymbolicLink(), true);

    // 4. --check 阶段：即便符号链接指向与 manifest SHA-256 完全一致的文件，也必须拒绝
    const goodOut = path.join(tmp, "good-out");
    assert.equal(stageFfiBundle({ platform: "linux", ffiDir: realFfi, outDir: goodOut }).ok, true);
    assert.equal(checkFfiBundle({ platform: "linux", outDir: goodOut }).ok, true);

    unlinkSync(path.join(goodOut, "libDSCoreFFI.so"));
    symlinkSync(path.join(realFfi, "libDSCoreFFI.so"), path.join(goodOut, "libDSCoreFFI.so"));
    const symCheck = checkFfiBundle({ platform: "linux", outDir: goodOut });
    assert.equal(symCheck.ok, false);
    assert.ok(symCheck.errors.some((e) => e.code === "SYMLINK_FILE"));

    // 5. --check 阶段拒绝符号链接 manifest
    const goodOut2 = path.join(tmp, "good-out-2");
    assert.equal(stageFfiBundle({ platform: "linux", ffiDir: realFfi, outDir: goodOut2 }).ok, true);
    const realManifest = path.join(tmp, "real-manifest.json");
    writeFileSync(realManifest, readFileSync(path.join(goodOut2, "ffi-bundle-manifest.linux.json")));
    unlinkSync(path.join(goodOut2, "ffi-bundle-manifest.linux.json"));
    symlinkSync(realManifest, path.join(goodOut2, "ffi-bundle-manifest.linux.json"));
    const symManifestCheck = checkFfiBundle({ platform: "linux", outDir: goodOut2 });
    assert.equal(symManifestCheck.ok, false);
    assert.ok(symManifestCheck.errors.some((e) => e.code === "SYMLINK_FILE"));
  });
});

test("Fail-Closed：--check 拦截 SHA-256 篡改、大小变化、空文件、缺失/错平台/含路径穿越的 manifest", () => {
  withTempDir((tmp) => {
    const ffiDir = path.join(tmp, "ffi");
    const outDir = path.join(tmp, "out");
    writeFiles(ffiDir, { "libDSCoreFFI.so": "ELF-original-bytes-1234" });
    assert.equal(stageFfiBundle({ platform: "linux", ffiDir, outDir }).ok, true);

    const stagedSo = path.join(outDir, "libDSCoreFFI.so");
    const manifestPath = path.join(outDir, "ffi-bundle-manifest.linux.json");
    const origManifest = readFileSync(manifestPath, "utf8");

    // 1. 等长单字节篡改 -> SHA256_MISMATCH
    writeFileSync(stagedSo, "ELF-original-bytes-1235");
    const tampered = checkFfiBundle({ platform: "linux", outDir });
    assert.equal(tampered.ok, false);
    assert.ok(tampered.errors.some((e) => e.code === "SHA256_MISMATCH"));

    // 2. 截断为 0 字节 -> EMPTY_FILE
    writeFileSync(stagedSo, "");
    const emptied = checkFfiBundle({ platform: "linux", outDir });
    assert.equal(emptied.ok, false);
    assert.ok(emptied.errors.some((e) => e.code === "EMPTY_FILE"));

    // 还原合法二进制，测试 manifest 异常
    writeFileSync(stagedSo, "ELF-original-bytes-1234");
    assert.equal(checkFfiBundle({ platform: "linux", outDir }).ok, true);

    // 3. manifest 平台不匹配
    const wrongPlat = JSON.parse(origManifest);
    wrongPlat.platform = "windows";
    writeFileSync(manifestPath, JSON.stringify(wrongPlat));
    const platMismatch = checkFfiBundle({ platform: "linux", outDir });
    assert.equal(platMismatch.ok, false);
    assert.ok(platMismatch.errors.some((e) => e.code === "MANIFEST_PLATFORM_MISMATCH"));

    // 4. manifest 含路径穿越文件名 + 未知多余条目
    const traversalManifest = JSON.parse(origManifest);
    traversalManifest.files.push({
      filename: "../evil.so",
      role: "ffi",
      size: 4,
      sha256: sha256Of("evil"),
    });
    traversalManifest.files.push({
      filename: "extra.so",
      role: "ffi",
      size: 4,
      sha256: sha256Of("more"),
    });
    writeFileSync(manifestPath, JSON.stringify(traversalManifest));
    const badEntries = checkFfiBundle({ platform: "linux", outDir });
    assert.equal(badEntries.ok, false);
    assert.ok(badEntries.errors.some((e) => e.code === "PATH_TRAVERSAL"));
    assert.ok(badEntries.errors.some((e) => e.code === "UNEXPECTED_MANIFEST_ENTRY"));

    // 5. manifest 损坏 JSON
    writeFileSync(manifestPath, "{not-json");
    const brokenJson = checkFfiBundle({ platform: "linux", outDir });
    assert.equal(brokenJson.ok, false);
    assert.ok(brokenJson.errors.some((e) => e.code === "INVALID_MANIFEST"));

    // 6. 缺失 manifest
    unlinkSync(manifestPath);
    const missingManifest = checkFfiBundle({ platform: "linux", outDir });
    assert.equal(missingManifest.ok, false);
    assert.ok(missingManifest.errors.some((e) => e.code === "MISSING_FILE"));
  });
});

test("Fail-Closed：篡改 Tauri 配置中的路径穿越、绝对路径或 Linux deb/appimage 分叉会被拦截", () => {
  withTempDir((tmp) => {
    const fakeRepo = path.join(tmp, "repo");
    const fakeTauriDir = path.join(fakeRepo, "app", "src-tauri");
    mkdirSync(fakeTauriDir, { recursive: true });

    // 1. 相对路径逃出仓库根
    const escapeConf = path.join(fakeTauriDir, "escape.json");
    writeFileSync(
      escapeConf,
      JSON.stringify({
        bundle: {
          resources: {
            "../../../outside/DSCoreFFI.dll": "DSCoreFFI.dll",
          },
        },
      }),
    );
    assert.throws(
      () => loadRequiredBundleSpec("windows", { configPath: escapeConf }),
      (err) => err.code === "PATH_TRAVERSAL",
    );

    // 2. 绝对路径源
    const absConf = path.join(fakeTauriDir, "abs.json");
    writeFileSync(
      absConf,
      JSON.stringify({
        bundle: {
          resources: {
            "/etc/DSCoreFFI.dll": "DSCoreFFI.dll",
          },
        },
      }),
    );
    assert.throws(
      () => loadRequiredBundleSpec("windows", { configPath: absConf }),
      (err) => err.code === "PATH_TRAVERSAL",
    );

    // 3. Windows target 含路径穿越
    const badTargetConf = path.join(fakeTauriDir, "bad-target.json");
    writeFileSync(
      badTargetConf,
      JSON.stringify({
        bundle: {
          resources: {
            "../../.build/release/DSCoreFFI.dll": "../DSCoreFFI.dll",
          },
        },
      }),
    );
    assert.throws(
      () => loadRequiredBundleSpec("windows", { configPath: badTargetConf }),
      (err) => err.code === "PATH_TRAVERSAL",
    );

    // 4. Linux deb.files 与 appimage.files 不一致
    const divergeLinuxConf = path.join(fakeTauriDir, "diverge-linux.json");
    writeFileSync(
      divergeLinuxConf,
      JSON.stringify({
        bundle: {
          linux: {
            deb: {
              files: {
                "/usr/lib/matchsticks-driver-station/libDSCoreFFI.so": "../../.build/release/libDSCoreFFI.so",
              },
            },
            appimage: {
              files: {
                "/usr/lib/matchsticks-driver-station/libDSCoreFFI.so": "../../.build/debug/libDSCoreFFI.so",
              },
            },
          },
        },
      }),
    );
    assert.throws(
      () => loadRequiredBundleSpec("linux", { configPath: divergeLinuxConf }),
      (err) => err.code === "CONFIG_MISMATCH",
    );
  });
});

test("CLI 参数校验与错误态 JSON 输出稳定（含 --help、未知参数、Linux 禁用 --crt-dir）", () => {
  const helpRes = runCliSubprocess(["--help"]);
  assert.equal(helpRes.status, 0);
  assert.match(helpRes.stdout, /--platform/);
  assert.match(helpRes.stdout, /--check/);

  const noPlatRes = runCliSubprocess(["--json"]);
  assert.equal(noPlatRes.status, 2);
  const noPlatJson = JSON.parse(noPlatRes.stdout);
  assert.equal(noPlatJson.ok, false);
  assert.equal(noPlatJson.errors[0].code, "MISSING_ARG");

  const badPlatRes = runCliSubprocess(["--platform", "macos", "--ffi-dir", ".", "--json"]);
  assert.equal(badPlatRes.status, 1);
  assert.equal(JSON.parse(badPlatRes.stdout).errors[0].code, "INVALID_PLATFORM");

  const linuxWithCrt = runCliSubprocess(["--platform", "linux", "--ffi-dir", ".", "--crt-dir", ".", "--json"]);
  assert.equal(linuxWithCrt.status, 1);
  assert.equal(JSON.parse(linuxWithCrt.stdout).errors[0].code, "INVALID_ARG");

  assert.throws(() => parseCliArgs(["--unknown-flag"]), (err) => err.code === "UNKNOWN_FLAG");
  assert.throws(() => parseCliArgs(["--platform"]), (err) => err.code === "MISSING_FLAG_VALUE");
});

test("app/package.json 接通 stage:ffi、stage:ffi:check 与 test，且工具与测试无隐私泄漏", () => {
  const pkg = JSON.parse(readFileSync(path.join(APP_DIR, "package.json"), "utf8"));
  assert.equal(pkg.scripts["stage:ffi"], "node scripts/stage-ffi-bundle.mjs");
  assert.equal(pkg.scripts["stage:ffi:check"], "node scripts/stage-ffi-bundle.mjs --check");
  assert.ok(pkg.scripts.test.includes("web/tests/stage-ffi-bundle.test.mjs"));

  const emailLikeRe = /[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}/g;
  for (const filePath of [SCRIPT_PATH, __filename]) {
    const text = readFileSync(filePath, "utf8");
    assert.doesNotMatch(text, /\/Users\/[A-Za-z0-9._-]/, `${path.basename(filePath)} 不得含本机用户路径`);
    assert.doesNotMatch(text, /\/home\/[A-Za-z0-9._-]/, `${path.basename(filePath)} 不得含 Linux 用户路径`);
    assert.deepEqual(text.match(emailLikeRe) ?? [], [], `${path.basename(filePath)} 不得含邮箱地址`);
  }
});

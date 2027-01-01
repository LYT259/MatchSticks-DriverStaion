// app/scripts/verify-linux-bundle.test.mjs — Linux Tauri 打包链接与 rpath 审计工具离线单元测试。
//
// 仅使用 Node 内置模块，100% 离线、零网络请求、不触碰仓库真实 .build 目录。
// 运行：node --test app/scripts/verify-linux-bundle.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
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
  isLinuxSystemBaseLib,
  stageFfiBundle,
} from "./stage-ffi-bundle.mjs";
import {
  EXIT_CODES,
  VERIFY_SCHEMA_VERSION,
  detectLeakedDeveloperPath,
  parseCliArgs,
  parseLddOutput,
  parseReadelfDynamic,
  verifyLinuxBundle,
} from "./verify-linux-bundle.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const VERIFY_SCRIPT = path.join(__dirname, "verify-linux-bundle.mjs");

function withTempDir(fn) {
  const dir = mkdtempSync(path.join(os.tmpdir(), "mds-verify-linux-bundle-"));
  try {
    return fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function createStagedFixture(root) {
  const ffiSrc = path.join(root, "ffi-src");
  const bundleRoot = path.join(root, "bundle");
  const binDir = path.join(bundleRoot, "bin");
  const libDir = path.join(bundleRoot, "lib", "matchsticks-driver-station");
  mkdirSync(ffiSrc, { recursive: true });
  mkdirSync(binDir, { recursive: true });

  writeFileSync(path.join(ffiSrc, "libDSCoreFFI.so"), "ELF-synthetic-libDSCoreFFI-payload-v1");
  const staged = stageFfiBundle({
    platform: "linux",
    ffiDir: ffiSrc,
    outDir: libDir,
  });
  assert.equal(staged.ok, true);

  const binaryPath = path.join(binDir, "matchsticks-driver-station");
  writeFileSync(binaryPath, "ELF-synthetic-matchsticks-driver-station-bin");
  chmodSync(binaryPath, 0o755);

  return {
    bundleRoot,
    binDir,
    libDir,
    binaryPath,
    stagedSo: path.join(libDir, "libDSCoreFFI.so"),
    manifestPath: path.join(libDir, "ffi-bundle-manifest.linux.json"),
  };
}

const GOOD_READELF = `
Dynamic section at offset 0x12345 contains 28 entries:
  Tag        Type                         Name/Value
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             Shared library: [libwebkit2gtk-4.1.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
`;

const GOOD_LDD_INSTALLED = `
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibDSCoreFFI.so => /usr/lib/matchsticks-driver-station/libDSCoreFFI.so (0x00007f0000100000)
\tlibwebkit2gtk-4.1.so.0 => /lib/x86_64-linux-gnu/libwebkit2gtk-4.1.so.0 (0x00007f0000200000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
`;

test("parseReadelfDynamic 与 parseLddOutput 正确解析标准 GNU ELF 输出", () => {
  const dyn = parseReadelfDynamic(GOOD_READELF);
  assert.deepEqual(dyn.needed, ["libDSCoreFFI.so", "libwebkit2gtk-4.1.so.0", "libc.so.6"]);
  assert.deepEqual(dyn.runpaths, ["$ORIGIN", "$ORIGIN/../lib/matchsticks-driver-station"]);
  assert.equal(dyn.hasEmptyRpathEntry, false);
  assert.equal(dyn.rawTagCount, 4);

  // 非英文 locale（例如实体 Linux zh_CN.UTF-8 下 GNU readelf 输出「共享库：[...]」）同样可解析
  const localizedReadelf = `
 0x0000000000000001 (NEEDED)             共享库：[libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             共享库：[libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
`;
  const locDyn = parseReadelfDynamic(localizedReadelf);
  assert.deepEqual(locDyn.needed, ["libDSCoreFFI.so", "libc.so.6"]);
  assert.deepEqual(locDyn.runpaths, ["$ORIGIN", "$ORIGIN/../lib/matchsticks-driver-station"]);

  const ldd = parseLddOutput(GOOD_LDD_INSTALLED);
  assert.equal(ldd.notDynamic, false);
  assert.deepEqual(ldd.missing, []);
  assert.equal(ldd.entries.length, 5);
  assert.equal(
    ldd.entries.find((e) => e.name === "libDSCoreFFI.so")?.resolvedPath,
    "/usr/lib/matchsticks-driver-station/libDSCoreFFI.so",
  );
});

test("detectLeakedDeveloperPath 识别本机/开发者/临时/构建产物绝对路径且放行系统与 $ORIGIN 路径", () => {
  const leakedCases = [
    "/home/builder/project/.build/release",
    "/Users/builder/project/.build/release",
    "/root/.cargo/bin",
    "/tmp/mds-smoke/lib",
    "/var/folders/ab/cd/T/build",
    "/opt/worktrees/branch/.build/release",
    "/opt/repo/app/src-tauri/target/release",
    "C:\\Users\\builder\\project",
  ];
  for (const sample of leakedCases) {
    assert.equal(detectLeakedDeveloperPath(sample).leaked, true, `应识别泄漏路径：${sample}`);
  }

  const safeCases = [
    "$ORIGIN",
    "$ORIGIN/../lib/matchsticks-driver-station",
    "/usr/lib/matchsticks-driver-station/libDSCoreFFI.so",
    "/lib/x86_64-linux-gnu/libc.so.6",
    "/lib64/ld-linux-x86-64.so.2",
  ];
  for (const sample of safeCases) {
    assert.equal(detectLeakedDeveloperPath(sample).leaked, false, `不应误报安全路径：${sample}`);
  }
});

test("正向验证：合法 staged FFI + 相对 $ORIGIN RUNPATH + 完整 ldd 解析通过", () => {
  withTempDir((tmp) => {
    const fx = createStagedFixture(tmp);
    const stagedLdd = `
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibDSCoreFFI.so => ${fx.stagedSo} (0x00007f0000100000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
`;
    const result = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfOutput: GOOD_READELF,
      lddOutput: stagedLdd,
    });
    assert.equal(result.ok, true);
    assert.equal(result.exitCode, EXIT_CODES.OK);
    assert.equal(result.schemaVersion, VERIFY_SCHEMA_VERSION);
    assert.equal(result.dynamic.hasFfiNeeded, true);
    assert.equal(result.ldd.ffiResolved, true);
    assert.deepEqual(result.errors, []);
  });
});

test("反向对照：SHA-256 篡改返回退出码 11，缺失 libDSCoreFFI.so 返回退出码 10", () => {
  withTempDir((tmp) => {
    const fx = createStagedFixture(tmp);

    // 1. 等长单字节篡改 -> SHA256_MISMATCH (11)
    writeFileSync(fx.stagedSo, "ELF-synthetic-libDSCoreFFI-payload-v2");
    const tampered = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: GOOD_READELF,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(tampered.ok, false);
    assert.equal(tampered.exitCode, EXIT_CODES.SHA256_MISMATCH);
    assert.ok(tampered.errors.some((e) => e.code === "SHA256_MISMATCH"));

    // 2. 删除 staged libDSCoreFFI.so -> FFI_STAGING_FAILED (10)
    unlinkSync(fx.stagedSo);
    const missing = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: GOOD_READELF,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(missing.ok, false);
    assert.equal(missing.exitCode, EXIT_CODES.FFI_STAGING_FAILED);
    assert.ok(missing.errors.some((e) => e.code === "MISSING_FILE"));
  });
});

test("反向对照：缺失 $ORIGIN rpath、含空片段 :: 或非相对 rpath 返回退出码 13", () => {
  withTempDir((tmp) => {
    const fx = createStagedFixture(tmp);

    const noRpath = `
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
`;
    const r1 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: noRpath,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(r1.ok, false);
    assert.equal(r1.exitCode, EXIT_CODES.RPATH_INVALID);
    assert.ok(r1.errors.some((e) => e.code === "RPATH_MISSING_ORIGIN"));

    const emptySegRpath = `
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN::$ORIGIN/../lib/matchsticks-driver-station]
`;
    const r2 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: emptySegRpath,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(r2.ok, false);
    assert.equal(r2.exitCode, EXIT_CODES.RPATH_INVALID);
    assert.ok(r2.errors.some((e) => e.code === "RPATH_EMPTY_ENTRY"));

    const absSystemRpath = `
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x000000000000001d (RUNPATH)            Library runpath: [/usr/local/lib:$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
`;
    const r3 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: absSystemRpath,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(r3.ok, false);
    assert.equal(r3.exitCode, EXIT_CODES.RPATH_INVALID);
    assert.ok(r3.errors.some((e) => e.code === "RPATH_NON_RELATIVE"));
  });
});

test("反向对照：RUNPATH 或 ldd 泄漏 /home/ 或 /Users/ 开发者绝对路径返回退出码 14", () => {
  withTempDir((tmp) => {
    const fx = createStagedFixture(tmp);

    const leakedHomeRpath = `
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x000000000000001d (RUNPATH)            Library runpath: [/home/builder/repo/.build/release:$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
`;
    const r1 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfOutput: leakedHomeRpath,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(r1.ok, false);
    assert.equal(r1.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(r1.errors.some((e) => e.code === "LEAKED_DEV_PATH"));

    const leakedUsersLdd = `
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibDSCoreFFI.so => /Users/builder/repo/.build/release/libDSCoreFFI.so (0x00007f0000100000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
`;
    const r2 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfOutput: GOOD_READELF,
      lddOutput: leakedUsersLdd,
    });
    assert.equal(r2.ok, false);
    assert.equal(r2.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(r2.errors.some((e) => e.code === "LEAKED_DEV_PATH"));
  });
});

test("反向对照：缺失 libDSCoreFFI.so 链接返回 15，缺失其他 .so 依赖返回 16，符号链接二进制返回 12", () => {
  withTempDir((tmp) => {
    const fx = createStagedFixture(tmp);

    // 1. DT_NEEDED 缺失 libDSCoreFFI.so -> 15
    const missingFfiNeeded = `
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
`;
    const r1 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: missingFfiNeeded,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(r1.ok, false);
    assert.equal(r1.exitCode, EXIT_CODES.FFI_LINK_MISSING);
    assert.ok(r1.errors.some((e) => e.code === "FFI_NOT_NEEDED"));

    // 2. ldd 报 libDSCoreFFI.so => not found -> 15
    const missingFfiLdd = `
\tlibDSCoreFFI.so => not found
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
`;
    const r2 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: GOOD_READELF,
      lddOutput: missingFfiLdd,
    });
    assert.equal(r2.ok, false);
    assert.equal(r2.exitCode, EXIT_CODES.FFI_LINK_MISSING);
    assert.ok(r2.errors.some((e) => e.code === "FFI_LDD_NOT_FOUND"));

    // 3. ldd 报其他系统库 not found -> 16
    const missingOtherDep = `
\tlibDSCoreFFI.so => /usr/lib/matchsticks-driver-station/libDSCoreFFI.so (0x00007f0000100000)
\tlibwebkit2gtk-4.1.so.0 => not found
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
`;
    const r3 = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      readelfOutput: GOOD_READELF,
      lddOutput: missingOtherDep,
    });
    assert.equal(r3.ok, false);
    assert.equal(r3.exitCode, EXIT_CODES.MISSING_SO_DEP);
    assert.ok(r3.errors.some((e) => e.code === "MISSING_SO_DEP"));

    // 4. 符号链接可执行文件 -> 12
    const symBin = path.join(tmp, "sym-bin");
    symlinkSync(fx.binaryPath, symBin);
    const r4 = verifyLinuxBundle({
      binaryPath: symBin,
      ffiOutDir: fx.libDir,
      readelfOutput: GOOD_READELF,
      lddOutput: GOOD_LDD_INSTALLED,
    });
    assert.equal(r4.ok, false);
    assert.equal(r4.exitCode, EXIT_CODES.BINARY_INVALID);
    assert.ok(r4.errors.some((e) => e.code === "BINARY_SYMLINK"));
  });
});

test("CLI 端到端：支持可注入 mock readelf/ldd（同时审计二进制与打包 .so 且剥离 LD_LIBRARY_PATH）与非法参数退出码 2", () => {
  withTempDir((tmp) => {
    const fx = createStagedFixture(tmp);
    const mockDir = path.join(tmp, "mock-bin");
    mkdirSync(mockDir, { recursive: true });

    const mockReadelf = path.join(mockDir, "mock-readelf");
    writeFileSync(
      mockReadelf,
      `#!/bin/sh
if [ "$1" != "-d" ]; then echo "expected -d" >&2; exit 2; fi
if [ "\${LC_ALL:-}" != "C" ] || [ "\${LANG:-}" != "C" ]; then
  echo "expected LC_ALL=C and LANG=C" >&2
  exit 8
fi
case "$(basename "$2")" in
  libDSCoreFFI.so)
    cat <<'EOF'
 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
EOF
    ;;
  *)
    cat <<'EOF'
${GOOD_READELF}
EOF
    ;;
esac
`,
    );
    chmodSync(mockReadelf, 0o755);

    const mockLdd = path.join(mockDir, "mock-ldd");
    writeFileSync(
      mockLdd,
      `#!/bin/sh
if [ -n "\${LD_LIBRARY_PATH:-}" ]; then
  echo "LD_LIBRARY_PATH should be stripped during bundle audit" >&2
  exit 9
fi
if [ "\${LC_ALL:-}" != "C" ] || [ "\${LANG:-}" != "C" ]; then
  echo "expected LC_ALL=C and LANG=C" >&2
  exit 8
fi
target_dir="$(cd "$(dirname "$1")" && pwd)"
case "$(basename "$1")" in
  libDSCoreFFI.so)
    cat <<'EOF'
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibm.so.6 => /lib/x86_64-linux-gnu/libm.so.6 (0x00007f0000200000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
EOF
    ;;
  *)
    staged_so="\${target_dir}/../lib/matchsticks-driver-station/libDSCoreFFI.so"
    cat <<EOF
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibDSCoreFFI.so => \${staged_so} (0x00007f0000100000)
\tlibwebkit2gtk-4.1.so.0 => /lib/x86_64-linux-gnu/libwebkit2gtk-4.1.so.0 (0x00007f0000200000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
EOF
    ;;
esac
`,
    );
    chmodSync(mockLdd, 0o755);

    const okProc = spawnSync(
      process.execPath,
      [
        VERIFY_SCRIPT,
        "--binary", fx.binaryPath,
        "--ffi-out-dir", fx.libDir,
        "--bundle-root", fx.bundleRoot,
        "--readelf", mockReadelf,
        "--ldd", mockLdd,
        "--json",
      ],
      {
        encoding: "utf8",
        env: {
          ...process.env,
          LC_ALL: "zh_CN.UTF-8",
          LANG: "zh_CN.UTF-8",
          LD_LIBRARY_PATH: "/home/builder/should-be-stripped",
        },
      },
    );
    assert.equal(okProc.status, 0, okProc.stderr);
    const parsed = JSON.parse(okProc.stdout);
    assert.equal(parsed.ok, true);
    assert.equal(parsed.exitCode, 0);
    assert.equal(parsed.libraries.length, 1);
    assert.equal(parsed.libraries[0].filename, "libDSCoreFFI.so");
    assert.equal(parsed.libraries[0].ok, true);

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

// ============================================================================
// Swift 运行库 .so 传递收集、清单校验、多 ELF 审计与跨目录重定位回归
// ============================================================================

function writeRuntimeGraphMocks(mockDir) {
  mkdirSync(mockDir, { recursive: true });
  const mockReadelf = path.join(mockDir, "readelf-runtime");
  writeFileSync(
    mockReadelf,
    `#!/bin/sh
if [ "$1" != "-d" ]; then echo "expected -d" >&2; exit 2; fi
case "$(basename "$2")" in
  matchsticks-driver-station)
    cat <<'EOF'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             Shared library: [libwebkit2gtk-4.1.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
EOF
    ;;
  libDSCoreFFI.so)
    cat <<'EOF'
 0x0000000000000001 (NEEDED)             Shared library: [libswiftCore.so]
 0x0000000000000001 (NEEDED)             Shared library: [libFoundation.so]
 0x0000000000000001 (NEEDED)             Shared library: [libBlocksRuntime.so]
 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
EOF
    ;;
  libFoundation.so)
    cat <<'EOF'
 0x0000000000000001 (NEEDED)             Shared library: [libswiftCore.so]
 0x0000000000000001 (NEEDED)             Shared library: [lib_FoundationICU.so]
 0x0000000000000001 (NEEDED)             Shared library: [libBlocksRuntime.so]
 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libgcc_s.so.1]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
EOF
    ;;
  libswiftCore.so)
    cat <<'EOF'
 0x0000000000000001 (NEEDED)             Shared library: [libstdc++.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libgcc_s.so.1]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [ld-linux-x86-64.so.2]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
EOF
    ;;
  lib_FoundationICU.so)
    cat <<'EOF'
 0x0000000000000001 (NEEDED)             Shared library: [libstdc++.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libgcc_s.so.1]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
EOF
    ;;
  libBlocksRuntime.so)
    cat <<'EOF'
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
EOF
    ;;
  *)
    echo "unexpected target: $2" >&2
    exit 3
    ;;
esac
`,
  );
  chmodSync(mockReadelf, 0o755);

  const mockLdd = path.join(mockDir, "ldd-runtime");
  writeFileSync(
    mockLdd,
    `#!/bin/sh
if [ -n "\${LD_LIBRARY_PATH:-}" ]; then
  echo "LD_LIBRARY_PATH should be stripped" >&2
  exit 9
fi
target_dir="$(cd "$(dirname "$1")" && pwd)"
case "$(basename "$1")" in
  matchsticks-driver-station)
    lib_dir="$(cd "\${target_dir}/../lib/matchsticks-driver-station" && pwd)"
    cat <<EOF
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibDSCoreFFI.so => \${lib_dir}/libDSCoreFFI.so (0x00007f0000100000)
\tlibswiftCore.so => \${lib_dir}/libswiftCore.so (0x00007f0000110000)
\tlibFoundation.so => \${lib_dir}/libFoundation.so (0x00007f0000120000)
\tlib_FoundationICU.so => \${lib_dir}/lib_FoundationICU.so (0x00007f0000130000)
\tlibBlocksRuntime.so => \${lib_dir}/libBlocksRuntime.so (0x00007f0000140000)
\tlibwebkit2gtk-4.1.so.0 => /lib/x86_64-linux-gnu/libwebkit2gtk-4.1.so.0 (0x00007f0000200000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
EOF
    ;;
  libDSCoreFFI.so)
    cat <<EOF
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibswiftCore.so => \${target_dir}/libswiftCore.so (0x00007f0000110000)
\tlibFoundation.so => \${target_dir}/libFoundation.so (0x00007f0000120000)
\tlib_FoundationICU.so => \${target_dir}/lib_FoundationICU.so (0x00007f0000130000)
\tlibBlocksRuntime.so => \${target_dir}/libBlocksRuntime.so (0x00007f0000140000)
\tlibm.so.6 => /lib/x86_64-linux-gnu/libm.so.6 (0x00007f0000210000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\tlibstdc++.so.6 => /lib/x86_64-linux-gnu/libstdc++.so.6 (0x00007f0000310000)
\tlibgcc_s.so.1 => /lib/x86_64-linux-gnu/libgcc_s.so.1 (0x00007f0000320000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
EOF
    ;;
  libFoundation.so)
    cat <<EOF
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibswiftCore.so => \${target_dir}/libswiftCore.so (0x00007f0000110000)
\tlib_FoundationICU.so => \${target_dir}/lib_FoundationICU.so (0x00007f0000130000)
\tlibBlocksRuntime.so => \${target_dir}/libBlocksRuntime.so (0x00007f0000140000)
\tlibm.so.6 => /lib/x86_64-linux-gnu/libm.so.6 (0x00007f0000210000)
\tlibgcc_s.so.1 => /lib/x86_64-linux-gnu/libgcc_s.so.1 (0x00007f0000320000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
EOF
    ;;
  libswiftCore.so|lib_FoundationICU.so)
    cat <<EOF
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibstdc++.so.6 => /lib/x86_64-linux-gnu/libstdc++.so.6 (0x00007f0000310000)
\tlibm.so.6 => /lib/x86_64-linux-gnu/libm.so.6 (0x00007f0000210000)
\tlibgcc_s.so.1 => /lib/x86_64-linux-gnu/libgcc_s.so.1 (0x00007f0000320000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
EOF
    ;;
  libBlocksRuntime.so)
    cat <<EOF
\tlinux-vdso.so.1 (0x00007ffd00000000)
\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
\t/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
EOF
    ;;
  *)
    echo "unexpected ldd target: $1" >&2
    exit 3
    ;;
esac
`,
  );
  chmodSync(mockLdd, 0o755);

  return { mockReadelf, mockLdd };
}

function createRuntimeBundleFixture(root) {
  const ffiSrc = path.join(root, "ffi-src");
  const swiftLibSrc = path.join(root, "swift-runtime-src");
  const mockDir = path.join(root, "mocks");
  const bundleRoot = path.join(root, "bundle");
  const binDir = path.join(bundleRoot, "bin");
  const libDir = path.join(bundleRoot, "lib", "matchsticks-driver-station");

  mkdirSync(ffiSrc, { recursive: true });
  mkdirSync(swiftLibSrc, { recursive: true });
  mkdirSync(binDir, { recursive: true });

  writeFileSync(path.join(ffiSrc, "libDSCoreFFI.so"), "ELF-libDSCoreFFI-reloc-v1");
  writeFileSync(path.join(swiftLibSrc, "libswiftCore.so"), "ELF-libswiftCore-v1");
  writeFileSync(path.join(swiftLibSrc, "libFoundation.so"), "ELF-libFoundation-v1");
  writeFileSync(path.join(swiftLibSrc, "lib_FoundationICU.so"), "ELF-lib_FoundationICU-v1");
  writeFileSync(path.join(swiftLibSrc, "libBlocksRuntime.so"), "ELF-libBlocksRuntime-v1");
  // 未被引用的无关库不应被误打进清单
  writeFileSync(path.join(swiftLibSrc, "libXCTest.so"), "ELF-unused-xctest");

  const { mockReadelf, mockLdd } = writeRuntimeGraphMocks(mockDir);
  const staged = stageFfiBundle({
    platform: "linux",
    ffiDir: ffiSrc,
    runtimeLibDir: swiftLibSrc,
    readelfBin: mockReadelf,
    outDir: libDir,
  });
  assert.equal(staged.ok, true, JSON.stringify(staged.errors));

  const binaryPath = path.join(binDir, "matchsticks-driver-station");
  writeFileSync(binaryPath, "ELF-matchsticks-driver-station-reloc-v1");
  chmodSync(binaryPath, 0o755);

  return {
    ffiSrc,
    swiftLibSrc,
    mockReadelf,
    mockLdd,
    bundleRoot,
    binDir,
    libDir,
    binaryPath,
    manifestPath: path.join(libDir, "ffi-bundle-manifest.linux.json"),
    staged,
  };
}

test("isLinuxSystemBaseLib 精准排除 glibc/libstdc++/libgcc_s/loader 且放行全部 Swift 运行库", () => {
  for (const sysLib of [
    "libc.so.6",
    "libm.so.6",
    "libpthread.so.0",
    "libdl.so.2",
    "librt.so.1",
    "libgcc_s.so.1",
    "libstdc++.so.6",
    "ld-linux-x86-64.so.2",
    "ld-linux-aarch64.so.1",
    "linux-vdso.so.1",
  ]) {
    assert.equal(isLinuxSystemBaseLib(sysLib), true, `应判定为系统基座库：${sysLib}`);
  }
  for (const swiftLib of [
    "libDSCoreFFI.so",
    "libswiftCore.so",
    "libFoundation.so",
    "libFoundationEssentials.so",
    "lib_FoundationICU.so",
    "libBlocksRuntime.so",
    "libdispatch.so",
    "libswift_Concurrency.so",
    "libswift_Builtin_float.so",
    "libswiftSynchronization.so",
  ]) {
    assert.equal(isLinuxSystemBaseLib(swiftLib), false, `不应把 Swift 库误判为系统库：${swiftLib}`);
  }
});

test("Linux Swift 运行库传递收集 + SHA-256 清单 + 全量 ELF 审计与跨目录重定位正向闭环", () => {
  withTempDir((tmp) => {
    const fx = createRuntimeBundleFixture(tmp);

    // 应精准收集 1 个 FFI + 4 个传递 Swift 运行库，排除 libXCTest.so 与系统库
    assert.deepEqual(
      fx.staged.files.map((f) => `${f.role}:${f.filename}`),
      [
        "runtime:libBlocksRuntime.so",
        "ffi:libDSCoreFFI.so",
        "runtime:libFoundation.so",
        "runtime:lib_FoundationICU.so",
        "runtime:libswiftCore.so",
      ],
    );
    assert.equal(existsSync(path.join(fx.libDir, "libXCTest.so")), false);

    // 清单中不得泄漏任何宿主绝对路径
    const manifestRaw = readFileSync(fx.manifestPath, "utf8");
    assert.doesNotMatch(manifestRaw, /\/Users\/|\/home\/|\/tmp\/|\/var\//);

    const checked = checkFfiBundle({ platform: "linux", outDir: fx.libDir });
    assert.equal(checked.ok, true);
    assert.equal(checked.files.length, 5);

    // 审计二进制 + 全部 5 个打包 .so
    const verified = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfBin: fx.mockReadelf,
      lddBin: fx.mockLdd,
    });
    assert.equal(verified.ok, true, JSON.stringify(verified.errors));
    assert.equal(verified.exitCode, EXIT_CODES.OK);
    assert.equal(verified.libraries.length, 5);
    assert.ok(verified.libraries.every((lib) => lib.ok));
    assert.equal(
      verified.libraries.find((l) => l.filename === "libBlocksRuntime.so")?.dynamic?.requiresOrigin,
      false,
    );
    assert.equal(
      verified.libraries.find((l) => l.filename === "libDSCoreFFI.so")?.dynamic?.requiresOrigin,
      true,
    );

    // 跨目录重定位验证：复制到全新目录后零 LD_LIBRARY_PATH 仍 100% 通过
    const movedRoot = path.join(tmp, "relocated-bundle-copy");
    cpSync(fx.bundleRoot, movedRoot, { recursive: true });
    const relocated = verifyLinuxBundle({
      binaryPath: path.join(movedRoot, "bin", "matchsticks-driver-station"),
      ffiOutDir: path.join(movedRoot, "lib", "matchsticks-driver-station"),
      bundleRoot: movedRoot,
      readelfBin: fx.mockReadelf,
      lddBin: fx.mockLdd,
    });
    assert.equal(relocated.ok, true, JSON.stringify(relocated.errors));
    assert.equal(relocated.exitCode, EXIT_CODES.OK);
    assert.equal(relocated.libraries.length, 5);
  });
});

test("反向对照：stageFfiBundle 缺失传递 Swift 运行库、符号链接运行库或 Windows 传 --runtime-lib-dir 均 fail-closed", () => {
  withTempDir((tmp) => {
    const ffiSrc = path.join(tmp, "ffi");
    const swiftSrc = path.join(tmp, "swift-incomplete");
    const mockDir = path.join(tmp, "mocks");
    mkdirSync(ffiSrc, { recursive: true });
    mkdirSync(swiftSrc, { recursive: true });
    writeFileSync(path.join(ffiSrc, "libDSCoreFFI.so"), "ELF-ffi");
    writeFileSync(path.join(swiftSrc, "libswiftCore.so"), "ELF-core");
    writeFileSync(path.join(swiftSrc, "libFoundation.so"), "ELF-foundation");
    writeFileSync(path.join(swiftSrc, "libBlocksRuntime.so"), "ELF-blocks");
    // 故意缺少 libFoundation.so 传递依赖的 lib_FoundationICU.so

    const { mockReadelf } = writeRuntimeGraphMocks(mockDir);
    const out1 = path.join(tmp, "out-missing");
    const rMissing = stageFfiBundle({
      platform: "linux",
      ffiDir: ffiSrc,
      runtimeLibDir: swiftSrc,
      readelfBin: mockReadelf,
      outDir: out1,
    });
    assert.equal(rMissing.ok, false);
    assert.ok(rMissing.errors.some((e) => e.code === "MISSING_RUNTIME_DEP" && e.file === "lib_FoundationICU.so"));
    assert.equal(existsSync(out1), false, "缺少传递依赖时不得创建半成品输出目录");

    // 符号链接运行时 .so 源同样拒绝
    const realIcu = path.join(tmp, "real-icu.so");
    writeFileSync(realIcu, "ELF-icu-real");
    symlinkSync(realIcu, path.join(swiftSrc, "lib_FoundationICU.so"));
    const out2 = path.join(tmp, "out-symlink");
    const rSym = stageFfiBundle({
      platform: "linux",
      ffiDir: ffiSrc,
      runtimeLibDir: swiftSrc,
      readelfBin: mockReadelf,
      outDir: out2,
    });
    assert.equal(rSym.ok, false);
    assert.ok(rSym.errors.some((e) => e.code === "SYMLINK_FILE" && e.file === "lib_FoundationICU.so"));
    assert.equal(existsSync(out2), false);

    // Windows 平台拒绝 --runtime-lib-dir
    const rWin = stageFfiBundle({
      platform: "windows",
      ffiDir: ffiSrc,
      runtimeLibDir: swiftSrc,
      outDir: path.join(tmp, "out-win"),
    });
    assert.equal(rWin.ok, false);
    assert.equal(rWin.errors[0].code, "INVALID_ARG");

    // manifest 伪造系统基座库 libc.so.6 为 runtime 条目 -> 拒绝
    const fx = createRuntimeBundleFixture(path.join(tmp, "forged-sys"));
    const manifest = JSON.parse(readFileSync(fx.manifestPath, "utf8"));
    manifest.files.push({
      filename: "libc.so.6",
      role: "runtime",
      configSource: null,
      bundleTarget: "/usr/lib/matchsticks-driver-station/libc.so.6",
      size: 10,
      sha256: "a".repeat(64),
    });
    writeFileSync(fx.manifestPath, JSON.stringify(manifest, null, 2));
    const checkForged = checkFfiBundle({ platform: "linux", outDir: fx.libDir });
    assert.equal(checkForged.ok, false);
    assert.ok(checkForged.errors.some((e) => e.code === "INVALID_RUNTIME_ENTRY" && e.file === "libc.so.6"));
  });
});

test("反向对照：libDSCoreFFI.so 或打包运行库 .so 泄漏 /home/ DT_RUNPATH、缺 $ORIGIN、缺打包运行库或含未登记 .so 均被拦截", () => {
  withTempDir((tmp) => {
    const fx = createRuntimeBundleFixture(tmp);

    // 1. libDSCoreFFI.so 自身 DT_RUNPATH 泄漏 /home/... -> exit 14
    const leakedFfiRes = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfOutput: GOOD_READELF,
      lddOutput: `\tlibDSCoreFFI.so => ${path.join(fx.libDir, "libDSCoreFFI.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      libReadelfOutputs: {
        "libDSCoreFFI.so": `
 0x0000000000000001 (NEEDED)             Shared library: [libswiftCore.so]
 0x000000000000001d (RUNPATH)            Library runpath: [/home/builder/toolchains/swift/usr/lib/swift/linux:$ORIGIN]
`,
        "libFoundation.so": ` 0x0000000000000001 (NEEDED) Shared library: [libswiftCore.so]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libswiftCore.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "lib_FoundationICU.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libBlocksRuntime.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n`,
      },
      libLddOutputs: {
        "libDSCoreFFI.so": `\tlibswiftCore.so => ${path.join(fx.libDir, "libswiftCore.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libFoundation.so": `\tlibswiftCore.so => ${path.join(fx.libDir, "libswiftCore.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libswiftCore.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "lib_FoundationICU.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libBlocksRuntime.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      },
    });
    assert.equal(leakedFfiRes.ok, false);
    assert.equal(leakedFfiRes.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(leakedFfiRes.errors.some((e) => e.code === "LEAKED_DEV_PATH" && e.message.includes("libDSCoreFFI.so")));

    // 2. libDSCoreFFI.so 缺失 $ORIGIN RUNPATH -> exit 13
    const noOriginFfiRes = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfOutput: GOOD_READELF,
      lddOutput: `\tlibDSCoreFFI.so => ${path.join(fx.libDir, "libDSCoreFFI.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      libReadelfOutputs: {
        "libDSCoreFFI.so": ` 0x0000000000000001 (NEEDED) Shared library: [libswiftCore.so]\n`,
        "libFoundation.so": ` 0x0000000000000001 (NEEDED) Shared library: [libswiftCore.so]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libswiftCore.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "lib_FoundationICU.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libBlocksRuntime.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n`,
      },
      libLddOutputs: {
        "libDSCoreFFI.so": `\tlibswiftCore.so => ${path.join(fx.libDir, "libswiftCore.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libFoundation.so": `\tlibswiftCore.so => ${path.join(fx.libDir, "libswiftCore.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libswiftCore.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "lib_FoundationICU.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libBlocksRuntime.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      },
    });
    assert.equal(noOriginFfiRes.ok, false);
    assert.equal(noOriginFfiRes.exitCode, EXIT_CODES.RPATH_INVALID);
    assert.ok(noOriginFfiRes.errors.some((e) => e.code === "RPATH_MISSING_ORIGIN" && e.message.includes("libDSCoreFFI.so")));

    // 3. libDSCoreFFI.so 依赖未打包进清单的 libswiftDispatch.so（且 ldd 报 not found）-> exit 16
    const missingSwiftDepRes = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfOutput: GOOD_READELF,
      lddOutput: `\tlibDSCoreFFI.so => ${path.join(fx.libDir, "libDSCoreFFI.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      libReadelfOutputs: {
        "libDSCoreFFI.so": ` 0x0000000000000001 (NEEDED) Shared library: [libswiftDispatch.so]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libFoundation.so": ` 0x0000000000000001 (NEEDED) Shared library: [libswiftCore.so]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libswiftCore.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "lib_FoundationICU.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libBlocksRuntime.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n`,
      },
      libLddOutputs: {
        "libDSCoreFFI.so": `\tlibswiftDispatch.so => not found\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libFoundation.so": `\tlibswiftCore.so => ${path.join(fx.libDir, "libswiftCore.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libswiftCore.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "lib_FoundationICU.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libBlocksRuntime.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      },
    });
    assert.equal(missingSwiftDepRes.ok, false);
    assert.equal(missingSwiftDepRes.exitCode, EXIT_CODES.MISSING_SO_DEP);
    assert.ok(missingSwiftDepRes.errors.some((e) => e.code === "MISSING_BUNDLED_RUNTIME_SO" && e.detail === "libswiftDispatch.so"));
    assert.ok(missingSwiftDepRes.errors.some((e) => e.code === "MISSING_SO_DEP" && e.detail === "libswiftDispatch.so"));

    // 4. 打包 Swift 运行库从宿主 /usr/lib/swift/linux 而非暂存 $ORIGIN 解析 -> exit 13
    const outsideOriginRes = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfOutput: GOOD_READELF,
      lddOutput: `\tlibDSCoreFFI.so => ${path.join(fx.libDir, "libDSCoreFFI.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      libReadelfOutputs: {
        "libDSCoreFFI.so": ` 0x0000000000000001 (NEEDED) Shared library: [libswiftCore.so]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libFoundation.so": ` 0x0000000000000001 (NEEDED) Shared library: [libswiftCore.so]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libswiftCore.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "lib_FoundationICU.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]\n`,
        "libBlocksRuntime.so": ` 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]\n`,
      },
      libLddOutputs: {
        "libDSCoreFFI.so": `\tlibswiftCore.so => /usr/lib/swift/linux/libswiftCore.so (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libFoundation.so": `\tlibswiftCore.so => ${path.join(fx.libDir, "libswiftCore.so")} (0x1)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libswiftCore.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "lib_FoundationICU.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
        "libBlocksRuntime.so": `\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x2)\n`,
      },
    });
    assert.equal(outsideOriginRes.ok, false);
    assert.equal(outsideOriginRes.exitCode, EXIT_CODES.RPATH_INVALID);
    assert.ok(outsideOriginRes.errors.some((e) => e.code === "RUNTIME_SO_OUTSIDE_ORIGIN"));

    // 5. 暂存目录混入未登记的 librogue.so -> exit 10
    const rogueSo = path.join(fx.libDir, "librogue.so");
    writeFileSync(rogueSo, "ELF-rogue");
    const unmanifestedRes = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfBin: fx.mockReadelf,
      lddBin: fx.mockLdd,
    });
    assert.equal(unmanifestedRes.ok, false);
    assert.equal(unmanifestedRes.exitCode, EXIT_CODES.FFI_STAGING_FAILED);
    assert.ok(unmanifestedRes.errors.some((e) => e.code === "UNMANIFESTED_SO_FILE" && e.detail === "librogue.so"));
    unlinkSync(rogueSo);

    // 6. 删除打包运行库 lib_FoundationICU.so -> exit 10；篡改 libswiftCore.so -> exit 11
    writeFileSync(path.join(fx.libDir, "libswiftCore.so"), "ELF-libswiftCore-v2");
    const tamperedRuntimeRes = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfBin: fx.mockReadelf,
      lddBin: fx.mockLdd,
    });
    assert.equal(tamperedRuntimeRes.ok, false);
    assert.equal(tamperedRuntimeRes.exitCode, EXIT_CODES.SHA256_MISMATCH);
    assert.ok(tamperedRuntimeRes.errors.some((e) => e.code === "SHA256_MISMATCH" && e.detail === "libswiftCore.so"));

    unlinkSync(path.join(fx.libDir, "lib_FoundationICU.so"));
    const deletedRuntimeRes = verifyLinuxBundle({
      binaryPath: fx.binaryPath,
      ffiOutDir: fx.libDir,
      bundleRoot: fx.bundleRoot,
      readelfBin: fx.mockReadelf,
      lddBin: fx.mockLdd,
    });
    assert.equal(deletedRuntimeRes.ok, false);
    assert.ok(deletedRuntimeRes.errors.some((e) => e.code === "MISSING_FILE" && e.detail === "lib_FoundationICU.so"));
  });
});

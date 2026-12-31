// app/scripts/verify-linux-bundle.test.mjs — Linux Tauri 打包链接与 rpath 审计工具离线单元测试。
//
// 仅使用 Node 内置模块，100% 离线、零网络请求、不触碰仓库真实 .build 目录。
// 运行：node --test app/scripts/verify-linux-bundle.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  mkdirSync,
  mkdtempSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { stageFfiBundle } from "./stage-ffi-bundle.mjs";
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

test("CLI 端到端：支持可注入 mock readelf/ldd（且默认剥离 LD_LIBRARY_PATH）与非法参数退出码 2", () => {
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
cat <<'EOF'
${GOOD_READELF}
EOF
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
cat <<'EOF'
${GOOD_LDD_INSTALLED}
EOF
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

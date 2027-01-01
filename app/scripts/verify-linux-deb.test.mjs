// app/scripts/verify-linux-deb.test.mjs — Linux Tauri `.deb` 打包与 FHS 根目录审计工具离线单元测试。
//
// 仅使用 Node 内置模块，100% 离线、零网络请求、不触碰仓库真实 .build 或系统目录，
// 在 macOS 与 Linux 上均可快速运行。
// 运行：node --test app/scripts/verify-linux-deb.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { SRC_TAURI_DIR, stageFfiBundle } from "./stage-ffi-bundle.mjs";
import {
  auditDebianDependsParity,
  DEFAULT_LINUX_DEB_DEPENDS,
  detectMetadataPrivacyLeaks,
  EXIT_CODES,
  inspectPngIcon,
  loadDebPackageExpectations,
  parseCliArgs,
  parseDebianControl,
  parseDebianDepends,
  parseDesktopEntry,
  renderDebianControl,
  renderDesktopEntry,
  VERIFY_DEB_SCHEMA_VERSION,
  verifyLinuxDebArchive,
  verifyLinuxDebRoot,
} from "./verify-linux-deb.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const VERIFY_DEB_SCRIPT = path.join(__dirname, "verify-linux-deb.mjs");

function withTempDir(fn) {
  const dir = mkdtempSync(path.join(os.tmpdir(), "mds-verify-linux-deb-test-"));
  try {
    return fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function writeExecutable(filePath, content) {
  writeFileSync(filePath, content, "utf8");
  chmodSync(filePath, 0o755);
}

function createMockTools(tmp) {
  const mockBin = path.join(tmp, "mock-bin");
  mkdirSync(mockBin, { recursive: true });

  const readelfPass = path.join(mockBin, "readelf-pass");
  writeExecutable(
    readelfPass,
    `#!/bin/sh
if [ "\${1:-}" != "-d" ]; then echo "expected -d" >&2; exit 2; fi
case "$(basename "$2")" in
    libDSCoreFFI.so)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libswiftCore.so]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
OUT
        ;;
    libswiftCore.so)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libstdc++.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
OUT
        ;;
    *)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             Shared library: [libwebkit2gtk-4.1.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
        ;;
esac
`,
  );

  const lddPass = path.join(mockBin, "ldd-pass");
  writeExecutable(
    lddPass,
    `#!/bin/sh
if [ -n "\${LD_LIBRARY_PATH:-}" ]; then
    echo "LD_LIBRARY_PATH was not stripped" >&2
    exit 9
fi
target_dir="$(cd "$(dirname "$1")" && pwd)"
case "$(basename "$1")" in
    libDSCoreFFI.so)
        cat <<OUT
	linux-vdso.so.1 (0x00007ffd00000000)
	libswiftCore.so => \${target_dir}/libswiftCore.so (0x00007f0000110000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
        ;;
    libswiftCore.so)
        cat <<'OUT'
	linux-vdso.so.1 (0x00007ffd00000000)
	libstdc++.so.6 => /lib/x86_64-linux-gnu/libstdc++.so.6 (0x00007f0000310000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
        ;;
    *)
        lib_dir="$(cd "\${target_dir}/../lib/matchsticks-driver-station" && pwd)"
        cat <<OUT
	linux-vdso.so.1 (0x00007ffd00000000)
	libDSCoreFFI.so => \${lib_dir}/libDSCoreFFI.so (0x00007f0000100000)
	libswiftCore.so => \${lib_dir}/libswiftCore.so (0x00007f0000110000)
	libwebkit2gtk-4.1.so.0 => /lib/x86_64-linux-gnu/libwebkit2gtk-4.1.so.0 (0x00007f0000200000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
        ;;
esac
`,
  );

  const readelfLeakHome = path.join(mockBin, "readelf-leak-home");
  writeExecutable(
    readelfLeakHome,
    `#!/bin/sh
case "$(basename "$2")" in
    *.so) exec "$(dirname "$0")/readelf-pass" "$@" ;;
    *)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x000000000000001d (RUNPATH)            Library runpath: [/home/builder/.build/release:$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
        ;;
esac
`,
  );

  const desktopValidatePass = path.join(mockBin, "desktop-file-validate-pass");
  writeExecutable(desktopValidatePass, "#!/bin/sh\nexit 0\n");

  const desktopValidateFail = path.join(mockBin, "desktop-file-validate-fail");
  writeExecutable(desktopValidateFail, "#!/bin/sh\necho 'error: synthetic invalid desktop entry' >&2\nexit 1\n");

  return { mockBin, readelfPass, lddPass, readelfLeakHome, desktopValidatePass, desktopValidateFail };
}

function createValidDebRootFixture(tmp, options = {}) {
  const {
    arch = "amd64",
    baseConfigPath = null,
    linuxConfigPath = null,
    readelfBin,
  } = options;
  const expectations = loadDebPackageExpectations({ baseConfigPath, linuxConfigPath });
  const rootDir = path.join(tmp, "pkg-root");
  const debianDir = path.join(rootDir, "DEBIAN");
  const binDir = path.join(rootDir, "usr", "bin");
  const libDir = path.join(rootDir, "usr", "lib", expectations.packageName);
  const appsDir = path.join(rootDir, "usr", "share", "applications");
  const ffiSrc = path.join(tmp, "ffi-src");
  const runtimeSrc = path.join(tmp, "runtime-src");

  mkdirSync(debianDir, { recursive: true });
  mkdirSync(binDir, { recursive: true });
  mkdirSync(appsDir, { recursive: true });
  mkdirSync(ffiSrc, { recursive: true });
  mkdirSync(runtimeSrc, { recursive: true });

  writeFileSync(path.join(ffiSrc, "libDSCoreFFI.so"), "ELF-synthetic-libDSCoreFFI-v1");
  writeFileSync(path.join(runtimeSrc, "libswiftCore.so"), "ELF-synthetic-libswiftCore-v1");

  const staged = stageFfiBundle({
    platform: "linux",
    ffiDir: ffiSrc,
    runtimeLibDir: runtimeSrc,
    readelfBin,
    outDir: libDir,
    configPath: linuxConfigPath,
  });
  assert.equal(staged.ok, true, `stageFfiBundle fixture failed: ${JSON.stringify(staged.errors)}`);

  const binaryPath = path.join(binDir, expectations.packageName);
  writeFileSync(binaryPath, "ELF-synthetic-matchsticks-driver-station-bin");
  chmodSync(binaryPath, 0o755);

  const desktopPath = path.join(appsDir, `${expectations.packageName}.desktop`);
  writeFileSync(desktopPath, renderDesktopEntry(expectations), "utf8");

  for (const iconSpec of expectations.iconPaths) {
    const dest = path.join(rootDir, iconSpec.installPath.replace(/^\//, ""));
    mkdirSync(path.dirname(dest), { recursive: true });
    copyFileSync(path.join(SRC_TAURI_DIR, iconSpec.sourceRel), dest);
  }

  const controlPath = path.join(debianDir, "control");
  writeFileSync(controlPath, renderDebianControl(expectations, { arch, installedSizeKb: 128 }), "utf8");

  return {
    rootDir,
    expectations,
    controlPath,
    desktopPath,
    binaryPath,
    libDir,
  };
}

test("loadDebPackageExpectations、renderDebianControl 与 renderDesktopEntry 与 tauri 配置完全对齐且零隐私泄漏", () => {
  const exp = loadDebPackageExpectations();
  assert.equal(exp.packageName, "matchsticks-driver-station");
  assert.equal(exp.productName, "MatchSticks Driver Station");
  assert.equal(exp.version, "0.1.0");
  assert.equal(exp.maintainer, "GH-FRC");
  assert.equal(exp.section, "utils");
  assert.equal(exp.priority, "optional");
  assert.equal(exp.freedesktopCategory, "Utility");
  assert.equal(exp.dependsSource, "tauri-v2-linux-baseline");
  assert.deepEqual(exp.expectedDepends, [...DEFAULT_LINUX_DEB_DEPENDS]);

  const controlText = renderDebianControl(exp, { arch: "amd64", installedSizeKb: 4096 });
  assert.deepEqual(detectMetadataPrivacyLeaks(controlText, "DEBIAN/control"), []);
  const parsedControl = parseDebianControl(controlText);
  assert.deepEqual(parsedControl.parseErrors, []);
  assert.equal(parsedControl.fields.get("package"), "matchsticks-driver-station");
  assert.equal(parsedControl.fields.get("architecture"), "amd64");
  assert.equal(parsedControl.fields.get("installed-size"), "4096");

  const desktopText = renderDesktopEntry(exp);
  assert.deepEqual(detectMetadataPrivacyLeaks(desktopText, ".desktop"), []);
  const parsedDesktop = parseDesktopEntry(desktopText);
  assert.deepEqual(parsedDesktop.parseErrors, []);
  const entry = parsedDesktop.groups.get("Desktop Entry");
  assert.equal(entry.get("Type"), "Application");
  assert.equal(entry.get("Exec"), "/usr/bin/matchsticks-driver-station");
  assert.equal(entry.get("Icon"), "matchsticks-driver-station");
  assert.equal(entry.get("Categories"), "Utility;");
  assert.equal(entry.get("StartupWMClass"), "matchsticks-driver-station");
});

test("parseDebianDepends 与 auditDebianDependsParity 正确核验依赖及检测缺失/弱化漂移", () => {
  const parsed = parseDebianDepends(
    "libwebkit2gtk-4.1-0 (>= 2.40), libgtk-3-0 | libgtk-3-0t64, libayatana-appindicator3-1 | libappindicator3-1, libudev1",
  );
  assert.deepEqual(parsed.invalid, []);
  assert.equal(parsed.clauses.length, 4);

  const okAudit = auditDebianDependsParity(
    "libwebkit2gtk-4.1-0, libgtk-3-0 | libgtk-3-0t64, libayatana-appindicator3-1 | libappindicator3-1, libudev1",
    DEFAULT_LINUX_DEB_DEPENDS,
  );
  assert.equal(okAudit.ok, true);
  assert.deepEqual(okAudit.missing, []);

  // 缺失 libwebkit2gtk-4.1-0 -> 必须报错
  const missingWebkit = auditDebianDependsParity(
    "libgtk-3-0 | libgtk-3-0t64, libayatana-appindicator3-1 | libappindicator3-1, libudev1",
    DEFAULT_LINUX_DEB_DEPENDS,
  );
  assert.equal(missingWebkit.ok, false);
  assert.equal(missingWebkit.missing.length, 1);
  assert.equal(missingWebkit.missing[0].expected, "libwebkit2gtk-4.1-0");

  // 用无关备选包弱化 required dep -> 必须报错
  const weakened = auditDebianDependsParity(
    "libwebkit2gtk-4.1-0 | unrelated-dummy, libgtk-3-0 | libgtk-3-0t64, libayatana-appindicator3-1 | libappindicator3-1, libudev1",
    DEFAULT_LINUX_DEB_DEPENDS,
  );
  assert.equal(weakened.ok, false);
});

test("detectMetadataPrivacyLeaks 拦截开发者路径与个人邮箱，放行正常元数据", () => {
  const sampleEmail = ["builder", "example.com"].join("@");
  const leaky = [
    `Maintainer: Builder <${sampleEmail}>`,
    "Description: Built from /home/builder/repo/.build/release",
    "Comment=Test /Users/builder/worktrees/w5",
    "Exec=file:///tmp/stage/bin",
  ].join("\n");
  const leaks = detectMetadataPrivacyLeaks(leaky, "DEBIAN/control");
  assert.ok(leaks.some((l) => l.code === "LEAKED_EMAIL" && l.match === sampleEmail));
  assert.ok(leaks.some((l) => l.code === "LEAKED_DEV_PATH" && l.match.includes("/home/builder")));
  assert.ok(leaks.some((l) => l.code === "LEAKED_DEV_PATH" && l.match.includes("/Users/builder")));
  assert.ok(leaks.some((l) => l.code === "LEAKED_DEV_PATH" && l.match.includes("/tmp/stage")));
});

test("正向验证：合法 staged FHS root 通过全部控制文件、桌面项、图标、权限及委托 ELF 审计", () => {
  withTempDir((tmp) => {
    const tools = createMockTools(tmp);
    const fx = createValidDebRootFixture(tmp, { readelfBin: tools.readelfPass });

    const result = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      expectedArch: "amd64",
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      desktopFileValidateBin: tools.desktopValidatePass,
      runDesktopFileValidate: true,
    });
    assert.equal(result.ok, true, `unexpected errors: ${JSON.stringify(result.errors)}`);
    assert.equal(result.exitCode, EXIT_CODES.OK);
    assert.equal(result.schemaVersion, VERIFY_DEB_SCHEMA_VERSION);
    assert.equal(result.control.package, "matchsticks-driver-station");
    assert.equal(result.control.dependsOk, true);
    assert.equal(result.desktop.externalValidator.ok, true);
    assert.equal(result.icons.length, 3);
    assert.ok(result.icons.every((i) => i.ok));
    assert.equal(result.bundle.ok, true);
    assert.equal(result.bundle.libraries.length, 2);
  });
});

test("反向对照：缺失 control 字段、Depends 漂移与显式 tauri.linux.conf.json depends 漂移均被拦截", () => {
  withTempDir((tmp) => {
    const tools = createMockTools(tmp);
    const fx = createValidDebRootFixture(tmp, { readelfBin: tools.readelfPass });
    const origControl = readFileSync(fx.controlPath, "utf8");

    // 1. 删除 Maintainer 字段 -> CONTROL_INVALID (21)
    writeFileSync(
      fx.controlPath,
      origControl.replace(/^Maintainer:.*\n/m, ""),
      "utf8",
    );
    const missingMaintainer = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(missingMaintainer.ok, false);
    assert.equal(missingMaintainer.exitCode, EXIT_CODES.CONTROL_INVALID);
    assert.ok(missingMaintainer.errors.some((e) => e.code === "CONTROL_MISSING_FIELD" && e.detail === "Maintainer"));

    // 2. 删除 Depends 中的 libwebkit2gtk-4.1-0 -> DEPENDS_DRIFT (22)
    writeFileSync(
      fx.controlPath,
      origControl.replace("libwebkit2gtk-4.1-0, ", ""),
      "utf8",
    );
    const missingWebkit = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(missingWebkit.ok, false);
    assert.equal(missingWebkit.exitCode, EXIT_CODES.DEPENDS_DRIFT);
    assert.ok(missingWebkit.errors.some((e) => e.code === "CONTROL_DEPENDS_DRIFT" && e.detail === "libwebkit2gtk-4.1-0"));

    // 3. 当 tauri.linux.conf.json 显式声明额外 depends（例如 libxdo3）而 control 未同步 -> DEPENDS_DRIFT (22)
    writeFileSync(fx.controlPath, origControl, "utf8");
    const customLinuxConf = JSON.parse(readFileSync(path.join(SRC_TAURI_DIR, "tauri.linux.conf.json"), "utf8"));
    customLinuxConf.bundle.linux.deb.depends = [...DEFAULT_LINUX_DEB_DEPENDS, "libxdo3"];
    // 把相对路径改到真实仓库根内的可解析路径，避免 configPath 在 tmp 目录逃逸
    const customConfDir = path.join(tmp, "repo", "app", "src-tauri");
    mkdirSync(customConfDir, { recursive: true });
    const customConfPath = path.join(customConfDir, "tauri.linux.conf.json");
    writeFileSync(customConfPath, JSON.stringify(customLinuxConf, null, 2), "utf8");

    const explicitDrift = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      linuxConfigPath: customConfPath,
      repoRoot: path.join(tmp, "repo"),
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(explicitDrift.ok, false);
    assert.equal(explicitDrift.exitCode, EXIT_CODES.DEPENDS_DRIFT);
    assert.ok(explicitDrift.errors.some((e) => e.code === "CONTROL_DEPENDS_DRIFT" && e.detail === "libxdo3"));
  });
});

test("反向对照：DEBIAN/control 或 .desktop 泄漏 /home/ 路径或邮箱返回 LEAKED_DEV_PATH (14)", () => {
  withTempDir((tmp) => {
    const tools = createMockTools(tmp);
    const fx = createValidDebRootFixture(tmp, { readelfBin: tools.readelfPass });
    const origControl = readFileSync(fx.controlPath, "utf8");

    writeFileSync(
      fx.controlPath,
      `${origControl.trimEnd()} built at /home/builder/repo\n`,
      "utf8",
    );
    const leakedPath = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(leakedPath.ok, false);
    assert.equal(leakedPath.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(leakedPath.errors.some((e) => e.code === "LEAKED_DEV_PATH"));

    const syntheticEmail = ["dev", "example.com"].join("@");
    writeFileSync(
      fx.controlPath,
      origControl.replace("Maintainer: GH-FRC", `Maintainer: GH-FRC <${syntheticEmail}>`),
      "utf8",
    );
    const leakedEmail = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(leakedEmail.ok, false);
    assert.equal(leakedEmail.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(leakedEmail.errors.some((e) => e.code === "LEAKED_EMAIL"));
  });
});

test("反向对照：缺失或损坏 .desktop、损坏/错尺寸 PNG 图标、非可执行二进制、符号链接与委托 ELF 失败均被拦截", () => {
  withTempDir((tmp) => {
    const tools = createMockTools(tmp);
    const fx = createValidDebRootFixture(tmp, { readelfBin: tools.readelfPass });
    const origDesktop = readFileSync(fx.desktopPath, "utf8");

    // 1. .desktop Exec 错误 -> DESKTOP_INVALID (24)
    writeFileSync(
      fx.desktopPath,
      origDesktop.replace("Exec=/usr/bin/matchsticks-driver-station", "Exec=/opt/wrong-bin"),
      "utf8",
    );
    const badExec = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(badExec.ok, false);
    assert.equal(badExec.exitCode, EXIT_CODES.DESKTOP_INVALID);
    assert.ok(badExec.errors.some((e) => e.code === "DESKTOP_EXEC_MISMATCH"));

    // 2. 删除 .desktop -> DESKTOP_MISSING (24)
    unlinkSync(fx.desktopPath);
    const missingDesktop = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(missingDesktop.ok, false);
    assert.equal(missingDesktop.exitCode, EXIT_CODES.DESKTOP_INVALID);
    assert.ok(missingDesktop.errors.some((e) => e.code === "DESKTOP_MISSING"));
    writeFileSync(fx.desktopPath, origDesktop, "utf8");

    // 3. 外部 desktop-file-validate 报错 -> DESKTOP_FILE_VALIDATE_FAILED (24)
    const badExt = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      desktopFileValidateBin: tools.desktopValidateFail,
      runDesktopFileValidate: true,
    });
    assert.equal(badExt.ok, false);
    assert.equal(badExt.exitCode, EXIT_CODES.DESKTOP_INVALID);
    assert.ok(badExt.errors.some((e) => e.code === "DESKTOP_FILE_VALIDATE_FAILED"));

    // 4. 256x256 目录放入 32x32 PNG -> ICON_DIMENSION_MISMATCH (25)
    const icon256 = path.join(fx.rootDir, "usr/share/icons/hicolor/256x256/apps/matchsticks-driver-station.png");
    const origIcon256 = readFileSync(icon256);
    copyFileSync(path.join(SRC_TAURI_DIR, "icons/32x32.png"), icon256);
    const wrongDim = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(wrongDim.ok, false);
    assert.equal(wrongDim.exitCode, EXIT_CODES.ICON_INVALID);
    assert.ok(wrongDim.errors.some((e) => e.code === "ICON_DIMENSION_MISMATCH"));

    // 5. 非 PNG 魔数 -> ICON_INVALID_PNG_MAGIC (25)
    writeFileSync(icon256, "NOT-A-PNG-PAYLOAD-012345678901234567890123456789");
    const badMagic = inspectPngIcon(icon256, 256, 256);
    assert.equal(badMagic.ok, false);
    assert.equal(badMagic.error.code, "ICON_INVALID_PNG_MAGIC");
    writeFileSync(icon256, origIcon256);

    // 6. 二进制缺执行位 -> BINARY_NOT_EXECUTABLE (26)；包根目录 0700 -> FHS_DIR_MODE_INVALID (26)
    chmodSync(fx.binaryPath, 0o644);
    const nonExec = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(nonExec.ok, false);
    assert.equal(nonExec.exitCode, EXIT_CODES.FHS_LAYOUT_INVALID);
    assert.ok(nonExec.errors.some((e) => e.code === "BINARY_NOT_EXECUTABLE"));
    chmodSync(fx.binaryPath, 0o755);

    chmodSync(fx.rootDir, 0o700);
    const badRootMode = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    chmodSync(fx.rootDir, 0o755);
    assert.equal(badRootMode.ok, false);
    assert.equal(badRootMode.exitCode, EXIT_CODES.FHS_LAYOUT_INVALID);
    assert.ok(badRootMode.errors.some((e) => e.code === "FHS_DIR_MODE_INVALID"));

    // 7. 包内混入符号链接 -> FHS_SYMLINK_FORBIDDEN (26)
    const strayLink = path.join(fx.rootDir, "usr/share/stray-link");
    symlinkSync("/etc/passwd", strayLink);
    const symlinkRes = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(symlinkRes.ok, false);
    assert.equal(symlinkRes.exitCode, EXIT_CODES.FHS_LAYOUT_INVALID);
    assert.ok(symlinkRes.errors.some((e) => e.code === "FHS_SYMLINK_FORBIDDEN"));
    unlinkSync(strayLink);

    // 8. 委托 verify-linux-bundle.mjs 抓出 RUNPATH 泄漏 /home/ -> LEAKED_DEV_PATH (14)
    const leakedElf = verifyLinuxDebRoot({
      rootDir: fx.rootDir,
      readelfBin: tools.readelfLeakHome,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(leakedElf.ok, false);
    assert.equal(leakedElf.exitCode, EXIT_CODES.LEAKED_DEV_PATH);
    assert.ok(leakedElf.errors.some((e) => e.code === "LEAKED_DEV_PATH"));
  });
});

test("verifyLinuxDebArchive 支持 --deb 校验（!<arch> 魔数、dpkg-deb -x / -e 委托解包与临时目录必清理）", () => {
  withTempDir((tmp) => {
    const tools = createMockTools(tmp);
    const fx = createValidDebRootFixture(tmp, { readelfBin: tools.readelfPass });

    // 构造一个带真实 ar 魔数的假 .deb，并配合 mock dpkg-deb 将 fx.rootDir 复制到目标解包目录
    const fakeDeb = path.join(tmp, "matchsticks-driver-station_0.1.0_amd64.deb");
    writeFileSync(fakeDeb, "!<arch>\nsynthetic-deb-payload\n", "utf8");

    const mockDpkgDeb = path.join(tools.mockBin, "dpkg-deb-mock");
    writeExecutable(
      mockDpkgDeb,
      `#!/bin/sh
set -eu
mode="$1"
deb="$2"
dest="$3"
if [ "\${mode}" = "-x" ]; then
    cp -R "${fx.rootDir}/usr" "\${dest}/usr"
elif [ "\${mode}" = "-e" ]; then
    mkdir -p "\${dest}"
    cp -R "${fx.rootDir}/DEBIAN/." "\${dest}/"
else
    echo "unexpected dpkg-deb args: $*" >&2
    exit 2
fi
`,
    );

    const beforeTmp = new Set(readdirSync(os.tmpdir()).filter((n) => n.startsWith("mds-verify-deb-")));
    const res = verifyLinuxDebArchive({
      debPath: fakeDeb,
      dpkgDebBin: mockDpkgDeb,
      expectedArch: "amd64",
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    const afterTmp = readdirSync(os.tmpdir()).filter((n) => n.startsWith("mds-verify-deb-") && !beforeTmp.has(n));

    assert.equal(res.ok, true, `unexpected errors: ${JSON.stringify(res.errors)}`);
    assert.equal(res.mode, "deb");
    assert.equal(res.exitCode, EXIT_CODES.OK);
    assert.match(res.deb.sha256, /^[0-9a-f]{64}$/);
    assert.deepEqual(afterTmp, [], "临时解包目录必须在返回前清理干净");

    // 魔数损坏的 .deb 必须被拒绝（exit 20）
    const badDeb = path.join(tmp, "corrupt.deb");
    writeFileSync(badDeb, "NOT-AN-AR-ARCHIVE-PAYLOAD", "utf8");
    const badRes = verifyLinuxDebArchive({
      debPath: badDeb,
      dpkgDebBin: mockDpkgDeb,
      readelfBin: tools.readelfPass,
      lddBin: tools.lddPass,
      runDesktopFileValidate: false,
    });
    assert.equal(badRes.ok, false);
    assert.equal(badRes.exitCode, EXIT_CODES.DEB_ARCHIVE_ERROR);
    assert.ok(badRes.errors.some((e) => e.code === "DEB_INVALID_MAGIC"));
  });
});

test("CLI 参数校验与 --json 输出契约", () => {
  const parsed = parseCliArgs(["--root", "/tmp/pkg", "--arch=arm64", "--json"]);
  assert.equal(parsed.rootDir, "/tmp/pkg");
  assert.equal(parsed.expectedArch, "arm64");
  assert.equal(parsed.json, true);

  const helpProc = spawnSync(process.execPath, [VERIFY_DEB_SCRIPT, "--help"], { encoding: "utf8" });
  assert.equal(helpProc.status, 0);
  assert.ok(helpProc.stdout.includes("--deb <file>"));
  assert.ok(helpProc.stdout.includes("--root <dir>"));

  const missingArgProc = spawnSync(process.execPath, [VERIFY_DEB_SCRIPT, "--json"], { encoding: "utf8" });
  assert.equal(missingArgProc.status, EXIT_CODES.CLI_ERROR);
  const errJson = JSON.parse(missingArgProc.stdout);
  assert.equal(errJson.ok, false);
  assert.equal(errJson.exitCode, EXIT_CODES.CLI_ERROR);
  assert.equal(errJson.errors[0].code, "INVALID_TARGET_MODE");

  const bothProc = spawnSync(
    process.execPath,
    [VERIFY_DEB_SCRIPT, "--deb", "a.deb", "--root", "r", "--json"],
    { encoding: "utf8" },
  );
  assert.equal(bothProc.status, EXIT_CODES.CLI_ERROR);
  assert.equal(JSON.parse(bothProc.stdout).errors[0].code, "INVALID_TARGET_MODE");
});

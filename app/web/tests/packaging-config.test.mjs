// app/web/tests/packaging-config.test.mjs — Tauri 跨平台打包配置与安全契约测试（macOS / Windows / Linux）。
//
// 仅使用 Node 内置模块（node:test / node:assert / node:fs / node:path），不新增任何第三方依赖。
// 覆盖：
//   1. 基础配置 tauri.conf.json 与平台叠层 tauri.windows.conf.json / tauri.linux.conf.json 的 JSON 合法性、
//      RFC 7396 合并结果、标识/产品名/版本一致性（对齐 app/package.json 与 app/src-tauri/Cargo.toml）；
//   2. 图标落盘与二进制头校验（PNG 尺寸 32/64/128/256/512、Windows .ico、macOS .icns）；
//   3. 生产 CSP 与 devCsp 严格性（零 unsafe-inline / unsafe-eval / 通配符，平台叠层不得覆写安全配置）；
//   4. capabilities 权限最小化（仅 main 窗口、禁止 remote、禁止高危/全局热键插件权限）；
//   5. Windows（NSIS/MSI、DSCoreFFI.dll 与 7 个 VC++ 运行库 app-local 资源）与 Linux（deb/AppImage、
//      FreeDesktop 分类、libDSCoreFFI.so 打包映射及 build.rs 相对 rpath 对齐）；
//   6. 反向对照测试（放宽 CSP、缺失图标、越权 capability、错误打包目标等均能被拦截）。
//
// 运行：npm --prefix app run check:packaging 或 npm --prefix app test
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APP_DIR = path.resolve(__dirname, "..", "..");
const SRC_TAURI_DIR = path.join(APP_DIR, "src-tauri");
const CAPABILITIES_DIR = path.join(SRC_TAURI_DIR, "capabilities");

const EXPECTED_SCHEMA = "https://schema.tauri.app/config/2";
const EXPECTED_PRODUCT_NAME = "MatchSticks Driver Station";
const EXPECTED_IDENTIFIER = "org.ghfrc.driverstation.tauri";
const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const REVERSE_DNS_RE = /^[a-z][a-z0-9-]*(?:\.[a-z0-9-]+){2,}$/;

// Tauri v2 BundleConfig.category 合法值（对齐 @tauri-apps/cli config.schema.json）
const VALID_TAURI_CATEGORIES = new Set([
  "Business", "DeveloperTool", "Education", "Entertainment", "Finance",
  "Game", "ActionGame", "AdventureGame", "ArcadeGame", "BoardGame",
  "CardGame", "CasinoGame", "DiceGame", "EducationalGame", "FamilyGame",
  "KidsGame", "MusicGame", "PuzzleGame", "RacingGame", "RolePlayingGame",
  "SimulationGame", "SportsGame", "StrategyGame", "TriviaGame", "WordGame",
  "GraphicsAndDesign", "HealthcareAndFitness", "Lifestyle", "Medical",
  "Music", "News", "Photography", "Productivity", "Reference",
  "SocialNetworking", "Sports", "Travel", "Utility", "Video", "Weather",
]);

const VALID_BUNDLE_TARGETS = new Set([
  "deb", "rpm", "appimage", "pacman", "nsis", "msi", "app", "dmg",
]);

const EXPECTED_WINDOWS_DLLS = [
  "DSCoreFFI.dll",
  "msvcp140.dll",
  "msvcp140_1.dll",
  "msvcp140_2.dll",
  "msvcp140_atomic_wait.dll",
  "concrt140.dll",
  "vcruntime140.dll",
  "vcruntime140_1.dll",
];

const EXPECTED_LINUX_FFI_DEST = "/usr/lib/matchsticks-driver-station/libDSCoreFFI.so";
const EXPECTED_LINUX_FFI_SRC = "../../.build/release/libDSCoreFFI.so";

const ALLOWED_CAPABILITY_PERMISSIONS = new Set([
  "core:default",
  "opener:default",
]);

const FORBIDDEN_PERMISSION_FRAGMENTS = [
  "*",
  "global-shortcut",
  "shell:",
  "fs:",
  "http:",
  "process:",
  "allow-execute",
  "allow-spawn",
  "allow-eval",
];

/** 读取并解析 JSON 文件。 */
function readJson(filePath) {
  const raw = readFileSync(filePath, "utf8");
  return JSON.parse(raw);
}

/** 深拷贝普通 JSON 对象。 */
function cloneJson(value) {
  return JSON.parse(JSON.stringify(value));
}

/**
 * RFC 7396 JSON Merge Patch，语义与 tauri-utils `json_patch::merge` 一致：
 * 对象递归合并，null 删除键，标量与数组整项替换。
 */
function mergeJsonPatch(base, patch) {
  if (patch === null || typeof patch !== "object" || Array.isArray(patch)) {
    return cloneJson(patch);
  }
  const result = (base !== null && typeof base === "object" && !Array.isArray(base))
    ? cloneJson(base)
    : {};
  for (const [key, value] of Object.entries(patch)) {
    if (value === null) {
      delete result[key];
    } else if (typeof value === "object" && !Array.isArray(value)) {
      result[key] = mergeJsonPatch(result[key], value);
    } else {
      result[key] = cloneJson(value);
    }
  }
  return result;
}

/** 将 CSP 字符串解析为 directive -> tokens 映射。 */
function parseCspDirectives(csp) {
  const map = new Map();
  for (const rawPart of csp.split(";")) {
    const part = rawPart.trim();
    if (!part) continue;
    const tokens = part.split(/\s+/);
    const name = tokens[0].toLowerCase();
    map.set(name, tokens.slice(1));
  }
  return map;
}

/** 校验生产 CSP 严格性（不允许放宽或置空）。 */
function validateProductionCsp(csp) {
  assert.equal(typeof csp, "string", "app.security.csp 必须为非空字符串（null 等同于关闭 CSP）");
  assert.ok(csp.trim().length > 0, "app.security.csp 不能为空白字符串");
  assert.ok(!/unsafe-inline/i.test(csp), `生产 CSP 禁止 unsafe-inline：${csp}`);
  assert.ok(!/unsafe-eval/i.test(csp), `生产 CSP 禁止 unsafe-eval：${csp}`);
  assert.ok(!/wasm-unsafe-eval/i.test(csp), `生产 CSP 禁止 wasm-unsafe-eval：${csp}`);

  const directives = parseCspDirectives(csp);
  for (const [name, tokens] of directives.entries()) {
    assert.ok(!tokens.includes("*"), `生产 CSP 指令 ${name} 禁止通配符 *`);
  }

  assert.deepEqual(directives.get("default-src"), ["'self'"], `default-src 必须严格为 'self'：${csp}`);
  assert.deepEqual(directives.get("script-src"), ["'self'"], `script-src 必须严格为 'self'：${csp}`);
  assert.deepEqual(directives.get("style-src"), ["'self'"], `style-src 必须严格为 'self'：${csp}`);
  assert.deepEqual(directives.get("object-src"), ["'none'"], `object-src 必须为 'none'：${csp}`);
  assert.deepEqual(directives.get("base-uri"), ["'self'"], `base-uri 必须为 'self'：${csp}`);
  assert.deepEqual(directives.get("form-action"), ["'self'"], `form-action 必须为 'self'：${csp}`);
  assert.deepEqual(directives.get("frame-ancestors"), ["'none'"], `frame-ancestors 必须为 'none'：${csp}`);

  const connectSrc = directives.get("connect-src") ?? [];
  assert.ok(connectSrc.includes("'self'"), `connect-src 须包含 'self'：${csp}`);
  assert.ok(connectSrc.includes("ipc:"), `connect-src 须放行 ipc:（macOS / Linux）：${csp}`);
  assert.ok(connectSrc.includes("http://ipc.localhost"), `connect-src 须放行 http://ipc.localhost（Windows）：${csp}`);
  const allowedConnect = new Set(["'self'", "ipc:", "http://ipc.localhost"]);
  for (const token of connectSrc) {
    assert.ok(allowedConnect.has(token), `connect-src 不得放行未授权来源 ${token}：${csp}`);
  }
}

/** 校验开发态 devCsp 仅放行本地 Vite 开发服务器。 */
function validateDevCsp(devCsp) {
  assert.equal(typeof devCsp, "string", "app.security.devCsp 必须为非空字符串");
  assert.ok(!/unsafe-eval/i.test(devCsp), `devCsp 禁止 unsafe-eval：${devCsp}`);
  const directives = parseCspDirectives(devCsp);
  assert.deepEqual(directives.get("object-src"), ["'none'"], "devCsp 的 object-src 必须为 'none'");
  assert.deepEqual(directives.get("frame-ancestors"), ["'none'"], "devCsp 的 frame-ancestors 必须为 'none'");
  const connectSrc = directives.get("connect-src") ?? [];
  assert.ok(connectSrc.includes("http://localhost:5173"), "devCsp 须放行 http://localhost:5173");
  assert.ok(connectSrc.includes("ws://localhost:5173"), "devCsp 须放行 ws://localhost:5173");
  assert.ok(connectSrc.includes("ipc:") && connectSrc.includes("http://ipc.localhost"), "devCsp 须放行 Tauri IPC");
}

/** 校验单个图标文件存在且二进制头合法；若为 PNG 返回尺寸，若为 ICO 返回尺寸列表。 */
function inspectIconAsset(iconRelPath, baseDir = SRC_TAURI_DIR) {
  assert.equal(typeof iconRelPath, "string", "图标路径必须为字符串");
  assert.ok(!path.isAbsolute(iconRelPath), `图标路径不得为绝对路径：${iconRelPath}`);
  assert.ok(!iconRelPath.split(/[\\/]/).includes(".."), `图标路径不得包含父目录逃逸：${iconRelPath}`);

  const fullPath = path.resolve(baseDir, iconRelPath);
  const relCheck = path.relative(baseDir, fullPath);
  assert.ok(!relCheck.startsWith("..") && !path.isAbsolute(relCheck), `图标路径越界：${iconRelPath}`);
  assert.ok(existsSync(fullPath), `缺少图标文件：${iconRelPath}`);

  const buf = readFileSync(fullPath);
  assert.ok(buf.length > 16, `图标文件过小或损坏：${iconRelPath}`);

  const ext = path.extname(iconRelPath).toLowerCase();
  if (ext === ".png") {
    const pngSig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    assert.ok(buf.subarray(0, 8).equals(pngSig), `PNG 魔数无效：${iconRelPath}`);
    assert.equal(buf.subarray(12, 16).toString("ascii"), "IHDR", `PNG 缺少 IHDR 头：${iconRelPath}`);
    const width = buf.readUInt32BE(16);
    const height = buf.readUInt32BE(20);
    assert.ok(width > 0 && width === height, `PNG 图标应为正方形且尺寸大于 0：${iconRelPath} (${width}x${height})`);
    return { format: "png", width, height };
  }
  if (ext === ".ico") {
    const reserved = buf.readUInt16LE(0);
    const type = buf.readUInt16LE(2);
    const count = buf.readUInt16LE(4);
    assert.equal(reserved, 0, `ICO 头 reserved 字段应为 0：${iconRelPath}`);
    assert.equal(type, 1, `ICO 头 type 字段应为 1：${iconRelPath}`);
    assert.ok(count >= 1, `ICO 至少包含 1 个图标条目：${iconRelPath}`);
    const sizes = [];
    for (let i = 0; i < count; i += 1) {
      const offset = 6 + i * 16;
      const w = buf.readUInt8(offset) || 256;
      const h = buf.readUInt8(offset + 1) || 256;
      sizes.push(Math.max(w, h));
    }
    return { format: "ico", count, sizes };
  }
  if (ext === ".icns") {
    assert.equal(buf.subarray(0, 4).toString("ascii"), "icns", `ICNS 魔数无效：${iconRelPath}`);
    return { format: "icns" };
  }
  assert.fail(`不支持的图标格式：${iconRelPath}`);
}

/** 校验 bundle.icon 集合涵盖 macOS / Windows / Linux 所需格式与尺寸。 */
function validateIconSet(icons, baseDir = SRC_TAURI_DIR) {
  assert.ok(Array.isArray(icons) && icons.length > 0, "bundle.icon 必须为非空数组");
  const seen = new Set();
  const pngWidths = new Set();
  let hasIcns = false;
  let icoInfo = null;

  for (const iconPath of icons) {
    assert.ok(!seen.has(iconPath), `bundle.icon 存在重复条目：${iconPath}`);
    seen.add(iconPath);
    const info = inspectIconAsset(iconPath, baseDir);
    if (info.format === "png") pngWidths.add(info.width);
    if (info.format === "icns") hasIcns = true;
    if (info.format === "ico") icoInfo = info;
  }

  assert.ok(hasIcns, "bundle.icon 必须包含 macOS .icns 图标");
  assert.ok(icoInfo !== null, "bundle.icon 必须包含 Windows .ico 图标");
  assert.ok(icoInfo.sizes.includes(256), `Windows .ico 须包含 256x256 高分条目（当前：${icoInfo.sizes.join(",")}）`);
  for (const requiredSize of [32, 64, 128, 256, 512]) {
    assert.ok(pngWidths.has(requiredSize), `bundle.icon 缺少 Linux/桌面所需 ${requiredSize}x${requiredSize} PNG 图标`);
  }
}

/** 校验单份 capability JSON 权限严格收口。 */
function validateCapability(cap, fileName = "capability") {
  assert.equal(typeof cap.identifier, "string", `${fileName}: identifier 必须为字符串`);
  assert.ok(cap.identifier.trim().length > 0, `${fileName}: identifier 不能为空`);
  assert.equal(cap.remote, undefined, `${fileName}: 禁止声明 remote 远程源 IPC 授权`);

  assert.ok(Array.isArray(cap.windows) && cap.windows.length > 0, `${fileName}: windows 必须为非空数组`);
  for (const win of cap.windows) {
    assert.equal(win, "main", `${fileName}: windows 仅允许绑定 main 主窗口（禁止通配符或额外窗口）：${win}`);
  }

  assert.ok(Array.isArray(cap.permissions) && cap.permissions.length > 0, `${fileName}: permissions 必须为非空数组`);
  for (const perm of cap.permissions) {
    const id = typeof perm === "string" ? perm : perm?.identifier;
    assert.equal(typeof id, "string", `${fileName}: 权限条目缺少字符串 identifier`);
    for (const bad of FORBIDDEN_PERMISSION_FRAGMENTS) {
      assert.ok(!id.toLowerCase().includes(bad), `${fileName}: 检测到禁止的权限片段 ${bad}：${id}`);
    }
    assert.ok(ALLOWED_CAPABILITY_PERMISSIONS.has(id), `${fileName}: 存在未列入白名单的权限：${id}`);
  }
}

/** 校验平台叠层不得擅自覆写安全、窗口或产品身份字段。 */
function validateOverlayIsolation(overlay, platformName) {
  assert.equal(overlay.$schema, EXPECTED_SCHEMA, `${platformName} 叠层须声明 Tauri v2 $schema`);
  for (const forbiddenTopKey of ["app", "build", "productName", "identifier", "version", "plugins"]) {
    assert.equal(
      overlay[forbiddenTopKey],
      undefined,
      `${platformName} 叠层不得覆写顶层字段 ${forbiddenTopKey}（安全与身份由基础配置统一定义）`,
    );
  }
  assert.ok(overlay.bundle && typeof overlay.bundle === "object", `${platformName} 叠层须包含 bundle 配置`);
}

/** 校验跨文件版本、标识与产品名一致。 */
function validateIdentityAndVersions(baseConf, pkgJson, cargoTomlText) {
  assert.equal(baseConf.$schema, EXPECTED_SCHEMA, "tauri.conf.json 须声明 Tauri v2 $schema");
  assert.equal(baseConf.productName, EXPECTED_PRODUCT_NAME, "productName 须与正式产品名一致");
  assert.equal(baseConf.identifier, EXPECTED_IDENTIFIER, "identifier 须与 Tauri 壳约定一致");
  assert.match(baseConf.identifier, REVERSE_DNS_RE, "identifier 须符合反向域名格式");
  assert.match(baseConf.version, SEMVER_RE, `tauri.conf.json version 非法：${baseConf.version}`);
  assert.equal(pkgJson.version, baseConf.version, "app/package.json 与 tauri.conf.json 版本必须一致");

  const cargoMatch = cargoTomlText.match(/^\s*version\s*=\s*"([^"]+)"/m);
  assert.ok(cargoMatch, "app/src-tauri/Cargo.toml 缺少 package version");
  assert.equal(cargoMatch[1], baseConf.version, "Cargo.toml 与 tauri.conf.json 版本必须一致");
}

/** 校验 Windows 合并后配置（NSIS/MSI、图标、DSCoreFFI.dll 与 7 个 VC++ 运行库）。 */
function validateWindowsConfig(baseConf, winOverlay, baseDir = SRC_TAURI_DIR) {
  validateOverlayIsolation(winOverlay, "Windows");
  const merged = mergeJsonPatch(baseConf, winOverlay);
  validateProductionCsp(merged.app?.security?.csp);
  validateDevCsp(merged.app?.security?.devCsp);
  assert.equal(merged.app?.security?.csp, baseConf.app?.security?.csp, "Windows 叠层不得改变生产 CSP");

  const targets = merged.bundle?.targets;
  assert.ok(Array.isArray(targets), "Windows bundle.targets 须显式声明为数组");
  for (const t of targets) {
    assert.ok(VALID_BUNDLE_TARGETS.has(t), `Windows bundle.targets 包含未知目标：${t}`);
  }
  assert.deepEqual([...targets].sort(), ["msi", "nsis"], "Windows bundle.targets 须声明 nsis 与 msi");

  const resources = merged.bundle?.resources;
  assert.ok(resources && typeof resources === "object" && !Array.isArray(resources), "Windows bundle.resources 须为源到目标映射");
  for (const dll of EXPECTED_WINDOWS_DLLS) {
    const srcKey = `../../.build/release/${dll}`;
    assert.equal(resources[srcKey], dll, `Windows bundle.resources 缺少 app-local DLL 映射：${srcKey} -> ${dll}`);
  }

  const win = merged.bundle?.windows;
  assert.ok(win && typeof win === "object", "缺少 bundle.windows 配置");
  assert.equal(win.webviewInstallMode?.type, "downloadBootstrapper", "Windows webviewInstallMode 须为 downloadBootstrapper");
  assert.equal(win.webviewInstallMode?.silent, true, "Windows webviewInstallMode.silent 须为 true");

  const nsis = win.nsis;
  assert.ok(nsis && typeof nsis === "object", "缺少 bundle.windows.nsis 配置");
  assert.equal(nsis.installMode, "currentUser", "NSIS 应默认 currentUser（免管理员权限安装）");
  assert.equal(nsis.compression, "lzma", "NSIS 压缩算法应为 lzma");
  assert.ok(Array.isArray(nsis.languages) && nsis.languages.includes("English") && nsis.languages.includes("SimpChinese"),
    "NSIS languages 须包含 English 与 SimpChinese");
  inspectIconAsset(nsis.installerIcon, baseDir);
  inspectIconAsset(nsis.uninstallerIcon, baseDir);

  const wix = win.wix;
  assert.ok(wix && typeof wix === "object", "缺少 bundle.windows.wix 配置");
  assert.match(wix.upgradeCode ?? "", UUID_RE, `WiX upgradeCode 须为合法 UUID：${wix.upgradeCode}`);
  assert.ok(Array.isArray(wix.language) && wix.language.includes("en-US") && wix.language.includes("zh-CN"),
    "WiX language 须包含 en-US 与 zh-CN");
}

/** 校验 Linux 合并后配置（deb/AppImage、桌面分类、libDSCoreFFI.so 打包就绪与不破坏 debug cargo test）。 */
function validateLinuxConfig(baseConf, linuxOverlay, buildRsText) {
  validateOverlayIsolation(linuxOverlay, "Linux");
  const merged = mergeJsonPatch(baseConf, linuxOverlay);
  validateProductionCsp(merged.app?.security?.csp);
  validateDevCsp(merged.app?.security?.devCsp);
  assert.equal(merged.app?.security?.csp, baseConf.app?.security?.csp, "Linux 叠层不得改变生产 CSP");

  const targets = merged.bundle?.targets;
  assert.ok(Array.isArray(targets), "Linux bundle.targets 须显式声明为数组");
  for (const t of targets) {
    assert.ok(VALID_BUNDLE_TARGETS.has(t), `Linux bundle.targets 包含未知目标：${t}`);
  }
  assert.deepEqual([...targets].sort(), ["appimage", "deb"], "Linux bundle.targets 须声明 deb 与 appimage");

  assert.ok(VALID_TAURI_CATEGORIES.has(merged.bundle?.category),
    `Linux bundle.category 非法：${merged.bundle?.category}`);

  // 关键防回归：tauri-build 在每次 cargo build / cargo test 时都会校验并复制 bundle.resources；
  // 若把未构建的 release libDSCoreFFI.so 放进 bundle.resources，会直接破坏 Linux 上的 debug cargo test。
  assert.equal(
    linuxOverlay.bundle?.resources,
    undefined,
    "Linux 叠层禁止在 bundle.resources 中硬编码 release 产物（应改用 deb.files / appimage.files）",
  );

  const linux = merged.bundle?.linux;
  assert.ok(linux && typeof linux === "object", "缺少 bundle.linux 配置");

  const deb = linux.deb;
  assert.ok(deb && typeof deb === "object", "缺少 bundle.linux.deb 配置");
  assert.equal(deb.section, "utils", "Debian section 应为 utils");
  assert.equal(deb.priority, "optional", "Debian priority 应为 optional");
  assert.equal(
    deb.files?.[EXPECTED_LINUX_FFI_DEST],
    EXPECTED_LINUX_FFI_SRC,
    `deb.files 须映射 ${EXPECTED_LINUX_FFI_DEST} -> ${EXPECTED_LINUX_FFI_SRC}`,
  );

  const appimage = linux.appimage;
  assert.ok(appimage && typeof appimage === "object", "缺少 bundle.linux.appimage 配置");
  assert.equal(appimage.bundleMediaFramework, false, "AppImage 默认关闭冗余 GStreamer 媒体框架打包");
  assert.equal(
    appimage.files?.[EXPECTED_LINUX_FFI_DEST],
    EXPECTED_LINUX_FFI_SRC,
    `appimage.files 须映射 ${EXPECTED_LINUX_FFI_DEST} -> ${EXPECTED_LINUX_FFI_SRC}`,
  );

  if (typeof buildRsText === "string") {
    assert.ok(
      buildRsText.includes("CARGO_CFG_TARGET_OS"),
      "build.rs 应按 CARGO_CFG_TARGET_OS 区分目标平台而非宿主 cfg!",
    );
    assert.ok(
      buildRsText.includes("$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station"),
      "build.rs 的 Linux rpath 须与 deb/appimage 的 /usr/lib/matchsticks-driver-station 布局对齐",
    );
  }
}

// MARK: 正向契约断言

test("基础配置、package.json 与 Cargo.toml 的身份、版本与元数据一致", () => {
  const baseConf = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json"));
  const pkgJson = readJson(path.join(APP_DIR, "package.json"));
  const cargoToml = readFileSync(path.join(SRC_TAURI_DIR, "Cargo.toml"), "utf8");

  validateIdentityAndVersions(baseConf, pkgJson, cargoToml);

  const win = baseConf.app?.windows?.[0];
  assert.ok(win, "tauri.conf.json 须声明主窗口");
  assert.equal(win.title, EXPECTED_PRODUCT_NAME, "主窗口标题须与 productName 一致");
  assert.equal(win.create, false, "主窗口须保持 create: false（由 shell.rs 注入安全桥接脚本后创建）");

  const bundle = baseConf.bundle;
  assert.equal(bundle.active, true, "bundle.active 必须为 true");
  assert.equal(bundle.targets, "all", "基础配置 bundle.targets 保持 all");
  assert.ok(VALID_TAURI_CATEGORIES.has(bundle.category), `基础配置 bundle.category 非法：${bundle.category}`);
  assert.equal(bundle.license, "Apache-2.0", "bundle.license 必须为 Apache-2.0");
  assert.equal(bundle.publisher, "GH-FRC", "bundle.publisher 须为 GH-FRC");
  assert.ok(typeof bundle.copyright === "string" && bundle.copyright.includes("Practice Only"), "bundle.copyright 须含 Practice Only 提示");
  assert.ok(typeof bundle.shortDescription === "string" && bundle.shortDescription.length >= 10, "bundle.shortDescription 不能为空");
  assert.ok(typeof bundle.longDescription === "string" && bundle.longDescription.length >= 20, "bundle.longDescription 不能为空");
  assert.equal(bundle.homepage, "https://github.com/LYT259/MatchSticks-DriverStaion", "bundle.homepage 须指向公开仓库地址");
});

test("所有声明的图标均落盘且二进制头与跨平台尺寸完整", () => {
  const baseConf = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json"));
  validateIconSet(baseConf.bundle.icon, SRC_TAURI_DIR);
});

test("生产 CSP 与 devCsp 保持严格且未被任何平台叠层削弱", () => {
  const baseConf = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json"));
  const winOverlay = readJson(path.join(SRC_TAURI_DIR, "tauri.windows.conf.json"));
  const linuxOverlay = readJson(path.join(SRC_TAURI_DIR, "tauri.linux.conf.json"));

  validateProductionCsp(baseConf.app?.security?.csp);
  validateDevCsp(baseConf.app?.security?.devCsp);

  for (const [name, overlay] of [["Windows", winOverlay], ["Linux", linuxOverlay]]) {
    const merged = mergeJsonPatch(baseConf, overlay);
    assert.equal(merged.app?.security?.csp, baseConf.app?.security?.csp, `${name} 合并后生产 CSP 不得变化`);
    assert.equal(merged.app?.security?.devCsp, baseConf.app?.security?.devCsp, `${name} 合并后 devCsp 不得变化`);
  }
});

test("capabilities 目录下全部能力声明严格限定主窗口与最小权限", () => {
  const files = readdirSync(CAPABILITIES_DIR).filter((name) => name.endsWith(".json")).sort();
  assert.ok(files.length > 0, "app/src-tauri/capabilities/ 至少须包含 default.json");
  assert.ok(files.includes("default.json"), "缺少 default.json 能力文件");

  for (const file of files) {
    const cap = readJson(path.join(CAPABILITIES_DIR, file));
    validateCapability(cap, file);
  }
});

test("Windows 打包叠层配置完整（NSIS/MSI、WebView2、8 个 DLL 与图标）", () => {
  const baseConf = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json"));
  const winOverlay = readJson(path.join(SRC_TAURI_DIR, "tauri.windows.conf.json"));
  validateWindowsConfig(baseConf, winOverlay, SRC_TAURI_DIR);
});

test("Linux 打包叠层配置完整（deb/AppImage、分类、libDSCoreFFI.so 与 build.rs rpath）", () => {
  const baseConf = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json"));
  const linuxOverlay = readJson(path.join(SRC_TAURI_DIR, "tauri.linux.conf.json"));
  const buildRs = readFileSync(path.join(SRC_TAURI_DIR, "build.rs"), "utf8");
  validateLinuxConfig(baseConf, linuxOverlay, buildRs);
});

test("app/package.json 接通 check:packaging、打包脚本与默认 test 入口", () => {
  const pkgJson = readJson(path.join(APP_DIR, "package.json"));
  const scripts = pkgJson.scripts ?? {};
  assert.ok(
    typeof scripts["check:packaging"] === "string" && scripts["check:packaging"].includes("web/tests/packaging-config.test.mjs"),
    "package.json 须提供 check:packaging 脚本执行 packaging-config.test.mjs",
  );
  assert.ok(
    typeof scripts.test === "string" && scripts.test.includes("web/tests/packaging-config.test.mjs"),
    "package.json 的 test 脚本须自动运行 packaging-config.test.mjs",
  );
  assert.equal(scripts["bundle:windows"], "tauri build --bundles nsis,msi");
  assert.equal(scripts["bundle:linux"], "tauri build --bundles deb,appimage");
});

test("打包配置与能力声明不包含本机绝对路径或个人邮箱等隐私信息", () => {
  const filesToScan = [
    path.join(APP_DIR, "package.json"),
    path.join(SRC_TAURI_DIR, "tauri.conf.json"),
    path.join(SRC_TAURI_DIR, "tauri.windows.conf.json"),
    path.join(SRC_TAURI_DIR, "tauri.linux.conf.json"),
    path.join(SRC_TAURI_DIR, "build.rs"),
    ...readdirSync(CAPABILITIES_DIR)
      .filter((name) => name.endsWith(".json"))
      .map((name) => path.join(CAPABILITIES_DIR, name)),
  ];
  const forbiddenPatterns = [
    { label: "macOS 用户目录绝对路径", re: /\/Users\// },
    { label: "Linux 用户目录绝对路径", re: /\/home\// },
    { label: "Windows 用户目录绝对路径", re: /[A-Za-z]:\\Users\\/ },
  ];
  const emailLikeRe = /[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}/g;
  const retinaAssetRe = /^\d+x\d+@\dx\.png$/i;

  for (const filePath of filesToScan) {
    const text = readFileSync(filePath, "utf8");
    const rel = path.relative(APP_DIR, filePath);
    for (const { label, re } of forbiddenPatterns) {
      assert.doesNotMatch(text, re, `${rel} 不得包含${label}`);
    }
    const emailMatches = (text.match(emailLikeRe) ?? []).filter((m) => !retinaAssetRe.test(m));
    assert.deepEqual(emailMatches, [], `${rel} 不得包含邮箱地址：${emailMatches.join(", ")}`);
  }
});

// MARK: 反向对照（确认放宽 CSP、缺失图标、越权权限或打包退化一定会被拦截）

test("反向对照：放宽生产 CSP 或叠层覆写 CSP 会被断言拦截", () => {
  const baseConf = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json"));
  const validCsp = baseConf.app.security.csp;

  const weakenedCases = [
    ["置空为 null", null],
    ["script-src 加入 unsafe-inline", validCsp.replace("script-src 'self'", "script-src 'self' 'unsafe-inline'")],
    ["script-src 加入 unsafe-eval", validCsp.replace("script-src 'self'", "script-src 'self' 'unsafe-eval'")],
    ["style-src 加入 unsafe-inline", validCsp.replace("style-src 'self'", "style-src 'self' 'unsafe-inline'")],
    ["default-src 放宽为通配符 *", validCsp.replace("default-src 'self'", "default-src *")],
    ["connect-src 放行外部 HTTPS 源", validCsp.replace("http://ipc.localhost", "http://ipc.localhost https://example.com")],
    ["frame-ancestors 放宽为 *", validCsp.replace("frame-ancestors 'none'", "frame-ancestors *")],
  ];

  for (const [label, mutatedCsp] of weakenedCases) {
    assert.throws(
      () => validateProductionCsp(mutatedCsp),
      `反向对照失败：${label} 未被拦截`,
    );
  }

  const rogueOverlay = cloneJson(readJson(path.join(SRC_TAURI_DIR, "tauri.linux.conf.json")));
  rogueOverlay.app = { security: { csp: null } };
  assert.throws(
    () => validateLinuxConfig(baseConf, rogueOverlay),
    "反向对照失败：Linux 叠层试图将 CSP 置空未被拦截",
  );
});

test("反向对照：缺失图标、路径逃逸或缺失平台格式会被断言拦截", () => {
  const baseIcons = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json")).bundle.icon;

  assert.throws(
    () => validateIconSet([...baseIcons, "icons/missing-icon.png"], SRC_TAURI_DIR),
    "反向对照失败：不存在的图标文件未被拦截",
  );
  assert.throws(
    () => validateIconSet([...baseIcons, "../package.json"], SRC_TAURI_DIR),
    "反向对照失败：父目录逃逸路径未被拦截",
  );
  assert.throws(
    () => validateIconSet(baseIcons.filter((p) => !p.endsWith(".ico")), SRC_TAURI_DIR),
    "反向对照失败：缺失 Windows .ico 未被拦截",
  );
  assert.throws(
    () => validateIconSet(baseIcons.filter((p) => !p.endsWith(".icns")), SRC_TAURI_DIR),
    "反向对照失败：缺失 macOS .icns 未被拦截",
  );
  assert.throws(
    () => validateIconSet(baseIcons.filter((p) => p !== "icons/icon.png"), SRC_TAURI_DIR),
    "反向对照失败：缺失 512x512 Linux 高分 PNG 未被拦截",
  );
});

test("反向对照：越权 capability 权限、通配符窗口或 remote 授权会被拦截", () => {
  const baseCap = readJson(path.join(CAPABILITIES_DIR, "default.json"));

  const wildcardWindow = { ...cloneJson(baseCap), windows: ["*"] };
  assert.throws(() => validateCapability(wildcardWindow, "wildcard"), "通配符窗口未被拦截");

  const globalShortcut = { ...cloneJson(baseCap), permissions: [...baseCap.permissions, "global-shortcut:default"] };
  assert.throws(() => validateCapability(globalShortcut, "global-shortcut"), "禁止的 global-shortcut 权限未被拦截");

  const shellExec = { ...cloneJson(baseCap), permissions: [...baseCap.permissions, "shell:allow-execute"] };
  assert.throws(() => validateCapability(shellExec, "shell-exec"), "禁止的 shell:allow-execute 权限未被拦截");

  const remoteCap = { ...cloneJson(baseCap), remote: { urls: ["https://example.com/*"] } };
  assert.throws(() => validateCapability(remoteCap, "remote"), "远程源 capability 授权未被拦截");
});

test("反向对照：版本漂移、错误目标或缺失 FFI 运行库映射会被拦截", () => {
  const baseConf = readJson(path.join(SRC_TAURI_DIR, "tauri.conf.json"));
  const pkgJson = readJson(path.join(APP_DIR, "package.json"));
  const cargoToml = readFileSync(path.join(SRC_TAURI_DIR, "Cargo.toml"), "utf8");
  const winOverlay = readJson(path.join(SRC_TAURI_DIR, "tauri.windows.conf.json"));
  const linuxOverlay = readJson(path.join(SRC_TAURI_DIR, "tauri.linux.conf.json"));

  assert.throws(
    () => validateIdentityAndVersions(baseConf, { ...pkgJson, version: "9.9.9" }, cargoToml),
    "package.json 版本漂移未被拦截",
  );

  const missingDllWin = cloneJson(winOverlay);
  delete missingDllWin.bundle.resources["../../.build/release/DSCoreFFI.dll"];
  assert.throws(
    () => validateWindowsConfig(baseConf, missingDllWin, SRC_TAURI_DIR),
    "Windows 缺失 DSCoreFFI.dll 未被拦截",
  );

  const badUuidWin = cloneJson(winOverlay);
  badUuidWin.bundle.windows.wix.upgradeCode = "not-a-uuid";
  assert.throws(
    () => validateWindowsConfig(baseConf, badUuidWin, SRC_TAURI_DIR),
    "Windows 非法 WiX upgradeCode 未被拦截",
  );

  const badTargetLinux = cloneJson(linuxOverlay);
  badTargetLinux.bundle.targets = ["dmg"];
  assert.throws(
    () => validateLinuxConfig(baseConf, badTargetLinux),
    "Linux 错误打包目标 dmg 未被拦截",
  );

  const resourcesTrapLinux = cloneJson(linuxOverlay);
  resourcesTrapLinux.bundle.resources = { "../../.build/release/libDSCoreFFI.so": "libDSCoreFFI.so" };
  assert.throws(
    () => validateLinuxConfig(baseConf, resourcesTrapLinux),
    "Linux 将未构建 release .so 放入 bundle.resources 未被拦截",
  );
});

// app/web/tests/safety-parity.test.mjs — Tauri 前端安全对等（ADR-0021 界面交接 7 项）回归测试。
//
// 使用 Node 自带 node:test 与 app 已有依赖（esbuild + react + react-dom/server），不新增任何第三方包。
// 真实编译并渲染 app/web/src 里的 status.ts / reference.ts / SafetyBar / StatusBar / PermissionsPage /
// OperationPage / SetupPage / JoysticksPage，并通过自定义 JSX 包装直接抓取真实 button 的 onClick 回调，
// 断言点击后向 Tauri IPC（@tauri-apps/api/core::invoke）发出的命令与参数。
//
// 运行：node --test app/web/tests/safety-parity.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APP_DIR = path.resolve(__dirname, "..", "..");
const WEB_SRC = path.join(APP_DIR, "web", "src");
const NODE_MODULES = path.join(APP_DIR, "node_modules");

// 为 reference.ts / hooks.ts 提供最小非浏览器宿主环境（不进入 reference 模式）
if (typeof globalThis.window === "undefined") {
  globalThis.window = {
    location: { search: "" },
    setInterval: () => 0,
    clearInterval: () => {},
  };
}

const REQUIRE_RENDER = process.env.MDS_REQUIRE_WEB_RENDER_TESTS === "1";
const HAS_NODE_MODULES = existsSync(path.join(NODE_MODULES, "esbuild")) && existsSync(path.join(NODE_MODULES, "react-dom", "server.node.js"));

if (REQUIRE_RENDER && !HAS_NODE_MODULES) {
  throw new Error("MDS_REQUIRE_WEB_RENDER_TESTS=1 但缺少 app/node_modules（请先在 app/ 执行 npm ci）");
}

/** 构造一份带全量 ADR-0021 字段的 CoreStatus（默认安全、已连接且就绪，按用例覆写）。 */
function makeStatus(overrides = {}) {
  return {
    team: 1234,
    commState: "connected",
    host: "10.12.34.2",
    enabled: false,
    estopLatched: false,
    mode: 0,
    alliance: 0,
    enableRefused: null,
    watchdogTripped: false,
    autoDisabledReason: null,
    lossPercent: 0,
    rttMillis: 2,
    txCount: 50,
    rxCount: 50,
    batteryVoltage: 12.4,
    ramBlock: null,
    ramFreeBytes: null,
    diskFreeBytes: null,
    watchdogFed: true,
    cpuCores: [],
    canUtilizationPercent: 0,
    canBusOffCount: 0,
    canTxFullCount: 0,
    robot: { hasRobotCode: true, isRoboRIO: true, teleopMode: true, disabled: true, enabled: false, estop: false },
    opModes: [],
    joystickCount: 0,
    practice: { active: false, phase: "idle", phaseName: "", remaining: 0, progress: 0 },
    events: [],
    logs: [],
    logSeq: 0,
    // ADR-0021 新增字段
    remoteEstopReported: false,
    watchdogHealthy: true,
    globalStopReady: true,
    globalStopState: "ready",
    stopGateExempt: false,
    probeSession: false,
    canEnable: true,
    enableRefusal: null,
    canStartPractice: true,
    practiceRefusal: null,
    configLocked: false,
    lifecycleMonitor: "active",
    heartbeatAgeMillis: 15,
    ...overrides,
  };
}

/**
 * 加载真实前端模块并在内存中打成一个 ESM 测试包：
 * - 拦下 @tauri-apps/api/core 的 invoke 记录所有命令调用
 * - 替换 Symbol 与静态资源（CSS / PNG），保留真实组件、状态派生、多语言与 React 渲染
 * - 通过虚拟 jsx-runtime 收集每次 renderToStaticMarkup 中每个 data-testid 元素的真实 props（含 onClick）
 */
async function loadFrontendHarness() {
  const esbuild = await import(pathToFileURL(path.join(NODE_MODULES, "esbuild", "lib", "main.js")).href);
  const react = (await import(pathToFileURL(path.join(NODE_MODULES, "react", "index.js")).href)).default;
  const reactJsxRuntime = (await import(pathToFileURL(path.join(NODE_MODULES, "react", "jsx-runtime.js")).href)).default;
  const reactDomServer = (await import(pathToFileURL(path.join(NODE_MODULES, "react-dom", "server.node.js")).href)).default;

  const invokeCalls = [];
  let invokeHandler = () => Promise.resolve(0);
  let recordedElements = new Map();

  globalThis.__MDS_TEST_HOST__ = {
    react,
    jsxRuntime: {
      Fragment: reactJsxRuntime.Fragment,
      jsx(type, props, key) {
        if (props && typeof props["data-testid"] === "string") {
          recordedElements.set(props["data-testid"], { type, props });
        }
        return reactJsxRuntime.jsx(type, props, key);
      },
      jsxs(type, props, key) {
        if (props && typeof props["data-testid"] === "string") {
          recordedElements.set(props["data-testid"], { type, props });
        }
        return reactJsxRuntime.jsxs(type, props, key);
      },
    },
    invoke(command, args) {
      invokeCalls.push({ command, args });
      return invokeHandler(command, args);
    },
    listen() {
      return Promise.resolve(() => {});
    },
  };

  const entrySource = `
    export { core } from "./core";
    export { idleStatus } from "./hooks";
    export { derive } from "./status";
    export { forceLanguage, t, hasCJK } from "./i18n";
    export { referenceStatus, referenceAIFixture } from "./reference";
    export * as PreferencesModule from "./preferences";
    export * as ConnectionModule from "./connection";
    export * as PlatformModule from "./platform";
    export * as PracticeTimelineModule from "./pages/practiceTimeline";
    export { SafetyBar } from "./shell/SafetyBar";
    export { StatusBar } from "./shell/StatusBar";
    export { Sidebar, Brand, pageTitle, hostNavigationLabel, isMultiplayerSidebarMode, resolveSidebarBrandIcon } from "./shell/Sidebar";
    export { PermissionsPage } from "./pages/PermissionsPage";
    export * as OperationModule from "./pages/OperationPage";
    export { OperationPage } from "./pages/OperationPage";
    export { SetupPage } from "./pages/SetupPage";
    export { JoysticksPage } from "./pages/JoysticksPage";
    export { SettingsPage } from "./pages/SettingsPage";
    export * as MessagesModule from "./pages/MessagesPage";
    export { MessagesPage } from "./pages/MessagesPage";
    export { CameraPage } from "./pages/CameraPage";
    export { MacPage } from "./pages/MacPage";
    export { PracticeRoomPage } from "./pages/PracticeRoomPage";
  `;

  const result = await esbuild.build({
    stdin: { contents: entrySource, resolveDir: WEB_SRC, loader: "tsx" },
    bundle: true,
    write: false,
    format: "esm",
    platform: "node",
    jsx: "automatic",
    jsxImportSource: "__mds_test_jsx__",
    plugins: [
      {
        name: "mds-test-stubs",
        setup(build) {
          build.onResolve({ filter: /^react$/ }, () => ({ path: "react", namespace: "mds-stub" }));
          build.onResolve({ filter: /^__mds_test_jsx__\/jsx-runtime$/ }, () => ({ path: "jsx-runtime", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/core$/ }, () => ({ path: "tauri-core", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/event$/ }, () => ({ path: "tauri-event", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/window$/ }, () => ({ path: "tauri-window", namespace: "mds-stub" }));
          build.onResolve({ filter: /\/symbols\/Symbol(\.tsx)?$/ }, () => ({ path: "symbol", namespace: "mds-stub" }));
          build.onResolve({ filter: /\.(css|png|jpg|svg)$/ }, (args) => ({ path: args.path, namespace: "mds-asset" }));

          build.onLoad({ filter: /.*/, namespace: "mds-stub" }, (args) => {
            if (args.path === "react") {
              return {
                contents: `
                  const R = globalThis.__MDS_TEST_HOST__.react;
                  export default R;
                  export const useState = R.useState;
                  export const useEffect = R.useEffect;
                  export const useRef = R.useRef;
                  export const useCallback = R.useCallback;
                  export const useMemo = R.useMemo;
                  export const Fragment = R.Fragment;
                `,
                loader: "js",
              };
            }
            if (args.path === "jsx-runtime") {
              return {
                contents: `
                  const J = globalThis.__MDS_TEST_HOST__.jsxRuntime;
                  export const Fragment = J.Fragment;
                  export const jsx = J.jsx;
                  export const jsxs = J.jsxs;
                `,
                loader: "js",
              };
            }
            if (args.path === "tauri-core") {
              return { contents: `export const invoke = (...a) => globalThis.__MDS_TEST_HOST__.invoke(...a);`, loader: "js" };
            }
            if (args.path === "tauri-event") {
              return { contents: `export const listen = (...a) => globalThis.__MDS_TEST_HOST__.listen(...a);`, loader: "js" };
            }
            if (args.path === "tauri-window") {
              return { contents: `export const getCurrentWindow = () => ({ setTheme: () => Promise.resolve() });`, loader: "js" };
            }
            if (args.path === "symbol") {
              return {
                contents: `
                  import { jsx } from "__mds_test_jsx__/jsx-runtime";
                  export function Symbol({ name }) { return jsx("span", { "data-symbol": name }); }
                `,
                loader: "js",
              };
            }
            return { contents: "", loader: "js" };
          });
          build.onLoad({ filter: /.*/, namespace: "mds-asset" }, (args) => ({
            contents: `export default ${JSON.stringify(args.path)};`,
            loader: "js",
          }));
        },
      },
    ],
  });

  const code = result.outputFiles[0].text;
  const mod = await import(`data:text/javascript;base64,${Buffer.from(code, "utf8").toString("base64")}`);

  function render(Component, props, lang = "zh") {
    mod.forceLanguage(lang);
    invokeCalls.length = 0;
    recordedElements = new Map();
    const html = reactDomServer.renderToStaticMarkup(react.createElement(Component, props));
    return {
      html,
      byTestId: recordedElements,
      calls: invokeCalls,
    };
  }

  function setInvokeHandler(fn) {
    invokeHandler = fn ?? (() => Promise.resolve(0));
  }

  return { mod, render, invokeCalls, setInvokeHandler };
}

/** 按 Tauri 2 tauri-macros（heck::ToLowerCamelCase）规则将 Rust snake_case 参数转为 JSON 键名。 */
function rustSnakeToTauriCamel(name) {
  const parts = name.split("_").filter(Boolean);
  if (parts.length === 0) return name;
  return parts
    .map((part, index) => {
      const lower = part.toLowerCase();
      return index === 0 ? lower : lower[0].toUpperCase() + lower.slice(1);
    })
    .join("");
}

/** 提取 app/src-tauri/src/core.rs 中每个 #[tauri::command] 的参数键清单（排除 State）。 */
function parseRustTauriCommands(src) {
  const commands = new Map();
  const re = /#\[tauri::command\]\s*pub\s+fn\s+(\w+)\s*\(([^)]*)\)/g;
  for (const match of src.matchAll(re)) {
    const [, name, rawParams] = match;
    const keys = [];
    for (const segment of rawParams.split(",")) {
      const trimmed = segment.trim();
      if (!trimmed) continue;
      const colon = trimmed.indexOf(":");
      if (colon < 0) continue;
      const paramName = trimmed.slice(0, colon).trim().replace(/^mut\s+/, "");
      const paramType = trimmed.slice(colon + 1).trim();
      if (paramType.startsWith("State<")) continue;
      keys.push(rustSnakeToTauriCamel(paramName));
    }
    commands.set(name, keys);
  }
  return commands;
}

/** 提取 JS/TS 源码里所有 invoke("core_...", { ... }) 调用的命令名与顶层参数键。 */
function parseInvokeCalls(src) {
  const calls = [];
  const re = /\binvoke(?:<[^>]*>)?\s*\(\s*"(core_\w+)"\s*(?:,\s*\{([\s\S]*?)\})?\s*\)/g;
  for (const match of src.matchAll(re)) {
    const [, command, objBody] = match;
    const keys = [];
    if (objBody !== undefined) {
      let depth = 0;
      let token = "";
      const parts = [];
      for (const ch of objBody) {
        if (ch === "(" || ch === "[" || ch === "{") depth += 1;
        else if (ch === ")" || ch === "]" || ch === "}") depth -= 1;
        if (ch === "," && depth === 0) {
          parts.push(token);
          token = "";
        } else {
          token += ch;
        }
      }
      if (token.trim()) parts.push(token);
      for (const part of parts) {
        const cleaned = part.trim();
        if (!cleaned) continue;
        const colon = cleaned.indexOf(":");
        const key = (colon >= 0 ? cleaned.slice(0, colon) : cleaned).trim().replace(/^["']|["']$/g, "");
        if (key) keys.push(key);
      }
    }
    calls.push({ command, keys });
  }
  return calls;
}

// MARK: 源码与命令契约（不依赖 node_modules 也可运行）

test("契约：core.ts 暴露 core_trigger_disable 与 core_request_listen_access 以及全部 ADR-0021 状态字段", () => {
  const src = readFileSync(path.join(WEB_SRC, "core.ts"), "utf8");
  assert.match(src, /core_trigger_disable/, "core.ts 必须暴露调用 core_trigger_disable 的方法");
  assert.match(src, /core_request_listen_access/, "core.ts 必须暴露调用 core_request_listen_access 的方法");
  for (const field of [
    "remoteEstopReported",
    "watchdogHealthy",
    "globalStopReady",
    "globalStopState",
    "stopGateExempt",
    "probeSession",
    "canEnable",
    "enableRefusal",
    "canStartPractice",
    "practiceRefusal",
    "configLocked",
    "lifecycleMonitor",
    "heartbeatAgeMillis",
  ]) {
    assert.ok(src.includes(field), `CoreStatus 缺少后端字段 ${field}`);
  }
});

test("契约：PermissionsPage 移除过时的「暂无后台全局快捷键」文案，JoysticksPage 不展示未接通的 F1 提示", () => {
  const permSrc = readFileSync(path.join(WEB_SRC, "pages", "PermissionsPage.tsx"), "utf8");
  for (const obsolete of [
    "当前尚未提供后台全局快捷键",
    "There are no global background shortcuts yet",
    "暂不使用此权限",
    "无需为此开启权限",
    "仅用于将来的后台按键功能",
  ]) {
    assert.ok(!permSrc.includes(obsolete), `PermissionsPage 仍残留过时文案：${obsolete}`);
  }
  const joySrc = readFileSync(path.join(WEB_SRC, "pages", "JoysticksPage.tsx"), "utf8");
  assert.ok(!joySrc.includes("F1"), "JoysticksPage 不得展示 Tauri 壳尚未接通的 F1 快捷键提示");
});

test("缺陷回归（#453）：最小窗口 760×480 下 StatusBar 样式在窄宽时将 AI 徽章折至次行且锁定电池单行不溢出，常规 1100×720 保持单行 74px 对齐", () => {
  const conf = JSON.parse(readFileSync(path.join(APP_DIR, "src-tauri", "tauri.conf.json"), "utf8"));
  const win = conf.app.windows[0];
  assert.equal(win.minWidth, 760, "tauri.conf.json 最小宽度应为 760");
  assert.equal(win.width, 1100, "tauri.conf.json 默认宽度应为 1100");

  const css = readFileSync(path.join(WEB_SRC, "styles", "ui.css"), "utf8");
  const statusBarRule = css.match(/\.status-bar\s*\{([^}]*)\}/);
  assert.ok(statusBarRule, "ui.css 必须定义 .status-bar 样式");
  assert.match(statusBarRule[1], /\bmin-height:\s*74px\b/, ".status-bar 应使用 min-height: 74px（宽屏保持 74px，窄屏可自然增高不裁切）");
  assert.doesNotMatch(statusBarRule[1], /(?:^|[\s;])height:\s*74px\b/, ".status-bar 不得使用固定 height: 74px 导致双行溢出裁切");
  assert.match(statusBarRule[1], /padding:\s*15px\s+18\.5px\s+15px\s+18px/, "常规宽度 .status-bar 必须保持 SwiftUI 像素对齐内边距");
  assert.match(statusBarRule[1], /\bgap:\s*18px\b/, "常规宽度 .status-bar 必须保持 gap: 18px");

  const batteryRule = css.match(/\.battery\s*\{([^}]*)\}/);
  assert.ok(batteryRule, "ui.css 必须定义 .battery 样式");
  assert.match(batteryRule[1], /\bflex:\s*none\b/, ".battery 必须 flex: none 防止被压缩挤出");
  assert.match(batteryRule[1], /\bwhite-space:\s*nowrap\b/, ".battery 必须禁止换行");
  assert.match(css, /\.battery-label\s*,\s*\.battery-value\s*\{[^}]*\bwhite-space:\s*nowrap\b/, ".battery-label 与 .battery-value 必须显式禁止换行");
  assert.match(css, /\.status-items\s*\{[^}]*\bflex:\s*none\b/, ".status-items 必须 flex: none");
  assert.match(css, /\.status-item\s*\{[^}]*\bwhite-space:\s*nowrap\b/, ".status-item 必须禁止换行");
  assert.match(css, /\.status-label-text\s*\{[^}]*\bmin-width:\s*0\b[^}]*\boverflow:\s*hidden\b[^}]*\btext-overflow:\s*ellipsis\b/, ".status-label-text 必须具备防溢出省略保护");
  assert.match(css, /\.status-ai-badge-label\s*\{[^}]*\bmin-width:\s*0\b[^}]*\boverflow:\s*hidden\b[^}]*\btext-overflow:\s*ellipsis\b/, ".status-ai-badge-label 必须具备防溢出省略保护");

  const mediaMatch = css.match(/@media\s*\(\s*max-width:\s*(\d+)px\s*\)\s*\{([\s\S]*?\n)\}/);
  assert.ok(mediaMatch, "ui.css 必须定义顶栏窄宽响应式 @media (max-width: ...px) 规则");
  const breakpoint = Number(mediaMatch[1]);
  assert.ok(
    breakpoint >= 960 && breakpoint < win.width && breakpoint > win.minWidth,
    `顶栏窄宽断点（${breakpoint}px）必须覆盖最小窗口 ${win.minWidth}px 及长英文徽章过渡宽度，且低于默认宽度 ${win.width}px 以保持常规像素对齐`,
  );
  const mediaBody = mediaMatch[2];
  assert.match(mediaBody, /\.status-bar\s*\{[^}]*display:\s*grid\b/, "窄宽模式下 .status-bar 必须切为 grid 布局");
  assert.match(mediaBody, /grid-template-columns:\s*minmax\(0,\s*1fr\)\s+auto\s+auto\s+auto\b/, "窄宽模式下第一行必须由 robot-status 弹性占剩余宽、右侧状态项与电池按固有宽度对齐");
  assert.match(mediaBody, /\.status-bar\s+\.robot-status\s*\{[^}]*min-width:\s*0\b/, "窄宽模式下 .robot-status 必须解除硬性 min-width 限制");
  assert.match(mediaBody, /\.status-bar\s+\.status-ai-badge\s*\{[^}]*grid-column:\s*1\s*\/\s*-1\b[^}]*grid-row:\s*2\b/, "窄宽模式下 .status-ai-badge 必须独立折至第二行留在卡片内");
  assert.match(mediaBody, /\.status-bar\s+\.battery\s*\{[^}]*grid-column:\s*4\b[^}]*grid-row:\s*1\b/, "窄宽模式下 .battery 必须稳居第一行第 4 列不被挤出");
});

test("契约：SafetyBar 的失能按钮不经 core.setControl 发送缓存模式/站位", () => {
  const src = readFileSync(path.join(WEB_SRC, "shell", "SafetyBar.tsx"), "utf8");
  assert.ok(src.includes("triggerDisable"), "SafetyBar 失能按钮必须改调 core.triggerDisable()");
  assert.ok(!src.includes("core.setControl(false, false"), "SafetyBar 不得再经 core.setControl(false, false, ...) 失能");
});

test("契约（#174）：core.ts 与 shell_bridge.js 的全部 Tauri 命令参数键与 Rust #[tauri::command] 严格对齐", () => {
  const rustSrc = readFileSync(path.join(APP_DIR, "src-tauri", "src", "core.rs"), "utf8");
  const rustCommands = parseRustTauriCommands(rustSrc);
  assert.ok(rustCommands.has("core_request"), "应解析到 Rust 端 core_request 命令");
  assert.deepEqual(rustCommands.get("core_request"), ["rebootRoborio", "restartCode"]);

  for (const rel of [path.join("web", "src", "core.ts"), path.join("src-tauri", "src", "shell_bridge.js")]) {
    const src = readFileSync(path.join(APP_DIR, rel), "utf8");
    const calls = parseInvokeCalls(src);
    assert.ok(calls.length > 0, `${rel} 应包含 core_* 的 invoke 调用`);
    for (const { command, keys } of calls) {
      assert.ok(rustCommands.has(command), `${rel} 调用了未在 core.rs 定义的命令：${command}`);
      const expected = [...rustCommands.get(command)].sort();
      const actual = [...keys].sort();
      assert.deepEqual(actual, expected, `${rel} 调用 ${command} 的参数键与 Rust 端不匹配`);
    }
  }
});

if (HAS_NODE_MODULES) {
  const harnessPromise = loadFrontendHarness();

  // MARK: 项 1 — 后端安全门唯一真源（canEnable / enableRefusal / canStartPractice / practiceRefusal / configLocked）

  test("项 1：derive() 直接信后端 canEnable，不再本地重算（已连接+无急停但 globalStopUnavailable 时必须禁用）", async () => {
    const { mod } = await harnessPromise;
    mod.forceLanguage("zh");

    // 即使连接正常、无急停、看门狗正常，只要后端 canEnable = false（如全局停机未就绪），前端必须是 false
    const blocked = makeStatus({
      commState: "connected",
      enabled: false,
      estopLatched: false,
      watchdogTripped: false,
      watchdogHealthy: true,
      globalStopReady: false,
      globalStopState: "permissionRequired",
      canEnable: false,
      enableRefusal: "globalStopUnavailable",
      canStartPractice: false,
      practiceRefusal: "globalStopUnavailable",
    });
    const dBlocked = mod.derive(blocked);
    assert.equal(dBlocked.canEnable, false, "后端拒绝使能时 derived.canEnable 必须为 false");
    assert.equal(dBlocked.canStartPractice, false, "后端拒绝 Practice 时 derived.canStartPractice 必须为 false");
    assert.ok(dBlocked.explanation.includes("输入监控") || dBlocked.explanation.includes("全局"), `缺少全局停机未就绪说明：${dBlocked.explanation}`);

    // 反之：回环探针豁免时 globalStopReady = false 但后端 canEnable = true，前端信任后端
    const exempt = makeStatus({
      host: "127.0.0.1",
      globalStopReady: false,
      globalStopState: "permissionRequired",
      stopGateExempt: true,
      probeSession: true,
      canEnable: true,
      enableRefusal: null,
      canStartPractice: true,
      practiceRefusal: null,
    });
    const dExempt = mod.derive(exempt);
    assert.equal(dExempt.canEnable, true, "回环探针豁免下后端 canEnable = true，前端应一致");
    assert.equal(dExempt.canStartPractice, true);
  });

  test("项 1：idleStatus 默认 fail-closed，referenceStatus 五种状态自洽", async () => {
    const { mod } = await harnessPromise;
    assert.equal(mod.idleStatus.canEnable, false);
    assert.equal(mod.idleStatus.canStartPractice, false);
    assert.equal(mod.idleStatus.globalStopReady, false);
    assert.equal(mod.idleStatus.globalStopState, "notReported");
    assert.equal(mod.idleStatus.configLocked, false);
    assert.equal(mod.idleStatus.lifecycleMonitor, "unknown");

    assert.equal(mod.referenceStatus("disconnected").canEnable, false);
    assert.equal(mod.referenceStatus("connected").canEnable, true);
    assert.equal(mod.referenceStatus("connected").canStartPractice, true);
    assert.equal(mod.referenceStatus("enabled").canEnable, false);
    assert.equal(mod.referenceStatus("enabled").configLocked, true);
    assert.equal(mod.referenceStatus("estop").canEnable, false);
    assert.equal(mod.referenceStatus("practice").canStartPractice, false);
    assert.equal(mod.referenceStatus("practice").configLocked, true);
  });

  test("项 1：OperationPage 与 SetupPage 读后端 configLocked / canStartPractice / practiceRefusal", async () => {
    const { mod, render } = await harnessPromise;

    // Practice 延迟阶段：status.enabled === false，但后端 configLocked === true
    const practiceDelay = makeStatus({
      enabled: false,
      configLocked: true,
      canEnable: false,
      canStartPractice: false,
      practiceRefusal: "practiceActive",
      practice: { active: true, phase: "delayBeforeAuto", phaseName: "准备自动阶段", remaining: 3.0, progress: 0.4 },
    });
    const opLocked = render(mod.OperationPage, { status: practiceDelay, derived: mod.derive(practiceDelay) }, "zh");
    assert.equal(opLocked.byTestId.get("mode-0")?.props.disabled, true, "configLocked=true 时驾驶模式必须禁用");
    assert.equal(opLocked.byTestId.get("mode-2")?.props.disabled, true);
    assert.equal(opLocked.byTestId.get("mode-1")?.props.disabled, true);
    assert.equal(opLocked.byTestId.get("restart-code")?.props.disabled, true, "configLocked=true 时重启程序必须禁用");
    assert.equal(opLocked.byTestId.get("reboot-controller")?.props.disabled, true, "configLocked=true 时重启控制器必须禁用");

    // 仅 configLocked=true（例如 configChangeInFlight，未使能、未 Practice）也必须锁住 SetupPage
    const configInFlight = makeStatus({
      enabled: false,
      configLocked: true,
      canEnable: false,
      enableRefusal: "configChanging",
      canStartPractice: false,
      practiceRefusal: "configChanging",
    });
    const setupLocked = render(mod.SetupPage, { status: configInFlight, derived: mod.derive(configInFlight) }, "zh");
    assert.equal(setupLocked.byTestId.get("setup-target")?.props.disabled, true, "configLocked=true 时目标输入必须禁用");
    assert.equal(setupLocked.byTestId.get("setup-apply")?.props.disabled, true, "configLocked=true 时应用按钮必须禁用");

    // 未急停但全局停机未就绪：开始练习赛按钮必须按 canStartPractice 禁用并给出原因
    const noGlobalStop = makeStatus({
      estopLatched: false,
      globalStopReady: false,
      globalStopState: "notSupported",
      canEnable: false,
      enableRefusal: "globalStopUnavailable",
      canStartPractice: false,
      practiceRefusal: "globalStopUnavailable",
    });
    const opNoStop = render(mod.OperationPage, { status: noGlobalStop, derived: mod.derive(noGlobalStop) }, "zh");
    assert.equal(opNoStop.byTestId.get("start-practice")?.props.disabled, true, "canStartPractice=false 时开始练习赛必须禁用");
    assert.ok(opNoStop.byTestId.get("practice-refusal"), "不能开始练习赛时应展示拒绝原因");
    assert.ok(opNoStop.html.includes("Wayland") || opNoStop.html.includes("不支持"), `应解释 notSupported 原因：${opNoStop.html}`);
  });

  // MARK: 项 2 — enableRefusal / enableRefused / practiceRefusal 全 9 种原因码中英双语映射

  test("项 2：全 9 种 Refusal 原因码在中英双语下均有准确文案且英文不泄漏中文", async () => {
    const { mod } = await harnessPromise;
    const codes = [
      "remoteEstop",
      "estopLatched",
      "notConnected",
      "watchdogUnhealthy",
      "globalStopUnavailable",
      "practiceActive",
      "enabled",
      "configChanging",
      "modeChanged",
    ];
    for (const code of codes) {
      const base =
        code === "modeChanged"
          ? makeStatus({ enableRefusal: null, enableRefused: "modeChanged", canEnable: true })
          : code === "practiceActive" || code === "enabled"
            ? makeStatus({ canStartPractice: false, practiceRefusal: code, enableRefusal: null, enableRefused: code })
            : makeStatus({
                commState: code === "notConnected" ? "idle" : "connected",
                estopLatched: code === "estopLatched",
                remoteEstopReported: code === "remoteEstop",
                watchdogHealthy: code !== "watchdogUnhealthy",
                watchdogTripped: code === "watchdogUnhealthy",
                globalStopReady: code !== "globalStopUnavailable",
                globalStopState: code === "globalStopUnavailable" ? "permissionRequired" : "ready",
                canEnable: false,
                enableRefusal: code,
                enableRefused: code,
                canStartPractice: false,
                practiceRefusal: code,
              });

      mod.forceLanguage("zh");
      const zh = mod.derive(base);
      const zhText = code === "practiceActive" || code === "enabled" ? zh.practiceExplanation : zh.explanation;
      assert.ok(zhText.length > 0, `zh 缺少 ${code} 提示文案`);
      assert.ok(!zhText.includes(code), `zh 不应直接把内部原因码 ${code} 裸露给用户：${zhText}`);

      mod.forceLanguage("en");
      const en = mod.derive(base);
      const enText = code === "practiceActive" || code === "enabled" ? en.practiceExplanation : en.explanation;
      assert.ok(enText.length > 0, `en 缺少 ${code} 提示文案`);
      assert.ok(!enText.includes(code), `en 不应直接把内部原因码 ${code} 裸露给用户：${enText}`);
      assert.equal(mod.hasCJK(enText), false, `en 文案不得泄漏中文（${code}）：${enText}`);
    }

    // 历史 enableRefused 仍在但门禁已恢复（canEnable=true，enableRefusal=null）时不自相矛盾
    mod.forceLanguage("zh");
    const recovered = mod.derive(makeStatus({ canEnable: true, enableRefusal: null, enableRefused: "notConnected" }));
    assert.ok(recovered.explanation.includes("上次使能被拒"), `恢复后应标明是上次拒绝而非当前未连接：${recovered.explanation}`);
    assert.ok(!recovered.explanation.includes("先在「连接」页配置机器人"), "已连接时不得再提示去配置连接");
  });

  // MARK: 项 3 — PermissionsPage 实时 globalStopState + core_request_listen_access + 未就绪隐藏快捷键提示

  test("项 3：未就绪时（含 5 种非 ready 状态及回环豁免运行中）SafetyBar 与 PermissionsPage 不得展示快捷键提示", async () => {
    const { mod, render } = await harnessPromise;
    const unreadyStates = ["permissionRequired", "listenerUnavailable", "secureInput", "notSupported", "notReported"];

    for (const globalStopState of unreadyStates) {
      for (const lang of ["zh", "en"]) {
        mod.forceLanguage(lang);
        const st = makeStatus({
          globalStopReady: false,
          globalStopState,
          canEnable: false,
          enableRefusal: "globalStopUnavailable",
          canStartPractice: false,
          practiceRefusal: "globalStopUnavailable",
        });
        const derived = mod.derive(st);
        assert.equal(derived.showShortcutHints, false, `${globalStopState} 下不得展示快捷键提示`);

        const bar = render(mod.SafetyBar, { status: st, derived }, lang);
        assert.equal(bar.byTestId.get("enable")?.props.disabled, true, `${globalStopState} 下使能按钮必须禁用`);
        for (const forbidden of ["Space", "Return", "[ + ] + \\", "空格", "回车", "Esc + I"]) {
          assert.ok(!bar.html.includes(forbidden), `SafetyBar 在 ${globalStopState}/${lang} 未就绪时泄露快捷键提示「${forbidden}」`);
        }
        if (lang === "en") {
          assert.equal(mod.hasCJK(bar.html), false, `SafetyBar(${globalStopState}) 英文界面泄漏中文`);
        }

        const perm = render(mod.PermissionsPage, { status: st, derived }, lang);
        for (const forbidden of ["Space", "Return", "[ + ] + \\", "空格", "回车"]) {
          assert.ok(!perm.html.includes(forbidden), `PermissionsPage 在 ${globalStopState}/${lang} 未就绪时泄露快捷键提示「${forbidden}」`);
        }
        if (lang === "en") {
          assert.equal(mod.hasCJK(perm.html), false, `PermissionsPage(${globalStopState}) 英文界面泄漏中文`);
        }
      }
    }

    // 回环探针豁免下已使能（enabled=true, stopGateExempt=true, globalStopReady=false）仍不得提示按空格/回车
    const exemptRunning = makeStatus({
      host: "127.0.0.1",
      enabled: true,
      globalStopReady: false,
      globalStopState: "permissionRequired",
      stopGateExempt: true,
      probeSession: true,
      canEnable: false,
      enableRefusal: null,
      configLocked: true,
    });
    const dExemptRun = mod.derive(exemptRunning);
    for (const forbidden of ["Space", "Return", "空格", "回车"]) {
      assert.ok(!dExemptRun.explanation.includes(forbidden), `回环豁免运行中未就绪时不得提示「${forbidden}」：${dExemptRun.explanation}`);
    }
  });

  test("项 3：globalStopReady=true 时恢复快捷键提示；PermissionsPage 按钮调用 core_request_listen_access", async () => {
    const { mod, render } = await harnessPromise;

    const readyStatus = makeStatus({ globalStopReady: true, globalStopState: "ready", canEnable: true });
    const barReady = render(mod.SafetyBar, { status: readyStatus, derived: mod.derive(readyStatus) }, "zh");
    assert.ok(barReady.html.includes("Space"), "就绪时急停按钮应显示 Space");
    assert.ok(barReady.html.includes("Return"), "就绪时失能按钮应显示 Return");
    assert.ok(barReady.html.includes("[ + ] + \\"), "就绪时使能按钮应显示和弦提示");

    const permReady = render(mod.PermissionsPage, { status: readyStatus, derived: mod.derive(readyStatus) }, "zh");
    assert.ok(permReady.html.includes("全局急停监听已就绪"), "就绪时权限页应显示已就绪状态");
    assert.equal(permReady.byTestId.get("request-listen-access")?.props.disabled, true, "已就绪时请求输入监控按钮应禁用");

    const permMissing = makeStatus({
      globalStopReady: false,
      globalStopState: "permissionRequired",
      canEnable: false,
      enableRefusal: "globalStopUnavailable",
    });
    const permView = render(mod.PermissionsPage, { status: permMissing, derived: mod.derive(permMissing) }, "zh");
    const reqBtn = permView.byTestId.get("request-listen-access");
    assert.ok(reqBtn, "权限页必须提供请求输入监控权限按钮");
    assert.equal(reqBtn.props.disabled, false, "permissionRequired 时请求按钮必须可点");
    await reqBtn.props.onClick();
    assert.deepEqual(permView.calls, [{ command: "core_request_listen_access", args: undefined }]);

    const permWayland = makeStatus({
      globalStopReady: false,
      globalStopState: "notSupported",
      canEnable: false,
      enableRefusal: "globalStopUnavailable",
    });
    const waylandView = render(mod.PermissionsPage, { status: permWayland, derived: mod.derive(permWayland) }, "zh");
    assert.equal(waylandView.byTestId.get("request-listen-access")?.props.disabled, true, "notSupported 时请求输入监控按钮应禁用");
    assert.ok(waylandView.html.includes("Wayland") || waylandView.html.includes("不支持"));
  });

  // MARK: 项 4 — 展示 stopGateExempt 与 lifecycleMonitor（unavailable 必须提示「睡眠 / 锁屏不会自动失能」）

  test("项 4：stopGateExempt 与 lifecycleMonitor=unavailable 在 SafetyBar 与 PermissionsPage 清晰可见", async () => {
    const { mod, render } = await harnessPromise;

    const warned = makeStatus({
      host: "127.0.0.1",
      globalStopReady: false,
      globalStopState: "permissionRequired",
      stopGateExempt: true,
      probeSession: true,
      canEnable: true,
      enableRefusal: null,
      lifecycleMonitor: "unavailable",
    });

    for (const lang of ["zh", "en"]) {
      mod.forceLanguage(lang);
      const derived = mod.derive(warned);
      const bar = render(mod.SafetyBar, { status: warned, derived }, lang);
      assert.ok(bar.byTestId.get("stop-gate-exempt-notice"), `SafetyBar(${lang}) 必须显示 stopGateExempt 提示`);
      assert.ok(bar.byTestId.get("lifecycle-warning"), `SafetyBar(${lang}) 必须显示 lifecycleMonitor 警告`);
      if (lang === "zh") {
        assert.ok(bar.html.includes("睡眠 / 锁屏不会自动失能"), `SafetyBar 缺少明确文案：${bar.html}`);
      } else {
        assert.match(bar.html, /sleep|lock/i);
        assert.equal(mod.hasCJK(bar.html), false, "SafetyBar 英文模式不得泄漏中文");
      }

      const perm = render(mod.PermissionsPage, { status: warned, derived }, lang);
      assert.ok(perm.byTestId.get("perm-stop-gate-exempt"), `PermissionsPage(${lang}) 必须展示回环探针豁免状态`);
      assert.ok(perm.byTestId.get("lifecycle-panel"), `PermissionsPage(${lang}) 必须展示生命周期监视面板`);
      if (lang === "zh") {
        assert.ok(perm.html.includes("睡眠 / 锁屏不会自动失能"), `PermissionsPage 缺少明确文案：${perm.html}`);
      } else {
        assert.equal(mod.hasCJK(perm.html), false, "PermissionsPage 英文模式不得泄漏中文");
      }
    }

    // 正常 active 且非豁免时不显示告警
    const normal = makeStatus({ stopGateExempt: false, lifecycleMonitor: "active" });
    const normalBar = render(mod.SafetyBar, { status: normal, derived: mod.derive(normal) }, "zh");
    assert.equal(normalBar.byTestId.get("stop-gate-exempt-notice"), undefined);
    assert.equal(normalBar.byTestId.get("lifecycle-warning"), undefined);
  });

  // MARK: 项 5 — joystickCount 是真实手柄数，不是 6

  test("项 5：StatusBar 与 JoysticksPage 按真实 joystickCount 显示（0 或 2，不硬编码为 6）", async () => {
    const { mod, render } = await harnessPromise;

    const zero = makeStatus({ joystickCount: 0 });
    const bar0 = render(mod.StatusBar, { status: zero, derived: mod.derive(zero), onNavigate: () => {} }, "zh");
    assert.ok(bar0.html.includes("手柄：未检测到"), "0 个手柄时 StatusBar 必须显示未检测到");
    const joy0 = render(mod.JoysticksPage, { status: zero, derived: mod.derive(zero) }, "zh");
    assert.ok(joy0.html.includes("0 个手柄"), "0 个手柄时 JoysticksPage 必须显示 0 个手柄");
    assert.ok(joy0.html.includes("连接你的手柄"), "0 个手柄时应显示空状态引导");

    const two = makeStatus({ joystickCount: 2 });
    const bar2 = render(mod.StatusBar, { status: two, derived: mod.derive(two), onNavigate: () => {} }, "zh");
    assert.ok(bar2.html.includes("手柄：已检测到"), "2 个手柄时 StatusBar 必须显示已检测到");
    const joy2 = render(mod.JoysticksPage, { status: two, derived: mod.derive(two) }, "zh");
    assert.ok(joy2.html.includes("2 个手柄"), "2 个手柄时 JoysticksPage 必须显示 2 个手柄而不是 6");
    assert.ok(!joy2.html.includes("6 个手柄"), "不得把 6 槽协议长度当手柄数量显示");
  });

  // MARK: 项 6 — 急停不复位；复位只走独立控件 core_clear_estop

  test("项 6：急停锁存时急停按钮禁用且永不调用 clearEstop，只有独立复位按钮调用 core_clear_estop", async () => {
    const { mod, render } = await harnessPromise;

    const latched = makeStatus({
      estopLatched: true,
      remoteEstopReported: true,
      canEnable: false,
      enableRefusal: "remoteEstop",
      canStartPractice: false,
      practiceRefusal: "remoteEstop",
    });
    const bar = render(mod.SafetyBar, { status: latched, derived: mod.derive(latched) }, "zh");
    const estopBtn = bar.byTestId.get("estop");
    const resetBtn = bar.byTestId.get("reset-estop");
    assert.equal(estopBtn?.props.disabled, true, "锁存态下急停按钮必须禁用");
    assert.ok(resetBtn, "锁存态下必须渲染独立的复位急停按钮");

    // 即使程序化直接调用锁存急停按钮的 onClick，也绝不得复位急停或发控制包
    await estopBtn.props.onClick?.();
    assert.deepEqual(bar.calls, [], "锁存态点击急停按钮不得触发任何清急停或控制命令");

    // 只有点击独立复位按钮才调用 core_clear_estop
    await resetBtn.props.onClick();
    assert.deepEqual(bar.calls, [{ command: "core_clear_estop", args: undefined }]);

    // 未锁存时不应渲染复位按钮
    const clear = makeStatus({ estopLatched: false });
    const barClear = render(mod.SafetyBar, { status: clear, derived: mod.derive(clear) }, "zh");
    assert.equal(barClear.byTestId.get("reset-estop"), undefined, "未锁存时不应渲染复位急停按钮");
  });

  // MARK: 项 7 — 失能按钮改调 core_trigger_disable（不带缓存模式/站位）

  test("项 7：SafetyBar 失能按钮直接调用 core_trigger_disable，不经 core_set_control 夹带旧模式或站位", async () => {
    const { mod, render } = await harnessPromise;

    const running = makeStatus({
      enabled: true,
      mode: 2,
      alliance: 4,
      canEnable: false,
      configLocked: true,
      practice: { active: true, phase: "autonomous", phaseName: "自动阶段", remaining: 8.2, progress: 0.5 },
    });
    const bar = render(mod.SafetyBar, { status: running, derived: mod.derive(running) }, "zh");
    const disableBtn = bar.byTestId.get("disable");
    assert.ok(disableBtn, "必须存在失能按钮");
    assert.ok(!disableBtn.props.disabled, "失能按钮应随时可点");
    await disableBtn.props.onClick();
    assert.deepEqual(bar.calls, [{ command: "core_trigger_disable", args: undefined }], "失能按钮必须直通 core_trigger_disable");
  });

  // MARK: 缺陷回归（#174 / #176 前端）

  test("缺陷回归（#174）：core.request 传 rebootRoborio 键，且维护命令拒绝或 IPC 失败返回明确双语错误而非静默吞错", async () => {
    const { mod, invokeCalls, setInvokeHandler } = await harnessPromise;
    try {
      invokeCalls.length = 0;
      setInvokeHandler(() => Promise.resolve(0));
      await mod.core.request(true, false);
      await mod.core.request(false, true);
      assert.deepEqual(invokeCalls, [
        { command: "core_request", args: { rebootRoborio: true, restartCode: false } },
        { command: "core_request", args: { rebootRoborio: false, restartCode: true } },
      ]);
      assert.equal("rebootRoboRIO" in invokeCalls[0].args, false, "不得再发送错误的 rebootRoboRIO 参数键");

      const exec = mod.OperationModule.executeMaintenanceRequest;
      assert.equal(typeof exec, "function", "OperationPage 必须导出维护请求执行器以显式处理返回码与异常");

      // 成功返回 0：无错误文案
      mod.forceLanguage("zh");
      setInvokeHandler(() => Promise.resolve(0));
      assert.equal(await exec("restart"), null);

      // 后端维护锁拒绝 (-3)：中英文均返回明确文案且英文无中文泄漏
      setInvokeHandler(() => Promise.resolve(-3));
      mod.forceLanguage("zh");
      const refusedZh = await exec("reboot");
      assert.ok(typeof refusedZh === "string" && refusedZh.length > 0, "返回 -3 时必须给出拒绝提示");
      mod.forceLanguage("en");
      const refusedEn = await exec("reboot");
      assert.ok(typeof refusedEn === "string" && refusedEn.length > 0, "en 返回 -3 时必须给出拒绝提示");
      assert.equal(mod.hasCJK(refusedEn), false, `en 维护拒绝文案不得泄漏中文：${refusedEn}`);

      // IPC 异常拒绝：中英文均返回明确失败文案，不得静默吞掉
      setInvokeHandler(() => Promise.reject(new Error("invalid args")));
      mod.forceLanguage("zh");
      const errZh = await exec("reboot");
      assert.ok(typeof errZh === "string" && errZh.length > 0, "IPC 拒绝时必须给出失败提示");
      mod.forceLanguage("en");
      const errEn = await exec("restart");
      assert.ok(typeof errEn === "string" && errEn.length > 0, "en IPC 拒绝时必须给出失败提示");
      assert.equal(mod.hasCJK(errEn), false, `en 维护失败文案不得泄漏中文：${errEn}`);
    } finally {
      setInvokeHandler(null);
    }
  });

  test("缺陷回归（#176）：仅 permissionRequired 时启用「请求输入监控权限」按钮，listenerUnavailable 等状态禁用且不调 IPC", async () => {
    const { mod, render, setInvokeHandler } = await harnessPromise;
    try {
      // 模拟非 macOS 后端即便返回 1，前端在非 permissionRequired 状态下也不得发起请求或误报已授予
      setInvokeHandler(() => Promise.resolve(1));
      const nonPermissionStates = ["listenerUnavailable", "secureInput", "notReported", "notSupported", "ready"];
      for (const globalStopState of nonPermissionStates) {
        const st = makeStatus({
          globalStopReady: globalStopState === "ready",
          globalStopState,
          canEnable: globalStopState === "ready",
          enableRefusal: globalStopState === "ready" ? null : "globalStopUnavailable",
        });
        for (const lang of ["zh", "en"]) {
          const view = render(mod.PermissionsPage, { status: st, derived: mod.derive(st) }, lang);
          const reqBtn = view.byTestId.get("request-listen-access");
          assert.ok(reqBtn, `${globalStopState} 下应渲染请求输入监控权限按钮`);
          assert.equal(reqBtn.props.disabled, true, `${globalStopState}/${lang} 下非缺权限态必须禁用请求按钮`);
          await reqBtn.props.onClick?.();
          assert.deepEqual(view.calls, [], `${globalStopState}/${lang} 下即使触发点击也不得调用 core_request_listen_access`);
          if (lang === "en") {
            assert.equal(mod.hasCJK(view.html), false, `PermissionsPage(${globalStopState}) 英文不得泄漏中文`);
          }
        }
      }

      // 仅 permissionRequired 允许点击并调用 core_request_listen_access
      const missing = makeStatus({
        globalStopReady: false,
        globalStopState: "permissionRequired",
        canEnable: false,
        enableRefusal: "globalStopUnavailable",
      });
      const viewMissing = render(mod.PermissionsPage, { status: missing, derived: mod.derive(missing) }, "zh");
      const reqBtn = viewMissing.byTestId.get("request-listen-access");
      assert.equal(reqBtn?.props.disabled, false, "permissionRequired 时请求按钮必须保持可用");
      await reqBtn.props.onClick();
      assert.deepEqual(viewMissing.calls, [{ command: "core_request_listen_access", args: undefined }]);
    } finally {
      setInvokeHandler(null);
    }
  });

  test("缺陷回归（#220）：英文模式下顶部 StatusBar 在三种使能模式均输出 Enabled · <Mode> 且零中文字符泄漏", async () => {
    const { mod, render } = await harnessPromise;
    const cases = [
      [0, "Enabled · Teleop"],
      [1, "Enabled · Test"],
      [2, "Enabled · Autonomous"],
    ];
    for (const [mode, expected] of cases) {
      const st = makeStatus({
        enabled: true,
        mode,
        canEnable: false,
        configLocked: true,
        robot: { hasRobotCode: true, isRoboRIO: true, teleopMode: mode === 0, disabled: false, enabled: true, estop: false },
      });
      mod.forceLanguage("en");
      const derived = mod.derive(st);
      assert.equal(derived.statusText, expected, `mode=${mode} 英文使能状态文案应为 ${expected}`);
      const bar = render(mod.StatusBar, { status: st, derived, onNavigate: () => {} }, "en");
      assert.ok(bar.html.includes(expected), `StatusBar 渲染应包含 ${expected}`);
      assert.equal(mod.hasCJK(bar.html), false, `StatusBar (mode=${mode}) 英文模式泄漏中文：${bar.html.match(/[\u2e80-\u9fff\uff00-\uffef]+/g)}`);
    }
  });

  test("缺陷回归（#453）：StatusBar 在无徽章与各类 AI 徽章状态下均输出完整防溢出语义结构且中英文无泄漏", async () => {
    const { mod, render } = await harnessPromise;
    const connected = mod.referenceStatus("connected");

    // 1. 无 AI 徽章：不带 has-ai-badge，电池读数与防换行类齐全
    for (const lang of ["zh", "en"]) {
      mod.forceLanguage(lang);
      const bar = render(mod.StatusBar, { status: connected, derived: mod.derive(connected), onNavigate: () => {} }, lang);
      assert.ok(bar.html.includes('class="status-bar hairline"'), `${lang} 无 AI 徽章时不应附加 has-ai-badge`);
      assert.ok(bar.html.includes('class="robot-status-title '), `${lang} 应渲染 .robot-status-title`);
      assert.ok(bar.html.includes('class="status-label-text"'), `${lang} 应渲染 .status-label-text`);
      assert.ok(bar.html.includes('class="battery-label '), `${lang} 应渲染 .battery-label`);
      assert.ok(bar.html.includes("12.42 V"), `${lang} 应保留完整电池读数 12.42 V`);
      if (lang === "en") {
        assert.equal(mod.hasCJK(bar.html), false, "无 AI 徽章英文模式不得泄漏中文");
      }
    }

    // 2. 带 AI 徽章：覆盖最长英文监听、控车、待审批与关闭状态
    const aiCases = [
      { aiState: "readOnly", statusState: "connected", enBadge: "AI Listening · Read-Only", zhBadge: "AI 监听中 · 只读", voltage: "12.42 V" },
      { aiState: "controlling", statusState: "enabled", enBadge: "AI Controlling · 3.8s", zhBadge: "AI 控车中 · 3.8s", voltage: "12.31 V" },
      { aiState: "approval", statusState: "connected", enBadge: "AI Approval · 1", zhBadge: "AI 待审批 · 1", voltage: "12.42 V" },
      { aiState: "off", statusState: "connected", enBadge: "AI Off", zhBadge: "AI 已关闭", voltage: "12.42 V" },
    ];
    for (const item of aiCases) {
      const st = mod.referenceStatus(item.statusState);
      const aiHost = { ...mod.referenceAIFixture(item.aiState).hostFixture, loading: false, stale: false, loadError: null };
      for (const [lang, expectedBadge] of [["en", item.enBadge], ["zh", item.zhBadge]]) {
        mod.forceLanguage(lang);
        const bar = render(mod.StatusBar, { status: st, derived: mod.derive(st), onNavigate: () => {}, ai: aiHost }, lang);
        assert.ok(bar.html.includes('class="status-bar hairline has-ai-badge"'), `${item.aiState}/${lang} 应标记 has-ai-badge`);
        assert.ok(bar.html.includes(`<span class="status-ai-badge-label">${expectedBadge}</span>`), `${item.aiState}/${lang} 应包含 ${expectedBadge}`);
        assert.ok(bar.html.includes(item.voltage), `${item.aiState}/${lang} 应包含电池读数 ${item.voltage}`);
        if (lang === "en") {
          assert.equal(mod.hasCJK(bar.html), false, `${item.aiState} 英文模式不得泄漏中文`);
        }
      }
    }
  });

  test("2026-12-26 桌面布局调整：侧栏独立扩展分组与驾驶页机器人维护移至右栏", async () => {
    const { mod, render } = await harnessPromise;
    const connected = mod.referenceStatus("connected");
    const roomActive = { role: "host", stage: "inRoom", controlsLocked: true, run: { state: "running" } };
    const aiHost = { ...mod.referenceAIFixture("controlling").hostFixture, loading: false, stale: false, loadError: null };

    for (const [lang, expectedGroups] of [
      ["zh", ["操作", "监测", "扩展"]],
      ["en", ["Operation", "Monitoring", "Extensions"]],
    ]) {
      mod.forceLanguage(lang);
      const sidebar = render(mod.Sidebar, {
        current: "operation",
        onSelect: () => {},
        team: 1234,
        room: roomActive,
        ai: aiHost,
      }, lang);
      const html = sidebar.html;
      const opIdx = html.indexOf('data-testid="nav-group-operation"');
      const monIdx = html.indexOf('data-testid="nav-group-monitoring"');
      const extIdx = html.indexOf('data-testid="nav-group-extensions"');
      assert.ok(opIdx >= 0 && monIdx > opIdx && extIdx > monIdx, `${lang}: 侧栏应按 操作 -> 监测 -> 扩展 顺序分组`);
      for (const title of expectedGroups) {
        assert.ok(html.includes(`<h2 class="nav-group-title">${title}</h2>`), `${lang}: 缺少分组标题 ${title}`);
      }
      const roomIdx = html.indexOf('data-testid="nav-room"');
      const aiIdx = html.indexOf('data-testid="nav-ai"');
      const setupIdx = html.indexOf('data-testid="nav-setup"');
      assert.ok(setupIdx > opIdx && setupIdx < monIdx, `${lang}: 连接应在操作分组内`);
      assert.ok(roomIdx > extIdx && aiIdx > roomIdx, `${lang}: 联机练习赛与 AI 控制与权限应在扩展分组内`);
      assert.match(html, /data-testid="nav-room"[\s\S]*?nav-dot live/, `${lang}: 联机房间状态提示应保留`);
      assert.match(html, /data-testid="nav-ai"[\s\S]*?nav-dot danger/, `${lang}: AI 状态指示点应保留`);
      const scrollIdx = html.indexOf('data-testid="sidebar-scroll"');
      const footerIdx = html.indexOf('data-testid="sidebar-footer"');
      assert.ok(scrollIdx >= 0 && extIdx > scrollIdx && footerIdx > aiIdx,
        `${lang}: 侧栏导航区应可独立滚动，底部队伍与练习安全说明固定在外`);
      if (lang === "en") {
        assert.equal(mod.hasCJK(html), false, "英文侧栏不得泄漏中文");
      }

      const op = render(mod.OperationPage, { status: connected, derived: mod.derive(connected), onNavigate: () => {} }, lang);
      const opHtml = op.html;
      const leftIdx = opHtml.indexOf('data-testid="operation-left-column"');
      const rightIdx = opHtml.indexOf('data-testid="operation-right-column"');
      const restartIdx = opHtml.indexOf('data-testid="restart-code"');
      const rebootIdx = opHtml.indexOf('data-testid="reboot-controller"');
      const timelineTitle = lang === "zh" ? "比赛时间线" : "Match Timeline";
      const timelineIdx = opHtml.indexOf(timelineTitle);
      assert.ok(leftIdx >= 0 && rightIdx > leftIdx, `${lang}: 驾驶页应保留左右两栏`);
      assert.ok(restartIdx > rightIdx && rebootIdx > rightIdx, `${lang}: 机器人维护应位于右栏`);
      assert.ok(timelineIdx > rebootIdx, `${lang}: 比赛时间线应位于机器人维护下方并横跨两栏`);
      assert.ok(opHtml.includes("op-panel-fill"), `${lang}: 左右栏顶部卡片应启用自然等高拉伸`);
      assert.doesNotMatch(opHtml, /data-testid="restart-code"[^>]*disabled/, `${lang}: 已连接且失能时允许重启机器人程序`);
      assert.doesNotMatch(opHtml, /data-testid="reboot-controller"[^>]*disabled/, `${lang}: 已连接且失能时允许重启控制器`);
      if (lang === "en") {
        assert.equal(mod.hasCJK(opHtml), false, "英文驾驶页不得泄漏中文");
      }

      // 运行态配置锁与维护锁在右移后 100% 保留：未连接 / 使能中 / Practice 中禁止维护与切模式，急停锁存保留重启排障能力
      for (const [stateName, statusFixture, expectMaintDisabled, expectModeDisabled] of [
        ["disconnected", mod.referenceStatus("disconnected"), true, false],
        ["enabled", mod.referenceStatus("enabled"), true, true],
        ["practice", mod.referenceStatus("practice"), true, true],
        ["estop", mod.referenceStatus("estop"), false, false],
      ]) {
        const rendered = render(mod.OperationPage, { status: statusFixture, derived: mod.derive(statusFixture), onNavigate: () => {} }, lang);
        const isRestartDisabled = /data-testid="restart-code"[^>]*disabled/.test(rendered.html);
        const isRebootDisabled = /data-testid="reboot-controller"[^>]*disabled/.test(rendered.html);
        const isModeDisabled = /data-testid="mode-0"[^>]*disabled/.test(rendered.html);
        assert.equal(isRestartDisabled, expectMaintDisabled, `${lang}/${stateName}: 重启机器人程序禁用态应与安全锁一致`);
        assert.equal(isRebootDisabled, expectMaintDisabled, `${lang}/${stateName}: 重启控制器禁用态应与安全锁一致`);
        assert.equal(isModeDisabled, expectModeDisabled, `${lang}/${stateName}: 驾驶模式运行态配置锁应保持生效`);
      }
    }
  });

  test("联机模式左侧栏品牌图标：入房/建房切换无线双摇杆图稿，其余模式保持默认图稿", async () => {
    const { mod, render } = await harnessPromise;

    // 1. 联机模式判定：未入房 / idle 为 false，任一联机角色或活动阶段为 true
    assert.equal(mod.isMultiplayerSidebarMode(undefined), false, "缺少 room 时不是联机模式");
    assert.equal(mod.isMultiplayerSidebarMode({ role: "none", stage: "idle" }), false, "idle + none 不是联机模式");
    for (const activeRoom of [
      { role: "host", stage: "hosting" },
      { role: "host", stage: "inRoom" },
      { role: "member", stage: "joining" },
      { role: "member", stage: "rejoining" },
      { role: "member", stage: "inRoom" },
      { role: "member", stage: "hostLost" },
      { role: "none", stage: "joining" },
    ]) {
      assert.equal(mod.isMultiplayerSidebarMode(activeRoom), true, `${activeRoom.role}/${activeRoom.stage} 应判为联机模式`);
    }

    // 2. 8 组合图稿映射（彩色/单色 × 浅/深 × 默认/联机）
    const cases = [
      ["color", false, false, "app-icon-day.png", "default"],
      ["color", true, false, "app-icon-night.png", "default"],
      ["monochrome", false, false, "app-icon-mono-day.png", "default"],
      ["monochrome", true, false, "app-icon-mono-night.png", "default"],
      ["color", false, true, "wireless-day.png", "wireless"],
      ["color", true, true, "wireless-night.png", "wireless"],
      ["monochrome", false, true, "wireless-mono-day.png", "wireless"],
      ["monochrome", true, true, "wireless-mono-night.png", "wireless"],
    ];
    for (const [iconStyle, systemDark, multiplayer, expectedFile, expectedVariant] of cases) {
      const resolved = mod.resolveSidebarBrandIcon(iconStyle, systemDark, multiplayer);
      assert.ok(String(resolved).includes(expectedFile),
        `${iconStyle}/dark=${systemDark}/mp=${multiplayer} 应解析到 ${expectedFile}，实际 ${resolved}`);
      const rendered = render(mod.Brand, { iconStyle, systemDark, multiplayer }, "zh");
      assert.ok(rendered.html.includes(`data-icon-variant="${expectedVariant}"`),
        `Brand(${iconStyle}/${systemDark}/${multiplayer}) 应标记 data-icon-variant="${expectedVariant}"`);
      assert.ok(rendered.html.includes(expectedFile),
        `Brand(${iconStyle}/${systemDark}/${multiplayer}) 应渲染 ${expectedFile}`);
    }

    // 3. Sidebar 端到端切换：入口页未入房保持默认；入房后无论在 room 页还是切回 operation 页均显示无线图；退房恢复默认
    const idleRoom = { role: "none", stage: "idle", controlsLocked: false, run: { state: "idle" } };
    const hostRoom = { role: "host", stage: "hosting", controlsLocked: false, run: { state: "idle" } };
    const memberRoom = { role: "member", stage: "inRoom", controlsLocked: true, run: { state: "running" } };

    for (const lang of ["zh", "en"]) {
      mod.forceLanguage(lang);
      const defaultOp = render(mod.Sidebar, { current: "operation", onSelect: () => {}, team: 1234, room: idleRoom }, lang);
      const defaultRoomEntry = render(mod.Sidebar, { current: "room", onSelect: () => {}, team: 1234, room: idleRoom }, lang);
      const hostOnRoom = render(mod.Sidebar, { current: "room", onSelect: () => {}, team: 1234, room: hostRoom }, lang);
      const memberOnOp = render(mod.Sidebar, { current: "operation", onSelect: () => {}, team: 1234, iconStyle: "monochrome", systemDark: true, room: memberRoom }, lang);
      const restoredOp = render(mod.Sidebar, { current: "operation", onSelect: () => {}, team: 1234, room: idleRoom }, lang);

      assert.ok(defaultOp.html.includes('data-icon-variant="default"') && defaultOp.html.includes("app-icon-day.png"),
        `${lang}: 非联机驾驶页应显示默认图标`);
      assert.ok(defaultRoomEntry.html.includes('data-icon-variant="default"') && defaultRoomEntry.html.includes("app-icon-day.png"),
        `${lang}: 未建房/未入房的联机入口页仍保持默认图标`);
      assert.ok(hostOnRoom.html.includes('data-icon-variant="wireless"') && hostOnRoom.html.includes("wireless-day.png"),
        `${lang}: 建房进入联机模式后侧栏图标应切换为无线样式`);
      assert.ok(memberOnOp.html.includes('data-icon-variant="wireless"') && memberOnOp.html.includes("wireless-mono-night.png"),
        `${lang}: 联机中切回驾驶页仍保持无线样式并跟随单色/深色偏好`);
      assert.ok(restoredOp.html.includes('data-icon-variant="default"') && restoredOp.html.includes("app-icon-day.png"),
        `${lang}: 离开联机模式后恢复默认图标`);
      if (lang === "en") {
        assert.equal(mod.hasCJK(hostOnRoom.html), false, "英文联机态侧栏不得泄漏中文");
      }
    }
  });

  // MARK: 缺陷回归（#708）— Tauri 前端视觉、样式、交互、CSP 与 SwiftUI 对等修复

  test("缺陷回归（#708）：样式契约、焦点环、reduced-motion、弹窗与导出符号清单", () => {
    const tokensCss = readFileSync(path.join(WEB_SRC, "styles", "tokens.css"), "utf8");
    const uiCss = readFileSync(path.join(WEB_SRC, "styles", "ui.css"), "utf8");
    const opCss = readFileSync(path.join(WEB_SRC, "pages", "Operation.css"), "utf8");
    const settingsCss = readFileSync(path.join(WEB_SRC, "pages", "Settings.css"), "utf8");
    const robotCss = readFileSync(path.join(WEB_SRC, "pages", "Robot.css"), "utf8");
    const permCss = readFileSync(path.join(WEB_SRC, "pages", "Permissions.css"), "utf8");

    // 1. .btn.tinted:hover 不再被普通 .btn:hover 覆写成浅灰底白字
    assert.match(uiCss, /\.btn:not\(\.tinted\):hover:not\(:disabled\)/, "普通按钮悬停样式必须排除 .tinted");
    assert.match(uiCss, /\.btn\.tinted:hover:not\(:disabled\)/, ".btn.tinted 必须定义专属悬停样式");
    // 2. 分段控件阴影方向改为 y=+1（消除 WKWebView 噪点）
    assert.doesNotMatch(uiCss, /box-shadow:\s*0\s+-1px\s+1px/, "分段控件不得使用反向 y=-1 阴影");
    assert.match(uiCss, /\.seg\s*>\s*button\[aria-pressed="true"\][^}]*box-shadow:\s*0\s+1px\s+/, "分段控件应使用正向 y=+1 阴影");
    // 3. 全局焦点环与 reduced-motion
    assert.doesNotMatch(tokensCss, /^:focus\s*\{\s*outline:\s*none;\s*\}/m, "不得全局吞掉 :focus 轮廓");
    assert.match(tokensCss, /:focus-visible\s*\{[^}]*outline:\s*2px\s+solid\s+var\(--focus-ring\)/, "必须提供全局 :focus-visible 焦点环");
    assert.match(tokensCss, /@media\s*\(prefers-reduced-motion:\s*reduce\)/, "必须遵守 prefers-reduced-motion");
    // 4. Operation 弹窗样式 + 响应式两栏折叠 + SafetyBar 窄宽紧凑规则
    assert.match(opCss, /\.confirm-backdrop\s*\{[^}]*position:\s*fixed/, "Operation.css 必须提供 .confirm-backdrop 浮层样式");
    assert.match(opCss, /\.confirm\s*\{[^}]*background:\s*var\(--surface\)/, "Operation.css 必须提供 .confirm 弹窗卡片样式");
    assert.match(opCss, /@media\s*\(max-width:\s*860px\)\s*\{[^}]*\.op-columns\s*\{[^}]*flex-direction:\s*column/, "窄宽下驾驶页两栏应堆叠");
    assert.match(uiCss, /@media\s*\(max-width:\s*860px\)\s*\{[\s\S]*\.safety-row\s*\{[^}]*flex-wrap:\s*wrap/, "窄宽下安全栏应允许折行/紧凑排布");
    assert.match(uiCss, /\.nav-row:hover:not\(\[aria-current="page"\]\)/, "侧栏导航项应具备悬停反馈");
    // 5. Settings 下拉不裁切 + 响应式 + Robot 等高卡片 + Permissions 页脚换行
    assert.match(settingsCss, /\.settings-card\s*\{[^}]*overflow:\s*visible/, ".settings-card 不得 overflow: hidden 裁切下拉弹层");
    assert.match(settingsCss, /\.settings-row\s*>\s*\.seg\s*\{[^}]*min\(360px,\s*100%\)/, "设置页分段控件应适配窄宽");
    assert.match(robotCss, /\.robot-grid\s*\{[^}]*align-items:\s*stretch/, "机器人监测卡片应同行等高");
    assert.match(permCss, /\.perm-footer\s*\{[^}]*flex-wrap:\s*wrap/, "权限页页脚按钮组在窄宽下应可换行");
    // 6. 清理遗留文件并补齐导出 SF 符号
    assert.equal(existsSync(path.join(APP_DIR, "web", ".vite-dev.log")), false, "不得继续跟踪 app/web/.vite-dev.log");
    assert.equal(existsSync(path.join(WEB_SRC, "pages", "PlaceholderPage.tsx")), false, "未使用的 PlaceholderPage.tsx 应已清理");
    const manifest = JSON.parse(readFileSync(path.join(WEB_SRC, "assets", "symbols", "symbols.json"), "utf8"));
    assert.ok("display@30-light" in manifest, "symbols.json 应包含 display@30-light");
    assert.ok("magnifyingglass@30-light" in manifest, "symbols.json 应包含 magnifyingglass@30-light");
    assert.equal(existsSync(path.join(WEB_SRC, "assets", "symbols", "display@30-light@2x.png")), true);
    assert.equal(existsSync(path.join(WEB_SRC, "assets", "symbols", "magnifyingglass@30-light@2x.png")), true);
  });

  test("缺陷回归（#708）：StatusBar 离线电池色、欠压图标与 AI 徽章位置与 SwiftUI 对齐", async () => {
    const { mod, render } = await harnessPromise;
    // 离线态（即使残留低电压或 brownout 标记）电池值恒为 secondary 且显示 — V
    const offlineStale = makeStatus({ commState: "idle", batteryVoltage: 6.5, robot: { brownout: true } });
    const dOffline = mod.derive(offlineStale);
    assert.equal(dOffline.batteryText, "— V");
    assert.equal(dOffline.batteryTone, "secondary", "未连接时电池色调必须为 secondary");

    // 已连接欠压应使用三角警示图标（与 DSStatusBar.swift 一致）
    const brownout = makeStatus({ commState: "connected", batteryVoltage: 6.4, robot: { brownout: true, disabled: true } });
    const dBrown = mod.derive(brownout);
    assert.equal(dBrown.statusSymbol, "exclamationmark.triangle.fill", "欠压状态应使用 exclamationmark.triangle.fill");
    assert.equal(dBrown.batteryTone, "danger");

    // StatusBar 中 AI 徽章应位于机器人状态之后、状态指示项之前（与 DSStatusBar.swift 一致）
    const aiFix = mod.referenceAIFixture("controlling").hostFixture;
    const bar = render(mod.StatusBar, {
      status: makeStatus(),
      derived: mod.derive(makeStatus()),
      onNavigate: () => {},
      ai: { ...aiFix, loading: false },
    }, "zh");
    const statusIdx = bar.html.indexOf('class="robot-status"');
    const aiIdx = bar.html.indexOf('data-testid="status-ai-badge"');
    const itemsIdx = bar.html.indexOf('class="status-items"');
    assert.ok(statusIdx >= 0 && aiIdx > statusIdx && itemsIdx > aiIdx, "AI 徽章应位于机器人状态与通信/程序/手柄指示项之间");
  });

  test("缺陷回归（#708）：OperationPage MatchTimeline 首帧句柄宽不为 1400% 且具备键盘无障碍与去碰撞时钟", async () => {
    const { mod, render } = await harnessPromise;
    const st = makeStatus();
    const out = render(mod.OperationPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
    assert.doesNotMatch(out.html, /width:\s*1400%/, "首帧句柄不得出现 1400% 宽度错算");
    assert.match(out.html, /class="timeline-handle"[^>]*width:\s*14px/, "句柄应使用固定 14px 宽度");
    assert.match(out.html, /role="slider"[^>]*tabindex="0"[^>]*aria-valuenow="/, "时间线拖动手柄必须支持键盘聚焦与 ARIA 数值");
    // 默认 2026 时序含 2s autoToTeleop（0:20–0:22）：相邻时钟去重防碰撞后不应把 0:20/0:22 挤叠在 0:22/0:32 上
    const clocksSection = out.html.match(/<div class="timeline-clocks">([\s\S]*?)<\/div><\/div><\/div>/)?.[1] ?? "";
    const clockCount = (clocksSection.match(/class="timeline-clock"/g) ?? []).length;
    assert.ok(clockCount > 0 && clockCount < 9, `窄段碰撞时钟应自动去重，实际时钟数=${clockCount}`);
  });

  test("缺陷回归（#708）：SettingsPage 图标双卡区分彩色/单色、英文无中文泄漏、Dashboard 多选与偏好持久化", async () => {
    const { mod, render } = await harnessPromise;
    const store = new Map();
    const prevStorage = globalThis.localStorage;
    globalThis.localStorage = {
      getItem: (k) => (store.has(k) ? store.get(k) : null),
      setItem: (k, v) => { store.set(k, String(v)); },
      removeItem: (k) => { store.delete(k); },
    };
    try {
      mod.PreferencesModule.resetPreferencesForTests();
      const st = makeStatus();
      const enOut = render(mod.SettingsPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "en");
      // Mini UI Reference 已翻译且不残留 "Mini UI 参考"
      assert.ok(enOut.html.includes("Mini UI Reference"), "英文设置页应显示 Mini UI Reference");
      assert.equal(enOut.html.includes("Mini UI 参考"), false, "英文设置页不得泄漏未翻译的 Mini UI 参考");
      // 彩色与单色卡片各自渲染对应的彩色与单色图标，不再显示两份同图
      const colorCardHtml = enOut.html.match(/data-testid="icon-style-color"[\s\S]*?<\/button>/)?.[0] ?? "";
      const monoCardHtml = enOut.html.match(/data-testid="icon-style-monochrome"[\s\S]*?<\/button>/)?.[0] ?? "";
      assert.ok(colorCardHtml.includes("app-icon-day.png") && !colorCardHtml.includes("mono"), "彩色图标卡应渲染彩色图标");
      assert.ok(monoCardHtml.includes("app-icon-mono-day.png"), "单色图标卡应渲染单色图标");
      // 启动 Dashboard 按钮已接通 onClick
      assert.equal(typeof enOut.byTestId.get("launch-dashboard")?.props.onClick, "function", "启动 Dashboard 按钮必须绑定 onClick");
      // 偏好写入与启动恢复
      mod.PreferencesModule.updatePreference("language", "english");
      mod.PreferencesModule.updatePreference("iconStyle", "monochrome");
      mod.PreferencesModule.resetPreferencesForTests();
      const restored = mod.PreferencesModule.initSavedPreferences();
      assert.equal(restored.language, "english");
      assert.equal(restored.iconStyle, "monochrome");
    } finally {
      mod.PreferencesModule.resetPreferencesForTests();
      globalThis.localStorage = prevStorage;
      mod.forceLanguage("zh");
    }
  });

  test("缺陷回归（#708）：CameraPage 在 Tauri 壳内经 camera_fetch_mock_frame IPC 取帧（零直连 CSP 违规）", async () => {
    const { mod, render, invokeCalls, setInvokeHandler } = await harnessPromise;
    const prevInternals = globalThis.window.__TAURI_INTERNALS__;
    globalThis.window.__TAURI_INTERNALS__ = {};
    invokeCalls.length = 0;
    setInvokeHandler((cmd) => {
      if (cmd === "camera_fetch_mock_frame") {
        return Promise.resolve("data:image/jpeg;base64,/9j/4AAQSkZJRgABAQEASABIAAD/");
      }
      return Promise.resolve(0);
    });
    try {
      const st = makeStatus();
      const out = render(mod.CameraPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
      await out.byTestId.get("camera-refresh").props.onClick();
      assert.ok(
        invokeCalls.some((c) => c.command === "camera_fetch_mock_frame"),
        "Tauri 环境下 CameraPage 必须经 camera_fetch_mock_frame IPC 取帧，避免直连触发 CSP 违规",
      );
    } finally {
      if (prevInternals === undefined) delete globalThis.window.__TAURI_INTERNALS__;
      else globalThis.window.__TAURI_INTERNALS__ = prevInternals;
      setInvokeHandler(() => Promise.resolve(0));
    }
  });

  test("缺陷回归（#708）：MacPage GPU 空态使用有效符号 display，PermissionsPage 检测按钮接通，JoysticksPage 无虚假拖拽提示", async () => {
    const { mod, render, invokeCalls, setInvokeHandler } = await harnessPromise;
    const st = makeStatus({ joystickCount: 1 });
    const macOut = render(mod.MacPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
    assert.ok(macOut.html.includes('data-symbol="display"'), "MacPage GPU 空态应使用有效 SF 符号 display");
    assert.equal(macOut.html.includes('data-symbol="gpu"'), false, "MacPage 不得继续使用无效符号 gpu");

    invokeCalls.length = 0;
    setInvokeHandler(() => Promise.resolve(0));
    const permOut = render(mod.PermissionsPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
    permOut.byTestId.get("recheck-local-network").props.onClick();
    permOut.byTestId.get("recheck-firewall").props.onClick();
    const refreshCalls = invokeCalls.filter((c) => c.command === "core_refresh");
    assert.equal(refreshCalls.length, 2, "本地网络与防火墙的「重新检测」按钮均应触发 core_refresh");

    const joyOut = render(mod.JoysticksPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
    assert.equal(joyOut.html.includes("拖动卡面调整顺序"), false, "非交互手柄卡不得提示未实现的拖拽重排");
    assert.equal(joyOut.html.includes("拖到空闲卡即占据该槽位"), false, "非交互手柄卡不得提示未实现的拖放占位");
  });

  test("缺陷回归（#708）：useConnection 单次 apply 不重复调用 configure/start", async () => {
    const { mod, render, invokeCalls, setInvokeHandler } = await harnessPromise;
    const store = new Map();
    const prevStorage = globalThis.localStorage;
    globalThis.localStorage = {
      getItem: (k) => (store.has(k) ? store.get(k) : null),
      setItem: (k, v) => { store.set(k, String(v)); },
      removeItem: (k) => { store.delete(k); },
    };
    invokeCalls.length = 0;
    setInvokeHandler(() => Promise.resolve(0));
    try {
      mod.ConnectionModule.resetConnectionStoreForTests();
      let capturedApply = null;
      function Probe() {
        const conn = mod.ConnectionModule.useConnection();
        capturedApply = conn.apply;
        return null;
      }
      render(Probe, {}, "zh");
      assert.equal(typeof capturedApply, "function");
      const err = await capturedApply({ targetText: "1234", protocolKind: 0 });
      assert.equal(err, null);
      assert.equal(invokeCalls.filter((c) => c.command === "core_configure").length, 1, "apply 只应调用一次 core_configure");
      assert.equal(invokeCalls.filter((c) => c.command === "core_start").length, 1, "apply 只应调用一次 core_start");
    } finally {
      mod.ConnectionModule.resetConnectionStoreForTests();
      globalThis.localStorage = prevStorage;
    }
  });

  test("缺陷回归（#708）：MessagesPage 水位清空后新日志可见、事件与错误提取正确，PracticeRoom 预览仅单枚退出按钮", async () => {
    const { mod, render } = await harnessPromise;
    const { selectVisibleConsoleLines, selectErrorItems, formatEventLine } = mod.MessagesModule;
    // 清空后历史日志隐藏，但后续新到达的日志正常显示（不再永久隐藏）
    assert.deepEqual(selectVisibleConsoleLines(["old-1", "old-2"], 2, 2, 2), []);
    assert.deepEqual(selectVisibleConsoleLines(["old-1", "old-2", "new-3"], 3, 2, 2), ["new-3"]);
    assert.deepEqual(selectVisibleConsoleLines(["a", "b", "c"], 0, 0, 2), ["c"]);
    // 错误与警告提取覆盖日志与事件
    const errors = selectErrorItems(
      ["Robot initialized", "ERROR: motor fault", "Warning: CAN timeout"],
      [{ seq: 5, kind: "estop", value: "local" }, { seq: 6, kind: "info", value: "ok" }],
    );
    assert.equal(errors.length, 3);
    assert.equal(errors[0].isError, true);
    assert.equal(errors[1].isError, false);
    assert.equal(errors[2].isError, true);
    assert.equal(formatEventLine({ seq: 5, kind: "estop", value: "local" }), "#5 [estop] local");

    // MessagesPage 复用统一 .seg 分段控件且不出现重复的 .messages-tabs
    const msgOut = render(mod.MessagesPage, { status: makeStatus({ logs: ["line 1"] }), derived: mod.derive(makeStatus()), onNavigate: () => {} }, "zh");
    assert.ok(msgOut.html.includes('class="seg"'), "MessagesPage 应复用共享 .seg 分段控件");

    // PracticeRoomPage 模拟预览开启时只渲染单枚「退出模拟预览」按钮，不再上下堆叠两枚重复按钮
    const st = makeStatus();
    const roomPreview = render(mod.PracticeRoomPage, {
      status: st,
      derived: mod.derive(st),
      onNavigate: () => {},
      initialPreviewScenario: "sixFullyAssigned",
    }, "zh");
    const exitMatches = roomPreview.html.match(/退出模拟预览/g) ?? [];
    assert.equal(exitMatches.length, 1, `模拟预览开启时应只有 1 枚退出按钮，实际=${exitMatches.length}`);
  });

  test("UI 决策 1：浅色模式 --warning-text / --success-text 达到 WCAG AA >= 4.5:1 且保留基础填充与联盟色", () => {
    const tokensCss = readFileSync(path.join(WEB_SRC, "styles", "tokens.css"), "utf8");
    const uiCss = readFileSync(path.join(WEB_SRC, "styles", "ui.css"), "utf8");
    const aiCss = readFileSync(path.join(WEB_SRC, "pages", "AIControl.css"), "utf8");
    const opCss = readFileSync(path.join(WEB_SRC, "pages", "Operation.css"), "utf8");

    // 保留基础填充/圆点语义色与联盟色不动
    assert.match(tokensCss, /--success:\s*#34c759;/);
    assert.match(tokensCss, /--warning:\s*#ff9500;/);
    assert.match(tokensCss, /--alliance-blue:\s*var\(--accent\);/);
    assert.match(tokensCss, /--alliance-red:\s*var\(--danger\);/);

    // 新增浅色可访问前景色 token 与深色回退 token
    const warnLightHex = tokensCss.match(/--warning-text:\s*(#[0-9a-fA-F]{6});/)?.[1];
    const successLightHex = tokensCss.match(/--success-text:\s*(#[0-9a-fA-F]{6});/)?.[1];
    assert.equal(warnLightHex?.toLowerCase(), "#b25000");
    assert.equal(successLightHex?.toLowerCase(), "#1d7a36");
    assert.ok((tokensCss.match(/--warning-text:\s*#ff9f0a;/g) ?? []).length === 2, "深色外观双块均应声明 --warning-text: #ff9f0a");
    assert.ok((tokensCss.match(/--success-text:\s*#30d158;/g) ?? []).length === 2, "深色外观双块均应声明 --success-text: #30d158");

    // 严格计算 WCAG 2.1 相对亮度与对比度
    const relLum = (hex) => {
      const [r, g, b] = [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255);
      const lin = (c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
      return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
    };
    const cr = (hexA, hexB) => {
      const la = relLum(hexA);
      const lb = relLum(hexB);
      return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
    };
    assert.ok(cr(warnLightHex, "#ffffff") >= 4.5 && cr(warnLightHex, "#f1f1f3") >= 4.5,
      `--warning-text 浅色对比度须 >= 4.5:1，实际 white=${cr(warnLightHex, "#ffffff").toFixed(2)}, sidebar=${cr(warnLightHex, "#f1f1f3").toFixed(2)}`);
    assert.ok(cr(successLightHex, "#ffffff") >= 4.5 && cr(successLightHex, "#f1f1f3") >= 4.5,
      `--success-text 浅色对比度须 >= 4.5:1，实际 white=${cr(successLightHex, "#ffffff").toFixed(2)}, sidebar=${cr(successLightHex, "#f1f1f3").toFixed(2)}`);

    // 浅底文本/徽章/按钮/限幅列全部切换至 --warning-text / --success-text
    assert.match(uiCss, /\.badge\.tone-warning\s*\{[^}]*color:\s*var\(--warning-text\)/);
    assert.match(uiCss, /\.badge\.green,\s*\.badge\.tone-success\s*\{[^}]*color:\s*var\(--success-text\)/);
    assert.match(uiCss, /\.warning-text\s*\{\s*color:\s*var\(--warning-text\);\s*\}/);
    assert.match(aiCss, /\.btn\.warning-outline\s*\{[^}]*color:\s*var\(--warning-text\)/);
    assert.match(aiCss, /\.ai-cell-clamped\s*\{[^}]*color:\s*var\(--warning-text\)/);
    assert.match(opCss, /\.room-lock-banner \.sym\s*\{\s*color:\s*var\(--warning-text\);\s*\}/);
  });

  test("UI 决策 2：OperationPage 驾驶模式卡片保持单行并暴露双语悬停 detail 提示", async () => {
    const { mod, render } = await harnessPromise;
    const st = makeStatus();
    const zhOut = render(mod.OperationPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
    assert.equal(zhOut.byTestId.get("mode-0")?.props.title, "用手柄直接控制机器人");
    assert.equal(zhOut.byTestId.get("mode-2")?.props.title, "运行机器人预设的自动程序");
    assert.equal(zhOut.byTestId.get("mode-1")?.props.title, "调试机器人程序中的测试功能");

    const enOut = render(mod.OperationPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "en");
    assert.equal(enOut.byTestId.get("mode-0")?.props.title, "Drive the robot directly with joysticks");
    assert.equal(enOut.byTestId.get("mode-2")?.props.title, "Run the robot's pre-programmed autonomous");
    assert.equal(enOut.byTestId.get("mode-1")?.props.title, "Debug test routines in robot code");

    // 联机赛锁定态仍优先展示房间锁定提示
    const locked = makeStatus({ room: { controlsLocked: true } });
    const lockedOut = render(mod.OperationPage, { status: locked, derived: mod.derive(locked), onNavigate: () => {} }, "zh");
    assert.ok(lockedOut.byTestId.get("mode-0")?.props.title?.includes("联机赛进行中"));
  });

  test("UI 决策 3：PracticeTimeline 窄段 (< 42px) 隐藏中间时钟、保留 0:00 与总时长、零碰撞且悬停含起止时刻", async () => {
    const { mod, render } = await harnessPromise;
    const { DEFAULT_TIMING, layout, visibleTimelineClocks, TIMELINE_CLOCK_MIN_SEGMENT_WIDTH, TIMELINE_CLOCK_LABEL_FOOTPRINT, TIMELINE_CLOCK_MIN_GAP } = mod.PracticeTimelineModule;
    assert.equal(TIMELINE_CLOCK_MIN_SEGMENT_WIDTH, 42);

    // 820px 宽：5s startDelay (<42px) 转为 0:00 起点锚点，2s autoToTeleop 隐藏，10s transitionShift (>=42px) 保留
    const clocks820 = visibleTimelineClocks(layout(DEFAULT_TIMING, 820));
    assert.equal(clocks820[0].kind, "boundary-start");
    assert.equal(clocks820[0].startText, "0:00");
    assert.equal(clocks820.some((c) => c.id === "autoToTeleop"), false, "2s 窄段不应渲染挤压时钟");
    assert.equal(clocks820.some((c) => c.id === "transitionShift"), true, "820px 下 10s Transition Shift >= 42px 应显示");
    assert.equal(clocks820[clocks820.length - 1].endText, "2:42");

    // 560px 窄宽：10s transitionShift (~34.6px < 42px) 也自动隐藏，避免挤压
    const clocks560 = visibleTimelineClocks(layout(DEFAULT_TIMING, 560));
    assert.equal(clocks560[0].startText, "0:00");
    assert.equal(clocks560.some((c) => c.id === "autoToTeleop"), false);
    assert.equal(clocks560.some((c) => c.id === "transitionShift"), false);

    // 极窄末段（2s endgame < 42px）：隐藏窄段堆叠时钟并保留右侧总时长锚点
    const narrowEnd = { ...DEFAULT_TIMING, startDelay: 0, autoTime: 20, delayTime: 3, endgame: 2 };
    const clocksNarrowEnd = visibleTimelineClocks(layout(narrowEnd, 820));
    assert.equal(clocksNarrowEnd[0].startText, "0:00");
    assert.equal(clocksNarrowEnd[clocksNarrowEnd.length - 1].kind, "boundary-end");
    assert.equal(clocksNarrowEnd[clocksNarrowEnd.length - 1].startText, "2:15");

    // 任意相邻时钟无水平重叠
    for (const list of [clocks820, clocks560, clocksNarrowEnd]) {
      let prevRight = -Infinity;
      for (const c of list) {
        const left = c.kind === "boundary-start" ? 0
          : c.kind === "boundary-end" ? c.x
            : (c.x + c.width / 2) - TIMELINE_CLOCK_LABEL_FOOTPRINT / 2;
        const right = c.kind === "segment"
          ? (c.x + c.width / 2) + TIMELINE_CLOCK_LABEL_FOOTPRINT / 2
          : left + TIMELINE_CLOCK_LABEL_FOOTPRINT;
        assert.ok(left >= prevRight + TIMELINE_CLOCK_MIN_GAP - 1e-6, `时钟 ${c.id} 发生水平碰撞`);
        prevRight = right;
      }
    }

    // OperationPage 轨道悬停提示包含完整 (start–end) 时刻范围
    const st = makeStatus();
    const opOut = render(mod.OperationPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
    assert.ok(opOut.html.includes("过渡 2 秒 (0:20–0:22)"), "窄段悬停提示应展示完整起止时刻 (0:20–0:22)");
  });

  test("UI 决策 4：Tauri 侧栏「Mac」标签按平台自适应（macOS/参考模式=Mac，Windows/Linux=本机/Host）", async () => {
    const { mod, render } = await harnessPromise;
    const { detectHostOS, isMacOS } = mod.PlatformModule;

    // 平台检测：覆盖 macOS（含 Darwin 不得误判为 win）、Windows、Linux 与参考模式强制 macOS
    assert.equal(detectHostOS({ platform: "MacIntel", userAgent: "Macintosh; Intel Mac OS X 10_15_7" }), "macos");
    assert.equal(detectHostOS({ platform: "Darwin", userAgent: "Darwin/24.0" }), "macos", "Darwin 不得误匹配 Windows");
    assert.equal(detectHostOS({ platform: "Win32", userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" }), "windows");
    assert.equal(detectHostOS({ platform: "Linux x86_64", userAgent: "Mozilla/5.0 (X11; Linux x86_64)" }), "linux");
    assert.equal(detectHostOS({ platform: "Win32", referenceMode: true }), "macos", "参考截图模式固定按 macOS 保持 1:1 对齐");
    assert.equal(isMacOS({ platform: "Win32" }), false);
    assert.equal(isMacOS({ platform: "Linux x86_64" }), false);
    assert.equal(isMacOS({ platform: "MacIntel" }), true);

    // 中文/英文侧栏与页头标题验证，且不干扰 PracticeRoom 的 "This DS" 译文
    mod.forceLanguage("zh");
    assert.equal(mod.pageTitle("mac", { platform: "MacIntel" }), "Mac");
    assert.equal(mod.pageTitle("mac", { platform: "Win32" }), "本机");
    assert.equal(mod.pageTitle("mac", { platform: "Linux x86_64" }), "本机");

    const sidebarWinZh = render(mod.Sidebar, { current: "mac", onSelect: () => {}, team: 1234, platformEnv: { platform: "Win32" } }, "zh");
    assert.match(sidebarWinZh.html, /data-testid="nav-mac"[\s\S]*?<span class="nav-label">本机<\/span>/);
    const sidebarMacZh = render(mod.Sidebar, { current: "mac", onSelect: () => {}, team: 1234, platformEnv: { platform: "MacIntel" } }, "zh");
    assert.match(sidebarMacZh.html, /data-testid="nav-mac"[\s\S]*?<span class="nav-label">Mac<\/span>/);

    mod.forceLanguage("en");
    assert.equal(mod.pageTitle("mac", { platform: "MacIntel" }), "Mac");
    assert.equal(mod.pageTitle("mac", { platform: "Win32" }), "Host");
    assert.equal(mod.pageTitle("mac", { platform: "Linux x86_64" }), "Host");
    assert.equal(mod.t("本机"), "This DS", "导航上下文 nav 译文 Host 不得覆盖联机房间的 This DS");

    const sidebarLinuxEn = render(mod.Sidebar, { current: "mac", onSelect: () => {}, team: 1234, platformEnv: { platform: "Linux x86_64" } }, "en");
    assert.match(sidebarLinuxEn.html, /data-testid="nav-mac"[\s\S]*?<span class="nav-label">Host<\/span>/);

    // MacPage 在 Windows/Linux 下风扇说明不硬写 macOS，且英文模式零中文泄漏
    const st = makeStatus();
    const macWinEn = render(mod.MacPage, { status: st, derived: mod.derive(st), onNavigate: () => {}, platformEnv: { platform: "Win32" } }, "en");
    assert.ok(macWinEn.html.includes("not supported on this platform"));
    assert.equal(macWinEn.html.includes("macOS does not let"), false);
    assert.doesNotMatch(macWinEn.html.replace(/<[^>]+>/g, " "), /[\u4e00-\u9fff]/);
    mod.forceLanguage("zh");
  });
}

// app/web/tests/practice-room.test.mjs — 联机练习房间第 4 步（app/web/ 真实界面，ADR-0024）回归测试。
//
// 使用 Node 自带 node:test 与 app 已有依赖（esbuild + react + react-dom/server），不新增第三方包。
// 覆盖：16 条 room_* 命令契约与 JS 驼峰参数键、房间码前导零、安全门唯一真源、local.isReady vs ready.consent、
// readyWithdrawn 不自动重发、startRefused/teleopRefused 组合提示、全量错误码/中止原因双语映射与零 detail 泄漏、
// 房主踢人/站位/授权/时间表、离线保席、房主失联、跨页 controlsLocked 锁与英文模式零中文泄漏。
//
// 运行：node --test app/web/tests/practice-room.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APP_DIR = path.resolve(__dirname, "..", "..");
const WEB_SRC = path.join(APP_DIR, "web", "src");
const NODE_MODULES = path.join(APP_DIR, "node_modules");

if (typeof globalThis.window === "undefined") {
  globalThis.window = {
    location: { search: "" },
    setInterval: () => 0,
    clearInterval: () => {},
    setTimeout: () => 0,
    clearTimeout: () => {},
  };
}

const REQUIRE_RENDER = process.env.MDS_REQUIRE_WEB_RENDER_TESTS === "1";
const HAS_NODE_MODULES =
  existsSync(path.join(NODE_MODULES, "esbuild")) &&
  existsSync(path.join(NODE_MODULES, "react-dom", "server.node.js"));

if (REQUIRE_RENDER && !HAS_NODE_MODULES) {
  throw new Error("MDS_REQUIRE_WEB_RENDER_TESTS=1 但缺少 app/node_modules（请先在 app/ 执行 npm ci）");
}

function rustSnakeToTauriCamel(name) {
  const parts = name.split("_").filter(Boolean);
  if (parts.length === 0) return name;
  return parts
    .map((part, idx) => {
      const lower = part.toLowerCase();
      return idx === 0 ? lower : lower[0].toUpperCase() + lower.slice(1);
    })
    .join("");
}

function parseAsyncRoomCommands(src) {
  const commands = new Map();
  const re = /#\[tauri::command\(async\)\]\s*pub\s+fn\s+(room_\w+)\s*\(([^)]*)\)/g;
  for (const match of src.matchAll(re)) {
    const [, name, rawParams] = match;
    const keys = [];
    for (const segment of rawParams.split(",")) {
      const trimmed = segment.trim();
      if (!trimmed) continue;
      const colon = trimmed.indexOf(":");
      if (colon === -1) continue;
      const paramName = trimmed.slice(0, colon).trim();
      const paramType = trimmed.slice(colon + 1).trim();
      if (paramType.includes("State<")) continue;
      keys.push(rustSnakeToTauriCamel(paramName));
    }
    commands.set(name, keys);
  }
  return commands;
}

function makeRoom(overrides = {}) {
  return {
    role: "none",
    stage: "idle",
    link: "idle",
    binding: { kind: "any" },
    run: { state: "idle" },
    ready: { consent: false, canReady: false, refusal: "notInRoom" },
    edit: { auto: false, transition: false, teleop: false },
    controlsLocked: false,
    events: [],
    ...overrides,
  };
}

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
    room: makeRoom(),
    ...overrides,
  };
}

async function loadRoomHarness() {
  const esbuild = await import(pathToFileURL(path.join(NODE_MODULES, "esbuild", "lib", "main.js")).href);
  const react = (await import(pathToFileURL(path.join(NODE_MODULES, "react", "index.js")).href)).default;
  const reactJsxRuntime = (await import(pathToFileURL(path.join(NODE_MODULES, "react", "jsx-runtime.js")).href)).default;
  const reactDomServer = (await import(pathToFileURL(path.join(NODE_MODULES, "react-dom", "server.node.js")).href)).default;

  const invokeCalls = [];
  let invokeHandler = () => Promise.resolve({ ok: true, room: makeRoom(), interfaces: [] });
  let recordedElements = new Map();
  let activeHookState = null;

  const hooks = {
    useState(initial) {
      if (!activeHookState) return react.useState(initial);
      const st = activeHookState;
      const idx = st.cursor++;
      if (!(idx in st.hooks)) {
        st.hooks[idx] = typeof initial === "function" ? initial() : initial;
      }
      const setState = (next) => {
        const prev = st.hooks[idx];
        const value = typeof next === "function" ? next(prev) : next;
        if (!Object.is(prev, value)) {
          st.hooks[idx] = value;
          st.dirty = true;
        }
      };
      return [st.hooks[idx], setState];
    },
    useRef(initial) {
      if (!activeHookState) return react.useRef(initial);
      const st = activeHookState;
      const idx = st.cursor++;
      if (!(idx in st.hooks)) {
        st.hooks[idx] = { current: initial };
      }
      return st.hooks[idx];
    },
    useEffect(fn, deps) {
      if (!activeHookState) return react.useEffect(fn, deps);
      const st = activeHookState;
      const idx = st.effectCursor++;
      st.pendingEffects.push({ idx, fn, deps });
    },
    useCallback(fn, deps) {
      if (!activeHookState) return react.useCallback(fn, deps);
      return fn;
    },
    useMemo(fn, deps) {
      if (!activeHookState) return react.useMemo(fn, deps);
      return fn();
    },
  };

  globalThis.__MDS_ROOM_TEST_HOST__ = {
    react,
    hooks,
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
    export * as Room from "./room";
    export * as RoomTopology from "./roomTopology";
    export { derive } from "./status";
    export { forceLanguage, t, hasCJK } from "./i18n";
    export { Sidebar } from "./shell/Sidebar";
    export { SafetyBar } from "./shell/SafetyBar";
    export { OperationPage } from "./pages/OperationPage";
    export { SetupPage } from "./pages/SetupPage";
    export * as PracticeRoomModule from "./pages/PracticeRoomPage";
    export { PracticeRoomPage } from "./pages/PracticeRoomPage";
    export { PracticeRoomTopology } from "./components/PracticeRoomTopology";
    export { PracticeRoomTopologyPreview } from "./components/PracticeRoomTopologyPreview";
  `;

  const result = await esbuild.build({
    stdin: { contents: entrySource, resolveDir: WEB_SRC, loader: "tsx" },
    bundle: true,
    write: false,
    format: "esm",
    platform: "node",
    jsx: "automatic",
    jsxImportSource: "__mds_room_jsx__",
    plugins: [
      {
        name: "mds-room-test-stubs",
        setup(build) {
          build.onResolve({ filter: /^react$/ }, () => ({ path: "react", namespace: "mds-stub" }));
          build.onResolve({ filter: /^__mds_room_jsx__\/jsx-runtime$/ }, () => ({ path: "jsx-runtime", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/core$/ }, () => ({ path: "tauri-core", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/event$/ }, () => ({ path: "tauri-event", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/window$/ }, () => ({ path: "tauri-window", namespace: "mds-stub" }));
          build.onResolve({ filter: /\/symbols\/Symbol(\.tsx)?$/ }, () => ({ path: "symbol", namespace: "mds-stub" }));
          build.onResolve({ filter: /\.(css|png|jpg|svg)$/ }, (args) => ({ path: args.path, namespace: "mds-asset" }));

          build.onLoad({ filter: /.*/, namespace: "mds-stub" }, (args) => {
            if (args.path === "react") {
              return {
                contents: `
                  const H = globalThis.__MDS_ROOM_TEST_HOST__;
                  const R = H.react;
                  export default R;
                  export const useState = (...a) => H.hooks.useState(...a);
                  export const useEffect = (...a) => H.hooks.useEffect(...a);
                  export const useRef = (...a) => H.hooks.useRef(...a);
                  export const useCallback = (...a) => H.hooks.useCallback(...a);
                  export const useMemo = (...a) => H.hooks.useMemo(...a);
                  export const Fragment = R.Fragment;
                `,
                loader: "js",
              };
            }
            if (args.path === "jsx-runtime") {
              return {
                contents: `
                  const J = globalThis.__MDS_ROOM_TEST_HOST__.jsxRuntime;
                  export const Fragment = J.Fragment;
                  export const jsx = J.jsx;
                  export const jsxs = J.jsxs;
                `,
                loader: "js",
              };
            }
            if (args.path === "tauri-core") {
              return { contents: `export const invoke = (...a) => globalThis.__MDS_ROOM_TEST_HOST__.invoke(...a);`, loader: "js" };
            }
            if (args.path === "tauri-event") {
              return { contents: `export const listen = (...a) => globalThis.__MDS_ROOM_TEST_HOST__.listen(...a);`, loader: "js" };
            }
            if (args.path === "tauri-window") {
              return { contents: `export const getCurrentWindow = () => ({ setTheme: () => Promise.resolve() });`, loader: "js" };
            }
            if (args.path === "symbol") {
              return {
                contents: `
                  import { jsx } from "__mds_room_jsx__/jsx-runtime";
                  export function Symbol({ name, size, weight }) { return jsx("span", { "data-symbol": name, "data-size": size, "data-weight": weight }); }
                `,
                loader: "js",
              };
            }
            return { contents: "", loader: "js" };
          });
          build.onLoad({ filter: /.*/, namespace: "mds-asset" }, () => ({ contents: `export default "";`, loader: "js" }));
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
    return { html, byTestId: recordedElements, calls: invokeCalls };
  }

  function mount(Component, initialProps, lang = "zh") {
    const inst = {
      hooks: [],
      effects: [],
      cursor: 0,
      effectCursor: 0,
      pendingEffects: [],
      dirty: false,
      props: initialProps,
      lang,
      lastRender: null,
    };

    const runRender = () => {
      for (let pass = 0; pass < 12; pass += 1) {
        mod.forceLanguage(inst.lang);
        recordedElements = new Map();
        inst.cursor = 0;
        inst.effectCursor = 0;
        inst.pendingEffects = [];
        inst.dirty = false;
        let tree;
        activeHookState = inst;
        try {
          tree = Component(inst.props);
        } finally {
          activeHookState = null;
        }
        const byTestId = recordedElements;
        const html = reactDomServer.renderToStaticMarkup(tree);
        inst.lastRender = { html, byTestId };

        const pending = inst.pendingEffects;
        inst.pendingEffects = [];
        for (const eff of pending) {
          const prev = inst.effects[eff.idx];
          const changed =
            !prev ||
            !eff.deps ||
            !prev.deps ||
            eff.deps.length !== prev.deps.length ||
            eff.deps.some((d, i) => !Object.is(d, prev.deps[i]));
          if (changed) {
            prev?.cleanup?.();
            const cleanup = eff.fn();
            inst.effects[eff.idx] = {
              deps: eff.deps ? [...eff.deps] : undefined,
              cleanup: typeof cleanup === "function" ? cleanup : null,
            };
          }
        }
        if (!inst.dirty) break;
      }
      return inst.lastRender;
    };

    runRender();

    return {
      current() {
        return inst.dirty ? runRender() : inst.lastRender;
      },
      rerender(nextProps, nextLang = inst.lang) {
        inst.props = nextProps;
        inst.lang = nextLang;
        return runRender();
      },
      async flush() {
        for (let i = 0; i < 6; i += 1) {
          await new Promise((resolve) => setImmediate(resolve));
          if (inst.dirty) runRender();
        }
        return inst.lastRender;
      },
      unmount() {
        for (const eff of inst.effects) {
          eff?.cleanup?.();
        }
        inst.effects = [];
      },
    };
  }

  function setInvokeHandler(fn) {
    invokeHandler = fn ?? (() => Promise.resolve({ ok: true, room: makeRoom(), interfaces: [] }));
  }

  return { mod, render, mount, invokeCalls, setInvokeHandler };
}

// ============================================================================
// ① 静态结构与源码守卫（无 node_modules 也可运行）
// ============================================================================

test("静态守卫：无预览标/演示假面板，联盟色用语义 token，全部 Symbol 均已导出", () => {
  const pageSrc = readFileSync(path.join(WEB_SRC, "pages", "PracticeRoomPage.tsx"), "utf8");
  const cssSrc = readFileSync(path.join(WEB_SRC, "pages", "PracticeRoom.css"), "utf8");
  const topoSrc = readFileSync(path.join(WEB_SRC, "components", "PracticeRoomTopology.tsx"), "utf8");
  const topoCssSrc = readFileSync(path.join(WEB_SRC, "components", "PracticeRoomTopology.css"), "utf8");
  const previewSrc = readFileSync(path.join(WEB_SRC, "components", "PracticeRoomTopologyPreview.tsx"), "utf8");
  const sidebarSrc = readFileSync(path.join(WEB_SRC, "shell", "Sidebar.tsx"), "utf8");
  const manifest = JSON.parse(readFileSync(path.join(WEB_SRC, "assets", "symbols", "symbols.json"), "utf8"));

  // 无旧版预览残余
  assert.doesNotMatch(pageSrc, /本地 UI 预览|模拟房主开始|本地演示控制|advanceDemo|simulateHostStart/);
  // 联盟色遵循软件语义色，禁止硬编码 FIRST Avatar 色
  assert.match(cssSrc, /var\(--alliance-red\)/);
  assert.match(cssSrc, /var\(--alliance-blue\)/);
  assert.match(topoCssSrc, /var\(--alliance-red\)/);
  assert.match(topoCssSrc, /var\(--alliance-blue\)/);
  assert.doesNotMatch(cssSrc, /#0066b3|#ed1c24/i);
  assert.doesNotMatch(topoCssSrc, /#0066b3|#ed1c24/i);
  // 入口页满宽对齐守卫：不再用 1088px 截断，双列 1fr 满宽
  assert.doesNotMatch(cssSrc, /max-width:\s*1088px/);
  assert.match(cssSrc, /\.room-columns\s*\{[\s\S]*width:\s*100%/);

  // 所有 Symbol 均在 symbols.json 清单内
  for (const [label, src] of [
    ["PracticeRoomPage.tsx", pageSrc],
    ["PracticeRoomTopology.tsx", topoSrc],
    ["PracticeRoomTopologyPreview.tsx", previewSrc],
    ["Sidebar.tsx", sidebarSrc],
  ]) {
    for (const m of src.matchAll(/<Symbol\s+([^>]+)\/>/g)) {
      const attrs = m[1];
      const nameMatch = attrs.match(/name="([^"]+)"/);
      const ternaryMatch = attrs.match(/name=\{[^?]+\?\s*"([^"]+)"\s*:\s*"([^"]+)"\}/);
      const names = nameMatch ? [nameMatch[1]] : ternaryMatch ? [ternaryMatch[1], ternaryMatch[2]] : [];
      const sizeMatch = attrs.match(/size=\{(\d+)\}/);
      const weightMatch = attrs.match(/weight="([^"]+)"/);
      const size = sizeMatch ? sizeMatch[1] : null;
      const weight = weightMatch ? weightMatch[1] : "regular";
      for (const n of names) {
        const key = `${n}@${size}-${weight}`;
        assert.ok(manifest[key], `${label} 使用的符号 ${key} 缺失于 symbols.json`);
      }
    }
  }
});

test("静态守卫：room.ts 覆盖 room.rs 的全部 16 条 v1 命令名，roomV2Client.ts 覆盖全部 15 条门控 v2 命令名", () => {
  const rustSrc = readFileSync(path.join(APP_DIR, "src-tauri", "src", "room.rs"), "utf8");
  const roomTsSrc = readFileSync(path.join(WEB_SRC, "room.ts"), "utf8");
  const roomV2TsSrc = readFileSync(path.join(WEB_SRC, "roomV2Client.ts"), "utf8");
  const allRustCommands = parseAsyncRoomCommands(rustSrc);
  const v1Commands = [...allRustCommands.keys()].filter((cmd) => !cmd.startsWith("room_v2_"));
  const v2Commands = [...allRustCommands.keys()].filter((cmd) => cmd.startsWith("room_v2_"));
  assert.equal(v1Commands.length, 16, "app/src-tauri/src/room.rs 应声明 16 条 v1 room_* 命令");
  assert.equal(v2Commands.length, 15, "app/src-tauri/src/room.rs 应声明 15 条门控 room_v2_* 命令");
  for (const cmd of v1Commands) {
    assert.ok(roomTsSrc.includes(`"${cmd}"`), `app/web/src/room.ts 缺少对 ${cmd} 的调用封装`);
  }
  for (const cmd of v2Commands) {
    assert.ok(roomV2TsSrc.includes(`"${cmd}"`), `app/web/src/roomV2Client.ts 缺少对 ${cmd} 的调用封装`);
  }
});

// ============================================================================
// ② 真实前端编译与 React 渲染回归（依赖 app/node_modules）
// ============================================================================

test("联机第 4 步：真实前端契约、安全门与全状态渲染测试", { skip: !HAS_NODE_MODULES && "缺少 app/node_modules" }, async (t) => {
  const { mod, render, mount, invokeCalls, setInvokeHandler } = await loadRoomHarness();
  const rustCommands = parseAsyncRoomCommands(readFileSync(path.join(APP_DIR, "src-tauri", "src", "room.rs"), "utf8"));

  await t.test("1. 全部 16 条 room_* IPC 命令入参键名与 Rust Tauri 元数据逐字一致，前导零严格保留", async () => {
    invokeCalls.length = 0;
    const { roomApi } = mod.Room;
    await roomApi.status();
    await roomApi.interfaces();
    await roomApi.hostCreate("Team 1234", "en0");
    await roomApi.discoveryStart("000123");
    await roomApi.discoveryCancel();
    await roomApi.join("000123", "Team 254", "192.168.1.20", "en0");
    await roomApi.leave();
    await roomApi.kickMember(2);
    await roomApi.setReady(true);
    await roomApi.assignStation(2, 4);
    await roomApi.setEditGrant(2, 2, true);
    await roomApi.setDuration(0, 20);
    await roomApi.startMatch();
    await roomApi.abortMatch();
    await roomApi.returnToLobby();
    await roomApi.closeRoom();

    assert.equal(invokeCalls.length, 16);
    const seen = new Set();
    for (const call of invokeCalls) {
      seen.add(call.command);
      const expectedKeys = rustCommands.get(call.command);
      assert.ok(expectedKeys, `未知房间命令：${call.command}`);
      const actualKeys = call.args ? Object.keys(call.args) : [];
      assert.deepEqual([...actualKeys].sort(), [...expectedKeys].sort(), `${call.command} 参数键不匹配 Rust 定义`);
    }
    assert.equal(seen.size, 16);

    // 房间码前导零验证
    const discCall = invokeCalls.find((c) => c.command === "room_discovery_start");
    const joinCall = invokeCalls.find((c) => c.command === "room_join");
    assert.strictEqual(discCall.args.roomCode, "000123");
    assert.strictEqual(joinCall.args.roomCode, "000123");
    assert.strictEqual(mod.Room.sanitizeRoomCodeInput("00ab12345"), "001234");
    assert.strictEqual(mod.Room.isValidRoomCode("000001"), true);
    assert.strictEqual(mod.Room.isValidRoomCode("12345"), false);

    // 名称与 IPv4 校验边界
    assert.strictEqual(mod.Room.isValidDisplayName("Team 1234"), true);
    assert.strictEqual(mod.Room.isValidDisplayName(" Team 1234"), false);
    assert.strictEqual(mod.Room.isValidDisplayName("Team\n1234"), false);
    assert.strictEqual(mod.Room.isValidDisplayName("a".repeat(33)), false);
    assert.strictEqual(mod.Room.isValidIPv4Literal("192.168.1.20"), true);
    assert.strictEqual(mod.Room.isValidIPv4Literal("192.168.1.20:19795"), false);
    assert.strictEqual(mod.Room.isValidIPv4Literal("host.local"), false);
    assert.strictEqual(mod.Room.isValidIPv4Literal("192.168.01.2"), false);

    // 省略可选参数时不传空字段
    invokeCalls.length = 0;
    await roomApi.hostCreate("Team 1234", "");
    await roomApi.join("004218", "Team 254", "", "");
    assert.deepEqual(invokeCalls[0].args, { hostName: "Team 1234" });
    assert.deepEqual(invokeCalls[1].args, { roomCode: "004218", name: "Team 254" });
  });

  await t.test("2. ADR-0024 §9 全量错误码与 §10 全量中止原因码中英映射完整且零英文/中文泄漏", () => {
    const errorCodes = [
      "unknownOperation", "invalidArgument", "invalidRoomCode", "invalidName", "invalidAddress",
      "invalidPhase", "invalidStation", "invalidDuration", "invalidMember",
      "notInRoom", "alreadyInRoom", "alreadyHosting", "notHosting", "notInLobby", "hostLost", "hostNotFound", "hostNotReady",
      "unknownInterface", "interfaceUnsupported", "bindFailed", "socketFailed", "discoveryFailed",
      "remoteEstop", "estopLatched", "notConnected", "watchdogUnhealthy", "globalStopUnavailable", "practiceActive", "enabled", "configChanging",
      "roomReady", "roomMatchActive",
      "forbidden", "notAMember", "roomNotFound", "roomFull", "notEditable", "stationOccupied", "unknownMember",
      "startNotAllowed", "noActiveMatch", "unknownResumeToken", "invalidRequest",
      "noResponse", "inconsistentHost", "coreUnavailable", "bridgeError",
    ];
    const abortReasons = [
      "localDisable", "localEstop", "autonomousStop",
      "lifecycleAppQuit", "lifecycleWindowClosed", "lifecycleSystemSleep", "lifecycleScreenLocked",
      "lifecycleUserSwitch", "lifecycleDisplaySleep",
      "robotLinkLost", "autoDisabled", "remoteEstop", "watchdog", "globalStopLost",
      "startRefused", "teleopRefused", "startMissed",
      "roomHostLost", "roomClosed", "roomDroppedByHost", "roomInconsistentHostState", "roomLeftRoom", "safetyStop",
    ];
    for (const code of errorCodes) {
      mod.forceLanguage("zh");
      const zh = mod.Room.roomErrorMessage(code, "permissionRequired");
      assert.ok(zh.length > 0 && !zh.includes(`（${code}）`), `中文错误码 ${code} 落入兜底：${zh}`);
      mod.forceLanguage("en");
      const en = mod.Room.roomErrorMessage(code, "permissionRequired");
      assert.ok(en.length > 0 && !en.includes(`(${code})`), `英文错误码 ${code} 落入兜底：${en}`);
      assert.equal(mod.hasCJK(en), false, `英文错误码 ${code} 泄漏中文：${en}`);
    }
    for (const reason of abortReasons) {
      mod.forceLanguage("zh");
      const zh = mod.Room.roomAbortReasonMessage(reason, "globalStopUnavailable", "permissionRequired");
      assert.ok(zh.length > 0, `中文中止原因 ${reason} 为空`);
      mod.forceLanguage("en");
      const en = mod.Room.roomAbortReasonMessage(reason, "globalStopUnavailable", "permissionRequired");
      assert.equal(mod.hasCJK(en), false, `英文中止原因 ${reason} 泄漏中文：${en}`);
    }
  });

  await t.test("3. 入口页：建房、搜房命中/空结果、被踢/关房回显横幅且绝不向操作员直出 detail", async () => {
    const endedStatus = makeStatus({
      room: makeRoom({
        discovery: {
          running: true,
          hits: [{ roomCode: "004218", hostName: "Host-A", address: "192.168.1.10", port: 19795 }],
        },
        lastError: { operation: "join", code: "roomNotFound", detail: "SECRET_DIAGNOSTIC_DETAIL_DO_NOT_SHOW" },
        events: [
          { seq: 1, kind: "roomEnded", value: "reservationLost" },
          { seq: 2, kind: "discovery", value: "hit", detail: "RAW_INTERNAL_DETAIL" },
        ],
      }),
    });
    const out = render(mod.PracticeRoomPage, { status: endedStatus, derived: mod.derive(endedStatus), onNavigate: () => {} }, "zh");
    assert.ok(out.byTestId.has("room-entry-view"));
    assert.ok(out.byTestId.has("room-ended-banner"), "被踢退回入口应显示明确提示横幅");
    assert.match(out.html, /已被房主移出房间/);
    assert.ok(out.byTestId.has("room-discovering-badge"), "搜索进行中应显示查房中标记");
    assert.ok(out.byTestId.has("room-discovery-hits"));
    assert.ok(!out.html.includes("SECRET_DIAGNOSTIC_DETAIL_DO_NOT_SHOW"), "绝不能把 lastError.detail 直接渲染给操作员");
    assert.ok(!out.html.includes("RAW_INTERNAL_DETAIL"), "绝不能把 event.detail 直接渲染给操作员");

    // 点击发现命中项的「加入此房间」应发出 room_join 且保留前导零
    setInvokeHandler(() => Promise.resolve({ ok: true, room: makeRoom() }));
    await out.byTestId.get("room-join-hit-0").props.onClick();
    assert.equal(out.calls.length, 1);
    assert.equal(out.calls[0].command, "room_join");
    assert.equal(out.calls[0].args.roomCode, "004218");
    assert.equal(out.calls[0].args.hostIp, undefined, "单条命中应走后端发现结果，不冗余覆盖 hostIp");

    // 点击停止搜索发出 room_discovery_cancel
    out.calls.length = 0;
    await out.byTestId.get("room-discover-cancel-btn").props.onClick();
    assert.equal(out.calls[0].command, "room_discovery_cancel");
  });

  await t.test("4. 大厅安全门：Ready 严格读 local.isReady 与 ready.canReady/refusal；readyWithdrawn 提示且绝不自动重发", async () => {
    // 场景 A：ready.canReady=false（globalStopUnavailable）→ Ready 按钮禁用 + 显示原因与权限页入口
    const blockedStatus = makeStatus({
      globalStopReady: false,
      globalStopState: "permissionRequired",
      canEnable: false,
      enableRefusal: "globalStopUnavailable",
      room: makeRoom({
        role: "member",
        stage: "inRoom",
        roomCode: "004218",
        link: "connected",
        memberID: 2,
        local: { name: "Team 254", station: 3, isHost: false, isReady: false, editGrants: [], isConnected: true },
        snapshot: {
          roomCode: "004218",
          schedule: { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 },
          state: { kind: "lobby" },
          members: [
            { id: 1, name: "Host", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
            { id: 2, name: "Team 254", station: 3, isHost: false, isReady: false, editGrants: [], isConnected: true },
          ],
        },
        ready: { consent: false, canReady: false, refusal: "globalStopUnavailable" },
        events: [{ seq: 5, kind: "readyWithdrawn", value: "rejected" }],
      }),
    });

    let navigated = null;
    const outA = render(
      mod.PracticeRoomPage,
      { status: blockedStatus, derived: mod.derive(blockedStatus), onNavigate: (p) => { navigated = p; } },
      "zh",
    );
    assert.equal(outA.byTestId.get("room-ready-btn").props.disabled, true, "安全门未过时 Ready 按钮必须禁用");
    assert.ok(outA.byTestId.has("room-ready-refusal"), "必须展示后端 ready.refusal 原因");
    assert.ok(outA.byTestId.has("room-open-permissions"), "globalStopUnavailable 应提供权限页跳转按钮");
    outA.byTestId.get("room-open-permissions").props.onClick();
    assert.equal(navigated, "permissions");
    assert.ok(outA.byTestId.has("room-ready-withdrawn-banner"), "收到 readyWithdrawn 必须提示操作员重新准备");
    assert.equal(outA.calls.length, 0, "收到 readyWithdrawn 绝不能自动重发 room_set_ready");

    // 场景 B：ready.consent=true 但 local.isReady=false → 不得画「已准备」，显示等待房主确认且可取消
    const pendingStatus = makeStatus({
      room: {
        ...blockedStatus.room,
        ready: { consent: true, canReady: true },
        events: [],
      },
    });
    const outB = render(mod.PracticeRoomPage, { status: pendingStatus, derived: mod.derive(pendingStatus), onNavigate: () => {} }, "zh");
    assert.ok(outB.byTestId.has("room-ready-pending-badge"), "同意已发但房主未确认时应显示等待确认标记");
    assert.match(outB.html, /未准备/, "local.isReady 为假时本机状态徽章必须是未准备，不能用 ready.consent 画对勾");
    assert.equal(outB.byTestId.get("room-ready-btn").props.disabled, false, "取消准备随时允许");
    await outB.byTestId.get("room-ready-btn").props.onClick();
    assert.equal(outB.calls[0].command, "room_set_ready");
    assert.equal(outB.calls[0].args.ready, false);
  });

  await t.test("5. 房主大厅管理：站位分配、踢人（不含房主自身）、授权勾选、时间表与开赛门禁", async () => {
    const hostLobby = makeStatus({
      room: makeRoom({
        role: "host",
        stage: "hosting",
        roomCode: "009988",
        port: 19795,
        link: "connected",
        binding: { kind: "interface", name: "en0", address: "192.168.1.5" },
        local: { name: "Host", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true },
        snapshot: {
          roomCode: "009988",
          schedule: { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 },
          state: { kind: "lobby" },
          members: [
            { id: 1, name: "Host", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true },
            { id: 2, name: "BlueBot", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
            { id: 3, name: "OfflineBot", station: 1, isHost: false, isReady: false, editGrants: [], isConnected: false },
          ],
        },
        ready: { consent: false, canReady: true },
        start: { canStart: false, refusal: "hostNotReady", canAbort: false, canReturnToLobby: false },
        edit: { auto: true, transition: true, teleop: true },
      }),
    });

    const out = render(mod.PracticeRoomPage, { status: hostLobby, derived: mod.derive(hostLobby), onNavigate: () => {} }, "zh");
    assert.equal(out.byTestId.get("room-start-btn").props.disabled, true, "房主未 Ready 时开始按钮禁用");
    assert.ok(out.byTestId.has("room-start-refusal"));
    assert.ok(!out.byTestId.has("kick-member-1"), "绝不能为房主自己渲染踢人按钮");
    assert.ok(out.byTestId.has("kick-member-2"), "房主可对非房主成员发起移出");
    assert.ok(out.byTestId.has("member-offline-3"), "失联成员必须显示离线保席标记");

    // 分配站位
    await out.byTestId.get("station-select-2").props.onChange({ target: { value: "4" } });
    assert.equal(out.calls[0].command, "room_assign_station");
    assert.deepEqual(out.calls[0].args, { memberId: 2, station: 4 });

    // 勾选授权
    out.calls.length = 0;
    await out.byTestId.get("grant-2-auto").props.onChange({ target: { checked: true } });
    assert.equal(out.calls[0].command, "room_set_edit_grant");
    assert.deepEqual(out.calls[0].args, { memberId: 2, phase: 0, allowed: true });

    // 修改时间表
    out.calls.length = 0;
    await out.byTestId.get("duration-inc-auto").props.onClick();
    assert.equal(out.calls[0].command, "room_set_duration");
    assert.deepEqual(out.calls[0].args, { phase: 0, seconds: 16 });
  });

  await t.test("6. 成员按 room.edit 控制时间表只读/可编辑，且不渲染房主管理面板", () => {
    const memberLobby = makeStatus({
      room: makeRoom({
        role: "member",
        stage: "inRoom",
        roomCode: "009988",
        link: "connected",
        memberID: 2,
        local: { name: "BlueBot", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
        snapshot: {
          roomCode: "009988",
          schedule: { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 },
          state: { kind: "lobby" },
          members: [
            { id: 1, name: "Host", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
            { id: 2, name: "BlueBot", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
          ],
        },
        ready: { consent: true, canReady: true },
        edit: { auto: false, transition: false, teleop: true },
      }),
    });
    const out = render(mod.PracticeRoomPage, { status: memberLobby, derived: mod.derive(memberLobby), onNavigate: () => {} }, "zh");
    assert.ok(!out.byTestId.has("room-grants-table"), "成员不显示房主授权面板");
    assert.ok(!out.byTestId.has("kick-member-1") && !out.byTestId.has("kick-member-2"), "成员不显示踢人按钮");
    assert.ok(out.byTestId.has("duration-readonly-auto"), "未授权阶段显示只读");
    assert.ok(out.byTestId.has("duration-readonly-transition"), "未授权阶段显示只读");
    assert.ok(out.byTestId.has("duration-input-teleop"), "已授权阶段允许修改");
    assert.ok(out.byTestId.has("room-waiting-host-start"), "已准备成员显示等待房主开始");
  });

  await t.test("7. 比赛态：武装倒数、运行阶段倒计时、startRefused/teleopRefused 横幅、房主即时中止与结束回大厅", async () => {
    const participants = [
      { id: 1, name: "Host", station: 0 },
      { id: 2, name: "BlueBot", station: 3 },
    ];
    const members = [
      { id: 1, name: "Host", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
      { id: 2, name: "BlueBot", station: 3, isHost: false, isReady: true, editGrants: [], isConnected: true },
    ];
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };

    // Armed 倒数直接读 room.run.startIn
    const armedStatus = makeStatus({
      configLocked: true,
      canEnable: false,
      enableRefusal: "roomMatchActive",
      room: makeRoom({
        role: "host",
        stage: "hosting",
        roomCode: "004218",
        link: "connected",
        local: members[0],
        snapshot: { roomCode: "004218", schedule, state: { kind: "armed", matchID: 3, participants }, members },
        run: { state: "armed", matchID: 3, phase: "auto", startIn: 4.2 },
        start: { canStart: false, refusal: "notInLobby", canAbort: true, canReturnToLobby: false },
        controlsLocked: true,
      }),
    });
    const outArmed = render(mod.PracticeRoomPage, { status: armedStatus, derived: mod.derive(armedStatus), onNavigate: () => {} }, "zh");
    assert.match(outArmed.html, /4\.2 s/);
    // 房主点中止立即发出 room_abort_match（无二次确认阻塞安全停机）
    await outArmed.byTestId.get("room-abort-btn").props.onClick();
    assert.equal(outArmed.calls[0].command, "room_abort_match");

    // Running 直接读 phase / phaseRemaining / remaining
    const runningStatus = makeStatus({
      enabled: true,
      configLocked: true,
      room: {
        ...armedStatus.room,
        snapshot: { roomCode: "004218", schedule, state: { kind: "running", matchID: 3, participants }, members },
        run: { state: "running", matchID: 3, phase: "teleop", phaseRemaining: 84.6, remaining: 84.6 },
      },
    });
    const outRun = render(mod.PracticeRoomPage, { status: runningStatus, derived: mod.derive(runningStatus), onNavigate: () => {} }, "zh");
    assert.match(outRun.html, /遥控阶段/);
    assert.match(outRun.html, /84\.6 s/);
    assert.match(outRun.html, /1:25/);

    // Aborted (teleopRefused + globalStopUnavailable) 同时展示「本局已作废」与 run.refusal
    const abortedStatus = makeStatus({
      globalStopReady: false,
      globalStopState: "permissionRequired",
      configLocked: true,
      room: {
        ...runningStatus.room,
        role: "member",
        stage: "inRoom",
        memberID: 2,
        local: members[1],
        start: undefined,
        run: { state: "aborted", matchID: 3, reason: "teleopRefused", refusal: "globalStopUnavailable" },
      },
    });
    const outAbort = render(mod.PracticeRoomPage, { status: abortedStatus, derived: mod.derive(abortedStatus), onNavigate: () => {} }, "zh");
    assert.ok(outAbort.byTestId.has("room-abort-banner"));
    assert.match(outAbort.html, /本局已作废/);
    assert.match(outAbort.html, /输入监控/);

    // Finished 房主点返回大厅发出 room_return_to_lobby
    const finishedStatus = makeStatus({
      room: {
        ...armedStatus.room,
        snapshot: { roomCode: "004218", schedule, state: { kind: "finished", matchID: 3, endReason: "abortedByHost", participants }, members },
        run: { state: "finished", matchID: 3 },
        start: { canStart: false, refusal: "notInLobby", canAbort: false, canReturnToLobby: true },
        controlsLocked: false,
      },
    });
    const outFin = render(mod.PracticeRoomPage, { status: finishedStatus, derived: mod.derive(finishedStatus), onNavigate: () => {} }, "zh");
    assert.match(outFin.html, /房主已中止本轮比赛/);
    await outFin.byTestId.get("room-return-lobby-btn").props.onClick();
    assert.equal(outFin.calls[0].command, "room_return_to_lobby");
  });

  await t.test("8. 跨页联动：room.controlsLocked=true 与 roomReady/roomMatchActive 禁用并给出原因，失能/急停始终畅通", () => {
    const lockedStatus = makeStatus({
      canEnable: false,
      enableRefusal: "roomMatchActive",
      canStartPractice: false,
      practiceRefusal: "roomMatchActive",
      configLocked: true,
      room: makeRoom({
        role: "member",
        stage: "inRoom",
        roomCode: "004218",
        link: "connected",
        run: { state: "running", matchID: 1, phase: "auto", phaseRemaining: 12, remaining: 150 },
        controlsLocked: true,
      }),
    });
    const derived = mod.derive(lockedStatus);
    assert.equal(derived.roomControlsLocked, true);
    assert.equal(derived.configLocked, true);

    const op = render(mod.OperationPage, { status: lockedStatus, derived, onNavigate: () => {} }, "zh");
    assert.ok(op.byTestId.has("operation-room-lock"), "驾驶页必须展示联机锁定横幅");
    assert.equal(op.byTestId.get("mode-0").props.disabled, true);
    assert.equal(op.byTestId.get("restart-code").props.disabled, true);
    assert.equal(op.byTestId.get("start-practice").props.disabled, true);

    const setup = render(mod.SetupPage, { status: lockedStatus, derived, onNavigate: () => {} }, "zh");
    assert.ok(setup.byTestId.has("setup-room-lock"), "连接页必须展示联机锁定原因");
    assert.equal(setup.byTestId.get("setup-target").props.disabled, true);

    const safety = render(mod.SafetyBar, { status: lockedStatus, derived, onNavigate: () => {} }, "zh");
    assert.equal(safety.byTestId.get("enable").props.disabled, true);
    assert.ok(!safety.byTestId.get("disable").props.disabled, "联机锁定期间失能按钮必须始终可用");
    assert.ok(!safety.byTestId.get("estop").props.disabled, "联机锁定期间急停按钮必须始终可用");
    assert.ok(safety.byTestId.has("open-room"), "roomMatchActive 应在底栏提供前往联机页按钮");

    const sidebar = render(mod.Sidebar, { current: "operation", onSelect: () => {}, team: 1234, room: lockedStatus.room }, "zh");
    assert.ok(sidebar.byTestId.has("nav-room"));
    assert.match(sidebar.html, /nav-dot live/);
  });

  await t.test("9. 双语全覆盖：英文模式下所有联机与跨页锁定视图零中文字符泄漏", () => {
    const members = [
      { id: 1, name: "Team 1234", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
      { id: 2, name: "Team 254", station: 3, isHost: false, isReady: false, editGrants: ["teleop"], isConnected: false },
    ];
    const participants = [
      { id: 1, name: "Team 1234", station: 0 },
      { id: 2, name: "Team 254", station: 3 },
    ];
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };

    const scenarios = [
      ["entry", makeStatus({ room: makeRoom({ events: [{ seq: 1, kind: "roomEnded", value: "closedByHost" }], discovery: { running: false, hits: [] } }) })],
      ["connecting", makeStatus({ room: makeRoom({ role: "member", stage: "joining", roomCode: "001234", hostAddress: "192.168.1.9", link: "connecting" }) })],
      ["hostLobby", makeStatus({
        room: makeRoom({
          role: "host", stage: "hosting", roomCode: "001234", link: "connected",
          local: members[0],
          snapshot: { roomCode: "001234", schedule, state: { kind: "lobby" }, members },
          ready: { consent: true, canReady: true },
          start: { canStart: false, refusal: "hostNotReady", canAbort: false, canReturnToLobby: false },
          edit: { auto: true, transition: true, teleop: true },
          events: [{ seq: 2, kind: "readyWithdrawn", value: "notListed" }],
        }),
      })],
      ["armed", makeStatus({
        configLocked: true, canEnable: false, enableRefusal: "roomMatchActive", canStartPractice: false, practiceRefusal: "roomMatchActive",
        room: makeRoom({
          role: "host", stage: "hosting", roomCode: "001234", link: "connected",
          local: members[0],
          snapshot: { roomCode: "001234", schedule, state: { kind: "armed", matchID: 1, participants }, members },
          run: { state: "armed", matchID: 1, phase: "auto", startIn: 2.5 },
          start: { canStart: false, refusal: "notInLobby", canAbort: true, canReturnToLobby: false },
          controlsLocked: true,
        }),
      })],
      ["running", makeStatus({
        enabled: true, configLocked: true,
        room: makeRoom({
          role: "host", stage: "hosting", roomCode: "001234", link: "connected",
          local: members[0],
          snapshot: { roomCode: "001234", schedule, state: { kind: "running", matchID: 1, participants }, members },
          run: { state: "running", matchID: 1, phase: "transition", phaseRemaining: 2.1, remaining: 137.1 },
          start: { canStart: false, refusal: "notInLobby", canAbort: true, canReturnToLobby: false },
          controlsLocked: true,
        }),
      })],
      ["aborted", makeStatus({
        configLocked: true, globalStopReady: false, globalStopState: "notSupported",
        room: makeRoom({
          role: "member", stage: "inRoom", memberID: 2, roomCode: "001234", link: "connected",
          local: members[1],
          snapshot: { roomCode: "001234", schedule, state: { kind: "running", matchID: 1, participants }, members },
          run: { state: "aborted", matchID: 1, reason: "startRefused", refusal: "globalStopUnavailable" },
          controlsLocked: true,
        }),
      })],
      ["finished", makeStatus({
        room: makeRoom({
          role: "host", stage: "hosting", roomCode: "001234", link: "connected",
          local: { ...members[0], isReady: false },
          snapshot: { roomCode: "001234", schedule, state: { kind: "finished", matchID: 1, endReason: "completed", participants }, members },
          run: { state: "finished", matchID: 1 },
          start: { canStart: false, refusal: "notInLobby", canAbort: false, canReturnToLobby: true },
        }),
      })],
      ["hostLost", makeStatus({
        room: makeRoom({
          role: "member", stage: "hostLost", memberID: 2, roomCode: "001234", link: "waiting",
          local: { ...members[1], isReady: true },
          snapshot: {
            roomCode: "001234", schedule, state: { kind: "lobby" },
            members: [members[0], { ...members[1], isReady: true }],
          },
          ready: { consent: false, canReady: false, refusal: "hostLost" },
        }),
      })],
      ["rejoining", makeStatus({
        room: makeRoom({
          role: "member", stage: "rejoining", memberID: 2, roomCode: "001234", link: "connecting",
          local: { ...members[1], isReady: true },
          snapshot: {
            roomCode: "001234", schedule, state: { kind: "lobby" },
            members: [members[0], { ...members[1], isReady: true }],
          },
          ready: { consent: false, canReady: false, refusal: "hostLost" },
        }),
      })],
    ];

    for (const [label, status] of scenarios) {
      mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
      const derived = mod.derive(status);
      const out = render(mod.PracticeRoomPage, { status, derived, onNavigate: () => {} }, "en");
      assert.equal(mod.hasCJK(out.html), false, `英文模式 PracticeRoomPage (${label}) 泄漏中文：${out.html.match(/[\u2e80-\u9fff]+/g)}`);
    }

    // 跨页锁定场景英文零泄漏
    const locked = scenarios.find(([l]) => l === "armed")[1];
    const derived = mod.derive(locked);
    for (const [label, Component] of [
      ["OperationPage", mod.OperationPage],
      ["SetupPage", mod.SetupPage],
      ["SafetyBar", mod.SafetyBar],
    ]) {
      const out = render(Component, { status: locked, derived, onNavigate: () => {} }, "en");
      assert.equal(mod.hasCJK(out.html), false, `英文模式 ${label} 联机锁定视图泄漏中文`);
    }
  });

  await t.test("10. 缺陷回归（#218）：hostLost / rejoining / 停机收回窗口期保留旧快照时绝不把过期 local.isReady 误判为已准备", () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const staleMembers = [
      { id: 1, name: "Host", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
      { id: 2, name: "Team 254", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
    ];

    // A. hostLost 保留旧快照（local.isReady 仍为 true，但 ready.consent=false, ready.canReady=false, refusal=hostLost）
    const hostLostStale = makeStatus({
      room: makeRoom({
        role: "member",
        stage: "hostLost",
        roomCode: "004218",
        link: "waiting",
        memberID: 2,
        local: { name: "Team 254", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members: staleMembers },
        ready: { consent: false, canReady: false, refusal: "hostLost" },
        edit: { auto: false, transition: false, teleop: true },
      }),
    });
    const outHostLost = render(mod.PracticeRoomPage, { status: hostLostStale, derived: mod.derive(hostLostStale), onNavigate: () => {} }, "zh");
    assert.ok(outHostLost.byTestId.has("room-host-lost-banner"), "hostLost 应显示房主失联横幅");
    assert.match(outHostLost.html, /data-testid="room-local-ready-badge"[^>]*>.*?未准备/, "hostLost 过期快照下本机准备徽章必须为「未准备」");
    assert.match(outHostLost.html, /data-testid="member-ready-2"[^>]*>.*?未准备/, "hostLost 过期快照下成员行本机状态必须为「未准备」");
    assert.ok(!outHostLost.byTestId.has("room-waiting-host-start"), "hostLost 不得显示「等待房主发起同步开赛」");
    assert.ok(outHostLost.byTestId.has("room-ready-refusal"), "hostLost 必须展示 ready.refusal 原因");
    assert.equal(outHostLost.byTestId.get("room-ready-btn").props.disabled, true, "hostLost 下准备按钮必须禁用");
    assert.ok(!outHostLost.byTestId.has("duration-input-teleop"), "hostLost 下不得允许修改时长");
    assert.equal(outHostLost.byTestId.get("room-host-lost-leave").props.disabled, false, "hostLost 下离开房间必须可用");

    // B. inRoom 停机收回窗口期（local.isReady 仍是旧 true，ready.consent=false + refusal=estopLatched）
    const withdrawWindow = makeStatus({
      estopLatched: true,
      canEnable: false,
      enableRefusal: "estopLatched",
      room: makeRoom({
        role: "member",
        stage: "inRoom",
        roomCode: "004218",
        link: "connected",
        memberID: 2,
        local: { name: "Team 254", station: 3, isHost: false, isReady: true, editGrants: [], isConnected: true },
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members: staleMembers },
        ready: { consent: false, canReady: false, refusal: "estopLatched" },
      }),
    });
    const outWithdraw = render(mod.PracticeRoomPage, { status: withdrawWindow, derived: mod.derive(withdrawWindow), onNavigate: () => {} }, "zh");
    assert.match(outWithdraw.html, /data-testid="room-local-ready-badge"[^>]*>.*?未准备/, "停机收回窗口期内本机准备徽章必须立即回落为「未准备」");
    assert.match(outWithdraw.html, /data-testid="member-ready-2"[^>]*>.*?未准备/, "停机收回窗口期内成员行本机状态不得继续显示已准备");
    assert.ok(!outWithdraw.byTestId.has("room-waiting-host-start"), "停机收回窗口期内不得显示等待开赛");
    assert.ok(outWithdraw.byTestId.has("room-ready-refusal"), "停机收回窗口期必须显示 estopLatched 拒绝原因");
    assert.equal(outWithdraw.byTestId.get("room-ready-btn").props.disabled, true, "停机收回窗口期准备按钮必须禁用");

    // C. rejoining 带旧快照：显示明确重连横幅、重连状态徽章、禁用修改并保持离开畅通
    const rejoiningStale = makeStatus({
      room: makeRoom({
        role: "member",
        stage: "rejoining",
        roomCode: "004218",
        link: "connecting",
        memberID: 2,
        local: { name: "Team 254", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members: staleMembers },
        ready: { consent: false, canReady: false, refusal: "hostLost" },
        edit: { auto: false, transition: false, teleop: true },
      }),
    });
    const outRejoinZh = render(mod.PracticeRoomPage, { status: rejoiningStale, derived: mod.derive(rejoiningStale), onNavigate: () => {} }, "zh");
    assert.ok(outRejoinZh.byTestId.has("room-rejoining-banner"), "rejoining 带旧快照必须渲染重连提示横幅");
    assert.equal(outRejoinZh.byTestId.get("room-rejoining-leave").props.disabled, false, "rejoining 横幅的离开房间按钮必须可用");
    assert.match(outRejoinZh.html, /data-testid="room-link-badge"[^>]*>.*?重连中/, "rejoining 顶部链路徽章应显示「重连中」");
    assert.match(outRejoinZh.html, /data-testid="room-local-ready-badge"[^>]*>.*?未准备/, "rejoining 过期快照下本机准备徽章必须为「未准备」");
    assert.ok(outRejoinZh.byTestId.has("room-ready-refusal"), "rejoining 必须展示 ready.refusal 原因");
    assert.equal(outRejoinZh.byTestId.get("room-ready-btn").props.disabled, true, "rejoining 下准备按钮必须禁用");
    assert.ok(!outRejoinZh.byTestId.has("duration-input-teleop"), "rejoining 下不得允许编辑时长");

    const outRejoinEn = render(mod.PracticeRoomPage, { status: rejoiningStale, derived: mod.derive(rejoiningStale), onNavigate: () => {} }, "en");
    assert.match(outRejoinEn.html, /data-testid="room-link-badge"[^>]*>.*?Reconnecting/);
    assert.equal(mod.hasCJK(outRejoinEn.html), false, "rejoining 英文模式不得泄漏中文");
  });

  await t.test("11. 缺陷回归（#219 横幅生命周期）：入口页不渲染作废横幅；报错一次点掉且切页重挂不复活，新错仍会重新浮出", async () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    setInvokeHandler(() => Promise.resolve({ ok: true, interfaces: [] }));

    // A. 入口页（role === "none"）即便带有旧 run.state === "aborted" 也不得渲染 room-abort-banner
    const entryWithStaleAbort = makeStatus({
      room: makeRoom({
        role: "none",
        stage: "idle",
        run: { state: "aborted", matchID: 2, reason: "roomClosed" },
        events: [{ seq: 3, kind: "roomEnded", value: "closedByHost" }],
      }),
    });
    const outEntryAbort = render(mod.PracticeRoomPage, { status: entryWithStaleAbort, derived: mod.derive(entryWithStaleAbort), onNavigate: () => {} }, "zh");
    assert.ok(outEntryAbort.byTestId.has("room-ended-banner"), "入口页应保留 roomEnded 提示");
    assert.ok(!outEntryAbort.byTestId.has("room-abort-banner"), "入口页绝不能再叠加渲染旧局次的 room-abort-banner");

    // B. joinFailed + lastError：点一次「知道了」同时消掉两个来源，切页卸载重挂后不复活，新 seq 同错重新浮出
    const joinFailStatus1 = makeStatus({
      room: makeRoom({
        role: "none",
        stage: "idle",
        lastError: { operation: "join", code: "roomNotFound" },
        events: [{ seq: 10, kind: "joinFailed", value: "roomNotFound" }],
      }),
    });
    const m1 = mount(mod.PracticeRoomPage, { status: joinFailStatus1, derived: mod.derive(joinFailStatus1), onNavigate: () => {} }, "zh");
    await m1.flush();
    assert.ok(m1.current().byTestId.has("room-join-failed-banner"), "首次入房失败应显示 joinFailed 横幅");
    const dismissJoinBtn = m1.current().byTestId.get("room-join-failed-dismiss");
    assert.ok(dismissJoinBtn, "joinFailed 横幅应有可定位的关闭按钮");
    dismissJoinBtn.props.onClick();
    await m1.flush();
    assert.ok(!m1.current().byTestId.has("room-join-failed-banner"), "点击一次后 joinFailed 横幅应消失");
    assert.ok(!m1.current().byTestId.has("room-error-banner"), "点击一次后不得回退弹出同一 lastError 的二次横幅");
    m1.unmount();

    // 切页后重新挂载：同一 seq 绝不复活
    const m2 = mount(mod.PracticeRoomPage, { status: joinFailStatus1, derived: mod.derive(joinFailStatus1), onNavigate: () => {} }, "zh");
    await m2.flush();
    assert.ok(!m2.current().byTestId.has("room-join-failed-banner"), "卸载重挂后已关闭的 joinFailed 不得复活");
    assert.ok(!m2.current().byTestId.has("room-error-banner"), "卸载重挂后已关闭的 lastError 不得复活");

    // 同一错误以新 seq 再次发生：必须重新浮出
    const joinFailStatus2 = makeStatus({
      room: makeRoom({
        role: "none",
        stage: "idle",
        lastError: { operation: "join", code: "roomNotFound" },
        events: [
          { seq: 10, kind: "joinFailed", value: "roomNotFound" },
          { seq: 15, kind: "joinFailed", value: "roomNotFound" },
        ],
      }),
    });
    m2.rerender({ status: joinFailStatus2, derived: mod.derive(joinFailStatus2), onNavigate: () => {} });
    assert.ok(m2.current().byTestId.has("room-join-failed-banner"), "新的同类型入房失败必须重新浮出");
    m2.unmount();

    // C. 同步命令失败（commandError + lastError）：一次点掉不二次弹出，新 seq 同错可重新浮出
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const hostMembers = [
      { id: 1, name: "Host", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true },
    ];
    const hostBase = (roomOverrides = {}) => makeStatus({
      room: makeRoom({
        role: "host", stage: "hosting", roomCode: "009988", link: "connected",
        local: hostMembers[0],
        snapshot: { roomCode: "009988", schedule, state: { kind: "lobby" }, members: hostMembers },
        ready: { consent: false, canReady: true },
        edit: { auto: true, transition: true, teleop: true },
        ...roomOverrides,
      }),
    });
    setInvokeHandler((cmd) => {
      if (cmd === "room_set_duration") return Promise.resolve({ ok: false, code: "notEditable" });
      return Promise.resolve({ ok: true, interfaces: [] });
    });
    const m3 = mount(mod.PracticeRoomPage, { status: hostBase(), derived: mod.derive(hostBase()), onNavigate: () => {} }, "zh");
    await m3.flush();
    await m3.current().byTestId.get("duration-inc-auto").props.onClick();
    const stWithLastErr1 = hostBase({
      lastError: { operation: "setDuration", code: "notEditable" },
      events: [{ seq: 20, kind: "rejected", value: "notEditable", detail: "setDuration" }],
    });
    m3.rerender({ status: stWithLastErr1, derived: mod.derive(stWithLastErr1), onNavigate: () => {} });
    assert.ok(m3.current().byTestId.has("room-error-banner"), "命令失败应展示错误横幅");
    m3.current().byTestId.get("room-error-dismiss").props.onClick();
    await m3.flush();
    assert.ok(!m3.current().byTestId.has("room-error-banner"), "一次点击「知道了」必须同时关闭 commandError 与匹配 lastError");
    m3.unmount();

    // 切页重挂同一错误不复活，即使旧事件滑出事件环也不复活，新 seq 同错（seq=25）重新浮出
    const m4 = mount(mod.PracticeRoomPage, { status: stWithLastErr1, derived: mod.derive(stWithLastErr1), onNavigate: () => {} }, "zh");
    await m4.flush();
    assert.ok(!m4.current().byTestId.has("room-error-banner"), "切页重挂后已关掉的 lastError 不得复活");
    const stEvictedRing = hostBase({
      lastError: { operation: "setDuration", code: "notEditable" },
      events: [{ seq: 24, kind: "stage", value: "hosting" }],
    });
    m4.rerender({ status: stEvictedRing, derived: mod.derive(stEvictedRing), onNavigate: () => {} });
    assert.ok(!m4.current().byTestId.has("room-error-banner"), "旧报错事件滑出事件环后也不得复活已关闭的 lastError");
    const stWithLastErr2 = hostBase({
      lastError: { operation: "setDuration", code: "notEditable" },
      events: [
        { seq: 20, kind: "rejected", value: "notEditable", detail: "setDuration" },
        { seq: 25, kind: "rejected", value: "notEditable", detail: "setDuration" },
      ],
    });
    m4.rerender({ status: stWithLastErr2, derived: mod.derive(stWithLastErr2), onNavigate: () => {} });
    assert.ok(m4.current().byTestId.has("room-error-banner"), "新 seq 的同类 lastError 必须重新浮出");
    m4.unmount();

    // D. readyWithdrawn 关闭后切页不复活
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    const stWithdrawn = hostBase({ events: [{ seq: 30, kind: "readyWithdrawn", value: "rejected" }] });
    const m5 = mount(mod.PracticeRoomPage, { status: stWithdrawn, derived: mod.derive(stWithdrawn), onNavigate: () => {} }, "zh");
    await m5.flush();
    assert.ok(m5.current().byTestId.has("room-ready-withdrawn-banner"));
    m5.current().byTestId.get("room-ready-withdrawn-dismiss").props.onClick();
    await m5.flush();
    assert.ok(!m5.current().byTestId.has("room-ready-withdrawn-banner"));
    m5.unmount();
    const m6 = mount(mod.PracticeRoomPage, { status: stWithdrawn, derived: mod.derive(stWithdrawn), onNavigate: () => {} }, "zh");
    await m6.flush();
    assert.ok(!m6.current().byTestId.has("room-ready-withdrawn-banner"), "切页重挂后已关掉的 readyWithdrawn 不得复活");
    m6.unmount();
  });

  await t.test("12. 缺陷回归（#219 状态清理）：跨房/切态/成员离场/撤权自动清理确认框、时长草稿与报错", async () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    setInvokeHandler(() => Promise.resolve({ ok: true, interfaces: [] }));
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const mHost = { id: 1, name: "Host", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true };
    const mBlue = { id: 2, name: "BlueBot", station: 3, isHost: false, isReady: false, editGrants: ["teleop"], isConnected: true };

    const hostStatus = (roomCode, members, stateKind = "lobby") => makeStatus({
      room: makeRoom({
        role: "host", stage: "hosting", roomCode, link: "connected",
        local: mHost,
        snapshot: { roomCode, schedule, state: { kind: stateKind }, members },
        ready: { consent: false, canReady: true },
        edit: { auto: true, transition: true, teleop: true },
      }),
    });

    // A. 踢人弹窗打开期间成员已离开 → 自动关闭确认框
    const m1 = mount(mod.PracticeRoomPage, { status: hostStatus("001111", [mHost, mBlue]), derived: mod.derive(hostStatus("001111", [mHost, mBlue])), onNavigate: () => {} }, "zh");
    await m1.flush();
    m1.current().byTestId.get("kick-member-2").props.onClick();
    assert.ok(m1.current().byTestId.has("room-confirm-kick"), "点击移出应弹出确认框");
    m1.rerender({ status: hostStatus("001111", [mHost]), derived: mod.derive(hostStatus("001111", [mHost])), onNavigate: () => {} });
    assert.ok(!m1.current().byTestId.has("room-confirm-kick"), "目标成员已离开房间时踢人确认框必须自动关闭");

    // B. 跨房（roomCode 变更）清理关闭弹窗与时长草稿
    m1.current().byTestId.get("room-close-btn").props.onClick();
    m1.current().byTestId.get("duration-input-auto").props.onChange({ target: { value: "88" } });
    assert.ok(m1.current().byTestId.has("room-confirm-close"));
    assert.equal(m1.current().byTestId.get("duration-input-auto").props.value, "88");
    const stRoom2 = hostStatus("002222", [mHost]);
    m1.rerender({ status: stRoom2, derived: mod.derive(stRoom2), onNavigate: () => {} });
    assert.ok(!m1.current().byTestId.has("room-confirm-close"), "跨房后不得遗留上一个房间的关闭确认框");
    assert.equal(m1.current().byTestId.get("duration-input-auto").props.value, "15", "跨房后时长草稿必须重置为新房权威值");

    // C. 状态切换（lobby -> armed -> lobby）清理时长草稿
    m1.current().byTestId.get("duration-input-auto").props.onChange({ target: { value: "77" } });
    assert.equal(m1.current().byTestId.get("duration-input-auto").props.value, "77");
    const stArmed = hostStatus("002222", [mHost], "armed");
    m1.rerender({ status: stArmed, derived: mod.derive(stArmed), onNavigate: () => {} });
    m1.rerender({ status: stRoom2, derived: mod.derive(stRoom2), onNavigate: () => {} });
    assert.equal(m1.current().byTestId.get("duration-input-auto").props.value, "15", "离开大厅再返回后不得遗留旧草稿");
    m1.unmount();

    // D. 成员某阶段编辑权被撤销后再恢复 → 旧草稿必须已清空
    const memberStatus = (canEditTeleop) => makeStatus({
      room: makeRoom({
        role: "member", stage: "inRoom", roomCode: "002222", link: "connected", memberID: 2,
        local: mBlue,
        snapshot: { roomCode: "002222", schedule, state: { kind: "lobby" }, members: [mHost, mBlue] },
        ready: { consent: false, canReady: true },
        edit: { auto: false, transition: false, teleop: canEditTeleop },
      }),
    });
    const m2 = mount(mod.PracticeRoomPage, { status: memberStatus(true), derived: mod.derive(memberStatus(true)), onNavigate: () => {} }, "zh");
    await m2.flush();
    m2.current().byTestId.get("duration-input-teleop").props.onChange({ target: { value: "99" } });
    assert.equal(m2.current().byTestId.get("duration-input-teleop").props.value, "99");
    m2.rerender({ status: memberStatus(false), derived: mod.derive(memberStatus(false)), onNavigate: () => {} });
    assert.ok(m2.current().byTestId.has("duration-readonly-teleop"));
    m2.rerender({ status: memberStatus(true), derived: mod.derive(memberStatus(true)), onNavigate: () => {} });
    assert.equal(m2.current().byTestId.get("duration-input-teleop").props.value, "135", "撤权后再次获权不得复活过期草稿");
    m2.unmount();
  });

  await t.test("13. 缺陷回归（#219 引用计数与逃生通道）：并发普通请求期间取消准备/离开/关房/中止/停止搜索绝不被禁用", async () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    const deferreds = {};
    const makeDeferred = (key) => new Promise((resolve) => { deferreds[key] = resolve; });

    setInvokeHandler((cmd) => {
      if (cmd === "room_assign_station") return makeDeferred("assign");
      if (cmd === "room_set_edit_grant") return makeDeferred("grant");
      return Promise.resolve({ ok: true, interfaces: [] });
    });

    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const members = [
      { id: 1, name: "Host", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
      { id: 2, name: "BlueBot", station: 3, isHost: false, isReady: true, editGrants: [], isConnected: true },
    ];
    const hostLobby = makeStatus({
      room: makeRoom({
        role: "host", stage: "hosting", roomCode: "004218", link: "connected",
        local: members[0],
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members },
        ready: { consent: true, canReady: true },
        start: { canStart: true, canAbort: false, canReturnToLobby: false },
        edit: { auto: true, transition: true, teleop: true },
      }),
    });

    const m = mount(mod.PracticeRoomPage, { status: hostLobby, derived: mod.derive(hostLobby), onNavigate: () => {} }, "zh");
    await m.flush();
    invokeCalls.length = 0;

    // 并发触发两个普通命令（station + grant），引用计数应为 2
    const p1 = m.current().byTestId.get("station-select-2").props.onChange({ target: { value: "4" } });
    const p2 = m.current().byTestId.get("grant-2-auto").props.onChange({ target: { checked: true } });
    assert.equal(m.current().byTestId.get("room-start-btn").props.disabled, true, "普通命令在途时普通开赛按钮禁用");
    assert.equal(m.current().byTestId.get("duration-inc-auto").props.disabled, true, "普通命令在途时时长步进禁用");

    // 关键安全/逃生通道：取消准备 & 关闭房间必须保持可点击！
    assert.equal(m.current().byTestId.get("room-ready-btn").props.disabled, false, "普通命令在途时「取消准备」绝不能被禁用");
    assert.equal(m.current().byTestId.get("room-close-btn").props.disabled, false, "普通命令在途时「关闭房间」绝不能被禁用");

    // 在途期间点击取消准备立即发出 room_set_ready(false)
    await m.current().byTestId.get("room-ready-btn").props.onClick();
    assert.ok(invokeCalls.some((c) => c.command === "room_set_ready" && c.args.ready === false), "在途期间必须能立即取消准备");

    // 第一个普通命令返回后，第二个仍在途 → 普通控件必须保持禁用（引用计数=1）
    deferreds.assign({ ok: true });
    await p1;
    await m.flush();
    assert.equal(m.current().byTestId.get("room-start-btn").props.disabled, true, "仅首个并发请求完成时不得提前解除 pending");

    // 切到比赛运行态但仍有普通命令在途：中止本局必须保持可用
    const hostRunning = makeStatus({
      room: {
        ...hostLobby.room,
        snapshot: { roomCode: "004218", schedule, state: { kind: "running", matchID: 1, participants: [{ id: 1, name: "Host", station: 0 }] }, members },
        run: { state: "running", matchID: 1, phase: "auto", phaseRemaining: 10, remaining: 148 },
        start: { canStart: false, refusal: "notInLobby", canAbort: true, canReturnToLobby: false },
      },
    });
    m.rerender({ status: hostRunning, derived: mod.derive(hostRunning), onNavigate: () => {} });
    assert.equal(m.current().byTestId.get("room-abort-btn").props.disabled, false, "普通命令在途时「中止本局」绝不能被禁用");

    // 第二个普通命令完成后才恢复空闲（引用计数=0）
    deferreds.grant({ ok: true });
    await p2;
    await m.flush();
    m.rerender({ status: hostLobby, derived: mod.derive(hostLobby), onNavigate: () => {} });
    assert.equal(m.current().byTestId.get("room-start-btn").props.disabled, false, "全部并发普通命令完成后恢复可用");
    m.unmount();
  });

  await t.test("14. 缺陷回归（#219 P3 细节）：懒读 localStorage、armed/running 过渡非空白、网卡报错不误报无网卡、0 命中切页不误报、复制码防占位与清定时器", async () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();

    // P3-1: localStorage.getItem 仅在首次挂载读取一次，50Hz 重渲染不得重复同步读盘
    let getItemCount = 0;
    const prevStorage = globalThis.localStorage;
    globalThis.localStorage = {
      getItem() { getItemCount += 1; return "Team 9999"; },
      setItem() {},
    };
    try {
      setInvokeHandler(() => Promise.resolve({ ok: true, interfaces: [] }));
      const st = makeStatus();
      const m = mount(mod.PracticeRoomPage, { status: st, derived: mod.derive(st), onNavigate: () => {} }, "zh");
      await m.flush();
      for (let i = 0; i < 5; i += 1) {
        m.rerender({ status: makeStatus({ heartbeatAgeMillis: 10 + i }), derived: mod.derive(st), onNavigate: () => {} });
      }
      assert.equal(getItemCount, 1, `localStorage.getItem 仅应在首次挂载读取一次，实际读取 ${getItemCount} 次`);
      m.unmount();
    } finally {
      globalThis.localStorage = prevStorage;
    }

    // P3-2: armed 下包含本地停机提示、armed+aborted 非空白、armed/running 短暂脱节非空白
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const members = [{ id: 1, name: "Host", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true }];
    const participants = [{ id: 1, name: "Host", station: 0 }];
    const makeMatch = (snapshotKind, run) => makeStatus({
      room: makeRoom({
        role: "host", stage: "hosting", roomCode: "004218", link: "connected",
        local: members[0],
        snapshot: { roomCode: "004218", schedule, state: { kind: snapshotKind, matchID: 1, participants }, members },
        run,
        start: { canStart: false, refusal: "notInLobby", canAbort: true, canReturnToLobby: false },
        controlsLocked: true,
      }),
    });

    const outArmedNormal = render(mod.PracticeRoomPage, { status: makeMatch("armed", { state: "armed", matchID: 1, startIn: 2.3 }), derived: mod.derive(makeStatus()), onNavigate: () => {} }, "zh");
    assert.ok(outArmedNormal.byTestId.has("room-armed-countdown"));
    assert.ok(outArmedNormal.byTestId.has("room-local-stop-hint"), "armed 阶段必须展示本机停机提示");

    const outArmedAborted = render(mod.PracticeRoomPage, { status: makeMatch("armed", { state: "aborted", matchID: 1, reason: "localDisable" }), derived: mod.derive(makeStatus()), onNavigate: () => {} }, "zh");
    assert.ok(outArmedAborted.byTestId.has("room-aborted-waiting-notice"), "armed + run.aborted 不得空白，应显示作废等待提示");
    assert.ok(outArmedAborted.byTestId.has("room-local-stop-hint"));

    const outRunWithArmed = render(mod.PracticeRoomPage, { status: makeMatch("running", { state: "armed", matchID: 1, startIn: 0.1 }), derived: mod.derive(makeStatus()), onNavigate: () => {} }, "zh");
    assert.ok(outRunWithArmed.byTestId.has("room-armed-countdown"), "running 快照叠加 run.armed 短暂脱节不得空白");

    const outRunWithFinished = render(mod.PracticeRoomPage, { status: makeMatch("running", { state: "finished", matchID: 1 }), derived: mod.derive(makeStatus()), onNavigate: () => {} }, "zh");
    assert.ok(outRunWithFinished.byTestId.has("room-state-syncing"), "running 快照叠加 run.finished 短暂脱节不得空白");

    const outArmedWithRunning = render(mod.PracticeRoomPage, { status: makeMatch("armed", { state: "running", matchID: 1, phase: "auto", phaseRemaining: 14.9, remaining: 152.9 }), derived: mod.derive(makeStatus()), onNavigate: () => {} }, "zh");
    assert.ok(outArmedWithRunning.byTestId.has("room-run-phase"), "armed 快照叠加 run.running 短暂脱节不得空白");

    // P3-3a: room_interfaces 返回 ok:false 不得误报「当前系统未枚举独立网卡」
    setInvokeHandler((cmd) => {
      if (cmd === "room_interfaces") return Promise.resolve({ ok: false, code: "coreUnavailable" });
      return Promise.resolve({ ok: true });
    });
    const mIfErr = mount(mod.PracticeRoomPage, { status: makeStatus(), derived: mod.derive(makeStatus()), onNavigate: () => {} }, "zh");
    await mIfErr.flush();
    assert.ok(mIfErr.current().byTestId.has("room-interfaces-error"), "网卡接口报错时应提示读取失败而非无网卡");
    assert.ok(!mIfErr.current().html.includes("当前系统未枚举独立网卡"), "网卡接口报错时绝不能误报「当前系统未枚举独立网卡」");
    mIfErr.unmount();

    // P3-3b: 0 命中搜房后切页重挂再输入新 6 位码，不得在未点击搜索前误报新码「未找到」
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    setInvokeHandler(() => Promise.resolve({ ok: true, interfaces: [] }));
    const stZeroHit = makeStatus({ room: makeRoom({ discovery: { running: false, hits: [] } }) });
    const mDisc1 = mount(mod.PracticeRoomPage, { status: stZeroHit, derived: mod.derive(stZeroHit), onNavigate: () => {} }, "zh");
    await mDisc1.flush();
    mDisc1.current().byTestId.get("room-code-input").props.onChange({ target: { value: "111111" } });
    await mDisc1.current().byTestId.get("room-discover-btn").props.onClick();
    await mDisc1.flush();
    assert.ok(mDisc1.current().byTestId.has("room-discovery-empty"), "搜索 111111 返回 0 命中应提示未找到");
    mDisc1.unmount();

    const mDisc2 = mount(mod.PracticeRoomPage, { status: stZeroHit, derived: mod.derive(stZeroHit), onNavigate: () => {} }, "zh");
    await mDisc2.flush();
    mDisc2.current().byTestId.get("room-code-input").props.onChange({ target: { value: "222222" } });
    assert.ok(!mDisc2.current().byTestId.has("room-discovery-empty"), "切页重挂后输入新房间码 222222 未点击搜索前不得误报未找到");
    mDisc2.unmount();

    // P3-4: 占位码 ------ 禁用复制且不写剪贴板；连点与卸载清理定时器
    const copiedTexts = [];
    const clearedTimers = [];
    let nextTimerId = 100;
    const prevNav = globalThis.navigator;
    const prevSetTimeout = globalThis.window.setTimeout;
    const prevClearTimeout = globalThis.window.clearTimeout;
    Object.defineProperty(globalThis, "navigator", {
      configurable: true,
      value: { clipboard: { writeText: (txt) => { copiedTexts.push(txt); return Promise.resolve(); } } },
    });
    globalThis.window.setTimeout = () => ++nextTimerId;
    globalThis.window.clearTimeout = (id) => { clearedTimers.push(id); };
    try {
      const waitSnapStatus = makeStatus({
        room: makeRoom({ role: "host", stage: "hosting", link: "connected", snapshot: undefined, roomCode: undefined }),
      });
      const outNoCode = render(mod.PracticeRoomPage, { status: waitSnapStatus, derived: mod.derive(waitSnapStatus), onNavigate: () => {} }, "zh");
      assert.equal(outNoCode.byTestId.get("room-copy-code").props.disabled, true, "无有效 6 位房间码时复制按钮必须禁用");
      outNoCode.byTestId.get("room-copy-code").props.onClick();
      assert.equal(copiedTexts.length, 0, "无效占位码 ------ 不得写入剪贴板");

      const validRoomStatus = makeStatus({
        room: makeRoom({
          role: "host", stage: "hosting", roomCode: "004218", link: "connected",
          local: members[0],
          snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members },
          ready: { consent: false, canReady: true },
        }),
      });
      const mCopy = mount(mod.PracticeRoomPage, { status: validRoomStatus, derived: mod.derive(validRoomStatus), onNavigate: () => {} }, "zh");
      await mCopy.flush();
      mCopy.current().byTestId.get("room-copy-code").props.onClick();
      await mCopy.flush();
      const firstId = nextTimerId;
      mCopy.current().byTestId.get("room-copy-code").props.onClick();
      await mCopy.flush();
      const secondId = nextTimerId;
      assert.ok(clearedTimers.includes(firstId), "重复点击复制房间码必须先清理前一个定时器");
      mCopy.unmount();
      assert.ok(clearedTimers.includes(secondId), "组件卸载必须清理尚未到期的复制提示定时器");
    } finally {
      Object.defineProperty(globalThis, "navigator", { configurable: true, value: prevNav });
      globalThis.window.setTimeout = prevSetTimeout;
      globalThis.window.clearTimeout = prevClearTimeout;
    }
  });

  await t.test("15. 缺陷回归（#220 授权表头双语短标签）：英文模式渲染 Auto / Trans. / Teleop 而非冲突长词", () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const members = [
      { id: 1, name: "Team 1234", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
      { id: 2, name: "Team 254", station: 3, isHost: false, isReady: false, editGrants: ["teleop"], isConnected: true },
    ];
    const hostLobby = makeStatus({
      room: makeRoom({
        role: "host", stage: "hosting", roomCode: "004218", link: "connected",
        local: members[0],
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members },
        ready: { consent: true, canReady: true },
        start: { canStart: true, canAbort: false, canReturnToLobby: false },
        edit: { auto: true, transition: true, teleop: true },
      }),
    });

    const outEn = render(mod.PracticeRoomPage, { status: hostLobby, derived: mod.derive(hostLobby), onNavigate: () => {} }, "en");
    assert.match(outEn.html, /data-testid="room-grant-header-auto"[^>]*>Auto</, "英文授权表头自动列应为短标签 Auto");
    assert.match(outEn.html, /data-testid="room-grant-header-transition"[^>]*>Trans\.</, "英文授权表头过渡列应为短标签 Trans.");
    assert.match(outEn.html, /data-testid="room-grant-header-teleop"[^>]*>Teleop</, "英文授权表头遥控列应为短标签 Teleop");
    assert.equal(mod.hasCJK(outEn.html), false);

    const outZh = render(mod.PracticeRoomPage, { status: hostLobby, derived: mod.derive(hostLobby), onNavigate: () => {} }, "zh");
    assert.match(outZh.html, /data-testid="room-grant-header-auto"[^>]*>自动</);
    assert.match(outZh.html, /data-testid="room-grant-header-transition"[^>]*>过渡</);
    assert.match(outZh.html, /data-testid="room-grant-header-teleop"[^>]*>遥控</);
  });

  await t.test("16. 真实数据边界（buildLiveRoomTopology）：房间在线不误显示为机器人已连接，不伪造远端系统与蓝牙链路", () => {
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const members = [
      { id: 1, name: "Host", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true },
      { id: 2, name: "Remote-Online", station: 3, isHost: false, isReady: true, editGrants: [], isConnected: true },
      { id: 3, name: "Remote-Offline", station: 1, isHost: false, isReady: false, editGrants: [], isConnected: false },
    ];
    // 本机在房间在线但机器人未连接（commState = "idle"）
    const stDisconnectedRobot = makeStatus({
      commState: "idle",
      room: makeRoom({
        role: "host",
        stage: "hosting",
        roomCode: "004218",
        link: "connected",
        local: members[0],
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members },
      }),
    });
    const topo1 = mod.RoomTopology.buildLiveRoomTopology(stDisconnectedRobot.room, stDisconnectedRobot);
    assert.ok(topo1);
    assert.equal(topo1.isSimulatedPreview, false, "真实房间绝不标记为模拟预览");
    const hostNode = topo1.members.find((m) => m.id === 1);
    const remoteOnline = topo1.members.find((m) => m.id === 2);
    const remoteOffline = topo1.members.find((m) => m.id === 3);
    assert.equal(hostNode.roomConnected, true);
    assert.equal(hostNode.robotState, "disconnected", "本机房间在线但机器人 idle 时必须显示未连接，不得误显示为已连接");
    assert.equal(remoteOnline.roomConnected, true);
    assert.equal(remoteOnline.robotState, "unknown", "协议 v1 未回报远端机器人状态时必须显示未知，不得伪造已连接");
    assert.equal(remoteOnline.platform, "unknown", "协议 v1 未回报远端系统时不得伪造 Windows/Ubuntu");
    assert.equal(remoteOffline.roomConnected, false);
    assert.equal(remoteOffline.robotState, "unknown");
    // 真实协议 v1 电脑间链路只显示诚实的单路 lan，不得伪造蓝牙或三路并发
    for (const link of topo1.peerLinks) {
      assert.deepEqual(link.transports.map((x) => x.kind), ["lan"]);
    }
    assert.equal(topo1.peerLinks.find((l) => l.toId === 2).transports[0].status, "connected");
    assert.equal(topo1.peerLinks.find((l) => l.toId === 3).transports[0].status, "interrupted");

    // 本机机器人连接中（searching）与连接中断（robotLinkLost）分别准确映射
    const stSearching = makeStatus({ commState: "searching", room: stDisconnectedRobot.room });
    assert.equal(mod.RoomTopology.buildLiveRoomTopology(stSearching.room, stSearching).members[0].robotState, "connecting");
    const stRobotLost = makeStatus({
      commState: "idle",
      room: { ...stDisconnectedRobot.room, run: { state: "aborted", matchID: 1, reason: "robotLinkLost" } },
    });
    assert.equal(mod.RoomTopology.buildLiveRoomTopology(stRobotLost.room, stRobotLost).members[0].robotState, "interrupted");

    // 真实大厅渲染拓扑面板，且不含 simulated 节点；点击站位走真实 room_assign_station
    const outLive = render(mod.PracticeRoomPage, { status: stDisconnectedRobot, derived: mod.derive(stDisconnectedRobot), onNavigate: () => {} }, "zh");
    assert.ok(outLive.byTestId.has("room-topology"), "真实大厅应渲染新版房间拓扑组件");
    assert.equal(outLive.byTestId.get("room-topology").props["data-simulated"], "false");
    assert.equal(outLive.byTestId.get("topo-robot-1").props["data-robot-state"], "disconnected");
    assert.equal(outLive.byTestId.get("topo-robot-2").props["data-robot-state"], "unknown");
  });

  await t.test("16-2. 缺陷回归（#611）：房主证据失效的 v2 视图经 buildLiveRoomTopology 后不显示任何 Ready（与 DSCoreTests、SwiftUI 测试共用同一份 JSON）", () => {
    // 取自 DSCoreTests RoomV2ProjectionTests 的 RoomV2HostLostReadyGolden：成员 3 视角，stale = true，
    // 上一次权威状态里成员 2、3 都 Ready；修复后契约在 hostFresh = false 时不再输出 Ready。
    // 与 Tests/MatchSticksDriverStaionUITests/PracticeRoomTests.swift 的 #611 用例逐字相同。
    const hostLostView = JSON.parse('{"localMemberID":3,"members":[{"device":{"deviceID":"11111111-1111-4111-8111-111111111111","displayName":"Host","os":{"distribution":null,"family":"macOS","version":"15.2"}},"emergency":{"evidence":"staleReport","incidentSequence":null,"lastKnownState":null,"originMemberID":null,"stale":true,"state":"unknown","updatedAtMs":"20000"},"isHost":true,"memberID":1,"presence":{"evidence":"staleReport","stale":true,"state":"unknown","updatedAtMs":"20000"},"ready":false,"robot":{"connection":"unknown","evidence":"staleReport","linkKind":"unknown","stale":true,"updatedAtMs":"20000"},"roomLinks":[{"kind":"ethernet","peerMemberID":3,"stale":true,"state":"down","updatedAtMs":"20000"}],"station":0},{"device":{"deviceID":"22222222-2222-4222-8222-222222222222","displayName":"Peer","os":{"distribution":null,"family":"unknown","version":null}},"emergency":{"evidence":"staleReport","incidentSequence":null,"lastKnownState":null,"originMemberID":null,"stale":true,"state":"unknown","updatedAtMs":"20000"},"isHost":false,"memberID":2,"presence":{"evidence":"staleReport","stale":true,"state":"unknown","updatedAtMs":"20000"},"ready":false,"robot":{"connection":"unknown","evidence":"staleReport","linkKind":"unknown","stale":true,"updatedAtMs":"20000"},"roomLinks":[],"station":3},{"device":{"deviceID":"33333333-3333-4333-8333-333333333333","displayName":"Local Member","os":{"distribution":"ubuntu","family":"linux","version":"24.04"}},"emergency":{"evidence":"localDirect","incidentSequence":null,"lastKnownState":"notLatched","originMemberID":null,"stale":false,"state":"notLatched","updatedAtMs":"21000"},"isHost":false,"memberID":3,"presence":{"evidence":"localDirect","stale":false,"state":"online","updatedAtMs":"20000"},"ready":false,"robot":{"connection":"disconnected","evidence":"localDirect","linkKind":"unknown","stale":false,"updatedAtMs":"21000"},"roomLinks":[{"kind":"ethernet","peerMemberID":1,"stale":false,"state":"down","updatedAtMs":"20000"}],"station":4}],"protocol":"msrm-v2","revision":"19","roomCode":"009900","roomID":"777","schemaVersion":2,"source":"v2Authority","stale":true,"updatedAtMs":"20000"}');
    assert.equal(hostLostView.localMemberID, 3);
    assert.deepEqual(hostLostView.members.map((m) => m.ready), [false, false, false], "golden sample itself carries no Ready");
    const readyFlags = (room, status) => mod.RoomTopology.buildLiveRoomTopology(room, status).members.map((m) => m.isReady);
    const idle = { commState: "idle" };

    // A. 房主心跳已过期、桥接层还没切到 hostLost：stage 仍是 inRoom，本机 ready.consent 仍是 true。
    //    这段窗口里只有契约能保护显示，拓扑不得显示任何 Ready。
    const stillInRoom = makeStatus({ ...idle, room: makeRoom({
      role: "member", stage: "inRoom", link: "connected", memberID: 3, view: hostLostView,
      ready: { consent: true, canReady: false, refusal: "notConnected" },
    }) });
    assert.deepEqual(readyFlags(stillInRoom.room, stillInRoom), [false, false, false],
      "host proof lost while stage is still inRoom: no node shows Ready (local consent is not enough)");
    // B. 桥接层已切到 hostLost：同样不显示任何 Ready。
    const hostLost = makeStatus({ ...idle, room: { ...stillInRoom.room, stage: "hostLost", link: "waiting" } });
    assert.deepEqual(readyFlags(hostLost.room, hostLost), [false, false, false], "hostLost stage shows no Ready");
    // C. 对照：同一视角、房主证据有效时，来自房主的第三方 Ready 与本机 Ready 照常显示，没有被整体隐藏。
    const freshView = {
      ...hostLostView, stale: false,
      members: hostLostView.members.map((m) => ({ ...m, ready: m.memberID !== 1, presence: { ...m.presence, stale: false } })),
    };
    const fresh = makeStatus({ ...idle, room: makeRoom({
      role: "member", stage: "inRoom", link: "connected", memberID: 3, view: freshView,
      ready: { consent: true, canReady: false, refusal: "roomReady" },
    }) });
    assert.deepEqual(readyFlags(fresh.room, fresh), [false, true, true], "fresh host proof keeps host-reported third-party Ready and local Ready");
  });

  await t.test("16-3. #629 v1 失联与重连时，本机和第三方都不沿用旧 Ready", () => {
    const members = [1, 2, 3].map((id) => ({
      id, name: "DS " + id, station: id - 1, isHost: id === 1, isReady: id !== 1, isConnected: true, editGrants: [],
    }));
    const snapshot = { roomCode: "004218", state: { kind: "lobby" }, members };
    const view = {
      schemaVersion: 2, protocol: "msrm-v1", source: "v1Bridge", revision: "5", localMemberID: 2, stale: false,
      members: members.map((m) => ({
        memberID: m.id, isHost: m.isHost, ready: m.isReady, presence: { state: "online", stale: false },
      })),
    };
    const results = [];
    for (const parsed of [true, false]) {
      const flags = (stage, stale = false, consent = true) => {
        const room = makeRoom({
          role: "member", memberID: 2, local: members[1], stage, snapshot,
          view: parsed ? { ...view, stale } : undefined, ready: { consent },
        });
        const topology = mod.RoomTopology.buildLiveRoomTopology(room, makeStatus({ room }));
        assert.equal(topology.revision, parsed ? "5" : "0");
        return topology.members.map((m) => m.isReady);
      };
      assert.deepEqual(flags("inRoom"), [false, true, true]);
      assert.deepEqual(flags("inRoom", false, false), [false, false, true]);
      results.push(flags("hostLost"), flags("rejoining"));
      if (parsed) results.push(flags("inRoom", true));
    }
    assert.deepEqual(results, Array(5).fill([false, false, false]), "v1 视图与旧快照在房主证据失效时都应清除 Ready");
    assert.deepEqual(members.map((m) => m.isReady), [false, true, true]);
    assert.deepEqual(view.members.map((m) => m.ready), [false, true, true]);
  });

  await t.test("17. 隔离模拟预览模式：默认入口不展示模拟节点；打开后覆盖 1-6 台、未分配/部分/全部分配与零 IPC 调用", async () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    setInvokeHandler(() => Promise.resolve({ ok: true, interfaces: [] }));

    const entryStatus = makeStatus();
    const m = mount(mod.PracticeRoomPage, { status: entryStatus, derived: mod.derive(entryStatus), onNavigate: () => {} }, "zh");
    await m.flush();
    assert.ok(!m.current().byTestId.has("room-topology-preview-container"), "默认入口页不应自动展示模拟预览");

    invokeCalls.length = 0;
    m.current().byTestId.get("room-topology-preview-open").props.onClick();
    await m.flush();
    assert.ok(m.current().byTestId.has("room-topology-preview-banner"), "预览模式必须有显著隔离模拟提示横幅");
    assert.equal(m.current().byTestId.get("room-topology").props["data-simulated"], "true");
    // 初始 6 台全部未分配：房主（id=1）不在红 1，且 4 类系统均存在
    assert.equal(m.current().byTestId.get("topo-computer-1").props["data-station"], "unassigned");
    assert.equal(m.current().byTestId.get("topo-computer-1").props["data-platform"], "macOS");
    assert.equal(m.current().byTestId.get("topo-computer-2").props["data-platform"], "windows11");
    assert.equal(m.current().byTestId.get("topo-computer-3").props["data-platform"], "windows10");
    assert.equal(m.current().byTestId.get("topo-computer-4").props["data-platform"], "ubuntu");

    // 预览内直接通过状态转移函数验证分配、移回未分配、1-6 台切换、机器人状态与多路通断，且零 room_* IPC 调用
    let simModel = mod.RoomTopology.createTopologyPreviewScenario("sixAllUnassigned");
    assert.equal(simModel.members[0].station, null, "房主初始未分配（非红 1）");
    simModel = mod.RoomTopology.previewAssignStation(simModel, 1, 0);
    assert.equal(simModel.members.find((x) => x.id === 1).station, 0, "房主可将自己分配到红 1");
    simModel = mod.RoomTopology.previewAssignStation(simModel, 2, 0);
    assert.equal(simModel.members.find((x) => x.id === 2).station, null, "已被占用的红 1 不能再分配给第二台电脑");
    simModel = mod.RoomTopology.previewAssignStation(simModel, 1, null);
    assert.equal(simModel.members.find((x) => x.id === 1).station, null, "房主可将设备移回未分配圆圈");
    simModel = mod.RoomTopology.previewSetMemberCount(simModel, 1);
    assert.equal(simModel.members.length, 1);
    simModel = mod.RoomTopology.previewSetMemberCount(simModel, 6);
    assert.equal(simModel.members.length, 6);
    simModel = mod.RoomTopology.previewTogglePeerTransport(simModel, "1-2", "ethernet");
    assert.equal(simModel.peerLinks.find((l) => l.id === "1-2").transports.find((tr) => tr.kind === "ethernet").status, "interrupted");
    simModel = mod.RoomTopology.previewTogglePeerTransport(simModel, "1-2", "ethernet");
    assert.equal(simModel.peerLinks.find((l) => l.id === "1-2").transports.some((tr) => tr.kind === "ethernet"), false, "再次切换断开的以太网后该图标干净移除");

    // 挂载独立的 PracticeRoomTopology 验证交互选点、点击空站位分配与点击圆圈取消分配
    const assignedCalls = [];
    const topoMount = mount(mod.PracticeRoomTopology, {
      model: mod.RoomTopology.createTopologyPreviewScenario("sixAllUnassigned"),
      forcedWidth: 823,
      onAssignStation: (memberId, station) => assignedCalls.push({ memberId, station }),
    }, "zh");
    await topoMount.flush();
    topoMount.current().byTestId.get("topo-computer-1").props.onClick();
    await topoMount.flush();
    assert.ok(topoMount.current().byTestId.has("topo-inspector"), "点击电脑节点应展开设备与链路明细栏");
    topoMount.current().byTestId.get("topo-slot-0").props.onClick();
    await topoMount.flush();
    assert.deepEqual(assignedCalls, [{ memberId: 1, station: 0 }]);
    topoMount.unmount();

    // 挂载链路中断与机器人五态场景验证 DOM 渲染
    const faultModel = mod.RoomTopology.createTopologyPreviewScenario("linkDropAndRobotFaults");
    const outFault = render(mod.PracticeRoomTopology, { model: faultModel, forcedWidth: 823 }, "zh");
    assert.equal(outFault.byTestId.get("topo-peer-transport-1-2-ethernet").props["data-status"], "interrupted");
    assert.equal(outFault.byTestId.get("topo-peer-transport-1-2-wifi").props["data-status"], "connected");
    assert.equal(outFault.byTestId.get("topo-peer-transport-1-2-bluetooth").props["data-status"], "connected");

    assert.equal(invokeCalls.length, 0, "模拟预览模式内任何操作绝不能发起真实 room_* IPC 请求");

    // 进入真实房间后自动关闭模拟预览
    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const realHost = makeStatus({
      room: makeRoom({
        role: "host", stage: "hosting", roomCode: "001234", link: "connected",
        local: { name: "Host", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true },
        snapshot: {
          roomCode: "001234", schedule, state: { kind: "lobby" },
          members: [{ id: 1, name: "Host", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true }],
        },
      }),
    });
    m.rerender({ status: realHost, derived: mod.derive(realHost), onNavigate: () => {} });
    assert.ok(!m.current().byTestId.has("room-topology-preview-container"), "进入真实房间后必须退出模拟预览");
    assert.equal(m.current().byTestId.get("room-topology").props["data-simulated"], "false");
    m.unmount();
  });

  await t.test("18. 几何零遮挡与外侧机器人守卫：覆盖 1-6 台 × 全部场景 × 窄/标准/宽三档窗口", () => {
    const {
      TOPOLOGY_PREVIEW_SCENARIOS,
      createTopologyPreviewScenario,
      previewSetMemberCount,
      computeRoomTopologyLayout,
      rectsOverlap,
    } = mod.RoomTopology;
    const widths = [490, 764, 823, 1163];

    const verifyLayout = (layout, label) => {
      for (let i = 0; i < layout.computers.length; i += 1) {
        const a = layout.computers[i];
        for (let j = i + 1; j < layout.computers.length; j += 1) {
          const b = layout.computers[j];
          assert.equal(rectsOverlap(a.rect, b.rect, 1), false, `[${label}] 电脑节点 ${a.member.id}/${b.member.id} 重叠`);
          assert.equal(rectsOverlap(a.robotRect, b.robotRect, 1), false, `[${label}] 机器人 ${a.member.id}/${b.member.id} 重叠`);
        }
        for (let j = 0; j < layout.computers.length; j += 1) {
          const b = layout.computers[j];
          assert.equal(rectsOverlap(a.rect, b.robotRect, 1), false, `[${label}] 电脑 ${a.member.id} 与机器人 ${b.member.id} 重叠`);
        }
        if (a.member.station === null) {
          const dist = Math.hypot(a.robotCenter.x - layout.circleCenter.x, a.robotCenter.y - layout.circleCenter.y);
          assert.ok(dist > layout.circleRadius + 10, `[${label}] 未分配机器人 ${a.member.id} 必须位于虚线圆外`);
        } else if (a.member.station < 3) {
          assert.ok(a.robotRect.x + a.robotRect.w < layout.redAllianceRect.x, `[${label}] 红方机器人 ${a.member.id} 必须位于红方联盟外侧`);
        } else {
          assert.ok(a.robotRect.x > layout.blueAllianceRect.x + layout.blueAllianceRect.w, `[${label}] 蓝方机器人 ${a.member.id} 必须位于蓝方联盟外侧`);
        }
      }
      for (let i = 0; i < layout.peerLinks.length; i += 1) {
        const pl = layout.peerLinks[i];
        for (const c of layout.computers) {
          assert.equal(rectsOverlap(pl.badgeRect, c.rect, 1), false, `[${label}] 链路图标 ${pl.link.id} 遮挡电脑 ${c.member.id}`);
          assert.equal(rectsOverlap(pl.badgeRect, c.robotRect, 1), false, `[${label}] 链路图标 ${pl.link.id} 遮挡机器人 ${c.member.id}`);
        }
        for (let j = i + 1; j < layout.peerLinks.length; j += 1) {
          const other = layout.peerLinks[j];
          assert.equal(rectsOverlap(pl.badgeRect, other.badgeRect, 1), false, `[${label}] 链路图标 ${pl.link.id}/${other.link.id} 重叠`);
        }
      }
    };

    for (const sc of TOPOLOGY_PREVIEW_SCENARIOS) {
      const model = createTopologyPreviewScenario(sc.id);
      for (const w of widths) {
        verifyLayout(computeRoomTopologyLayout(model, w), `${sc.id}@${w}`);
      }
    }
    const base = createTopologyPreviewScenario("sixAllUnassigned");
    for (let count = 1; count <= 6; count += 1) {
      const m = previewSetMemberCount(base, count);
      for (const w of widths) {
        verifyLayout(computeRoomTopologyLayout(m, w), `count${count}@${w}`);
      }
    }
  });

  await t.test("19. 新版拓扑与模拟预览英文模式零中文泄漏", async () => {
    const { TOPOLOGY_PREVIEW_SCENARIOS, createTopologyPreviewScenario } = mod.RoomTopology;
    for (const sc of TOPOLOGY_PREVIEW_SCENARIOS) {
      const m = mount(mod.PracticeRoomTopologyPreview, { initialScenario: sc.id, forcedWidth: 823, onClose: () => {} }, "en");
      await m.flush();
      assert.equal(mod.hasCJK(m.current().html), false, `英文预览 ${sc.id} 泄漏中文：${m.current().html.match(/[\u2e80-\u9fff]+/g)}`);
      m.unmount();

      // 独立挂载 PracticeRoomTopology 并选中首台设备展开检查器，验证英文零中文泄漏
      const tm = mount(mod.PracticeRoomTopology, {
        model: createTopologyPreviewScenario(sc.id),
        forcedWidth: 823,
        onAssignStation: () => {},
        onRequestKick: () => {},
        onPreviewCycleRobot: () => {},
        onPreviewToggleTransport: () => {},
      }, "en");
      await tm.flush();
      tm.current().byTestId.get("topo-computer-1").props.onClick();
      await tm.flush();
      assert.ok(tm.current().byTestId.has("topo-inspector"), `英文预览 ${sc.id} 选中设备应展开检查器`);
      assert.equal(mod.hasCJK(tm.current().html), false, `英文预览检查器 ${sc.id} 泄漏中文：${tm.current().html.match(/[\u2e80-\u9fff]+/g)}`);
      tm.unmount();
    }
  });

  await t.test("20. ADR-0031 P5/P6 金样本解析、大整数精度、OS 不猜测与非法字段容错", () => {
    const { parseRoomStateView, isValidUInt64Decimal, normalizeDeviceID } = mod.Room;
    const { classifyPlatformFromOS } = mod.RoomTopology;

    // 1. UInt64 字符串精度（超过 Number.MAX_SAFE_INTEGER = 9007199254740991）
    assert.equal(isValidUInt64Decimal("18446744073709551615"), true);
    assert.equal(isValidUInt64Decimal("18446744073709551616"), false, "超过 UInt64.max 必须拒绝");
    assert.equal(isValidUInt64Decimal("-1"), false);
    assert.equal(isValidUInt64Decimal("01"), false, "前导零非规范十进制数拒绝");

    // 2. deviceID 严格 UUID 格式，不接受 MAC/team/resumeToken
    assert.equal(normalizeDeviceID("11111111-2222-4333-8444-555555555551"), "11111111-2222-4333-8444-555555555551");
    assert.equal(normalizeDeviceID("aa:bb:cc:dd:ee:ff"), null);
    assert.equal(normalizeDeviceID("Team-1234"), null);

    // 3. OS 严格由结构化字段分类，绝不从设备名猜测
    assert.equal(classifyPlatformFromOS({ family: "macOS", version: "26.2", distribution: null }), "macOS");
    assert.equal(classifyPlatformFromOS({ family: "windows", version: "10.0.22631", distribution: null }), "windows11");
    assert.equal(classifyPlatformFromOS({ family: "windows", version: "10.0.19045", distribution: null }), "windows10");
    assert.equal(classifyPlatformFromOS({ family: "windows", version: null, distribution: null }), "windowsOther", "无 build 号时不得猜测 Win 10/11");
    assert.equal(classifyPlatformFromOS({ family: "linux", version: "24.04", distribution: "ubuntu" }), "ubuntu");
    assert.equal(classifyPlatformFromOS({ family: "linux", version: "42", distribution: "fedora" }), "linuxOther");
    assert.equal(classifyPlatformFromOS({ family: "unknown", version: null, distribution: null }), "unknown");

    // 4. v2 金样本完整解析并保留超安全整数字符串
    const goldenV2 = {
      schemaVersion: 2,
      protocol: "msrm-v2",
      roomID: "18446744073709551614",
      roomCode: "004218",
      revision: "90071992547409999",
      localMemberID: 1,
      source: "v2Authority",
      updatedAtMs: "1797240005000",
      stale: false,
      members: [
        {
          memberID: 1,
          isHost: true,
          device: {
            deviceID: "11111111-2222-4333-8444-555555555551",
            displayName: "Win11-Laptop-FakeName",
            os: { family: "unknown", version: null, distribution: null },
          },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "localDirect", updatedAtMs: "1797240005000", stale: false },
          roomLinks: [
            { peerMemberID: 2, kind: "ethernet", state: "available", updatedAtMs: "1797240005000", stale: false },
            { peerMemberID: 2, kind: "wifi", state: "available", updatedAtMs: "1797240005000", stale: false },
          ],
          robot: { connection: "connected", linkKind: "ethernet", evidence: "localDirect", updatedAtMs: "1797240005000", stale: false },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "localDirect", updatedAtMs: "1797240005000", stale: false, lastKnownState: "notLatched" },
        },
        {
          memberID: 2,
          isHost: false,
          device: {
            deviceID: "11111111-2222-4333-8444-555555555552",
            displayName: "MacBook-FakeName",
            os: { family: "linux", version: "24.04", distribution: "ubuntu" },
          },
          station: 3,
          ready: true,
          presence: { state: "online", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false },
          roomLinks: [
            { peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240005000", stale: false },
            { peerMemberID: 1, kind: "wifi", state: "connecting", updatedAtMs: "1797240005000", stale: false },
          ],
          robot: { connection: "connected", linkKind: "wifi", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false },
          emergency: { state: "latched", originMemberID: 2, incidentSequence: "18446744073709551610", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false, lastKnownState: "latched" },
        },
        {
          memberID: 3,
          isHost: false,
          device: {
            deviceID: null,
            displayName: "Team 1678",
            os: { family: "windows", version: "10.0.19045", distribution: null },
          },
          station: null,
          ready: false,
          presence: { state: "unknown", evidence: "unavailable", updatedAtMs: null, stale: false },
          roomLinks: [],
          robot: { connection: "unknown", linkKind: "unknown", evidence: "unavailable", updatedAtMs: null, stale: false },
          emergency: { state: "unknown", originMemberID: null, incidentSequence: null, evidence: "unavailable", updatedAtMs: null, stale: false, lastKnownState: null },
        },
      ],
    };

    const parsed = parseRoomStateView(goldenV2);
    assert.ok(parsed);
    assert.equal(parsed.roomID, "18446744073709551614");
    assert.equal(parsed.revision, "90071992547409999");
    assert.equal(parsed.members[1].emergency.incidentSequence, "18446744073709551610");
    assert.equal(parseRoomStateView({ schemaVersion: 1 }), null, "旧 schemaVersion 返回 null");
  });

  await t.test("21. ADR-0031 P6 真实 v2 接入：未分配站位/取消站位、星形链路不伪造、过期降级未知、四态急停与零越权按钮", async () => {
    mod.PracticeRoomModule.resetRoomUiSessionForTests?.();
    invokeCalls.length = 0;
    setInvokeHandler(() => Promise.resolve({ ok: true, room: makeRoom(), interfaces: [] }));

    const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
    const v2MembersSnapshot = [
      { id: 1, name: "Host-WinFake", station: 0, isHost: true, isReady: false, editGrants: ["auto", "transition", "teleop"], isConnected: true },
      { id: 2, name: "Peer-A", station: 3, isHost: false, isReady: true, editGrants: [], isConnected: true },
      { id: 3, name: "Peer-B", station: 1, isHost: false, isReady: false, editGrants: [], isConnected: true },
    ];
    const v2View = {
      schemaVersion: 2,
      protocol: "msrm-v2",
      roomID: "90071992547409931",
      roomCode: "004218",
      revision: "101",
      localMemberID: 1,
      source: "v2Authority",
      updatedAtMs: "1797240005000",
      stale: false,
      members: [
        {
          memberID: 1,
          isHost: true,
          device: {
            deviceID: "11111111-2222-4333-8444-555555555551",
            displayName: "Host-WinFake",
            os: { family: "unknown", version: null, distribution: null },
          },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "localDirect", updatedAtMs: "1797240005000", stale: false },
          roomLinks: [
            { peerMemberID: 2, kind: "ethernet", state: "available", updatedAtMs: "1797240005000", stale: false },
            { peerMemberID: 2, kind: "wifi", state: "available", updatedAtMs: "1797240005000", stale: false },
            { peerMemberID: 3, kind: "wifi", state: "connecting", updatedAtMs: "1797240005000", stale: false },
          ],
          robot: { connection: "connected", linkKind: "ethernet", evidence: "localDirect", updatedAtMs: "1797240005000", stale: false },
          emergency: { state: "latched", originMemberID: 1, incidentSequence: "90071992547409988", evidence: "localDirect", updatedAtMs: "1797240005000", stale: false, lastKnownState: "latched" },
        },
        {
          memberID: 2,
          isHost: false,
          device: {
            deviceID: "11111111-2222-4333-8444-555555555552",
            displayName: "Peer-A",
            os: { family: "windows", version: "10.0.22631", distribution: null },
          },
          station: 3,
          ready: true,
          presence: { state: "online", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false },
          roomLinks: [
            { peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240005000", stale: false },
            { peerMemberID: 1, kind: "wifi", state: "available", updatedAtMs: "1797240005000", stale: false },
          ],
          robot: { connection: "connected", linkKind: "wifi", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false },
          emergency: { state: "latched", originMemberID: 2, incidentSequence: "90071992547409989", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false, lastKnownState: "latched" },
        },
        {
          memberID: 3,
          isHost: false,
          device: {
            deviceID: "11111111-2222-4333-8444-555555555553",
            displayName: "Peer-B",
            os: { family: "linux", version: "24.04", distribution: "ubuntu" },
          },
          station: 1,
          ready: false,
          presence: { state: "unknown", evidence: "staleReport", updatedAtMs: "1797240001000", stale: true },
          roomLinks: [
            { peerMemberID: 1, kind: "wifi", state: "down", updatedAtMs: "1797240001000", stale: true },
          ],
          robot: { connection: "unknown", linkKind: "unknown", evidence: "staleReport", updatedAtMs: "1797240001000", stale: true },
          emergency: { state: "unknown", originMemberID: null, incidentSequence: null, evidence: "staleReport", updatedAtMs: "1797240001000", stale: true, lastKnownState: "latched" },
        },
      ],
    };

    const stV2Host = makeStatus({
      estopLatched: true,
      room: makeRoom({
        role: "host",
        stage: "hosting",
        roomCode: "004218",
        link: "connected",
        local: v2MembersSnapshot[0],
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members: v2MembersSnapshot },
        view: v2View,
      }),
    });

    const topoV2 = mod.RoomTopology.buildLiveRoomTopology(stV2Host.room, stV2Host);
    assert.ok(topoV2);
    assert.equal(topoV2.protocolVersion, "msrm-v2");
    assert.equal(topoV2.canUnassignStations, true, "v2 房主在大厅允许取消站位返回虚线圆圈");
    assert.equal(topoV2.members.find((m) => m.id === 1).station, null, "v2 房主遵循权威视图未分配");
    assert.equal(topoV2.members.find((m) => m.id === 1).platform, "unknown", "不得根据名称 Host-WinFake 猜测 Windows");
    // 星形拓扑只有 1-2 和 1-3，绝不凭空画出 2-3 成员直连！
    assert.deepEqual(topoV2.peerLinks.map((l) => l.id), ["1-2", "1-3"]);
    assert.deepEqual(topoV2.peerLinks.find((l) => l.id === "1-2").transports.map((x) => x.kind), ["ethernet", "wifi"]);
    assert.equal(topoV2.peerLinks.find((l) => l.id === "1-3").transports[0].status, "interrupted", "端点状态冲突取保守值");

    // 渲染完整 v2 大厅：验证四态急停、不得出现「全场已停止」、无远程复位按钮、以及取消站位 IPC 发 station: null
    const mHost = mount(mod.PracticeRoomPage, { status: stV2Host, derived: mod.derive(stV2Host), onNavigate: () => {} }, "zh");
    await mHost.flush();
    assert.ok(mHost.current().byTestId.has("topo-safety-strip"));
    assert.ok(mHost.current().byTestId.has("topo-estop-local-latched"));
    assert.ok(mHost.current().byTestId.has("topo-estop-remote-latched"));
    assert.ok(mHost.current().byTestId.has("topo-estop-stale-expired"));
    assert.equal(/全场已停止|All Stopped|解除急停|远程复位|强制使能/.test(mHost.current().html), false, "严禁出现未经确认的全场已停止或远程复位/强制使能文案");
    assert.equal(mHost.current().byTestId.get("topo-computer-1").props["data-station"], "unassigned");
    assert.equal(mHost.current().byTestId.get("topo-computer-3").props["data-presence"], "unknown");
    assert.equal(mHost.current().byTestId.get("topo-presence-dot-3").props["data-presence"], "unknown", "过期成员不得继续显示绿色在线");

    // 1) 在 PracticeRoomPage 成员站位下拉框中选择未分配 -> 必须调用 room_assign_station({ memberId: 2, station: null })
    invokeCalls.length = 0;
    mHost.current().byTestId.get("station-select-2").props.onChange({ target: { value: "unassigned" } });
    await mHost.flush();
    assert.ok(
      invokeCalls.some((c) => c.command === "room_assign_station" && c.args.memberId === 2 && c.args.station === null),
      "v2 下拉框取消站位应下发 station: null",
    );
    mHost.unmount();

    // 2) 在独立挂载的 PracticeRoomTopology 中点击 Peer-A -> 点击虚线圆圈取消站位 -> 回调 (2, null)
    const topoCalls = [];
    const topoV2Mount = mount(mod.PracticeRoomTopology, {
      model: topoV2,
      forcedWidth: 823,
      onAssignStation: (memberId, station) => topoCalls.push({ memberId, station }),
    }, "zh");
    await topoV2Mount.flush();
    topoV2Mount.current().byTestId.get("topo-computer-2").props.onClick();
    await topoV2Mount.flush();
    assert.ok(topoV2Mount.current().byTestId.has("topo-unassign-circle"), "v2 选中已分配成员时应显示虚线圆圈取消站位目标");
    assert.ok(topoV2Mount.current().byTestId.has("topo-inspector-device-id"));
    assert.ok(topoV2Mount.current().byTestId.has("topo-inspector-emergency"));
    topoV2Mount.current().byTestId.get("topo-unassign-circle").props.onClick();
    await topoV2Mount.flush();
    assert.deepEqual(topoCalls, [{ memberId: 2, station: null }]);
    topoV2Mount.unmount();

    // 非房主成员视角：不可修改站位；房主状态过期（stale=true / hostLost）时远端全部降级为 unknown，不再保持绿色
    const stMemberStale = makeStatus({
      estopLatched: false,
      room: makeRoom({
        role: "member",
        stage: "hostLost",
        memberID: 2,
        roomCode: "004218",
        link: "waiting",
        local: v2MembersSnapshot[1],
        snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members: v2MembersSnapshot },
        view: { ...v2View, localMemberID: 2, stale: true },
      }),
    });
    const topoStale = mod.RoomTopology.buildLiveRoomTopology(stMemberStale.room, stMemberStale);
    assert.equal(topoStale.canAssignStations, false, "非房主不可分配站位");
    assert.equal(topoStale.canUnassignStations, false, "非房主不可取消站位");
    assert.equal(topoStale.isStale, true);
    const remoteHostOnStale = topoStale.members.find((m) => m.id === 1);
    assert.equal(remoteHostOnStale.presenceState, "unknown", "房主状态过期时远端在线必须降级为未知");
    assert.equal(remoteHostOnStale.roomConnected, false, "房主状态过期时远端不得继续保持绿色在线");
    assert.equal(remoteHostOnStale.robotState, "unknown", "房主状态过期时远端机器人必须降级为未知");
    assert.equal(remoteHostOnStale.emergencyState, "unknown", "房主状态过期时远端急停必须降级为未知");
    const localOnStale = topoStale.members.find((m) => m.id === 2);
    assert.equal(localOnStale.presenceState, "online", "本机直采状态不受远端过期影响");
    assert.equal(localOnStale.emergencyEvidence, "localDirect");

    // 预览内站位变更同步撤销 Ready + 英文模式 v2 零中文泄漏
    let sim = mod.RoomTopology.createTopologyPreviewScenario("sixPartiallyAssigned");
    const targetBefore = sim.members.find((x) => x.isReady);
    assert.ok(targetBefore);
    const nextStation = targetBefore.station === 2 ? 4 : 2;
    sim = mod.RoomTopology.previewAssignStation(sim, targetBefore.id, nextStation);
    assert.equal(sim.members.find((x) => x.id === targetBefore.id).isReady, false, "站位变更必须同步撤销 Ready");

    const enOut = render(mod.PracticeRoomPage, { status: stV2Host, derived: mod.derive(stV2Host), onNavigate: () => {} }, "en");
    assert.equal(mod.hasCJK(enOut.html), false, `v2 英文模式泄漏中文：${enOut.html.match(/[\u2e80-\u9fff]+/g)}`);
    assert.equal(/All Stopped|Remote Reset|Clear E-Stop/i.test(enOut.html), false);
  });

  await t.test("22. MSRM v2 多路并发渲染（Ethernet + Wi-Fi + Bluetooth 同边）、协议冲突、过期链路与满三路几何零遮挡", async () => {
    const makeMember = (id, name, isHost, station, roomLinks) => ({
      memberID: id,
      isHost,
      device: {
        deviceID: `11111111-2222-4333-8444-55555555550${id}`,
        displayName: name,
        os: id === 1
          ? { family: "macOS", version: "15.4", distribution: null }
          : id === 2
            ? { family: "windows", version: "10.0.22631", distribution: null }
            : { family: "linux", version: "24.04", distribution: "ubuntu" },
      },
      station,
      ready: false,
      presence: { state: "online", evidence: isHost ? "localDirect" : "freshHeartbeat", updatedAtMs: "1797240010000", stale: false },
      roomLinks,
      robot: { connection: "connected", linkKind: "ethernet", evidence: isHost ? "localDirect" : "hostReport", updatedAtMs: "1797240010000", stale: false },
      emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: isHost ? "localDirect" : "hostReport", updatedAtMs: "1797240010000", stale: false, lastKnownState: "notLatched" },
    });

    const view = {
      schemaVersion: 2,
      protocol: "msrm-v2",
      roomID: "90071992547409961",
      roomCode: "004218",
      revision: "120",
      localMemberID: 1,
      source: "v2Authority",
      updatedAtMs: "1797240010000",
      stale: false,
      members: [
        makeMember(1, "Host-Mac", true, null, [
          { peerMemberID: 2, kind: "bluetooth", state: "available", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 2, kind: "wifi", state: "connecting", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 2, kind: "ethernet", state: "available", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 3, kind: "ethernet", state: "down", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 3, kind: "wifi", state: "protocolConflict", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 3, kind: "bluetooth", state: "available", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 4, kind: "bluetooth", state: "down", updatedAtMs: "1797240001000", stale: true },
        ]),
        makeMember(2, "Peer-Win11", false, 3, [
          { peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 1, kind: "wifi", state: "available", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 1, kind: "bluetooth", state: "available", updatedAtMs: "1797240010000", stale: false },
        ]),
        makeMember(3, "Peer-Ubuntu", false, null, [
          { peerMemberID: 1, kind: "ethernet", state: "down", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 1, kind: "wifi", state: "protocolConflict", updatedAtMs: "1797240010000", stale: false },
          { peerMemberID: 1, kind: "bluetooth", state: "available", updatedAtMs: "1797240010000", stale: false },
        ]),
        makeMember(4, "Peer-Stale", false, 1, [
          { peerMemberID: 1, kind: "bluetooth", state: "down", updatedAtMs: "1797240001000", stale: true },
        ]),
      ],
    };

    const room = makeRoom({ role: "host", stage: "hosting", roomCode: "004218", link: "connected", view });
    const topo = mod.RoomTopology.buildLiveRoomTopology(room, makeStatus({ room }));
    assert.ok(topo, "纯 v2 view（无旧 snapshot）应可直接构建拓扑模型");
    assert.deepEqual(topo.peerLinks.map((l) => l.id), ["1-2", "1-3", "1-4"], "星形拓扑不得伪造非房主直连边");

    const edge12 = topo.peerLinks.find((l) => l.id === "1-2");
    assert.deepEqual(edge12.transports.map((x) => x.kind), ["ethernet", "wifi", "bluetooth"], "三路同边按固定顺序排列");
    assert.deepEqual(edge12.transports.map((x) => x.status), ["connected", "degraded", "connected"], "端点状态冲突取保守值（connecting -> degraded）");
    assert.equal(edge12.stale, false);

    const edge13 = topo.peerLinks.find((l) => l.id === "1-3");
    assert.deepEqual(edge13.transports.map((x) => x.kind), ["ethernet", "wifi", "bluetooth"]);
    assert.equal(edge13.transports.find((x) => x.kind === "wifi").status, "interrupted");
    assert.equal(edge13.transports.find((x) => x.kind === "wifi").conflict, true, "protocolConflict 应保留 conflict 标记");
    assert.equal(mod.RoomTopology.overallPeerLinkStatus(edge13.transports), "connected", "蓝牙仍可用时整体边保持连通");

    const edge14 = topo.peerLinks.find((l) => l.id === "1-4");
    assert.equal(edge14.stale, true, "过期链路必须保留 stale=true");

    const tm = mount(mod.PracticeRoomTopology, { model: topo, forcedWidth: 823 }, "zh");
    await tm.flush();
    assert.equal(tm.current().byTestId.get("topo-peer-badge-1-2").props["data-transports"], "ethernet,wifi,bluetooth");
    assert.equal(tm.current().byTestId.get("topo-peer-transport-1-2-ethernet").props["data-status"], "connected");
    assert.equal(tm.current().byTestId.get("topo-peer-transport-1-2-wifi").props["data-status"], "degraded");
    assert.equal(tm.current().byTestId.get("topo-peer-transport-1-2-bluetooth").props["data-status"], "connected");
    assert.equal(tm.current().byTestId.get("topo-peer-transport-1-3-wifi").props["data-conflict"], "true");
    assert.equal(tm.current().byTestId.get("topo-peer-badge-1-4").props["data-stale"], "true");
    assert.equal(tm.current().byTestId.get("topo-peer-line-1-4").props["data-stale"], "true");

    // 选中 Host 展开检查器：验证协议冲突与过期链路标签在中文与英文下均正确呈现且零中文泄漏
    tm.current().byTestId.get("topo-computer-1").props.onClick();
    await tm.flush();
    assert.ok(tm.current().byTestId.has("topo-inspector-link-1-3-wifi"));
    assert.match(tm.current().html, /协议冲突/);
    assert.ok(tm.current().byTestId.has("topo-inspector-peer-link-stale-1-4"));

    tm.rerender({ model: topo, forcedWidth: 823 }, "en");
    assert.match(tm.current().html, /Protocol Conflict/);
    assert.equal(mod.hasCJK(tm.current().html), false, "英文模式多路与协议冲突检查器不得泄漏中文");
    tm.unmount();

    // 6 台全部未分配 + 全部 5 条边同时满载 Ethernet+Wi-Fi+Bluetooth 几何零遮挡
    const fullTripleModel = mod.RoomTopology.createTopologyPreviewScenario("sixAllUnassigned");
    fullTripleModel.peerLinks = fullTripleModel.peerLinks.map((l) => ({
      ...l,
      transports: [
        { kind: "ethernet", status: "connected" },
        { kind: "wifi", status: "degraded" },
        { kind: "bluetooth", status: "connected" },
      ],
    }));
    for (const width of [490, 764, 823, 1163]) {
      const layout = mod.RoomTopology.computeRoomTopologyLayout(fullTripleModel, width);
      for (let i = 0; i < layout.peerLinks.length; i += 1) {
        const pl = layout.peerLinks[i];
        for (const c of layout.computers) {
          assert.equal(mod.RoomTopology.rectsOverlap(pl.badgeRect, c.rect, 1), false, `满三路@${width} 链路胶囊 ${pl.link.id} 不得遮挡电脑 ${c.member.id}`);
          assert.equal(mod.RoomTopology.rectsOverlap(pl.badgeRect, c.robotRect, 1), false, `满三路@${width} 链路胶囊 ${pl.link.id} 不得遮挡机器人 ${c.member.id}`);
        }
        for (let j = i + 1; j < layout.peerLinks.length; j += 1) {
          assert.equal(mod.RoomTopology.rectsOverlap(pl.badgeRect, layout.peerLinks[j].badgeRect, 1), false, `满三路@${width} 链路胶囊不得互相重叠`);
        }
      }
    }
  });

  await t.test("23. MSRM v2 remoteEvidenceStale：房主正常时失联/超期成员的机器人与急停报告明确标示过期，不误改离线/在线语义", async () => {
    // 严格对应 RoomV2StateProjector / buildFromV2：
    // - 房主自身健康（view.stale = false）
    // - 成员 2 已离线（presence = offline, presence.stale = false），但其机器人与急停报告均因失联而 remoteEvidenceStale=true（lastKnownState=latched）
    // - 成员 3 仍在线（presence = online, presence.stale = false），但仅机器人报告超过 reportLifetime（robot.stale = true）
    const view = {
      schemaVersion: 2,
      protocol: "msrm-v2",
      roomID: "90071992547409962",
      roomCode: "004218",
      revision: "130",
      localMemberID: 1,
      source: "v2Authority",
      updatedAtMs: "1797240020000",
      stale: false,
      members: [
        {
          memberID: 1,
          isHost: true,
          device: { deviceID: "11111111-2222-4333-8444-555555555501", displayName: "Host-Mac", os: { family: "macOS", version: "15.4", distribution: null } },
          station: 0,
          ready: false,
          presence: { state: "online", evidence: "localDirect", updatedAtMs: "1797240020000", stale: false },
          roomLinks: [
            { peerMemberID: 2, kind: "ethernet", state: "down", updatedAtMs: "1797240010000", stale: false },
            { peerMemberID: 3, kind: "wifi", state: "available", updatedAtMs: "1797240020000", stale: false },
          ],
          robot: { connection: "connected", linkKind: "ethernet", evidence: "localDirect", updatedAtMs: "1797240020000", stale: false },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "localDirect", updatedAtMs: "1797240020000", stale: false, lastKnownState: "notLatched" },
        },
        {
          memberID: 2,
          isHost: false,
          device: { deviceID: "11111111-2222-4333-8444-555555555502", displayName: "Dropped-Peer", os: { family: "windows", version: "10.0.22631", distribution: null } },
          station: 3,
          ready: false,
          presence: { state: "offline", evidence: "hostReport", updatedAtMs: "1797240010000", stale: false },
          roomLinks: [
            { peerMemberID: 1, kind: "ethernet", state: "down", updatedAtMs: "1797240010000", stale: false },
          ],
          robot: { connection: "unknown", linkKind: "unknown", evidence: "staleReport", updatedAtMs: "1797240010000", stale: true },
          emergency: { state: "unknown", originMemberID: 2, incidentSequence: "90071992547409955", evidence: "staleReport", updatedAtMs: "1797240010000", stale: true, lastKnownState: "latched" },
        },
        {
          memberID: 3,
          isHost: false,
          device: { deviceID: "11111111-2222-4333-8444-555555555503", displayName: "Aged-Robot-Peer", os: { family: "linux", version: "24.04", distribution: "ubuntu" } },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "freshHeartbeat", updatedAtMs: "1797240020000", stale: false },
          roomLinks: [
            { peerMemberID: 1, kind: "wifi", state: "available", updatedAtMs: "1797240020000", stale: false },
          ],
          robot: { connection: "unknown", linkKind: "unknown", evidence: "staleReport", updatedAtMs: "1797240005000", stale: true },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "hostReport", updatedAtMs: "1797240020000", stale: false, lastKnownState: "notLatched" },
        },
      ],
    };

    const room = makeRoom({ role: "host", stage: "hosting", roomCode: "004218", link: "connected", view });
    const topo = mod.RoomTopology.buildLiveRoomTopology(room, makeStatus({ room }));
    assert.equal(topo.isStale, false, "房主健康时整体快照不标记为 stale");

    const hostNode = topo.members.find((m) => m.id === 1);
    const droppedNode = topo.members.find((m) => m.id === 2);
    const agedNode = topo.members.find((m) => m.id === 3);

    assert.equal(hostNode.remoteEvidenceStale, false, "本机直采绝不标为远端过期");
    assert.equal(droppedNode.presenceState, "offline", "失联成员保持 offline 而非丢失离线事实");
    assert.equal(droppedNode.presenceStale, false);
    assert.equal(droppedNode.robotStale, true);
    assert.equal(droppedNode.emergencyStale, true);
    assert.equal(droppedNode.remoteEvidenceStale, true);
    assert.equal(droppedNode.emergencyLastKnownState, "latched");
    assert.equal(agedNode.presenceState, "online");
    assert.equal(agedNode.robotStale, true);
    assert.equal(agedNode.emergencyStale, false);
    assert.equal(agedNode.remoteEvidenceStale, true, "仅机器人报告超期也必须置 remoteEvidenceStale=true");

    const tm = mount(mod.PracticeRoomTopology, { model: topo, forcedWidth: 823 }, "zh");
    await tm.flush();
    // 顶部安全条必须浮出远端报告过期、最后已知急停已锁存（已过期）、触发来源与事件序号
    assert.ok(tm.current().byTestId.has("topo-safety-strip"));
    assert.ok(tm.current().byTestId.has("topo-remote-evidence-stale"));
    assert.ok(tm.current().byTestId.has("topo-estop-stale-expired"));
    assert.ok(tm.current().byTestId.has("topo-estop-stale-last-latched"));
    assert.ok(tm.current().byTestId.has("topo-estop-origin"));
    assert.equal(tm.current().byTestId.get("topo-estop-origin").props["data-origin-member-id"], "2");
    assert.match(tm.current().html, /Dropped-Peer \(#2\)/);
    assert.ok(tm.current().byTestId.has("topo-estop-incident"));
    assert.match(tm.current().html, /90071992547409955/);
    assert.equal(/全场已停止|All Stopped|解除急停|远程复位|强制使能/.test(tm.current().html), false);

    // 卡片与机器人芯片显式反映 remoteEvidenceStale / robotStale
    assert.equal(tm.current().byTestId.get("topo-computer-2").props["data-presence"], "offline");
    assert.equal(tm.current().byTestId.get("topo-computer-2").props["data-remote-evidence-stale"], "true");
    assert.ok(tm.current().byTestId.has("topo-stale-pill-2"));
    assert.equal(tm.current().byTestId.get("topo-robot-2").props["data-stale"], "true");
    assert.equal(tm.current().byTestId.get("topo-robot-link-badge-2").props["data-stale"], "true");
    assert.equal(tm.current().byTestId.get("topo-robot-line-2").props["data-stale"], "true");
    assert.equal(tm.current().byTestId.get("topo-computer-3").props["data-remote-evidence-stale"], "true");
    assert.ok(tm.current().byTestId.has("topo-stale-pill-3"));
    assert.equal(tm.current().byTestId.get("topo-robot-1").props["data-stale"], "false");

    // 选中失联成员 2：检查器应展示远端报告已过期、机器人报告已过期、触发来源与最后已知急停已锁存
    tm.current().byTestId.get("topo-computer-2").props.onClick();
    await tm.flush();
    assert.ok(tm.current().byTestId.has("topo-inspector-stale"));
    assert.ok(tm.current().byTestId.has("topo-inspector-robot-stale"));
    assert.ok(tm.current().byTestId.has("topo-inspector-emergency-origin"));
    assert.ok(tm.current().byTestId.has("topo-inspector-emergency-last-known"));
    assert.match(tm.current().html, /最后已知：已锁存/);

    // 英文模式零中文泄漏
    tm.rerender({ model: topo, forcedWidth: 823 }, "en");
    assert.equal(mod.hasCJK(tm.current().html), false, `remoteEvidenceStale 英文模式泄漏中文：${tm.current().html.match(/[\u2e80-\u9fff]+/g)}`);
    assert.match(tm.current().html, /Stale remote evidence/);
    assert.match(tm.current().html, /Origin: Dropped-Peer \(#2\)/);
    assert.equal(/All Stopped|Remote Reset|Clear E-Stop/i.test(tm.current().html), false);
    tm.unmount();
  });

  await t.test("24. MSRM v2 房间级急停徽章与触发源展示、freshHeartbeat 远端锁存与 6 台全未分配圆圈布局", async () => {
    const view = {
      schemaVersion: 2,
      protocol: "msrm-v2",
      roomID: "18446744073709551601",
      roomCode: "000777",
      revision: "200",
      localMemberID: 1,
      source: "v2Authority",
      updatedAtMs: "1797240030000",
      stale: false,
      members: [
        {
          memberID: 1,
          isHost: true,
          device: { deviceID: "11111111-2222-4333-8444-555555555601", displayName: "Host-Alpha", os: { family: "macOS", version: "15.4", distribution: null } },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "localDirect", updatedAtMs: "1797240030000", stale: false },
          roomLinks: [2, 3, 4, 5, 6].map((id) => ({ peerMemberID: id, kind: "ethernet", state: "available", updatedAtMs: "1797240030000", stale: false })),
          robot: { connection: "connected", linkKind: "ethernet", evidence: "localDirect", updatedAtMs: "1797240030000", stale: false },
          emergency: { state: "latched", originMemberID: 2, incidentSequence: "18446744073709551600", evidence: "localDirect", updatedAtMs: "1797240030000", stale: false, lastKnownState: "latched" },
        },
        {
          memberID: 2,
          isHost: false,
          device: { deviceID: "11111111-2222-4333-8444-555555555602", displayName: "Peer-Bravo", os: { family: "windows", version: "10.0.22631", distribution: null } },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "freshHeartbeat", updatedAtMs: "1797240030000", stale: false },
          roomLinks: [{ peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240030000", stale: false }],
          robot: { connection: "connected", linkKind: "wifi", evidence: "hostReport", updatedAtMs: "1797240030000", stale: false },
          emergency: { state: "latched", originMemberID: 2, incidentSequence: "18446744073709551600", evidence: "freshHeartbeat", updatedAtMs: "1797240030000", stale: false, lastKnownState: "latched" },
        },
        {
          memberID: 3,
          isHost: false,
          device: { deviceID: "11111111-2222-4333-8444-555555555603", displayName: "Peer-Charlie", os: { family: "linux", version: "24.04", distribution: "ubuntu" } },
          station: null,
          ready: false,
          presence: { state: "offline", evidence: "hostReport", updatedAtMs: "1797240020000", stale: false },
          roomLinks: [{ peerMemberID: 1, kind: "ethernet", state: "down", updatedAtMs: "1797240020000", stale: false }],
          robot: { connection: "unknown", linkKind: "unknown", evidence: "staleReport", updatedAtMs: "1797240020000", stale: true },
          emergency: { state: "unknown", originMemberID: 2, incidentSequence: "18446744073709551600", evidence: "staleReport", updatedAtMs: "1797240020000", stale: true, lastKnownState: "latched" },
        },
        {
          memberID: 4,
          isHost: false,
          device: { deviceID: null, displayName: "Peer-Delta", os: { family: "unknown", version: null, distribution: null } },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "hostReport", updatedAtMs: "1797240030000", stale: false },
          roomLinks: [{ peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240030000", stale: false }],
          robot: { connection: "unknown", linkKind: "unknown", evidence: "unavailable", updatedAtMs: null, stale: false },
          emergency: { state: "unknown", originMemberID: null, incidentSequence: null, evidence: "unavailable", updatedAtMs: null, stale: false, lastKnownState: null },
        },
        {
          memberID: 5,
          isHost: false,
          device: { deviceID: "11111111-2222-4333-8444-555555555605", displayName: "Peer-Echo", os: { family: "windows", version: "10.0.19045", distribution: null } },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "hostReport", updatedAtMs: "1797240030000", stale: false },
          roomLinks: [{ peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240030000", stale: false }],
          robot: { connection: "disconnected", linkKind: "unknown", evidence: "hostReport", updatedAtMs: "1797240030000", stale: false },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "hostReport", updatedAtMs: "1797240030000", stale: false, lastKnownState: "notLatched" },
        },
        {
          memberID: 6,
          isHost: false,
          device: { deviceID: "11111111-2222-4333-8444-555555555606", displayName: "Peer-Foxtrot", os: { family: "linux", version: "42", distribution: "fedora" } },
          station: null,
          ready: false,
          presence: { state: "online", evidence: "hostReport", updatedAtMs: "1797240030000", stale: false },
          roomLinks: [{ peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240030000", stale: false }],
          robot: { connection: "disconnected", linkKind: "unknown", evidence: "hostReport", updatedAtMs: "1797240030000", stale: false },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "hostReport", updatedAtMs: "1797240030000", stale: false, lastKnownState: "notLatched" },
        },
      ],
    };

    const room = makeRoom({ role: "host", stage: "hosting", roomCode: "000777", link: "connected", view });
    const topo = mod.RoomTopology.buildLiveRoomTopology(room, makeStatus({ estopLatched: true, room }));
    assert.equal(topo.members.every((m) => m.station === null), true, "6 台电脑均处于未分配圆圈");
    assert.equal(mod.RoomTopology.classifyEmergencyDisplay(topo.members.find((m) => m.id === 2)), "remoteLatched", "freshHeartbeat 急停锁存应归类为 remoteLatched");

    const summary = mod.RoomTopology.summarizeRoomTopologySafety(topo);
    assert.equal(summary.hasRoomWideEstop, true);
    assert.deepEqual(summary.activeOrigins, [{ memberId: 2, displayName: "Peer-Bravo" }]);
    assert.deepEqual(summary.incidentSequences, ["18446744073709551600"]);

    const outZh = render(mod.PracticeRoomTopology, { model: topo, forcedWidth: 823 }, "zh");
    assert.ok(outZh.byTestId.has("topo-estop-room-badge"));
    assert.ok(outZh.byTestId.has("topo-estop-origin"));
    assert.match(outZh.html, /触发来源：Peer-Bravo \(#2\)/);
    assert.match(outZh.html, /事件 #18446744073709551600/);
    assert.equal(outZh.byTestId.get("topo-computer-2").props["data-emergency-origin"], "true");
    assert.equal(outZh.byTestId.get("topo-computer-1").props["data-emergency-origin"], "false");
    for (let id = 1; id <= 6; id += 1) {
      assert.equal(outZh.byTestId.get(`topo-computer-${id}`).props["data-station"], "unassigned");
    }

    const outEn = render(mod.PracticeRoomTopology, { model: topo, forcedWidth: 823 }, "en");
    assert.equal(mod.hasCJK(outEn.html), false, `v2 房间急停英文模式泄漏中文：${outEn.html.match(/[\u2e80-\u9fff]+/g)}`);
    assert.match(outEn.html, /Room E-Stop Active/);
    assert.match(outEn.html, /Origin: Peer-Bravo \(#2\)/);
    assert.match(outEn.html, /Incident #18446744073709551600/);
  });

  await t.test("25. 纵深防御（#611 + #629）：v2 房主失联/重连或 stale=true 时即便残留旧 ready=true 也全部清除，且远端与链路降级为过期", () => {
    const retainedV2View = {
      schemaVersion: 2,
      protocol: "msrm-v2",
      roomID: "90071992547409970",
      roomCode: "004218",
      revision: "44",
      localMemberID: 3,
      source: "v2Authority",
      updatedAtMs: "1797240040000",
      stale: false,
      members: [
        {
          memberID: 1,
          isHost: true,
          device: { deviceID: "11111111-1111-4111-8111-111111111111", displayName: "Host", os: { family: "macOS", version: "15.4", distribution: null } },
          station: 0,
          ready: true,
          presence: { state: "online", evidence: "freshHeartbeat", updatedAtMs: "1797240040000", stale: false },
          roomLinks: [{ peerMemberID: 3, kind: "ethernet", state: "available", updatedAtMs: "1797240040000", stale: false }],
          robot: { connection: "connected", linkKind: "ethernet", evidence: "hostReport", updatedAtMs: "1797240040000", stale: false },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "hostReport", updatedAtMs: "1797240040000", stale: false, lastKnownState: "notLatched" },
        },
        {
          memberID: 2,
          isHost: false,
          device: { deviceID: "22222222-2222-4222-8222-222222222222", displayName: "Peer-2", os: { family: "windows", version: "10.0.22631", distribution: null } },
          station: 3,
          ready: true,
          presence: { state: "online", evidence: "hostReport", updatedAtMs: "1797240040000", stale: false },
          roomLinks: [],
          robot: { connection: "connected", linkKind: "wifi", evidence: "hostReport", updatedAtMs: "1797240040000", stale: false },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "hostReport", updatedAtMs: "1797240040000", stale: false, lastKnownState: "notLatched" },
        },
        {
          memberID: 3,
          isHost: false,
          device: { deviceID: "33333333-3333-4333-8333-333333333333", displayName: "Local-3", os: { family: "linux", version: "24.04", distribution: "ubuntu" } },
          station: 4,
          ready: true,
          presence: { state: "online", evidence: "localDirect", updatedAtMs: "1797240040000", stale: false },
          roomLinks: [{ peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240040000", stale: false }],
          robot: { connection: "connected", linkKind: "ethernet", evidence: "localDirect", updatedAtMs: "1797240040000", stale: false },
          emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "localDirect", updatedAtMs: "1797240040000", stale: false, lastKnownState: "notLatched" },
        },
      ],
    };

    const runCase = (stage, viewStale) => {
      const room = makeRoom({
        role: "member",
        stage,
        memberID: 3,
        roomCode: "004218",
        link: stage === "inRoom" ? "connected" : "waiting",
        ready: { consent: true, canReady: false, refusal: "hostLost" },
        view: { ...retainedV2View, stale: viewStale },
      });
      return mod.RoomTopology.buildLiveRoomTopology(room, makeStatus({ commState: "connected", room }));
    };

    // 正常对照：房主证据新鲜时三方 Ready 均保留
    const freshTopo = runCase("inRoom", false);
    assert.deepEqual(freshTopo.members.map((m) => m.isReady), [true, true, true]);
    assert.equal(freshTopo.isStale, false);

    // 房主失联 / 重连 / 视图过期：即便旧 view 里仍残留 ready=true，也必须全部清零，远端降级为 unknown+stale，本机直采保留
    for (const [stage, viewStale] of [["hostLost", false], ["rejoining", false], ["inRoom", true]]) {
      const staleTopo = runCase(stage, viewStale);
      assert.equal(staleTopo.isStale, true, `${stage}/stale=${viewStale} 应标记整体 stale`);
      assert.deepEqual(staleTopo.members.map((m) => m.isReady), [false, false, false], `${stage}/stale=${viewStale} 不得保留任何旧 Ready`);
      for (const remote of staleTopo.members.filter((m) => !m.isLocal)) {
        assert.equal(remote.presenceState, "unknown");
        assert.equal(remote.robotState, "unknown");
        assert.equal(remote.emergencyState, "unknown");
        assert.equal(remote.remoteEvidenceStale, true);
      }
      const local = staleTopo.members.find((m) => m.isLocal);
      assert.equal(local.presenceState, "online");
      assert.equal(local.robotState, "connected");
      assert.equal(local.remoteEvidenceStale, false);
      assert.equal(staleTopo.peerLinks.every((l) => l.stale === true), true, "房主失联时全部边应标记 stale");
    }
  });
});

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
    ramUsedBytes: null,
    ramTotalBytes: null,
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

  globalThis.__MDS_ROOM_TEST_HOST__ = {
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
    export * as Room from "./room";
    export { derive } from "./status";
    export { forceLanguage, t, hasCJK } from "./i18n";
    export { Sidebar } from "./shell/Sidebar";
    export { SafetyBar } from "./shell/SafetyBar";
    export { OperationPage } from "./pages/OperationPage";
    export { SetupPage } from "./pages/SetupPage";
    export { PracticeRoomPage } from "./pages/PracticeRoomPage";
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
                  const R = globalThis.__MDS_ROOM_TEST_HOST__.react;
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

  function setInvokeHandler(fn) {
    invokeHandler = fn ?? (() => Promise.resolve({ ok: true, room: makeRoom(), interfaces: [] }));
  }

  return { mod, render, invokeCalls, setInvokeHandler };
}

// ============================================================================
// ① 静态结构与源码守卫（无 node_modules 也可运行）
// ============================================================================

test("静态守卫：无预览标/演示假面板，联盟色用语义 token，全部 Symbol 均已导出", () => {
  const pageSrc = readFileSync(path.join(WEB_SRC, "pages", "PracticeRoomPage.tsx"), "utf8");
  const cssSrc = readFileSync(path.join(WEB_SRC, "pages", "PracticeRoom.css"), "utf8");
  const sidebarSrc = readFileSync(path.join(WEB_SRC, "shell", "Sidebar.tsx"), "utf8");
  const manifest = JSON.parse(readFileSync(path.join(WEB_SRC, "assets", "symbols", "symbols.json"), "utf8"));

  // 无旧版预览残余
  assert.doesNotMatch(pageSrc, /本地 UI 预览|模拟房主开始|本地演示控制|advanceDemo|simulateHostStart/);
  // 联盟色遵循软件语义色，禁止硬编码 FIRST Avatar 色
  assert.match(cssSrc, /var\(--alliance-red\)/);
  assert.match(cssSrc, /var\(--alliance-blue\)/);
  assert.doesNotMatch(cssSrc, /#0066b3|#ed1c24/i);

  // 所有 Symbol 均在 symbols.json 清单内
  for (const [label, src] of [["PracticeRoomPage.tsx", pageSrc], ["Sidebar.tsx", sidebarSrc]]) {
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

test("静态守卫：room.ts 覆盖 room.rs 的全部 16 条命令名", () => {
  const rustSrc = readFileSync(path.join(APP_DIR, "src-tauri", "src", "room.rs"), "utf8");
  const roomTsSrc = readFileSync(path.join(WEB_SRC, "room.ts"), "utf8");
  const rustCommands = parseAsyncRoomCommands(rustSrc);
  assert.equal(rustCommands.size, 16, "app/src-tauri/src/room.rs 应声明 16 条 room_* 命令");
  for (const cmd of rustCommands.keys()) {
    assert.ok(roomTsSrc.includes(`"${cmd}"`), `app/web/src/room.ts 缺少对 ${cmd} 的调用封装`);
  }
});

// ============================================================================
// ② 真实前端编译与 React 渲染回归（依赖 app/node_modules）
// ============================================================================

test("联机第 4 步：真实前端契约、安全门与全状态渲染测试", { skip: !HAS_NODE_MODULES && "缺少 app/node_modules" }, async (t) => {
  const { mod, render, invokeCalls, setInvokeHandler } = await loadRoomHarness();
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
          local: members[1],
          snapshot: { roomCode: "001234", schedule, state: { kind: "lobby" }, members },
          ready: { consent: false, canReady: false, refusal: "hostLost" },
        }),
      })],
    ];

    for (const [label, status] of scenarios) {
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
});

// app/web/tests/ai-control.test.mjs — AI CLI Phase 3 跨平台 Tauri 前端「AI 控制与权限」回归测试（ADR-0025）。
//
// 使用 Node 自带 node:test 与 app 已有依赖（esbuild + react + react-dom/server），不新增第三方包。
// 覆盖：12 条固定 ai_* 命令契约与参数键、策略不传只读摘要与 null、Phase 3 真机硬锁、人工显式提交、
// 权限放宽/收紧分类、实时会话与租约倒计时、人工审批队列与过期/安全门拦截、虚拟输入原始/限幅/实发对照、
// 实体输入仲裁、NT4 写入历史、不可信文本转义与防注入、审计分页与 JSONL 导出、CLI 健康检查与安装卸载、
// 跨页常驻徽章与导航入口、异常状态（加载失败/过期快照/断联/拒绝/CLI 缺失）及英文模式零中文泄漏。
//
// 运行：node --test app/web/tests/ai-control.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APP_DIR = path.resolve(__dirname, "..", "..");
const WEB_SRC = path.join(APP_DIR, "web", "src");
const RUST_SRC = path.join(APP_DIR, "src-tauri", "src");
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

function parseAsyncAICommands(src) {
  const commands = new Map();
  const re = /#\[tauri::command\(async\)\]\s*pub\s+fn\s+(ai_\w+)\s*\(([^)]*)\)/g;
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
      if (paramType.includes("State<") || paramType.includes("WebviewWindow")) continue;
      keys.push(rustSnakeToTauriCamel(paramName));
    }
    commands.set(name, keys);
  }
  return commands;
}

function makeStatus(overrides = {}) {
  return {
    team: 1234,
    commState: "connected",
    host: "127.0.0.1",
    enabled: false,
    estopLatched: false,
    mode: 0,
    alliance: 0,
    enableRefused: null,
    watchdogTripped: false,
    autoDisabledReason: null,
    lossPercent: 0,
    rttMillis: 1,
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
    ...overrides,
  };
}

function makeGuardrails(overrides = {}) {
  return {
    allowRealRobot: false,
    maxEnableDurationSeconds: 300,
    leaseIntervalSeconds: 1,
    maxStickMagnitude: 0.5,
    allowedModes: ["teleop", "autonomous", "test"],
    allowVirtualInput: true,
    allowNT4Write: true,
    nt4WritePrefixAllowlist: ["/Tuning/"],
    requirePerEnableApproval: true,
    allowRestartRobotCode: false,
    allowRebootRoboRIO: false,
    idleRevokeSeconds: 600,
    ...overrides,
  };
}

function makeSnapshot(overrides = {}) {
  const level = overrides.policy?.level ?? "simOnly";
  const guardrails = makeGuardrails(overrides.policy?.guardrails);
  const { policy: policyOverride, lease: leaseOverride, safety: safetyOverride, ...rest } = overrides;
  return {
    paused: false,
    sessions: [],
    listening: true,
    owner: null,
    lastCommand: null,
    lastStop: null,
    pending: [],
    target: "127.0.0.1",
    virtualInput: { neutral: true, activeSlots: [] },
    inputHistory: [],
    ntWrites: [],
    arbitration: "neutral",
    ...rest,
    policy: {
      level,
      levelSummary: "Simulation only",
      guardrails,
      allows: { attach: level !== "off", read: level !== "off", control: level === "simOnly" || level === "askBeforeAct", realRobot: false },
      ...(policyOverride ?? {}),
    },
    lease: {
      configuredLevel: level,
      effectiveLevel: level,
      idleDowngraded: false,
      breakerRejectionsInWindow: 0,
      ...(leaseOverride ?? {}),
    },
    safety: {
      enabled: false,
      connected: true,
      mode: 0,
      lease: null,
      lastEnd: null,
      virtualInput: { neutral: true, activeSlots: [] },
      globalStopReady: true,
      estop: false,
      remoteEstop: false,
      watchdogHealthy: true,
      monitored: true,
      loopback: true,
      paused: false,
      ...(safetyOverride ?? {}),
    },
  };
}

function makeCLIHealth(overrides = {}) {
  return {
    installed: true,
    binaryAvailable: true,
    onPath: true,
    shadowed: false,
    healthy: true,
    pathIssue: null,
    listening: true,
    tokenReady: true,
    authenticatedSessions: 1,
    ...overrides,
  };
}

async function loadAIHarness() {
  const esbuild = await import(pathToFileURL(path.join(NODE_MODULES, "esbuild", "lib", "main.js")).href);
  const react = (await import(pathToFileURL(path.join(NODE_MODULES, "react", "index.js")).href)).default;
  const reactJsxRuntime = (await import(pathToFileURL(path.join(NODE_MODULES, "react", "jsx-runtime.js")).href)).default;
  const reactDomServer = (await import(pathToFileURL(path.join(NODE_MODULES, "react-dom", "server.node.js")).href)).default;

  const invokeCalls = [];
  let invokeHandler = () => Promise.resolve({ ok: true, data: makeSnapshot() });
  let recordedElements = new Map();
  let recordedAuditRows = [];
  let activeHookState = null;

  const hooks = {
    createContext: react.createContext,
    useContext(ctx) {
      if (!activeHookState) return react.useContext(ctx);
      return ctx && typeof ctx === "object" && "_currentValue" in ctx ? ctx._currentValue : undefined;
    },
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
      if (!(idx in st.hooks)) st.hooks[idx] = { current: initial };
      return st.hooks[idx];
    },
    useMemo(factory, deps) {
      if (!activeHookState) return react.useMemo(factory, deps);
      const st = activeHookState;
      const idx = st.cursor++;
      const prev = st.hooks[idx];
      if (!prev || !deps || !prev.deps || deps.length !== prev.deps.length || deps.some((d, i) => !Object.is(d, prev.deps[i]))) {
        const value = factory();
        st.hooks[idx] = { value, deps };
        return value;
      }
      return prev.value;
    },
    useCallback(fn, deps) {
      return hooks.useMemo(() => fn, deps);
    },
    useEffect(effect, deps) {
      if (!activeHookState) return react.useEffect(effect, deps);
      const st = activeHookState;
      const idx = st.cursor++;
      const prev = st.hooks[idx];
      const changed = !prev || !deps || !prev.deps || deps.length !== prev.deps.length || deps.some((d, i) => !Object.is(d, prev.deps[i]));
      if (changed) {
        st.pendingEffects.push(() => {
          if (prev?.cleanup) prev.cleanup();
          const cleanup = effect();
          st.hooks[idx] = { deps, cleanup: typeof cleanup === "function" ? cleanup : null };
        });
      }
    },
  };

  function recordNode(type, props, key) {
    if (props && typeof props["data-testid"] === "string") {
      recordedElements.set(props["data-testid"], { type, props, key });
      if (type === "tr" && props["data-testid"].startsWith("ai-audit-row-")) {
        recordedAuditRows.push({ testId: props["data-testid"], key, seq: props["data-audit-seq"] });
      }
    }
  }

  globalThis.__MDS_AI_TEST_HOST__ = {
    react,
    hooks,
    jsxRuntime: {
      Fragment: reactJsxRuntime.Fragment,
      jsx(type, props, key) {
        recordNode(type, props, key);
        return reactJsxRuntime.jsx(type, props, key);
      },
      jsxs(type, props, key) {
        recordNode(type, props, key);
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
    export * from "./ai";
    export * from "./aiHost";
    export { derive } from "./status";
    export { forceLanguage, t, hasCJK } from "./i18n";
    export { referenceAIFixture, referenceStatus } from "./reference";
    export { Sidebar } from "./shell/Sidebar";
    export { StatusBar } from "./shell/StatusBar";
    export { AIControlPage } from "./pages/AIControlPage";
  `;

  const result = await esbuild.build({
    stdin: { contents: entrySource, resolveDir: WEB_SRC, loader: "tsx" },
    bundle: true,
    write: false,
    format: "esm",
    platform: "node",
    jsx: "automatic",
    plugins: [
      {
        name: "mds-ai-test-stubs",
        setup(build) {
          build.onResolve({ filter: /^react$/ }, () => ({ path: "react", namespace: "mds-stub" }));
          build.onResolve({ filter: /^react\/jsx-runtime$/ }, () => ({ path: "jsx-runtime", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/core$/ }, () => ({ path: "tauri-core", namespace: "mds-stub" }));
          build.onResolve({ filter: /^@tauri-apps\/api\/event$/ }, () => ({ path: "tauri-event", namespace: "mds-stub" }));
          build.onResolve({ filter: /\.css$/ }, (args) => ({ path: args.path, namespace: "mds-empty" }));
          build.onResolve({ filter: /\.(png|svg|jpg|webp)$/ }, (args) => ({ path: args.path, namespace: "mds-asset" }));
          build.onResolve({ filter: /\/symbols\/Symbol(\.tsx)?$/ }, () => ({ path: "symbol", namespace: "mds-stub" }));

          build.onLoad({ filter: /.*/, namespace: "mds-empty" }, () => ({ contents: "", loader: "js" }));
          build.onLoad({ filter: /.*/, namespace: "mds-asset" }, () => ({ contents: 'export default "";', loader: "js" }));
          build.onLoad({ filter: /^react$/, namespace: "mds-stub" }, () => ({
            contents: `
              const H = globalThis.__MDS_AI_TEST_HOST__.hooks;
              export default globalThis.__MDS_AI_TEST_HOST__.react;
              export const createContext = H.createContext;
              export const useContext = H.useContext;
              export const useState = H.useState;
              export const useEffect = H.useEffect;
              export const useRef = H.useRef;
              export const useMemo = H.useMemo;
              export const useCallback = H.useCallback;
            `,
            loader: "js",
          }));
          build.onLoad({ filter: /^jsx-runtime$/, namespace: "mds-stub" }, () => ({
            contents: `
              export const Fragment = globalThis.__MDS_AI_TEST_HOST__.jsxRuntime.Fragment;
              export const jsx = globalThis.__MDS_AI_TEST_HOST__.jsxRuntime.jsx;
              export const jsxs = globalThis.__MDS_AI_TEST_HOST__.jsxRuntime.jsxs;
            `,
            loader: "js",
          }));
          build.onLoad({ filter: /^tauri-core$/, namespace: "mds-stub" }, () => ({
            contents: `export const invoke = (...a) => globalThis.__MDS_AI_TEST_HOST__.invoke(...a);`,
            loader: "js",
          }));
          build.onLoad({ filter: /^tauri-event$/, namespace: "mds-stub" }, () => ({
            contents: `export const listen = (...a) => globalThis.__MDS_AI_TEST_HOST__.listen(...a);`,
            loader: "js",
          }));
          build.onLoad({ filter: /^symbol$/, namespace: "mds-stub" }, () => ({
            contents: `
              import { jsx } from "react/jsx-runtime";
              export function Symbol({ name }) { return jsx("span", { "data-symbol": name }); }
            `,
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
    recordedElements = new Map();
    recordedAuditRows = [];
    const html = reactDomServer.renderToStaticMarkup(react.createElement(Component, props));
    return { html, byTestId: recordedElements, auditRows: [...recordedAuditRows] };
  }

  function mount(Component, initialProps, lang = "zh") {
    const state = { hooks: [], cursor: 0, dirty: false, pendingEffects: [] };
    let currentProps = initialProps;
    let lastHtml = "";
    let lastByTestId = new Map();
    let lastAuditRows = [];

    function flush() {
      mod.forceLanguage(lang);
      for (let pass = 0; pass < 8; pass += 1) {
        state.cursor = 0;
        state.dirty = false;
        state.pendingEffects = [];
        recordedElements = new Map();
        recordedAuditRows = [];
        activeHookState = state;
        let tree;
        try {
          tree = Component(currentProps);
        } finally {
          activeHookState = null;
        }
        lastHtml = reactDomServer.renderToStaticMarkup(tree);
        lastByTestId = recordedElements;
        lastAuditRows = [...recordedAuditRows];
        const effects = state.pendingEffects;
        state.pendingEffects = [];
        for (const fn of effects) fn();
        if (!state.dirty) break;
      }
      return { html: lastHtml, byTestId: lastByTestId, auditRows: lastAuditRows };
    }

    flush();

    return {
      get html() { return lastHtml; },
      get byTestId() { return lastByTestId; },
      get auditRows() { return lastAuditRows; },
      rerender(nextProps = currentProps) {
        currentProps = nextProps;
        return flush();
      },
      async act(fn) {
        await fn();
        for (let round = 0; round < 3; round += 1) {
          await Promise.resolve();
          await Promise.resolve();
          flush();
        }
        return { html: lastHtml, byTestId: lastByTestId, auditRows: lastAuditRows };
      },
      unmount() {
        for (const h of state.hooks) {
          if (h && typeof h.cleanup === "function") h.cleanup();
        }
      },
    };
  }

  function setInvokeHandler(fn) {
    invokeHandler = fn;
  }

  return { mod, render, mount, invokeCalls, setInvokeHandler };
}

// ============================================================================
// ① 静态结构与安全边界守卫（无 node_modules 也可运行）
// ============================================================================

test("静态守卫：ai.ts 与 ai.rs 的全部 12 条固定命令及参数键逐字一致，无通用透传或危险 HTML/eval", () => {
  const aiRs = readFileSync(path.join(RUST_SRC, "ai.rs"), "utf8");
  const libRs = readFileSync(path.join(RUST_SRC, "lib.rs"), "utf8");
  const aiTs = readFileSync(path.join(WEB_SRC, "ai.ts"), "utf8");
  const aiHostTsx = readFileSync(path.join(WEB_SRC, "aiHost.tsx"), "utf8");
  const pageTsx = readFileSync(path.join(WEB_SRC, "pages", "AIControlPage.tsx"), "utf8");
  const statusBarTsx = readFileSync(path.join(WEB_SRC, "shell", "StatusBar.tsx"), "utf8");
  const sidebarTsx = readFileSync(path.join(WEB_SRC, "shell", "Sidebar.tsx"), "utf8");

  const rustCommands = parseAsyncAICommands(aiRs);
  assert.equal(rustCommands.size, 12, "app/src-tauri/src/ai.rs 必须恰好导出 12 条固定命令");

  for (const [cmd, expectedKeys] of rustCommands.entries()) {
    assert.ok(libRs.includes(`ai::${cmd}`), `lib.rs 未注册 ai::${cmd}`);
    assert.ok(aiTs.includes(`"${cmd}"`), `ai.ts 缺少固定命令 ${cmd}`);
    for (const key of expectedKeys) {
      assert.ok(aiTs.includes(key), `ai.ts 缺少命令 ${cmd} 的参数键 ${key}`);
    }
  }

  // 禁止危险渲染、代码执行与越权方法
  for (const [name, src] of [
    ["ai.ts", aiTs],
    ["aiHost.tsx", aiHostTsx],
    ["AIControlPage.tsx", pageTsx],
    ["StatusBar.tsx", statusBarTsx],
  ]) {
    assert.doesNotMatch(src, /dangerouslySetInnerHTML|innerHTML|\beval\s*\(|new Function/, `${name} 不得使用危险 HTML/eval`);
    assert.doesNotMatch(src, /ds_core_ai_call|estop_reset|policy_set/, `${name} 不得包含通用透传或禁止方法`);
    assert.doesNotMatch(src, /拒绝（审计）|未连接（错误）/, `${name} 不得把内部消歧后缀写进中文源文案`);
  }

  // 校验 AIControlPage / StatusBar / Sidebar 中所有 Symbol 均在 symbols.json 清单内
  const manifest = JSON.parse(readFileSync(path.join(WEB_SRC, "assets", "symbols", "symbols.json"), "utf8"));
  for (const [label, src] of [
    ["AIControlPage.tsx", pageTsx],
    ["StatusBar.tsx", statusBarTsx],
    ["Sidebar.tsx", sidebarTsx],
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
  // 校验 StatusBadge 与 deriveAIBadge 使用的 11pt medium 符号
  for (const name of ["cpu", "pause", "timer", "lock.shield", "xmark.circle", "checkmark.circle.fill", "info.circle", "exclamationmark.triangle.fill", "network"]) {
    assert.ok(manifest[`${name}@11-medium`], `11pt 徽章符号 ${name}@11-medium 缺失于 symbols.json`);
  }
  assert.ok(manifest["cpu@14-regular"], "侧栏导航符号 cpu@14-regular 缺失于 symbols.json");
});

// ============================================================================
// ② 完整前端行为与渲染测试（esbuild + React SSR）
// ============================================================================

if (HAS_NODE_MODULES) {
  test("AI Phase 3 前端完整行为、安全门、异常态与双语测试", async (t) => {
    const { mod, render, mount, invokeCalls, setInvokeHandler } = await loadAIHarness();

    await t.test("1. 全部 12 条 aiClient 命令入参与 Rust 契约逐字对齐，且畸形/空响应 fail-closed", async () => {
      invokeCalls.length = 0;
      setInvokeHandler(async (cmd) => {
        if (cmd === "ai_audit_page") return { ok: true, data: { records: [], nextBefore: null } };
        if (cmd === "ai_audit_export") return { ok: true, data: { jsonl: "", nextBefore: null } };
        if (cmd.startsWith("ai_cli_")) return { ok: true, data: makeCLIHealth() };
        return { ok: true, data: makeSnapshot() };
      });

      assert.equal((await mod.aiClient.snapshot()).ok, true);
      assert.equal((await mod.aiClient.policyUpdate({ level: "simOnly" })).ok, true);
      assert.equal((await mod.aiClient.listen()).ok, true);
      assert.equal((await mod.aiClient.decide("req-1", true)).ok, true);
      assert.equal((await mod.aiClient.pause()).ok, true);
      assert.equal((await mod.aiClient.resume()).ok, true);
      assert.equal((await mod.aiClient.cutoff()).ok, true);
      assert.equal((await mod.aiClient.auditPage(101, 50)).ok, true);
      assert.equal((await mod.aiClient.auditExport(101, 20)).ok, true);
      assert.equal((await mod.aiClient.cliHealth()).ok, true);
      assert.equal((await mod.aiClient.cliInstall()).ok, true);
      assert.equal((await mod.aiClient.cliUninstall()).ok, true);

      assert.deepEqual(
        invokeCalls.map((c) => c.command),
        [
          "ai_snapshot", "ai_policy_update", "ai_listen", "ai_decide",
          "ai_pause", "ai_resume", "ai_cutoff",
          "ai_audit_page", "ai_audit_export",
          "ai_cli_health", "ai_cli_install", "ai_cli_uninstall",
        ],
      );
      assert.deepEqual(invokeCalls[1].args, { policy: { level: "simOnly" } });
      assert.deepEqual(invokeCalls[3].args, { requestId: "req-1", approve: true });
      assert.deepEqual(invokeCalls[7].args, { before: 101, limit: 50 });
      assert.deepEqual(invokeCalls[8].args, { before: 101, limit: 20 });

      // 畸形/空结果/异常抛出必须 fail-closed
      for (const bad of [null, undefined, {}, { ok: true, data: null }, { ok: true, data: { policy: "bad" } }]) {
        setInvokeHandler(async () => bad);
        const res = await mod.aiClient.snapshot();
        assert.equal(res.ok, false);
        assert.equal(res.error.code, "INVALID_RESPONSE");
      }
      setInvokeHandler(async () => { throw new Error("bridge offline"); });
      const errRes = await mod.aiClient.snapshot();
      assert.equal(errRes.ok, false);
      assert.equal(errRes.error.code, "IPC_ERROR");
    });

    await t.test("2. buildPolicyInput 与 classifyPolicyChange：不传只读摘要或 null，真机与高危维护永为 false", () => {
      const offPayload = mod.buildPolicyInput({ level: "off", guardrails: makeGuardrails() });
      assert.deepEqual(offPayload, { level: "off" });

      const stdReadOnly = mod.buildPolicyInput({ level: "readOnly", guardrails: mod.presetGuardrails("readOnly") });
      assert.deepEqual(stdReadOnly, { level: "readOnly" });

      const customPayload = mod.buildPolicyInput({
        level: "simOnly",
        guardrails: makeGuardrails({
          allowRealRobot: true,
          allowRestartRobotCode: true,
          allowRebootRoboRIO: true,
          allowedModes: ["teleop", "practice"],
          nt4WritePrefixAllowlist: [" /Tuning/ ", "/SmartDashboard/", "/Tuning/"],
        }),
      });
      assert.equal("levelSummary" in customPayload, false);
      assert.equal("allows" in customPayload, false);
      assert.equal(customPayload.guardrails.allowRealRobot, false);
      assert.equal(customPayload.guardrails.allowRestartRobotCode, false);
      assert.equal(customPayload.guardrails.allowRebootRoboRIO, false);
      assert.deepEqual(customPayload.guardrails.allowedModes, ["teleop"]);
      assert.deepEqual(customPayload.guardrails.nt4WritePrefixAllowlist, ["/SmartDashboard/", "/Tuning/"]);

      // 放宽/收紧分类
      const simSnap = makeSnapshot({ policy: { level: "simOnly", guardrails: makeGuardrails({ maxStickMagnitude: 0.5, nt4WritePrefixAllowlist: ["/Tuning/"] }) } });
      const tightenMag = mod.classifyPolicyChange(simSnap.policy, { level: "simOnly", guardrails: makeGuardrails({ maxStickMagnitude: 0.25, nt4WritePrefixAllowlist: ["/Tuning/"] }) });
      assert.equal(tightenMag.isTightening, true);
      assert.equal(tightenMag.isRelaxation, false);

      const relaxClearPrefix = mod.classifyPolicyChange(simSnap.policy, { level: "simOnly", guardrails: makeGuardrails({ maxStickMagnitude: 0.5, nt4WritePrefixAllowlist: [] }) });
      assert.equal(relaxClearPrefix.isRelaxation, true);

      const standardRevoke = mod.classifyPolicyChange(simSnap.policy, { level: "readOnly", guardrails: mod.presetGuardrails("readOnly") });
      assert.equal(standardRevoke.isStandardRevoke, true);
      assert.equal(standardRevoke.isRelaxation, false);

      const idleRestore = mod.classifyPolicyChange(simSnap.policy, { level: "simOnly", guardrails: simSnap.policy.guardrails }, "readOnly");
      assert.equal(idleRestore.changed, true);
      assert.equal(idleRestore.isRelaxation, true);
    });

    await t.test("3. 权限配置与显式提交：真机档位/勾选框硬禁用，本地编辑不自动下发，点击应用才发 ai_policy_update", async () => {
      invokeCalls.length = 0;
      const initial = makeSnapshot({ policy: { level: "off", guardrails: mod.presetGuardrails("off") }, listening: false });
      const updated = makeSnapshot({ policy: { level: "simOnly", guardrails: mod.presetGuardrails("simOnly") }, listening: false });
      const listeningSnap = makeSnapshot({ policy: { level: "simOnly", guardrails: mod.presetGuardrails("simOnly") }, listening: true });

      setInvokeHandler(async (cmd) => {
        if (cmd === "ai_policy_update") return { ok: true, data: updated };
        if (cmd === "ai_listen") return { ok: true, data: listeningSnap };
        if (cmd === "ai_audit_page") return { ok: true, data: { records: [], nextBefore: null } };
        if (cmd === "ai_cli_health") return { ok: true, data: makeCLIHealth({ listening: false, tokenReady: false }) };
        return { ok: true, data: initial };
      });

      let currentSnap = initial;
      const makeHost = () => ({
        snapshot: currentSnap,
        loading: false,
        stale: false,
        staleSeconds: 0,
        lastUpdatedAt: Date.now(),
        loadError: null,
        actionError: null,
        busy: false,
        refresh: async () => undefined,
        applySnapshotResult: () => true,
        runSnapshotAction: async (action) => {
          const res = await action();
          if (res.ok) currentSnap = res.data;
          return res;
        },
        clearActionError: () => undefined,
      });

      const status = makeStatus();
      const page = mount(mod.AIControlPage, { status, derived: mod.derive(status), hostOverride: makeHost() }, "zh");

      // 真机档位与高危勾选必须禁用
      assert.equal(page.byTestId.get("ai-level-benchTuning")?.props.disabled, true);
      assert.equal(page.byTestId.get("ai-level-fullAccess")?.props.disabled, true);
      assert.equal(page.byTestId.get("ai-guard-allow-real-robot")?.props.disabled, true);
      assert.equal(page.byTestId.get("ai-guard-restart-code")?.props.disabled, true);
      assert.equal(page.byTestId.get("ai-guard-reboot-rio")?.props.disabled, true);
      assert.equal(page.byTestId.get("ai-guard-mode-practice")?.props.disabled, true);
      // Off 态不能启动监听
      assert.equal(page.byTestId.get("ai-listen")?.props.disabled, true);

      // 仅点击档位卡片只修改草稿，绝不自动发 ai_policy_update
      await page.act(() => {
        page.byTestId.get("ai-level-simOnly").props.onClick();
      });
      assert.equal(invokeCalls.filter((c) => c.command === "ai_policy_update").length, 0, "点击档位不得静默自动提交策略");

      // 显式点击「应用权限策略」才触发 ai_policy_update
      await page.act(async () => {
        await page.byTestId.get("ai-apply-policy").props.onClick();
      });
      const policyCall = invokeCalls.find((c) => c.command === "ai_policy_update");
      assert.ok(policyCall, "点击应用策略后应调用 ai_policy_update");
      assert.equal(policyCall.args.policy.level, "simOnly");
      assert.equal(policyCall.args.policy.guardrails.allowRealRobot, false);

      // 切到已应用但未监听快照后，显式点击「启动本机监听」
      page.rerender({ status, derived: mod.derive(status), hostOverride: makeHost() });
      assert.equal(page.byTestId.get("ai-listen")?.props.disabled, false);
      await page.act(async () => {
        await page.byTestId.get("ai-listen").props.onClick();
      });
      assert.ok(invokeCalls.some((c) => c.command === "ai_listen"));
      page.unmount();
    });

    await t.test("4. 审批队列：展示不可信文本、单次批准/拒绝/切断，且过期或快照过期/暂停/安全门异常时禁用批准", async () => {
      invokeCalls.length = 0;
      setInvokeHandler(async (cmd) => ({ ok: true, data: makeSnapshot() }));
      const maliciousSession = "cli-<img src=x onerror=alert(1)>\u202Eevil";
      const snap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        pending: [
          {
            id: "req-live-1",
            request: {
              session: maliciousSession,
              method: "enable",
              target: "127.0.0.1",
              params: { mode: "teleop", duration: 5, note: "<script>alert(1)</script>\u001B[31m" },
              leaseId: null,
            },
            rawParamsJson: JSON.stringify({ duration: 5, mode: "teleop", note: "<script>alert(1)</script>\u001B[31m" }),
            rawRequestJson: JSON.stringify({
              method: "enable",
              params: { duration: 5, mode: "teleop", note: "<script>alert(1)</script>\u001B[31m" },
              session: maliciousSession,
              target: "127.0.0.1",
            }),
            secondsRemaining: 18.5,
            untrusted: true,
          },
          {
            id: "req-expired-2",
            request: { session: "s-2", method: "nt.set", target: "127.0.0.1", params: { topic: "/Tuning/kP" }, leaseId: 4 },
            rawParamsJson: JSON.stringify({ topic: "/Tuning/kP" }),
            secondsRemaining: 0,
            untrusted: true,
          },
        ],
      });

      const runCalls = [];
      const baseHost = {
        snapshot: snap,
        loading: false,
        stale: false,
        staleSeconds: 0,
        lastUpdatedAt: Date.now(),
        loadError: null,
        actionError: null,
        busy: false,
        refresh: async () => undefined,
        applySnapshotResult: () => true,
        runSnapshotAction: async (action) => {
          const res = await action();
          runCalls.push(res);
          return res;
        },
        clearActionError: () => undefined,
      };
      const status = makeStatus();
      const view = render(mod.AIControlPage, {
        status, derived: mod.derive(status), hostOverride: baseHost, fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
      }, "zh");

      // 不可信文本已转义，绝不出现未转义 script/img 标签或原始 BiDi/ESC 控制字符
      assert.equal(view.html.includes("<script>"), false);
      assert.equal(view.html.includes("<img src=x"), false);
      assert.equal(view.html.includes("\u202E"), false);
      assert.equal(view.html.includes("\u001B"), false);
      assert.ok(view.html.includes("\\u202E"));
      assert.match(view.html, /\\u001[bB]/);

      // 第一条有效审批可批准，第二条已过期必须禁用批准但允许拒绝/切断
      assert.equal(view.byTestId.get("ai-approve-0")?.props.disabled, false);
      assert.equal(view.byTestId.get("ai-approve-1")?.props.disabled, true);
      assert.equal(view.byTestId.get("ai-reject-1")?.props.disabled, false);

      await view.byTestId.get("ai-approve-0").props.onClick();
      await view.byTestId.get("ai-reject-0").props.onClick();
      await view.byTestId.get("ai-approval-cutoff-0").props.onClick();
      assert.deepEqual(
        invokeCalls.map((c) => [c.command, c.args]),
        [
          ["ai_decide", { requestId: "req-live-1", approve: true }],
          ["ai_decide", { requestId: "req-live-1", approve: false }],
          ["ai_cutoff", undefined],
        ],
      );

      // 快照过期、暂停、实体接管或安全门不就绪时，第一条审批也必须禁用批准，紧急切断保持可用
      for (const badPatch of [
        { stale: true, staleSeconds: 9 },
        { snapshot: { ...snap, paused: true } },
        { snapshot: { ...snap, arbitration: "physical" } },
        { snapshot: { ...snap, safety: { ...snap.safety, globalStopReady: false } } },
        { snapshot: { ...snap, safety: { ...snap.safety, loopback: false } } },
      ]) {
        const blocked = render(mod.AIControlPage, {
          status,
          derived: mod.derive(status),
          hostOverride: { ...baseHost, ...badPatch },
          fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
        }, "zh");
        assert.equal(blocked.byTestId.get("ai-approve-0")?.props.disabled, true);
        assert.equal(blocked.byTestId.get("ai-cutoff")?.props.disabled, false);
      }
    });

    await t.test("5. 虚拟输入原始/限幅/实发对照、实体输入仲裁、NT4 写入历史与暂停/恢复/切断", async () => {
      invokeCalls.length = 0;
      setInvokeHandler(async () => ({ ok: true, data: makeSnapshot() }));
      const snap = makeSnapshot({
        paused: true,
        owner: "s-1",
        lastStop: "human_intervention",
        arbitration: "physical",
        lease: {
          configuredLevel: "simOnly",
          effectiveLevel: "simOnly",
          idleDowngraded: false,
          breakerRejectionsInWindow: 6,
          breakerCoolingSecondsRemaining: 14.2,
          activeLease: { id: 9, mode: "teleop", target: "127.0.0.1", startedAt: 10, renewalDeadline: 11, hardStopAt: 15, requestedDuration: 5 },
          leaseSecondsRemaining: 0.6,
          hardStopSecondsRemaining: 3.1,
        },
        sessions: [
          { id: "s-1", client: { untrusted: true, source: "log.metadata", truncated: true, originalByteCount: 200, text: "agent\u202E" } },
        ],
        inputHistory: [
          {
            id: 1, slot: 0, session: "s-1",
            requested: { axes: [0.95], buttons: "5", povs: [90] },
            applied: { axes: [0.5], buttons: "5", povs: [90] },
            sent: { axes: [0.496], buttons: "5", povs: [90] },
          },
          {
            id: 2, slot: 1, session: "s-1",
            requested: { axes: [0.2], buttons: "0", povs: [-1] },
            applied: { axes: [0.2], buttons: "0", povs: [-1] },
            sent: null,
          },
        ],
        ntWrites: [
          {
            topic: { untrusted: true, source: "nt4.topic", truncated: false, originalByteCount: 10, text: "/Tuning/kP" },
            session: "s-1",
            untrusted: true,
            before: null,
            after: { type: "double", value: 0.42 },
          },
          {
            topic: { untrusted: true, source: "nt4.topic", truncated: false, originalByteCount: 12, text: "/Tuning/note" },
            session: "s-1",
            untrusted: true,
            before: { type: "string", value: { untrusted: true, source: "nt4.string", truncated: false, originalByteCount: 3, text: "old" } },
            after: { type: "string", value: { untrusted: true, source: "nt4.string", truncated: false, originalByteCount: 9, text: "<b>new</b>" } },
          },
        ],
      });
      const host = {
        snapshot: snap, loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(), clearActionError: () => undefined,
      };
      const status = makeStatus();
      const view = render(mod.AIControlPage, {
        status, derived: mod.derive(status), hostOverride: host, fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
      }, "zh");

      assert.ok(view.html.includes("实体手柄接管中（人工优先）"));
      assert.ok(view.html.includes("已限幅"));
      assert.ok(view.html.includes("未观测到发送"));
      assert.ok(view.html.includes("A0:0.95"));
      assert.ok(view.html.includes("A0:0.50"));
      assert.ok(view.html.includes("A0:0.50") && view.html.includes("#1,#3"));
      assert.ok(view.html.includes("/Tuning/kP") && view.html.includes("未知") && view.html.includes("double: 0.42"));
      assert.equal(view.html.includes("<b>new</b>"), false);
      assert.ok(view.html.includes("重试风暴熔断冷却中"));
      // 实体接管中禁止恢复，但暂停与紧急切断可用
      assert.equal(view.byTestId.get("ai-resume")?.props.disabled, true);
      await view.byTestId.get("ai-pause").props.onClick();
      await view.byTestId.get("ai-cutoff").props.onClick();
      assert.deepEqual(invokeCalls.map((c) => c.command), ["ai_pause", "ai_cutoff"]);

      // 解除实体接管且无阻塞时允许显式恢复
      invokeCalls.length = 0;
      const resumable = render(mod.AIControlPage, {
        status, derived: mod.derive(status),
        hostOverride: { ...host, snapshot: { ...snap, arbitration: "neutral" } },
        fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
      }, "zh");
      assert.equal(resumable.byTestId.get("ai-resume")?.props.disabled, false);
      await resumable.byTestId.get("ai-resume").props.onClick();
      assert.deepEqual(invokeCalls.map((c) => c.command), ["ai_resume"]);
    });

    await t.test("6. 审计分页、JSONL 导出与 CLI 健康检查 / 安装 / 卸载及异常状态回退", async () => {
      invokeCalls.length = 0;
      setInvokeHandler(async (cmd, args) => {
        if (cmd === "ai_audit_page") {
          if (args?.before === 100) {
            return {
              ok: true,
              data: {
                nextBefore: null,
                records: [{ seq: 99, time: 1797240000, session: "s-1", action: "mode.set", params: { mode: "teleop" }, decision: "allowed" }],
              },
            };
          }
          return {
            ok: true,
            data: {
              nextBefore: 100,
              records: [{ seq: 100, time: 1797240001, session: "s-1", action: "enable", params: { duration: 5 }, decision: "denied", errorCode: "DENIED_BY_POLICY", reason: "simulation_only" }],
            },
          };
        }
        if (cmd === "ai_audit_export") {
          return {
            ok: true,
            data: {
              jsonl: `${JSON.stringify({ seq: 100, time: 1797240001, session: "s-1", action: "enable", params: { duration: 5 }, decision: "denied", errorCode: "DENIED_BY_POLICY", reason: "simulation_only" })}\n`,
              nextBefore: 100,
            },
          };
        }
        if (cmd === "ai_cli_health") {
          return { ok: true, data: makeCLIHealth({ installed: false, onPath: false, shadowed: true, healthy: false }) };
        }
        if (cmd === "ai_cli_install") {
          return { ok: true, data: makeCLIHealth({ installed: true, onPath: false, shadowed: false, healthy: false }) };
        }
        if (cmd === "ai_cli_uninstall") {
          return { ok: true, data: makeCLIHealth({ installed: false, onPath: true, shadowed: false, healthy: false }) };
        }
        return { ok: true, data: makeSnapshot() };
      });

      const host = {
        snapshot: makeSnapshot(), loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(), clearActionError: () => undefined,
      };
      const status = makeStatus();
      const page = mount(mod.AIControlPage, { status, derived: mod.derive(status), hostOverride: host }, "zh");
      // 等待首屏 mount effect 完成
      await page.act(async () => undefined);
      assert.ok(page.html.includes("#100"));
      assert.ok(page.byTestId.has("ai-cli-path-hint"));
      assert.ok(page.byTestId.has("ai-cli-shadowed-hint"));
      assert.equal(page.byTestId.get("ai-cli-install")?.props.disabled, false);
      assert.equal(page.byTestId.get("ai-cli-uninstall")?.props.disabled, true);

      // 导出当前页 JSONL
      await page.act(async () => {
        await page.byTestId.get("ai-audit-export").props.onClick();
      });
      assert.ok(page.byTestId.has("ai-audit-export-result"));
      assert.ok(invokeCalls.some((c) => c.command === "ai_audit_export"));

      // 翻到下一页（before: 100）
      await page.act(async () => {
        page.byTestId.get("ai-audit-next").props.onClick();
      });
      assert.ok(invokeCalls.some((c) => c.command === "ai_audit_page" && c.args?.before === 100));
      assert.ok(page.html.includes("#99"));
      assert.equal(page.byTestId.get("ai-audit-next")?.props.disabled, true);
      assert.equal(page.byTestId.get("ai-audit-prev")?.props.disabled, false);

      // CLI 安装与卸载
      await page.act(async () => {
        await page.byTestId.get("ai-cli-install").props.onClick();
      });
      assert.equal(page.byTestId.get("ai-cli-uninstall")?.props.disabled, false);
      await page.act(async () => {
        await page.byTestId.get("ai-cli-uninstall").props.onClick();
      });
      assert.ok(invokeCalls.some((c) => c.command === "ai_cli_install"));
      assert.ok(invokeCalls.some((c) => c.command === "ai_cli_uninstall"));
      page.unmount();

      // CLI 二进制缺失与 unsafe_cli_path 异常回退展示（#276 兼容）
      const missingCli = render(mod.AIControlPage, {
        status, derived: mod.derive(status), hostOverride: host,
        fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth({ binaryAvailable: false, installed: false, healthy: false }) },
      }, "zh");
      assert.equal(missingCli.byTestId.get("ai-cli-install")?.props.disabled, true);
      assert.ok(missingCli.byTestId.has("ai-cli-missing-hint"));

      const unsafeCli = render(mod.AIControlPage, {
        status, derived: mod.derive(status), hostOverride: host,
        fixtures: { auditPage: { records: [], nextBefore: null }, cliError: { code: "DENIED_BY_POLICY", reason: "unsafe_cli_path" } },
      }, "zh");
      assert.ok(unsafeCli.byTestId.has("ai-cli-error"));
      assert.ok(unsafeCli.byTestId.has("ai-cli-fallback-diagnostics"));

      // PR #299 (#276) / #304：cli_health 返回结构化 pathIssue 诊断，前端完整解码、展示并保持中英双语与转义安全
      assert.equal(mod.parseCLIHealth(makeCLIHealth({ pathIssue: null }))?.pathIssue, null);
      assert.equal(mod.parseCLIHealth(makeCLIHealth({ pathIssue: "occupied_by_file", healthy: false, installed: false }))?.pathIssue, "occupied_by_file");
      assert.equal(mod.parseCLIHealth({ ...makeCLIHealth(), pathIssue: 123 }), null, "非法类型 pathIssue 必须 fail-closed");

      for (const issue of [
        "occupied_by_file",
        "stale_or_foreign_symlink",
        "insecure_directory_permissions",
        "unsafe_directory",
        "unsafe_cli_path",
      ]) {
        const degradedHealth = makeCLIHealth({
          installed: false,
          binaryAvailable: true,
          onPath: true,
          shadowed: false,
          healthy: false,
          pathIssue: issue,
          listening: true,
          tokenReady: true,
          authenticatedSessions: 2,
        });
        mod.forceLanguage("zh");
        const zhIssueView = render(mod.AIControlPage, {
          status,
          derived: mod.derive(status),
          hostOverride: host,
          fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: degradedHealth },
        }, "zh");
        assert.ok(zhIssueView.byTestId.has("ai-cli-path-issue-hint"), `中文视图应展示 ${issue} 诊断提示`);
        assert.ok(zhIssueView.html.includes("路径异常"), `受管符号链接在 ${issue} 下应标为路径异常`);
        assert.ok(zhIssueView.html.includes("凭据一致"), `${issue} 下仍应保留令牌与监听诊断`);

        mod.forceLanguage("en");
        const enIssueView = render(mod.AIControlPage, {
          status,
          derived: mod.derive(status),
          hostOverride: host,
          fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: degradedHealth },
        }, "en");
        assert.ok(enIssueView.byTestId.has("ai-cli-path-issue-hint"), `英文视图应展示 ${issue} 诊断提示`);
        assert.equal(
          mod.hasCJK(enIssueView.html),
          false,
          `pathIssue=${issue} 英文模式泄漏中文：${JSON.stringify(enIssueView.html.match(/[\u2e80-\u9fff\uff00-\uffef]+/g))}`,
        );
      }
      mod.forceLanguage("zh");
      const unknownIssueView = render(mod.AIControlPage, {
        status,
        derived: mod.derive(status),
        hostOverride: host,
        fixtures: {
          auditPage: { records: [], nextBefore: null },
          cliHealth: makeCLIHealth({ installed: false, healthy: false, pathIssue: "<script>x</script>\u202E" }),
        },
      }, "zh");
      assert.ok(unknownIssueView.byTestId.has("ai-cli-path-issue-hint"));
      assert.equal(unknownIssueView.html.includes("<script>"), false);
      assert.equal(unknownIssueView.html.includes("\u202E"), false);
      assert.ok(unknownIssueView.html.includes("\\u202E"));
    });

    await t.test("7. 跨页常驻 AI 状态徽章、Sidebar 导航与中英双语零中文泄漏", () => {
      const status = makeStatus();
      const derived = mod.derive(status);
      const navigated = [];

      const cases = [
        { name: "loadError", host: { snapshot: null, loading: false, stale: false, loadError: { code: "DENIED_BY_POLICY", reason: "desktop_window_required" } }, zh: "AI 异常", en: "AI Error" },
        { name: "cutoffError", host: { snapshot: makeSnapshot(), loading: false, stale: false, loadError: null, actionError: { code: "IPC_ERROR", reason: "invoke_rejected", action: "cutoff" }, stopping: false }, zh: "AI 切断失败", en: "AI Cutoff Failed" },
        { name: "pauseError", host: { snapshot: makeSnapshot(), loading: false, stale: false, loadError: null, actionError: { code: "NETWORK_ERROR", reason: "network_error", action: "pause" }, stopping: false }, zh: "AI 暂停失败", en: "AI Pause Failed" },
        { name: "stopping", host: { snapshot: makeSnapshot(), loading: false, stale: false, loadError: null, actionError: null, stopping: true }, zh: "AI 停机中", en: "AI Stopping" },
        { name: "stale", host: { snapshot: makeSnapshot(), loading: false, stale: true, loadError: null }, zh: "AI 快照过期", en: "AI Stale" },
        { name: "approval", host: { snapshot: makeSnapshot({ pending: [{ id: "p1", request: { session: "s1", method: "enable", target: "127.0.0.1", params: {}, leaseId: null }, secondsRemaining: 10, untrusted: true }] }), loading: false, stale: false, loadError: null }, zh: "AI 待审批 · 1", en: "AI Approval · 1" },
        { name: "controlling", host: { snapshot: makeSnapshot({ owner: "s1", safety: { ...makeSnapshot().safety, enabled: true }, lease: { ...makeSnapshot().lease, hardStopSecondsRemaining: 4.2 } }), loading: false, stale: false, loadError: null }, zh: "AI 控车中 · 4.2s", en: "AI Controlling · 4.2s" },
        { name: "paused", host: { snapshot: makeSnapshot({ paused: true }), loading: false, stale: false, loadError: null }, zh: "AI 已暂停", en: "AI Paused" },
        { name: "connected", host: { snapshot: makeSnapshot({ sessions: [{ id: "s1", client: { untrusted: true, source: "log.metadata", truncated: false, originalByteCount: 3, text: "cli" } }] }), loading: false, stale: false, loadError: null }, zh: "AI 已接入 · 1", en: "AI Connected · 1" },
        { name: "off", host: { snapshot: makeSnapshot({ policy: { level: "off", guardrails: mod.presetGuardrails("off") }, listening: false }), loading: false, stale: false, loadError: null }, zh: "AI 已关闭", en: "AI Off" },
      ];

      for (const item of cases) {
        mod.forceLanguage("zh");
        const barZh = render(mod.StatusBar, { status, derived: mod.derive(status), onNavigate: (p) => navigated.push(p), ai: item.host }, "zh");
        assert.ok(barZh.html.includes(item.zh), `中文状态栏应显示 ${item.zh}`);
        barZh.byTestId.get("status-ai-badge").props.onClick();

        mod.forceLanguage("en");
        const barEn = render(mod.StatusBar, { status, derived: mod.derive(status), onNavigate: () => {}, ai: item.host }, "en");
        assert.ok(barEn.html.includes(item.en), `英文状态栏应显示 ${item.en}`);
        assert.equal(mod.hasCJK(barEn.html), false, `StatusBar (${item.name}) 英文模式泄漏中文：${barEn.html.match(/[\u2e80-\u9fff\uff00-\uffef]+/g)}`);

        const sideEn = render(mod.Sidebar, { current: "operation", onSelect: () => {}, team: 1234, ai: item.host }, "en");
        assert.ok(sideEn.byTestId.has("nav-ai"));
        assert.equal(mod.hasCJK(sideEn.html), false, `Sidebar (${item.name}) 英文模式泄漏中文：${sideEn.html.match(/[\u2e80-\u9fff\uff00-\uffef]+/g)}`);
      }
      assert.ok(navigated.length === cases.length && navigated.every((p) => p === "ai"), "点击常驻 AI 徽章应直达 ai 页面");

      // 全量参考夹具状态在英文模式下零中文泄漏
      mod.forceLanguage("en");
      const enDerived = mod.derive(status);
      for (const aiState of ["off", "readOnly", "idleDowngraded", "listening", "controlling", "approval", "physical", "stale", "error", "stopping", "cutoffError", "auditExport", "auditExportError", "notConnectedError"]) {
        const ref = mod.referenceAIFixture(aiState);
        const enPage = render(mod.AIControlPage, {
          status,
          derived: enDerived,
          onNavigate: () => {},
          hostOverride: {
            snapshot: ref.hostFixture.snapshot,
            loading: false,
            stale: Boolean(ref.hostFixture.stale),
            staleSeconds: ref.hostFixture.stale ? 12 : 0,
            lastUpdatedAt: Date.now(),
            loadError: ref.hostFixture.loadError ?? null,
            actionError: ref.hostFixture.actionError ?? (aiState === "error" ? { code: "DENIED_BY_POLICY", reason: "policy_relaxation_requires_disabled" } : null),
            busy: false,
            stopping: Boolean(ref.hostFixture.stopping),
            refresh: async () => undefined,
            applySnapshotResult: () => false,
            runSnapshotAction: async () => ({ ok: false, error: { code: "UNAVAILABLE", reason: "desktop_unavailable" } }),
            clearActionError: () => undefined,
          },
          fixtures: ref.pageFixtures,
        }, "en");
        const leaked = enPage.html.match(/[\u2e80-\u9fff\uff00-\uffef]+/g);
        assert.equal(mod.hasCJK(enPage.html), false, `AIControlPage (${aiState}) 英文模式泄漏中文：${JSON.stringify(leaked)}`);
      }
    });

    await t.test("8. 护栏数值校验、NT4 前缀白名单增删、还原/重置预设与过期快照/加载失败状态", async () => {
      invokeCalls.length = 0;
      const snap = makeSnapshot({
        policy: {
          level: "simOnly",
          guardrails: makeGuardrails({ maxEnableDurationSeconds: 15, maxStickMagnitude: 0.25, nt4WritePrefixAllowlist: ["/Tuning/"] }),
        },
      });
      const host = {
        snapshot: snap, loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(), clearActionError: () => undefined,
      };
      const status = makeStatus();
      const page = mount(mod.AIControlPage, {
        status, derived: mod.derive(status), hostOverride: host,
        fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
      }, "zh");

      // 无修改时「应用权限策略」禁用
      assert.equal(page.byTestId.get("ai-apply-policy")?.props.disabled, true);

      // 输入越界数值（>3600）阻止提交并给出校验错误
      await page.act(() => {
        page.byTestId.get("ai-guard-max-duration").props.onChange({ target: { value: "9999" } });
      });
      assert.ok(page.byTestId.has("ai-policy-validation-errors"));
      assert.equal(page.byTestId.get("ai-apply-policy")?.props.disabled, true);

      // 恢复合法值后可应用，并可增删 NT4 前缀
      await page.act(() => {
        page.byTestId.get("ai-guard-max-duration").props.onChange({ target: { value: "30" } });
      });
      assert.equal(page.byTestId.has("ai-policy-validation-errors"), false);
      assert.equal(page.byTestId.get("ai-apply-policy")?.props.disabled, false);

      await page.act(() => {
        page.byTestId.get("ai-guard-prefix-input").props.onChange({ target: { value: "/SmartDashboard/" } });
      });
      await page.act(() => {
        page.byTestId.get("ai-guard-prefix-add").props.onClick();
      });
      assert.ok(page.html.includes("/SmartDashboard/"));

      // 点击还原恢复到生效策略
      await page.act(() => {
        page.byTestId.get("ai-revert-policy").props.onClick();
      });
      assert.equal(page.html.includes("/SmartDashboard/"), false);
      assert.equal(page.byTestId.get("ai-apply-policy")?.props.disabled, true);

      // 过期快照下：普通放宽策略禁用应用，但切到标准只读/关闭撤权仍允许提交，且紧急切断常通
      page.rerender({
        status,
        derived: mod.derive(status),
        hostOverride: { ...host, stale: true, staleSeconds: 10 },
        fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
      });
      assert.ok(page.byTestId.has("ai-stale-banner"));
      await page.act(() => {
        page.byTestId.get("ai-guard-max-duration").props.onChange({ target: { value: "60" } });
      });
      assert.equal(page.byTestId.get("ai-apply-policy")?.props.disabled, true, "过期快照下禁止放宽策略");
      await page.act(() => {
        page.byTestId.get("ai-level-readOnly").props.onClick();
      });
      assert.equal(page.byTestId.get("ai-apply-policy")?.props.disabled, false, "过期快照下仍允许向只读撤权");
      assert.equal(page.byTestId.get("ai-cutoff")?.props.disabled, false, "过期快照下仍允许紧急切断");
      page.unmount();

      // 加载失败（desktop_window_required）清晰提示且紧急切断仍可用
      const loadFail = render(mod.AIControlPage, {
        status,
        derived: mod.derive(status),
        hostOverride: {
          ...host,
          snapshot: null,
          loadError: { code: "DENIED_BY_POLICY", reason: "desktop_window_required" },
        },
        fixtures: { auditPage: null, cliHealth: null },
      }, "zh");
      assert.ok(loadFail.byTestId.has("ai-load-error"));
      assert.ok(loadFail.html.includes("本地打包主窗口"));
      assert.equal(loadFail.byTestId.get("ai-cutoff")?.props.disabled, false);
    });

    await t.test("9. #315 停机最高优先级与异步顺序：普通请求在途可暂停/切断、旧响应不覆盖停机、轮询不吞失败、连点与卸载安全", async () => {
      function createDeferred() {
        let resolve;
        let reject;
        const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
        return { promise, resolve, reject };
      }

      const approvalSnap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        listening: true,
        pending: [
          {
            id: "req-inflight-1",
            request: { session: "s-1", method: "enable", target: "127.0.0.1", params: { mode: "teleop", duration: 5 }, leaseId: null },
            rawParamsJson: JSON.stringify({ duration: 5, mode: "teleop" }),
            rawRequestJson: JSON.stringify({ method: "enable", params: { duration: 5, mode: "teleop" }, session: "s-1", target: "127.0.0.1" }),
            secondsRemaining: 25,
            untrusted: true,
          },
        ],
      });
      const pausedSnap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        listening: true,
        paused: true,
        lastStop: "pause",
      });
      const cutoffSnap = makeSnapshot({
        policy: { level: "off", guardrails: mod.presetGuardrails("off") },
        listening: false,
        paused: false,
        pending: [],
        lastStop: "cutoff",
      });

      let decideDeferred = null;
      let pauseDeferred = null;
      let cutoffDeferred = null;
      let snapshotDeferred = null;
      let nextSnapshot = approvalSnap;

      invokeCalls.length = 0;
      setInvokeHandler((cmd) => {
        if (cmd === "ai_snapshot") {
          if (snapshotDeferred) {
            const d = snapshotDeferred;
            snapshotDeferred = null;
            return d.promise;
          }
          return Promise.resolve({ ok: true, data: nextSnapshot });
        }
        if (cmd === "ai_decide" && decideDeferred) {
          const d = decideDeferred;
          decideDeferred = null;
          return d.promise;
        }
        if (cmd === "ai_pause" && pauseDeferred) {
          const d = pauseDeferred;
          pauseDeferred = null;
          return d.promise;
        }
        if (cmd === "ai_cutoff" && cutoffDeferred) {
          const d = cutoffDeferred;
          cutoffDeferred = null;
          return d.promise;
        }
        if (cmd === "ai_audit_page") return Promise.resolve({ ok: true, data: { records: [], nextBefore: null } });
        if (cmd === "ai_cli_health") return Promise.resolve({ ok: true, data: makeCLIHealth() });
        return Promise.resolve({ ok: true, data: nextSnapshot });
      });

      const status = makeStatus();
      const derived = mod.derive(status);
      let latestHost = null;

      function LiveAIControlWrapper() {
        const host = mod.useAIHostController({ activePage: true });
        latestHost = host;
        return mod.AIControlPage({
          status,
          derived,
          hostOverride: host,
          fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
        });
      }

      const mounted = mount(LiveAIControlWrapper, {}, "zh");
      await mounted.act(async () => undefined);
      assert.equal(mounted.byTestId.get("ai-current-level")?.props.children, "逐次审批");

      // 场景 A：普通请求 ai_decide 挂起期间，暂停与紧急切断保持可点击；后台 refresh 不得吞掉失败原因
      decideDeferred = createDeferred();
      const pendingDecide = decideDeferred;
      await mounted.act(() => {
        mounted.byTestId.get("ai-approve-0").props.onClick();
      });
      assert.equal(latestHost.busy, true, "ai_decide 在途时 busy 应为 true");
      assert.equal(mounted.byTestId.get("ai-approve-0")?.props.disabled, true, "普通批准按钮应防重入禁用");
      assert.equal(mounted.byTestId.get("ai-pause")?.props.disabled, false, "普通请求等待期间暂停按钮必须可用");
      assert.equal(mounted.byTestId.get("ai-cutoff")?.props.disabled, false, "普通请求等待期间顶部紧急切断必须可用");
      assert.equal(mounted.byTestId.get("ai-approval-cutoff-0")?.props.disabled, false, "普通请求等待期间审批卡紧急切断必须可用");

      // 后台轮询在 ai_decide 挂起期间成功返回
      await mounted.act(async () => {
        await latestHost.refresh();
      });
      // 随后 ai_decide 返回失败
      await mounted.act(() => {
        pendingDecide.resolve({ ok: false, error: { code: "REJECTED_BY_APPROVAL", reason: "approval_invalid_or_expired" } });
      });
      assert.equal(latestHost.busy, false);
      assert.ok(mounted.byTestId.has("ai-action-error"), "后台轮询不得吞掉用户操作失败提示");
      assert.equal(latestHost.actionError?.reason, "approval_invalid_or_expired");

      // 场景 B：普通请求在途时点击紧急切断，切断先返回，旧普通请求后返回不得覆盖已切断状态
      decideDeferred = createDeferred();
      cutoffDeferred = createDeferred();
      const staleDecide = decideDeferred;
      const urgentCutoff = cutoffDeferred;

      await mounted.act(() => {
        mounted.byTestId.get("ai-approve-0").props.onClick();
      });
      assert.equal(latestHost.busy, true);
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      assert.ok(invokeCalls.some((c) => c.command === "ai_cutoff"), "紧急切断命令应立即发往宿主");

      nextSnapshot = cutoffSnap;
      await mounted.act(() => {
        urgentCutoff.resolve({ ok: true, data: cutoffSnap });
      });
      assert.equal(latestHost.snapshot?.policy.level, "off");
      assert.equal(latestHost.snapshot?.listening, false);

      // 旧 ai_decide 迟到返回（无论是成功还是失败），均不得覆盖 cutoff 后的状态
      await mounted.act(() => {
        staleDecide.resolve({ ok: true, data: approvalSnap });
      });
      assert.equal(latestHost.snapshot?.policy.level, "off", "迟到的旧请求不得把 off 覆盖回 askBeforeAct");
      assert.equal(latestHost.snapshot?.listening, false, "迟到的旧请求不得把监听状态覆盖回 listening=true");
      assert.equal(latestHost.actionError, null, "被新停机取代的旧请求不得污染错误提示");

      // 场景 C：连续点击 pause -> cutoff，cutoff 先返回、pause 后返回，pause 不得覆盖 cutoff
      nextSnapshot = approvalSnap;
      await mounted.act(async () => {
        await latestHost.refresh();
      });
      pauseDeferred = createDeferred();
      cutoffDeferred = createDeferred();
      const slowPause = pauseDeferred;
      const fastCutoff = cutoffDeferred;

      await mounted.act(() => {
        mounted.byTestId.get("ai-pause").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        fastCutoff.resolve({ ok: true, data: cutoffSnap });
      });
      await mounted.act(() => {
        slowPause.resolve({ ok: true, data: pausedSnap });
      });
      assert.equal(latestHost.snapshot?.policy.level, "off", "后返回的 pause 不得覆盖更新的 cutoff 状态");

      // 场景 D：停机命令自身掉线/抛异常应报告错误，恢复后可正常刷新，卸载后迟到响应不抛异常
      cutoffDeferred = createDeferred();
      const failingCutoff = cutoffDeferred;
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        failingCutoff.reject(new Error("transport disconnected"));
      });
      assert.equal(latestHost.actionError?.code, "IPC_ERROR");

      // 卸载期间有在途请求，resolve 后不报错
      snapshotDeferred = createDeferred();
      const unmountSnap = snapshotDeferred;
      const refreshPromise = latestHost.refresh();
      mounted.unmount();
      unmountSnap.resolve({ ok: true, data: approvalSnap });
      await refreshPromise;
    });

    await t.test("10. #314 审批参数完整核对、64位大整数无损保留与不可核对 fail-closed 拦截", async () => {
      const longPrefix = "x".repeat(1700);
      const longTailA = `${longPrefix}-TAIL-ALPHA-999`;
      const longTailB = `${longPrefix}-TAIL-BETA-999`;
      const rawParamsA = `{"bigMax":9223372036854775807,"bigMin":-9223372036854775808,"bigUnsafe":9007199254740993,"i18n":"中文🚀العربية","items":[1,2,3,"<script>xss</script>\u202E\\u001b"],"payload":"${longTailA}"}`;
      const rawRequestA = `{"method":"nt.set","params":${rawParamsA},"session":"s-bigint","target":"127.0.0.1"}`;
      const rawParamsB = `{"bigUnsafe":9007199254740992,"payload":"${longTailB}"}`;

      const validSnap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        pending: [
          {
            id: "req-exact-1",
            request: {
              session: "s-bigint",
              method: "nt.set",
              target: "127.0.0.1",
              // Intentionally pass JS-rounded numbers in parsed params to prove UI uses lossless rawParamsJson
              params: { bigUnsafe: 9007199254740992, payload: longTailA },
              leaseId: null,
            },
            rawParamsJson: rawParamsA,
            rawRequestJson: rawRequestA,
            secondsRemaining: 22,
            untrusted: true,
          },
          {
            id: "req-exact-2",
            request: { session: "s-bigint", method: "nt.set", target: "127.0.0.1", params: { bigUnsafe: 9007199254740992, payload: longTailB }, leaseId: null },
            rawParamsJson: rawParamsB,
            secondsRemaining: 22,
            untrusted: true,
          },
        ],
      });

      const host = {
        snapshot: validSnap, loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(), clearActionError: () => undefined,
      };
      const status = makeStatus();
      const page = mount(mod.AIControlPage, {
        status, derived: mod.derive(status), hostOverride: host,
        fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
      }, "zh");

      // 无截断：1700+ 字符尾部差异完整可见；64 位大整数逐字保留，不舍入为 9007199254740992
      assert.ok(page.html.includes("TAIL-ALPHA-999"), "超长文本尾部 A 必须完整展示，不得在 1500 字符处截断");
      assert.ok(page.html.includes("TAIL-BETA-999"), "超长文本尾部 B 必须完整展示");
      assert.ok(page.html.includes("9007199254740993"), "2^53+1 必须精确保留，不得被 JS Number 舍入");
      assert.ok(page.html.includes("9223372036854775807"), "Int64.max 必须精确保留");
      assert.ok(page.html.includes("-9223372036854775808"), "Int64.min 必须精确保留");
      assert.ok(page.byTestId.has("ai-approval-bigint-0"), "存在超大整数时应显示大整数保留标识");
      assert.equal(page.html.includes("<script>xss</script>"), false, "不可信 HTML 必须转义");
      assert.equal(page.html.includes("\u202E"), false, "原始 BiDi 控制字符不得裸露");
      assert.ok(page.html.includes("\\u202E"), "BiDi 控制字符应显式转义");
      assert.equal(page.byTestId.get("ai-approve-0")?.props.disabled, false);

      // 切换「完整绑定请求」与「展开全部」
      assert.ok(page.byTestId.has("ai-approval-expand-0"));
      assert.ok(page.byTestId.has("ai-approval-toggle-binding-0"));
      await page.act(() => {
        page.byTestId.get("ai-approval-toggle-binding-0").props.onClick();
        page.byTestId.get("ai-approval-expand-0").props.onClick();
      });
      assert.ok(String(page.byTestId.get("ai-approval-params-0")?.props.children ?? "").includes('"method": "nt.set"'), "切换完整绑定请求后应展示 method/session/target/params");
      assert.ok(page.byTestId.get("ai-approval-params-0")?.props.className.includes("is-expanded"));
      page.unmount();

      // fail-closed：缺少 rawParamsJson、JSON 损坏、超大载荷 (>64KiB)、绑定不一致时必须禁止批准，但保留拒绝与切断
      const badCases = [
        {
          name: "missing_raw_binding",
          item: { id: "bad-1", request: { session: "s", method: "enable", target: "127.0.0.1", params: { duration: 5 }, leaseId: null }, rawParamsJson: null, secondsRemaining: 20, untrusted: true },
        },
        {
          name: "invalid_raw_json",
          item: { id: "bad-2", request: { session: "s", method: "enable", target: "127.0.0.1", params: {}, leaseId: null }, rawParamsJson: '{"a":1,"a":2}', secondsRemaining: 20, untrusted: true },
        },
        {
          name: "payload_too_large",
          item: { id: "bad-3", request: { session: "s", method: "nt.set", target: "127.0.0.1", params: {}, leaseId: null }, rawParamsJson: `{"blob":"${"A".repeat(70000)}"}`, secondsRemaining: 20, untrusted: true },
        },
        {
          name: "binding_mismatch",
          item: {
            id: "bad-4",
            request: { session: "s", method: "enable", target: "127.0.0.1", params: { duration: 5 }, leaseId: null },
            rawParamsJson: '{"duration":5}',
            rawRequestJson: '{"method":"enable","params":{"duration":300},"session":"s","target":"127.0.0.1"}',
            secondsRemaining: 20,
            untrusted: true,
          },
        },
      ];

      for (const tc of badCases) {
        const badSnap = makeSnapshot({
          policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
          pending: [tc.item],
        });
        const zhView = render(mod.AIControlPage, {
          status, derived: mod.derive(status), hostOverride: { ...host, snapshot: badSnap },
          fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
        }, "zh");
        assert.ok(zhView.byTestId.has("ai-approval-unverifiable-0"), `${tc.name} 必须显示不可核对阻断横幅`);
        assert.equal(zhView.byTestId.get("ai-approve-0")?.props.disabled, true, `${tc.name} 必须禁用批准`);
        assert.equal(zhView.byTestId.get("ai-reject-0")?.props.disabled, false, `${tc.name} 必须保留拒绝`);
        assert.equal(zhView.byTestId.get("ai-approval-cutoff-0")?.props.disabled, false, `${tc.name} 必须保留紧急切断`);

        const enView = render(mod.AIControlPage, {
          status, derived: mod.derive(status), hostOverride: { ...host, snapshot: badSnap },
          fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
        }, "en");
        assert.equal(mod.hasCJK(enView.html), false, `#314 ${tc.name} 英文模式不得泄漏中文`);
      }
    });

    await t.test("11. #318 审计日志导出与屏幕一致、第2页启动监听游标同步、异步乱序与导出失配拦截", async () => {
      function createDeferred() {
        let resolve;
        const promise = new Promise((res) => { resolve = res; });
        return { promise, resolve };
      }

      const rec = (seq, action = "status") => ({ seq, time: 1797240000 + seq, session: "s-1", action, params: {}, decision: "allowed" });
      let allRecords = [rec(100, "enable"), rec(99, "mode.set"), rec(98, "nt.set"), rec(97, "status")];
      let pageQueue = [];
      let forceExportMismatch = false;
      let failNextExport = false;

      invokeCalls.length = 0;
      setInvokeHandler((cmd, args) => {
        if (cmd === "ai_audit_page") {
          if (pageQueue.length > 0) {
            return pageQueue.shift().promise;
          }
          const before = args?.before;
          const limit = args?.limit ?? 50;
          const filtered = before ? allRecords.filter((r) => r.seq < before) : allRecords;
          const slice = filtered.slice(0, limit);
          const hasMore = filtered.length > limit;
          return Promise.resolve({ ok: true, data: { records: slice, nextBefore: hasMore ? slice[slice.length - 1].seq : null } });
        }
        if (cmd === "ai_audit_export") {
          if (failNextExport) {
            failNextExport = false;
            return Promise.resolve({ ok: false, error: { code: "IO_ERROR", reason: "audit_read_failed" } });
          }
          if (forceExportMismatch) {
            forceExportMismatch = false;
            return Promise.resolve({ ok: true, data: { jsonl: '{"seq":999,"action":"rotated"}\n', nextBefore: null } });
          }
          const before = args?.before;
          const limit = args?.limit ?? 50;
          const filtered = before ? allRecords.filter((r) => r.seq < before) : allRecords;
          const slice = filtered.slice(0, limit);
          const jsonl = slice.map((r) => JSON.stringify(r)).join("\n") + (slice.length ? "\n" : "");
          return Promise.resolve({ ok: true, data: { jsonl, nextBefore: null } });
        }
        if (cmd === "ai_listen") {
          allRecords = [rec(102, "listen"), rec(101, "policy"), ...allRecords];
          return Promise.resolve({ ok: true, data: makeSnapshot({ listening: true }) });
        }
        if (cmd === "ai_cutoff") {
          allRecords = [rec(103, "cutoff"), ...allRecords];
          return Promise.resolve({ ok: true, data: makeSnapshot({ policy: { level: "off", guardrails: mod.presetGuardrails("off") }, listening: false }) });
        }
        if (cmd === "ai_cli_health") {
          return Promise.resolve({ ok: true, data: makeCLIHealth() });
        }
        return Promise.resolve({ ok: true, data: makeSnapshot({ listening: false }) });
      });

      const host = {
        snapshot: makeSnapshot({ listening: false }), loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(), clearActionError: () => undefined,
      };
      const status = makeStatus();
      const page = mount(mod.AIControlPage, { status, derived: mod.derive(status), hostOverride: host }, "zh");
      await page.act(async () => undefined);

      // 场景 A：第 1 页加载 [100, 99, 98, 97]（请求页长 50）后新增 101，点击导出必须锚定 before=101 并保留原始请求页长 limit=50，导出精确 4 条（不含 101）
      assert.ok(page.html.includes("#100") && page.html.includes("#97"));
      allRecords = [rec(101, "new_after_load"), ...allRecords];
      await page.act(async () => {
        await page.byTestId.get("ai-audit-export").props.onClick();
      });
      const exportCall1 = invokeCalls.filter((c) => c.command === "ai_audit_export").at(-1);
      assert.deepEqual(exportCall1.args, { before: 101, limit: 50 }, "第 1 页导出必须以当前首条 seq+1 锚定并保留原始请求页长，不受新记录影响");
      assert.ok(page.byTestId.has("ai-audit-export-result"));
      assert.ok(page.html.includes("已导出 4 行 JSONL"));

      // 场景 B：调整页大小模拟翻到第 2 页后点击「启动本机监听」，必须重置页码/游标到第 1 页且导出与新第 1 页一致
      // 用自定义 2 条/页模拟多页
      allRecords = [rec(100), rec(99), rec(98), rec(97)];
      const p1Def = createDeferred();
      pageQueue.push(p1Def);
      await page.act(() => {
        page.byTestId.get("ai-audit-refresh").props.onClick();
      });
      await page.act(() => {
        p1Def.resolve({ ok: true, data: { records: [rec(100), rec(99)], nextBefore: 99 } });
      });
      assert.ok(page.html.includes("第 1 页 · 本页 2 条"));

      await page.act(() => {
        page.byTestId.get("ai-audit-next").props.onClick();
      });
      assert.ok(page.html.includes("第 2 页 · 本页 2 条"));
      assert.ok(page.html.includes("#98") && page.html.includes("#97"));

      // 在第 2 页启动监听
      await page.act(async () => {
        await page.byTestId.get("ai-listen").props.onClick();
      });
      assert.ok(page.html.includes("第 1 页"), "在第 2 页启动监听后页码必须重置为第 1 页");
      assert.ok(page.html.includes("#102"), "启动监听后应展示包含新记录 #102 的第 1 页");
      assert.equal(page.byTestId.get("ai-audit-prev")?.props.disabled, true, "回到第 1 页后上一页应禁用");

      await page.act(async () => {
        await page.byTestId.get("ai-audit-export").props.onClick();
      });
      const exportAfterListen = invokeCalls.filter((c) => c.command === "ai_audit_export").at(-1);
      assert.equal(exportAfterListen.args.before, 103, "启动监听后导出应锚定新第 1 页首条 102+1");

      // 场景 C：异步乱序返回（慢请求 A 后返回不得覆盖快请求 B）
      const slowRefresh = createDeferred();
      const fastLimitChange = createDeferred();
      pageQueue.push(slowRefresh, fastLimitChange);
      await page.act(() => {
        page.byTestId.get("ai-audit-refresh").props.onClick();
      });
      await page.act(() => {
        page.byTestId.get("ai-audit-limit").props.onChange({ target: { value: "20" } });
      });
      await page.act(() => {
        fastLimitChange.resolve({ ok: true, data: { records: [rec(200, "fresh")], nextBefore: null } });
      });
      assert.ok(page.html.includes("#200"));
      await page.act(() => {
        slowRefresh.resolve({ ok: true, data: { records: [rec(50, "stale")], nextBefore: null } });
      });
      assert.ok(page.html.includes("#200"), "迟到的旧分页响应不得覆盖更新的分页结果");
      assert.equal(page.html.includes("#50"), false);

      // 场景 D：导出失败与序号失配均给出明确错误，绝不静默导出错误页
      failNextExport = true;
      await page.act(async () => {
        await page.byTestId.get("ai-audit-export").props.onClick();
      });
      assert.ok(page.byTestId.has("ai-audit-export-error"));

      forceExportMismatch = true;
      await page.act(async () => {
        await page.byTestId.get("ai-audit-export").props.onClick();
      });
      assert.ok(page.byTestId.has("ai-audit-export-error"), "日志轮转导致序号失配时必须报错拦截");
      assert.equal(page.byTestId.has("ai-audit-export-result"), false);
      page.unmount();
    });

    await t.test("12. #319 CLI 健康状态与关闭策略一致、操作后及时刷新、失败明确标过期且保留路径诊断", async () => {
      function createDeferred() {
        let resolve;
        const promise = new Promise((res) => { resolve = res; });
        return { promise, resolve };
      }

      let currentSnap = makeSnapshot({ policy: { level: "simOnly", guardrails: mod.presetGuardrails("simOnly") }, listening: true });
      let nextCliHealth = makeCLIHealth({ listening: true, tokenReady: true, healthy: true, authenticatedSessions: 1 });
      let cliDeferredQueue = [];

      invokeCalls.length = 0;
      setInvokeHandler((cmd) => {
        if (cmd === "ai_policy_update") {
          currentSnap = makeSnapshot({ policy: { level: "off", guardrails: mod.presetGuardrails("off") }, listening: false });
          nextCliHealth = makeCLIHealth({ listening: false, tokenReady: false, healthy: false, authenticatedSessions: 0 });
          return Promise.resolve({ ok: true, data: currentSnap });
        }
        if (cmd === "ai_pause") {
          currentSnap = { ...currentSnap, paused: true };
          return Promise.resolve({ ok: true, data: currentSnap });
        }
        if (cmd === "ai_cli_health") {
          if (cliDeferredQueue.length > 0) return cliDeferredQueue.shift().promise;
          return Promise.resolve({ ok: true, data: nextCliHealth });
        }
        if (cmd === "ai_audit_page") {
          return Promise.resolve({ ok: true, data: { records: [], nextBefore: null } });
        }
        return Promise.resolve({ ok: true, data: currentSnap });
      });

      const makeHost = () => ({
        snapshot: currentSnap, loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => {
          const res = await action();
          if (res.ok) currentSnap = res.data;
          return res;
        },
        clearActionError: () => undefined,
      });

      const status = makeStatus();
      const page = mount(mod.AIControlPage, { status, derived: mod.derive(status), hostOverride: makeHost() }, "zh");
      await page.act(async () => undefined);
      assert.ok(page.html.includes("CLI 状态健康"));

      // 场景 A：应用 off 策略后，顶部监听状态与 CLI 健康卡同步刷新为「未监听」，不再残留「CLI 状态健康」
      const healthCallsBeforeOff = invokeCalls.filter((c) => c.command === "ai_cli_health").length;
      await page.act(() => {
        page.byTestId.get("ai-level-off").props.onClick();
      });
      await page.act(async () => {
        await page.byTestId.get("ai-apply-policy").props.onClick();
      });
      page.rerender({ status, derived: mod.derive(status), hostOverride: makeHost() });
      const healthCallsAfterOff = invokeCalls.filter((c) => c.command === "ai_cli_health").length;
      assert.ok(healthCallsAfterOff > healthCallsBeforeOff, "应用 off 策略后必须主动刷新 CLI 健康检查");
      assert.equal(page.html.includes("CLI 状态健康"), false, "关闭策略后 CLI 卡片不得继续显示健康");
      assert.ok(page.html.includes("CLI 需要处理"));

      // 场景 B：刷新失败时明确标为过期旧数据，绝不把后端异常伪装成健康，并保留 #276/#304 pathIssue 诊断
      nextCliHealth = makeCLIHealth({ installed: false, healthy: false, pathIssue: "occupied_by_file", listening: false, tokenReady: false });
      await page.act(async () => {
        await page.byTestId.get("ai-cli-health").props.onClick();
      });
      assert.ok(page.byTestId.has("ai-cli-path-issue-hint"), "应保留 pathIssue 路径诊断");

      const failDef = createDeferred();
      cliDeferredQueue.push(failDef);
      await page.act(() => {
        page.byTestId.get("ai-cli-health").props.onClick();
      });
      await page.act(() => {
        failDef.resolve({ ok: false, error: { code: "UNAVAILABLE", reason: "desktop_unavailable" } });
      });
      assert.ok(page.byTestId.has("ai-cli-error"), "CLI 刷新失败应展示错误横幅");
      assert.ok(page.byTestId.has("ai-cli-stale-banner"), "CLI 刷新失败应明确标识旧数据已过期");
      assert.ok(page.byTestId.has("ai-cli-stale-badge"));
      assert.ok(page.html.includes("CLI 状态已过期"));
      assert.equal(page.html.includes("CLI 状态健康"), false, "刷新失败时绝不得伪装成健康");
      assert.ok(page.byTestId.has("ai-cli-path-issue-hint"), "过期旧数据下仍保留已有路径异常诊断");

      // 场景 C：异步乱序（旧健康响应迟到不得覆盖新未监听响应）
      const slowHealthy = createDeferred();
      const fastUnhealthy = createDeferred();
      cliDeferredQueue.push(slowHealthy, fastUnhealthy);
      await page.act(() => {
        page.byTestId.get("ai-cli-health").props.onClick();
      });
      await page.act(() => {
        page.byTestId.get("ai-cli-health").props.onClick();
      });
      await page.act(() => {
        fastUnhealthy.resolve({ ok: true, data: makeCLIHealth({ listening: false, tokenReady: false, healthy: false }) });
      });
      await page.act(() => {
        slowHealthy.resolve({ ok: true, data: makeCLIHealth({ listening: true, tokenReady: true, healthy: true }) });
      });
      assert.equal(page.html.includes("CLI 状态健康"), false, "迟到的旧健康响应不得覆盖更新的未监听状态");
      page.unmount();

      // 场景 D：英文模式零中文泄漏（过期旧数据态）
      const enStale = render(mod.AIControlPage, {
        status, derived: mod.derive(status), hostOverride: makeHost(),
        fixtures: {
          auditPage: { records: [], nextBefore: null },
          cliHealth: makeCLIHealth({ healthy: true, listening: true, pathIssue: "occupied_by_file" }),
          cliError: { code: "UNAVAILABLE", reason: "desktop_unavailable" },
          cliStale: true,
        },
      }, "en");
      assert.ok(enStale.byTestId.has("ai-cli-stale-banner"));
      assert.equal(mod.hasCJK(enStale.html), false, "#319 CLI 过期态英文模式不得泄漏中文");
    });

    await t.test("13. #372 切断/暂停等待拦截冲突普通操作、失败防吞错、优先级与乱序、卸载及恢复全覆盖", async () => {
      function createDeferred() {
        let resolve;
        let reject;
        const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
        return { promise, resolve, reject };
      }

      const approvalItem = {
        id: "req-372-1",
        request: { session: "s-1", method: "nt.set", target: "127.0.0.1", params: { topic: "/Tuning/kP", type: "double", value: 0.5 }, leaseId: null },
        rawParamsJson: '{"topic":"/Tuning/kP","type":"double","value":0.5}',
        rawRequestJson: '{"leaseId":null,"method":"nt.set","params":{"topic":"/Tuning/kP","type":"double","value":0.5},"session":"s-1","target":"127.0.0.1"}',
        secondsRemaining: 24,
        untrusted: true,
      };
      const approvalSnap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        listening: true,
        paused: false,
        pending: [approvalItem],
      });
      const pausedSnap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        listening: true,
        paused: true,
        pending: [],
        lastStop: "pause",
      });
      const pausedNotListeningSnap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        listening: false,
        paused: true,
        pending: [approvalItem],
        lastStop: "pause",
      });
      const cutoffSnap = makeSnapshot({
        policy: { level: "off", guardrails: mod.presetGuardrails("off") },
        listening: false,
        paused: false,
        pending: [],
        lastStop: "cutoff",
      });
      const cutoffSnap2 = makeSnapshot({
        policy: { level: "off", guardrails: mod.presetGuardrails("off") },
        listening: false,
        paused: false,
        pending: [],
        lastStop: "cutoff",
        lastCommand: "cutoff-v2",
      });
      const simStoppedSnap = makeSnapshot({
        policy: { level: "simOnly", guardrails: mod.presetGuardrails("simOnly") },
        listening: false,
        paused: false,
        pending: [],
      });
      const simListeningSnap = makeSnapshot({
        policy: { level: "simOnly", guardrails: mod.presetGuardrails("simOnly") },
        listening: true,
        paused: false,
        pending: [],
      });

      const queues = {
        ai_snapshot: [],
        ai_decide: [],
        ai_pause: [],
        ai_cutoff: [],
        ai_policy_update: [],
        ai_listen: [],
        ai_resume: [],
      };
      let liveSnapshot = approvalSnap;

      const pushDeferred = (cmd) => {
        const d = createDeferred();
        queues[cmd].push(d);
        return d;
      };

      const resetHandler = () => {
        invokeCalls.length = 0;
        for (const k of Object.keys(queues)) queues[k].length = 0;
        setInvokeHandler((cmd) => {
          if (queues[cmd] && queues[cmd].length > 0) {
            return queues[cmd].shift().promise;
          }
          if (cmd === "ai_audit_page") return Promise.resolve({ ok: true, data: { records: [], nextBefore: null } });
          if (cmd === "ai_cli_health") return Promise.resolve({ ok: true, data: makeCLIHealth({ listening: liveSnapshot.listening }) });
          return Promise.resolve({ ok: true, data: liveSnapshot });
        });
      };

      const status = makeStatus();
      const derived = mod.derive(status);
      let latestHost = null;

      function ControlledPage({ activePage = true, showPage = true }) {
        const host = mod.useAIHostController({ activePage });
        latestHost = host;
        if (!showPage) {
          return mod.StatusBar({ status, derived, onNavigate: () => {}, ai: host });
        }
        return mod.AIControlPage({
          status,
          derived,
          hostOverride: host,
          fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
        });
      }

      // ------------------------------------------------------------------
      // 场景 1：切断先发，普通批准/拒绝/策略尝试后发（#372 原始复现 + 控制器同步硬拦截）
      // ------------------------------------------------------------------
      resetHandler();
      let mounted = mount(ControlledPage, { activePage: true, showPage: true }, "zh");
      await mounted.act(async () => undefined);
      invokeCalls.length = 0;

      const cut1 = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      assert.equal(latestHost.stopping, true, "ai_cutoff 等待期间 stopping 必须为 true");
      assert.ok(mounted.byTestId.has("ai-stopping-banner"), "等待停机期间应显示停机进行中横幅");
      assert.equal(mounted.byTestId.get("ai-approve-0")?.props.disabled, true, "切断等待期间批准按钮必须禁用");
      assert.equal(mounted.byTestId.get("ai-reject-0")?.props.disabled, true, "切断等待期间拒绝按钮必须禁用");
      assert.equal(mounted.byTestId.get("ai-level-simOnly")?.props.disabled, true, "切断等待期间策略档位按钮必须禁用");
      assert.equal(mounted.byTestId.get("ai-apply-policy")?.props.disabled, true, "切断等待期间应用策略必须禁用");
      assert.equal(mounted.byTestId.get("ai-cutoff")?.props.disabled, false, "切断等待期间顶部紧急切断必须保持可用");
      assert.equal(mounted.byTestId.get("ai-approval-cutoff-0")?.props.disabled, false, "切断等待期间审批卡紧急切断必须保持可用");
      assert.equal(mounted.byTestId.get("ai-pause")?.props.disabled, false, "切断等待期间暂停入口保持可用");

      // 即使绕过 disabled 直接调 onClick 或 runSnapshotAction（模拟同帧连点/竞态），控制器层也必须阻止发出 ai_decide
      let blockedRes = null;
      await mounted.act(async () => {
        mounted.byTestId.get("ai-approve-0").props.onClick();
        blockedRes = await latestHost.runSnapshotAction(() => mod.aiClient.decide("req-372-1", true));
      });
      assert.equal(blockedRes.ok, false);
      assert.equal(blockedRes.error.code, "ABORTED_BY_STOP_REQUEST");
      assert.equal(blockedRes.error.reason, "stop_in_progress");
      assert.deepEqual(
        invokeCalls.map((c) => c.command),
        ["ai_cutoff"],
        "切断等待期间绝不得发出冲突的 ai_decide 命令",
      );

      // 切断返回 IPC_ERROR / invoke_rejected：必须明确展示紧急切断失败横幅，不可被吞掉
      await mounted.act(() => {
        cut1.resolve({ ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } });
      });
      assert.equal(latestHost.stopping, false);
      assert.equal(latestHost.actionError?.code, "IPC_ERROR");
      assert.equal(latestHost.actionError?.reason, "invoke_rejected");
      assert.equal(latestHost.actionError?.action, "cutoff");
      assert.ok(mounted.byTestId.has("ai-action-error"), "切断失败后必须显示 ai-action-error 横幅");
      assert.ok(mounted.html.includes("紧急切断失败"), "中文错误横幅必须明确告知紧急切断失败");
      assert.ok(mounted.html.includes("请勿假定 AI 已切断"), "中文错误横幅必须给出明确安全指引");

      // 校验英文模式下切断失败横幅清晰且零中文泄漏
      const enCutoffFail = render(mod.AIControlPage, {
        status,
        derived: mod.derive(status),
        hostOverride: latestHost,
        fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
      }, "en");
      assert.ok(enCutoffFail.byTestId.has("ai-action-error"));
      assert.ok(enCutoffFail.html.includes("Emergency Cutoff Failed"));
      assert.ok(enCutoffFail.html.includes("Do not assume AI is cut off"));
      assert.equal(mod.hasCJK(enCutoffFail.html), false, "切断失败英文模式不得泄漏中文");
      mod.forceLanguage("zh");

      // ------------------------------------------------------------------
      // 场景 2：切断失败与后台刷新、后续普通操作成功交错（绝不得吞掉切断失败提示）
      // ------------------------------------------------------------------
      const interimRefresh = pushDeferred("ai_snapshot");
      const refreshPromise1 = latestHost.refresh();
      await mounted.act(() => {
        interimRefresh.resolve({ ok: true, data: approvalSnap });
      });
      await refreshPromise1;
      assert.equal(latestHost.actionError?.action, "cutoff", "后台刷新成功不得吞掉切断失败错误");
      assert.ok(mounted.byTestId.has("ai-action-error"));

      // 切断失败后，即使普通操作（如 ai_decide）随后成功返回，也不得吞掉未确认的切断失败告警
      const postFailDecide = pushDeferred("ai_decide");
      await mounted.act(() => {
        mounted.byTestId.get("ai-approve-0").props.onClick();
      });
      await mounted.act(() => {
        postFailDecide.resolve({ ok: true, data: approvalSnap });
      });
      assert.equal(latestHost.actionError?.action, "cutoff", "普通操作成功不得吞掉未确认的切断失败错误");
      assert.ok(mounted.byTestId.has("ai-action-error"));

      // 只有重试切断成功（或人工点击忽略）才清除切断失败错误
      const retryCutOk = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      assert.equal(latestHost.actionError?.action, "cutoff", "重试切断在途期间应保留旧切断失败警示直至确认成功");
      liveSnapshot = cutoffSnap;
      await mounted.act(() => {
        retryCutOk.resolve({ ok: true, data: cutoffSnap });
      });
      assert.equal(latestHost.actionError, null, "重试切断成功后应清除切断失败提示");
      assert.equal(latestHost.snapshot?.policy.level, "off");

      // ------------------------------------------------------------------
      // 场景 3：普通批准先发，切断后发（批准先成功、切断后失败；以及切断先失败、批准后成功）
      // ------------------------------------------------------------------
      liveSnapshot = approvalSnap;
      await mounted.act(async () => {
        await latestHost.refresh();
      });
      invokeCalls.length = 0;

      // 3a: 普通批准先发（挂起）-> 切断后发（不禁用，保留 #315）-> 批准先返回成功 -> 切断后返回 IPC_ERROR
      const firstApprove = pushDeferred("ai_decide");
      const secondCut = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-approve-0").props.onClick();
      });
      assert.equal(latestHost.busy, true);
      assert.equal(mounted.byTestId.get("ai-cutoff")?.props.disabled, false, "#315：普通批准等待期间紧急切断必须可用");
      assert.equal(mounted.byTestId.get("ai-approval-cutoff-0")?.props.disabled, false);
      assert.equal(mounted.byTestId.get("ai-pause")?.props.disabled, false);

      // 快速连点普通批准：同一帧内重复触发不得发出第二条 ai_decide
      let dupNormalRes = null;
      await mounted.act(async () => {
        dupNormalRes = await latestHost.runSnapshotAction(() => mod.aiClient.decide("req-372-1", true));
      });
      assert.equal(dupNormalRes.ok, false);
      assert.equal(dupNormalRes.error.code, "CONFLICT");
      assert.equal(invokeCalls.filter((c) => c.command === "ai_decide").length, 1, "普通操作快速连点不得重复下发");

      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      assert.deepEqual(invokeCalls.map((c) => c.command), ["ai_decide", "ai_cutoff"]);

      // 批准先返回成功（已被切断取代），切断随后返回网络错误
      await mounted.act(() => {
        firstApprove.resolve({ ok: true, data: approvalSnap });
      });
      await mounted.act(() => {
        secondCut.resolve({ ok: false, error: { code: "NETWORK_ERROR", reason: "network_error" } });
      });
      assert.equal(latestHost.actionError?.code, "NETWORK_ERROR", "先发批准先成功不得吞掉后发切断的失败提示");
      assert.equal(latestHost.actionError?.action, "cutoff");
      assert.ok(mounted.byTestId.has("ai-action-error"));
      assert.ok(mounted.html.includes("网络异常"));

      // 3b: 普通批准先发 -> 切断后发 -> 切断先返回失败 -> 旧批准后返回成功（同样不得吞错或覆盖状态）
      await mounted.act(() => {
        mounted.byTestId.get("ai-dismiss-error").props.onClick();
      });
      assert.equal(latestHost.actionError, null);
      const approveBeforeCutFail = pushDeferred("ai_decide");
      const fastFailCut = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-approve-0").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        fastFailCut.reject(new Error("ipc channel closed"));
      });
      assert.equal(latestHost.actionError?.code, "IPC_ERROR");
      assert.equal(latestHost.actionError?.action, "cutoff");
      await mounted.act(() => {
        approveBeforeCutFail.resolve({ ok: true, data: approvalSnap });
      });
      assert.equal(latestHost.actionError?.code, "IPC_ERROR", "迟到的旧批准成功不得清掉切断失败提示");
      assert.equal(latestHost.actionError?.action, "cutoff");

      // 3c: 策略更新在途时被切断取代，切断先成功后，迟到的策略更新不得覆盖草稿或快照
      const pendingPolicy = pushDeferred("ai_policy_update");
      const winningCut = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-dismiss-error").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-level-simOnly").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-apply-policy").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      liveSnapshot = cutoffSnap;
      await mounted.act(() => {
        winningCut.resolve({ ok: true, data: cutoffSnap });
      });
      await mounted.act(() => {
        pendingPolicy.resolve({ ok: true, data: simStoppedSnap });
      });
      assert.equal(latestHost.snapshot?.policy.level, "off", "迟到的策略更新不得覆盖切断后的 off 快照");
      assert.equal(mounted.byTestId.get("ai-level-off")?.props["aria-pressed"], true, "迟到的策略更新不得把草稿覆盖回 simOnly");

      // ------------------------------------------------------------------
      // 场景 4：暂停等待拦截冲突普通操作 + 暂停与切断双向交错（含多次暂停乱序）
      // ------------------------------------------------------------------
      liveSnapshot = pausedNotListeningSnap;
      await mounted.act(async () => {
        await latestHost.refresh();
      });
      invokeCalls.length = 0;

      // 4a: 暂停等待期间，监听/恢复/批准/拒绝/策略全部禁用；切断仍可立即升级
      const pauseWait = pushDeferred("ai_pause");
      await mounted.act(() => {
        mounted.byTestId.get("ai-pause").props.onClick();
      });
      assert.equal(latestHost.stopping, true);
      assert.equal(mounted.byTestId.get("ai-listen")?.props.disabled, true, "暂停等待期间启动监听必须禁用");
      assert.equal(mounted.byTestId.get("ai-resume")?.props.disabled, true, "暂停等待期间恢复按钮必须禁用");
      assert.equal(mounted.byTestId.get("ai-approve-0")?.props.disabled, true, "暂停等待期间批准按钮必须禁用");
      assert.equal(mounted.byTestId.get("ai-reject-0")?.props.disabled, true, "暂停等待期间拒绝按钮必须禁用");
      assert.equal(mounted.byTestId.get("ai-cutoff")?.props.disabled, false, "暂停等待期间必须允许升级为紧急切断");

      // 暂停先发 -> 切断后发 -> 暂停先成功，切断后失败：切断失败不得被暂停成功吞掉
      const escalatedCutFail = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        pauseWait.resolve({ ok: true, data: pausedSnap });
      });
      await mounted.act(() => {
        escalatedCutFail.resolve({ ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } });
      });
      assert.equal(latestHost.actionError?.action, "cutoff", "暂停成功不得吞掉更新的切断失败");
      assert.ok(mounted.byTestId.has("ai-action-error"));

      // 4b: 切断先发 -> 暂停后发（反向交错）：暂停先成功不得吞掉切断失败；切断先成功不得被后到暂停覆盖
      await mounted.act(() => {
        mounted.byTestId.get("ai-dismiss-error").props.onClick();
      });
      const cutFirstFail = pushDeferred("ai_cutoff");
      const pauseDuringCut1 = pushDeferred("ai_pause");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-pause").props.onClick();
      });
      await mounted.act(() => {
        pauseDuringCut1.resolve({ ok: true, data: pausedSnap });
      });
      await mounted.act(() => {
        cutFirstFail.resolve({ ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } });
      });
      assert.equal(latestHost.actionError?.action, "cutoff", "切断在途时点暂停并先成功，不得吞掉切断失败");

      const cutFirstOk = pushDeferred("ai_cutoff");
      const pauseDuringCut2 = pushDeferred("ai_pause");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-pause").props.onClick();
      });
      liveSnapshot = cutoffSnap;
      await mounted.act(() => {
        cutFirstOk.resolve({ ok: true, data: cutoffSnap });
      });
      await mounted.act(() => {
        pauseDuringCut2.resolve({ ok: true, data: pausedSnap });
      });
      assert.equal(latestHost.snapshot?.policy.level, "off", "切断先成功后，切断期间发出的暂停迟到不得把 off 覆盖回 askBeforeAct");
      assert.equal(latestHost.actionError, null);

      // 4c: 多次暂停乱序（后发暂停失败，先发暂停后返回成功不得覆盖失败）
      liveSnapshot = approvalSnap;
      await mounted.act(async () => {
        await latestHost.refresh();
      });
      const pauseOld = pushDeferred("ai_pause");
      const pauseNew = pushDeferred("ai_pause");
      await mounted.act(() => {
        mounted.byTestId.get("ai-pause").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-pause").props.onClick();
      });
      await mounted.act(() => {
        pauseNew.resolve({ ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } });
      });
      await mounted.act(() => {
        pauseOld.resolve({ ok: true, data: pausedSnap });
      });
      assert.equal(latestHost.actionError?.action, "pause", "旧暂停响应不得覆盖更新暂停的失败状态");
      assert.ok(mounted.html.includes("暂停 AI 失败"));

      // ------------------------------------------------------------------
      // 场景 5：多次切断响应乱序（全组合：新成功/旧失败、新失败/旧成功、新成功/旧成功）
      // ------------------------------------------------------------------
      await mounted.act(() => {
        mounted.byTestId.get("ai-dismiss-error").props.onClick();
      });

      // 5a: cutoff#1 慢失败，cutoff#2 快成功 -> 保持 cutoff#2 快照且不误报旧失败
      const cutOldFail = pushDeferred("ai_cutoff");
      const cutNewOk = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      liveSnapshot = cutoffSnap2;
      await mounted.act(() => {
        cutNewOk.resolve({ ok: true, data: cutoffSnap2 });
      });
      assert.equal(latestHost.stopping, true, "尚有在途切断请求时 stopping 保持为 true");
      await mounted.act(() => {
        cutOldFail.resolve({ ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } });
      });
      assert.equal(latestHost.stopping, false);
      assert.equal(latestHost.snapshot?.lastCommand, "cutoff-v2");
      assert.equal(latestHost.actionError, null, "旧切断失败不得覆盖更新切断的成功结果");

      // 5b: cutoff#1 慢成功（旧快照），cutoff#2 快失败 -> 保持最新切断失败告警且不被旧成功覆盖
      const cutOldOk = pushDeferred("ai_cutoff");
      const cutNewFail = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        cutNewFail.resolve({ ok: false, error: { code: "TIMEOUT", reason: "timeout" } });
      });
      await mounted.act(() => {
        cutOldOk.resolve({ ok: true, data: approvalSnap });
      });
      assert.equal(latestHost.stopping, false);
      assert.equal(latestHost.actionError?.code, "TIMEOUT", "旧切断成功不得吞掉最新切断的超时失败");
      assert.equal(latestHost.actionError?.action, "cutoff");
      assert.equal(latestHost.snapshot?.policy.level, "off", "旧切断响应不得覆盖较新的 off 状态");

      // 5c: cutoff#1 与 cutoff#2 均成功但乱序返回 -> 保留更新快照 cutoffSnap2
      const cutOldSnap = pushDeferred("ai_cutoff");
      const cutNewSnap = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      await mounted.act(() => {
        cutNewSnap.resolve({ ok: true, data: cutoffSnap2 });
      });
      await mounted.act(() => {
        cutOldSnap.resolve({ ok: true, data: cutoffSnap });
      });
      assert.equal(latestHost.snapshot?.lastCommand, "cutoff-v2", "先发后到的旧切断快照不得覆盖新切断快照");
      assert.equal(latestHost.actionError, null);

      // ------------------------------------------------------------------
      // 场景 6：页面切换与完整卸载及重新挂载恢复
      // ------------------------------------------------------------------
      // 6a: 切断在途时切离 AI 页（AIControlPage 卸载，useAIHostController 存活）-> 切断失败 -> 状态栏红标 -> 切回 AI 页仍见失败横幅
      liveSnapshot = approvalSnap;
      await mounted.act(async () => {
        await latestHost.refresh();
      });
      const cutDuringSwitch = pushDeferred("ai_cutoff");
      await mounted.act(() => {
        mounted.byTestId.get("ai-cutoff").props.onClick();
      });
      mounted.rerender({ activePage: false, showPage: false });
      assert.ok(mounted.html.includes("AI 停机中"), "切离 AI 页时顶部状态栏应显示停机中");
      await mounted.act(() => {
        cutDuringSwitch.resolve({ ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } });
      });
      assert.ok(mounted.html.includes("AI 切断失败"), "切离 AI 页期间切断失败必须在状态栏显著警示");
      mounted.rerender({ activePage: true, showPage: true });
      await mounted.act(async () => undefined);
      assert.ok(mounted.byTestId.has("ai-action-error"), "切回 AI 页后切断失败横幅仍须可见，不得被回页刷新吞掉");
      assert.equal(latestHost.actionError?.action, "cutoff");

      // 6b: 整页控制器卸载期间存在在途切断/刷新，resolve 与 reject 均不抛异常
      const unmountCut = pushDeferred("ai_cutoff");
      const unmountCutPromise = latestHost.runSnapshotAction(() => mod.aiClient.cutoff(), { priority: "stop", kind: "cutoff" });
      mounted.unmount();
      unmountCut.reject(new Error("unmounted transport error"));
      const unmountRes = await unmountCutPromise;
      assert.equal(unmountRes.ok, false);
      assert.equal(unmountRes.error.code, "IPC_ERROR");

      // ------------------------------------------------------------------
      // 场景 7：重新挂载后正常恢复操作（切断 -> 重新应用策略 -> 启动监听 -> 暂停 -> 恢复 -> 批准）
      // ------------------------------------------------------------------
      resetHandler();
      liveSnapshot = cutoffSnap;
      mounted = mount(ControlledPage, { activePage: true, showPage: true }, "zh");
      await mounted.act(async () => undefined);
      assert.equal(latestHost.stopping, false);
      assert.equal(latestHost.busy, false);
      assert.equal(latestHost.actionError, null);
      assert.equal(mounted.byTestId.get("ai-current-level")?.props.children, "关闭");

      // 选择 simOnly 并应用策略
      await mounted.act(() => {
        mounted.byTestId.get("ai-level-simOnly").props.onClick();
      });
      assert.equal(mounted.byTestId.get("ai-apply-policy")?.props.disabled, false);
      const applyDef = pushDeferred("ai_policy_update");
      await mounted.act(() => {
        mounted.byTestId.get("ai-apply-policy").props.onClick();
      });
      liveSnapshot = simStoppedSnap;
      await mounted.act(() => {
        applyDef.resolve({ ok: true, data: simStoppedSnap });
      });
      assert.equal(latestHost.snapshot?.policy.level, "simOnly");
      assert.equal(mounted.byTestId.get("ai-listen")?.props.disabled, false);

      // 启动本机监听
      const listenDef = pushDeferred("ai_listen");
      await mounted.act(() => {
        mounted.byTestId.get("ai-listen").props.onClick();
      });
      liveSnapshot = simListeningSnap;
      await mounted.act(() => {
        listenDef.resolve({ ok: true, data: simListeningSnap });
      });
      assert.equal(latestHost.snapshot?.listening, true);

      // 暂停 -> 恢复
      const pauseRec = pushDeferred("ai_pause");
      await mounted.act(() => {
        mounted.byTestId.get("ai-pause").props.onClick();
      });
      liveSnapshot = pausedSnap;
      await mounted.act(() => {
        pauseRec.resolve({ ok: true, data: pausedSnap });
      });
      assert.equal(latestHost.snapshot?.paused, true);
      assert.equal(mounted.byTestId.get("ai-resume")?.props.disabled, false);

      const resumeRec = pushDeferred("ai_resume");
      await mounted.act(() => {
        mounted.byTestId.get("ai-resume").props.onClick();
      });
      liveSnapshot = approvalSnap;
      await mounted.act(() => {
        resumeRec.resolve({ ok: true, data: approvalSnap });
      });
      assert.equal(latestHost.snapshot?.paused, false);
      assert.equal(mounted.byTestId.get("ai-approve-0")?.props.disabled, false);

      // 正常批准一次
      const approveRec = pushDeferred("ai_decide");
      await mounted.act(() => {
        mounted.byTestId.get("ai-approve-0").props.onClick();
      });
      liveSnapshot = simListeningSnap;
      await mounted.act(() => {
        approveRec.resolve({ ok: true, data: simListeningSnap });
      });
      assert.equal(latestHost.busy, false);
      assert.equal(latestHost.actionError, null);
      assert.equal(latestHost.snapshot?.pending.length, 0);
      mounted.unmount();
    });

    await t.test("14. #404 旧日志重复序号补齐导出、请求页长契约、行唯一 React key 与真实变更拦截", async () => {
      // 镜像 Sources/DSCore/AIAuditLog.swift desktopPage + Sources/DSCoreFFI/AIHostBridge.swift 默认 limit=50 契约
      function dscoreDesktopPage(appendOrderRecords, args, exportMode) {
        const before = args?.before;
        const limit = args?.limit ?? 50;
        if (
          !Number.isInteger(limit) || limit < 1 || limit > 100 ||
          (before !== undefined && (!Number.isInteger(before) || before <= 0))
        ) {
          return { ok: false, error: { code: "INVALID_ARGUMENT", reason: "invalid_page" } };
        }
        const ordered = appendOrderRecords
          .map((record, offset) => ({ record, offset }))
          .sort((a, b) => (a.record.seq !== b.record.seq ? b.record.seq - a.record.seq : b.offset - a.offset))
          .map((item) => item.record);
        const page = [];
        let hasMore = false;
        for (const record of ordered) {
          if (before !== undefined && !(record.seq < before)) continue;
          if (page.length >= limit && record.seq !== page[page.length - 1].seq) {
            hasMore = true;
            break;
          }
          page.push(record);
        }
        const nextBefore = hasMore ? page[limit - 1].seq : null;
        if (exportMode) {
          return {
            ok: true,
            data: {
              jsonl: page.map((r) => `${JSON.stringify(r)}\n`).join(""),
              nextBefore,
            },
          };
        }
        return { ok: true, data: { records: page, nextBefore } };
      }

      function makeSeed(numbers, tag, baseTime) {
        return numbers.map((seq, off) => ({
          seq,
          time: baseTime + off,
          session: "s",
          action: `${tag}-${off}`,
          params: null,
          decision: "event",
        }));
      }

      // 14a: aiClient 参数校验 fail-closed（超过 100、非正数、非整数绝不静默丢弃回退 50）
      invokeCalls.length = 0;
      setInvokeHandler(async () => ({ ok: true, data: { jsonl: "", nextBefore: null } }));
      for (const [before, limit] of [
        [102, 101],
        [102, 0],
        [102, -5],
        [102, 50.5],
        [0, 50],
        [-1, 50],
        [1.2, 50],
      ]) {
        const pageBad = await mod.aiClient.auditPage(before, limit);
        assert.equal(pageBad.ok, false, `auditPage(${before}, ${limit}) 应 fail-closed`);
        assert.equal(pageBad.error.code, "INVALID_ARGUMENT");
        assert.equal(pageBad.error.reason, "invalid_page");

        const exportBad = await mod.aiClient.auditExport(before, limit);
        assert.equal(exportBad.ok, false, `auditExport(${before}, ${limit}) 应 fail-closed`);
        assert.equal(exportBad.error.code, "INVALID_ARGUMENT");
        assert.equal(exportBad.error.reason, "invalid_page");
      }
      assert.equal(invokeCalls.length, 0, "非法分页参数不得发往宿主以免静默回退默认值");

      // 14b: 独立验收复现数据——旧日志（备份 1..100 + 当前 101, 1..90）与新连续日志（备份 1..100 + 当前 101..191）
      const legacyAppendOrder = [
        ...makeSeed(Array.from({ length: 100 }, (_, i) => i + 1), "backup", 3000),
        ...makeSeed([101, ...Array.from({ length: 90 }, (_, i) => i + 1)], "live", 3100),
      ];
      const continuousAppendOrder = [
        ...makeSeed(Array.from({ length: 100 }, (_, i) => i + 1), "backup", 3000),
        ...makeSeed(Array.from({ length: 91 }, (_, i) => i + 101), "live", 3100),
      ];

      const status = makeStatus();
      const host = {
        snapshot: makeSnapshot(), loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(), clearActionError: () => undefined,
      };

      for (const dataset of [
        { name: "legacy", records: legacyAppendOrder, cursor: 102, extra: 1 },
        { name: "new-log", records: continuousAppendOrder, cursor: 192, extra: 0 },
      ]) {
        let activeRecords = [...dataset.records];
        let lastExportPayload = null;
        invokeCalls.length = 0;
        setInvokeHandler(async (cmd, args) => {
          if (cmd === "ai_cli_health") return { ok: true, data: makeCLIHealth() };
          if (cmd === "ai_audit_page") return dscoreDesktopPage(activeRecords, args, false);
          if (cmd === "ai_audit_export") {
            const res = dscoreDesktopPage(activeRecords, args, true);
            lastExportPayload = res.ok ? res.data.jsonl : null;
            return res;
          }
          throw new Error(`unexpected cmd: ${cmd}`);
        });

        const page = mount(mod.AIControlPage, { status, derived: mod.derive(status), hostOverride: host }, "zh");
        await page.act(async () => undefined);

        for (const size of [20, 50, 100]) {
          await page.act(() => {
            page.byTestId.get("ai-audit-limit").props.onChange({ target: { value: String(size) } });
          });
          await page.act(async () => undefined);

          const expectedRows = size + dataset.extra;
          assert.equal(page.auditRows.length, expectedRows, `${dataset.name} limit=${size} 应展示 ${expectedRows} 行`);
          assert.equal(
            new Set(page.auditRows.map((r) => String(r.key))).size,
            expectedRows,
            `${dataset.name} limit=${size} 每行必须有唯一 React key`,
          );
          assert.equal(
            new Set(page.auditRows.map((r) => r.testId)).size,
            expectedRows,
            `${dataset.name} limit=${size} 每行必须有唯一 data-testid`,
          );
          assert.ok(page.html.includes(`第 1 页 · 本页 ${expectedRows} 条`));

          lastExportPayload = null;
          await page.act(() => page.byTestId.get("ai-audit-export").props.onClick());
          await page.act(async () => undefined);

          const lastExportCall = invokeCalls.filter((c) => c.command === "ai_audit_export").at(-1);
          assert.deepEqual(
            lastExportCall.args,
            { before: dataset.cursor, limit: size },
            `${dataset.name} limit=${size} 导出必须传原始请求页长 limit=${size} 与首页锚定 before=${dataset.cursor}`,
          );
          assert.equal(page.byTestId.has("ai-audit-export-error"), false, `${dataset.name} limit=${size} 不应误报内容冲突`);
          assert.ok(page.byTestId.has("ai-audit-export-result"), `${dataset.name} limit=${size} 应成功导出`);
          assert.ok(page.html.includes(`已导出 ${expectedRows} 行 JSONL`));
          const exportedLines = lastExportPayload.trim().split("\n");
          assert.equal(exportedLines.length, expectedRows, `${dataset.name} limit=${size} 导出 JSONL 行数应与展示一致`);
        }

        // 14c: 仅针对 legacy 数据进一步验证：后续页/末页逐页导出总计 191 条、日志新增时首页锚定、刷新与上一页
        if (dataset.name === "legacy") {
          // 当前在 limit=100 第 1 页（101 条）：先追加 seq=102/103 新记录，不刷新直接导出仍精准导出原 101 条
          activeRecords = [
            ...activeRecords,
            { seq: 102, time: 3300, session: "s", action: "new-102", params: null, decision: "allowed" },
            { seq: 103, time: 3301, session: "s", action: "new-103", params: null, decision: "allowed" },
          ];
          await page.act(() => page.byTestId.get("ai-audit-export").props.onClick());
          await page.act(async () => undefined);
          assert.equal(page.byTestId.has("ai-audit-export-error"), false, "新增记录后导出原第 1 页仍应匹配");
          assert.ok(page.html.includes("已导出 101 行 JSONL"));
          assert.equal(lastExportPayload.includes('"seq":102'), false, "第 1 页锚定导出不得混入后续新增记录 #102");

          // 翻到第 2 页（末页，before=46，展示 90 条），直接导出应发送 before=46, limit=100 并导出 90 条
          await page.act(() => page.byTestId.get("ai-audit-next").props.onClick());
          await page.act(async () => undefined);
          assert.equal(page.auditRows.length, 90);
          assert.equal(new Set(page.auditRows.map((r) => String(r.key))).size, 90);
          assert.equal(page.byTestId.get("ai-audit-next")?.props.disabled, true);
          await page.act(() => page.byTestId.get("ai-audit-export").props.onClick());
          await page.act(async () => undefined);
          const page2ExportCall = invokeCalls.filter((c) => c.command === "ai_audit_export").at(-1);
          assert.deepEqual(page2ExportCall.args, { before: 46, limit: 100 });
          assert.ok(page.html.includes("已导出 90 行 JSONL"));

          // 返回上一页 + 刷新：回到第 1 页看到 #103，导出锚定 before=104, limit=100
          await page.act(() => page.byTestId.get("ai-audit-prev").props.onClick());
          await page.act(async () => undefined);
          await page.act(() => page.byTestId.get("ai-audit-refresh").props.onClick());
          await page.act(async () => undefined);
          assert.equal(page.auditRows[0].seq, 103);
          const refreshedRowCount = page.auditRows.length;
          await page.act(() => page.byTestId.get("ai-audit-export").props.onClick());
          await page.act(async () => undefined);
          const refreshExportCall = invokeCalls.filter((c) => c.command === "ai_audit_export").at(-1);
          assert.deepEqual(refreshExportCall.args, { before: 104, limit: 100 });
          assert.ok(page.html.includes(`已导出 ${refreshedRowCount} 行 JSONL`));

          // 14d: 完整逐页走完 limit=50（51 + 50 + 50 + 40 = 191 条），每页均可导出且并集无漏无重
          activeRecords = [...dataset.records];
          await page.act(() => {
            page.byTestId.get("ai-audit-limit").props.onChange({ target: { value: "50" } });
          });
          await page.act(async () => undefined);
          const pageCounts = [];
          const exportedAllActions = [];
          for (let guard = 0; guard < 10; guard += 1) {
            pageCounts.push(page.auditRows.length);
            await page.act(() => page.byTestId.get("ai-audit-export").props.onClick());
            await page.act(async () => undefined);
            assert.equal(page.byTestId.has("ai-audit-export-error"), false);
            for (const line of lastExportPayload.trim().split("\n")) {
              exportedAllActions.push(JSON.parse(line).action);
            }
            if (page.byTestId.get("ai-audit-next")?.props.disabled) break;
            await page.act(() => page.byTestId.get("ai-audit-next").props.onClick());
            await page.act(async () => undefined);
          }
          assert.deepEqual(pageCounts, [51, 50, 50, 40]);
          assert.equal(exportedAllActions.length, 191);
          assert.equal(new Set(exportedAllActions).size, 191, "逐页导出 191 条旧日志应与全量无遗漏、无重复");
        }

        page.unmount();
      }

      // 14e: 边界场景——3 条同号记录在页尾（limit=100 返回 103 条）、末页同号补齐（>limit 且 nextBefore=null）、
      // 完全同内容重复行 React key 唯一性、空页导出不发 RPC、真实内容变化严格拦截
      const tripleTailRecords = [
        ...makeSeed(Array.from({ length: 99 }, (_, i) => i + 2), "main", 4000),
        { seq: 1, time: 3901, session: "s", action: "same-1", params: { k: 1 }, decision: "event" },
        { seq: 1, time: 3901, session: "s", action: "same-1", params: { k: 1 }, decision: "event" },
        { seq: 1, time: 3902, session: "s", action: "same-2", params: { k: 2 }, decision: "event" },
        { seq: 1, time: 3903, session: "s", action: "same-3", params: { k: 3 }, decision: "event" },
      ];
      let mode = "triple";
      let exportMutator = null;
      invokeCalls.length = 0;
      setInvokeHandler(async (cmd, args) => {
        if (cmd === "ai_cli_health") return { ok: true, data: makeCLIHealth() };
        if (cmd === "ai_audit_page") {
          if (mode === "empty") return { ok: true, data: { records: [], nextBefore: null } };
          return dscoreDesktopPage(tripleTailRecords, args, false);
        }
        if (cmd === "ai_audit_export") {
          const res = dscoreDesktopPage(tripleTailRecords, args, true);
          if (exportMutator && res.ok) {
            return { ok: true, data: { ...res.data, jsonl: exportMutator(res.data.jsonl) } };
          }
          return res;
        }
        throw new Error(`unexpected cmd: ${cmd}`);
      });

      const edgePage = mount(mod.AIControlPage, { status, derived: mod.derive(status), hostOverride: host }, "zh");
      await edgePage.act(async () => undefined);
      await edgePage.act(() => {
        edgePage.byTestId.get("ai-audit-limit").props.onChange({ target: { value: "100" } });
      });
      await edgePage.act(async () => undefined);
      // 99 条 (100..2) + 4 条 seq=1 = 103 条（且已是末页 nextBefore=null，包含两条完全同内容的 seq=1）
      assert.equal(edgePage.auditRows.length, 103);
      assert.equal(new Set(edgePage.auditRows.map((r) => String(r.key))).size, 103, "含完全同内容重复行时 React key 仍必须全部唯一");
      assert.equal(new Set(edgePage.auditRows.map((r) => r.testId)).size, 103);
      assert.equal(edgePage.byTestId.get("ai-audit-next")?.props.disabled, true, "末页同号补齐后下一页应禁用");
      await edgePage.act(() => edgePage.byTestId.get("ai-audit-export").props.onClick());
      await edgePage.act(async () => undefined);
      assert.equal(edgePage.byTestId.has("ai-audit-export-error"), false);
      assert.ok(edgePage.html.includes("已导出 103 行 JSONL"));

      // 真实内容变化 1：同号记录顺序互换（seq 序列完全不变但记录内容顺序变了）必须报错拦截
      exportMutator = (jsonl) => {
        const lines = jsonl.trim().split("\n");
        const last = lines.length - 1;
        [lines[last - 3], lines[last]] = [lines[last], lines[last - 3]];
        return `${lines.join("\n")}\n`;
      };
      await edgePage.act(() => edgePage.byTestId.get("ai-audit-export").props.onClick());
      await edgePage.act(async () => undefined);
      assert.ok(edgePage.byTestId.has("ai-audit-export-error"), "同号记录内容/顺序变化时必须拒绝导出");
      assert.equal(edgePage.byTestId.has("ai-audit-export-result"), false);

      // 真实内容变化 2：某条记录字段被篡改（seq 不变但 action 变化）必须报错拦截
      exportMutator = (jsonl) => jsonl.replace('"same-3"', '"mutated-3"');
      await edgePage.act(() => edgePage.byTestId.get("ai-audit-export").props.onClick());
      await edgePage.act(async () => undefined);
      assert.ok(edgePage.byTestId.has("ai-audit-export-error"), "同号记录字段变化时必须拒绝导出");
      assert.equal(edgePage.byTestId.has("ai-audit-export-result"), false);

      // 真实内容变化 3：导出条数减少（模拟日志轮转丢失旧备份）必须报错拦截
      exportMutator = (jsonl) => `${jsonl.trim().split("\n").slice(0, 51).join("\n")}\n`;
      await edgePage.act(() => edgePage.byTestId.get("ai-audit-export").props.onClick());
      await edgePage.act(async () => undefined);
      assert.ok(edgePage.byTestId.has("ai-audit-export-error"), "导出条数缩水时必须拒绝导出");

      // 真实内容变化 4：损坏 JSONL 行必须报错拦截
      exportMutator = (jsonl) => `${jsonl}{bad-json\n`;
      await edgePage.act(() => edgePage.byTestId.get("ai-audit-export").props.onClick());
      await edgePage.act(async () => undefined);
      assert.ok(edgePage.byTestId.has("ai-audit-export-error"), "导出含损坏 JSON 行时必须拒绝导出");

      // 空页导出：不发 ai_audit_export RPC，提示无记录
      exportMutator = null;
      mode = "empty";
      const exportCountBeforeEmpty = invokeCalls.filter((c) => c.command === "ai_audit_export").length;
      await edgePage.act(() => edgePage.byTestId.get("ai-audit-refresh").props.onClick());
      await edgePage.act(async () => undefined);
      await edgePage.act(() => edgePage.byTestId.get("ai-audit-export").props.onClick());
      await edgePage.act(async () => undefined);
      assert.equal(
        invokeCalls.filter((c) => c.command === "ai_audit_export").length,
        exportCountBeforeEmpty,
        "空页点击导出不应调用 ai_audit_export",
      );
      assert.ok(edgePage.html.includes("当前页没有可导出的审计记录。"));
      edgePage.unmount();
    });

    await t.test("15. #398 中英文消歧回归：审计决策徽章、错误码、审批按钮与目标连接状态均不暴露内部后缀且无串译", () => {
      // 15a: 全量审计决策徽章中英文对照
      const expectedDecisions = [
        ["allowed", "放行", "Allowed"],
        ["denied", "拒绝", "Denied"],
        ["failed", "失败", "Failed"],
        ["event", "事件", "Event"],
      ];
      for (const [decision, zh, en] of expectedDecisions) {
        mod.forceLanguage("zh");
        const zhText = mod.auditDecisionLabel(decision);
        assert.equal(zhText, zh, `中文 auditDecisionLabel(${decision}) 应为「${zh}」`);
        assert.doesNotMatch(zhText, /（审计）|（错误）|ai\./, `中文决策文案不得暴露内部后缀或翻译键：${zhText}`);

        mod.forceLanguage("en");
        const enText = mod.auditDecisionLabel(decision);
        assert.equal(enText, en, `英文 auditDecisionLabel(${decision}) 应为 "${en}"`);
        assert.equal(mod.hasCJK(enText), false, `英文决策文案不得泄漏中文：${enText}`);
      }

      // 15b: 全量 23 个错误码中英文对照（含 NOT_CONNECTED -> 未连接 / Not Connected）
      const expectedErrorCodes = [
        ["DENIED_BY_POLICY", "策略拒绝", "Denied by Policy"],
        ["REJECTED_BY_APPROVAL", "审批未通过", "Rejected by Approval"],
        ["BLOCKED_BY_SAFETY_GATE", "安全门拦截", "Blocked by Safety Gate"],
        ["EXCEEDED_LIMIT", "超出限制", "Exceeded Limit"],
        ["ABORTED_BY_HUMAN", "人工中止", "Aborted by Human"],
        ["ABORTED_BY_STOP_REQUEST", "停机请求中止", "Aborted by Stop Request"],
        ["TIMEOUT_AUTO_DISABLED", "超时自动失能", "Timeout Auto-Disabled"],
        ["RATE_LIMITED", "触发限流熔断", "Rate Limited"],
        ["INVALID_ARGUMENT", "参数无效", "Invalid Argument"],
        ["PROTOCOL_MISMATCH", "协议不匹配", "Protocol Mismatch"],
        ["UNAUTHORIZED", "未授权", "Unauthorized"],
        ["NOT_CONNECTED", "未连接", "Not Connected"],
        ["NOT_FOUND", "未找到", "Not Found"],
        ["UNAVAILABLE", "服务不可用", "Unavailable"],
        ["TIMEOUT", "操作超时", "Timeout"],
        ["CORRUPT_FILE", "文件损坏", "Corrupt File"],
        ["IO_ERROR", "文件读写失败", "I/O Error"],
        ["METHOD_NOT_FOUND", "方法不存在", "Method Not Found"],
        ["INTERNAL_ERROR", "内部错误", "Internal Error"],
        ["IPC_ERROR", "通信异常", "IPC Error"],
        ["NETWORK_ERROR", "网络异常", "Network Error"],
        ["INVALID_RESPONSE", "响应格式异常", "Invalid Host Response"],
        ["CONFLICT", "状态冲突", "State Conflict"],
      ];
      for (const [code, zh, en] of expectedErrorCodes) {
        mod.forceLanguage("zh");
        const zhText = mod.errorCodeLabel(code);
        assert.equal(zhText, zh, `中文 errorCodeLabel(${code}) 应为「${zh}」`);
        assert.doesNotMatch(zhText, /（审计）|（错误）|ai\./, `中文错误码文案不得暴露内部后缀或翻译键：${zhText}`);

        mod.forceLanguage("en");
        const enText = mod.errorCodeLabel(code);
        assert.equal(enText, en, `英文 errorCodeLabel(${code}) 应为 "${en}"`);
        assert.equal(mod.hasCJK(enText), false, `英文错误码文案不得泄漏中文：${enText}`);
      }
      assert.equal(mod.errorCodeLabel("FUTURE_UNKNOWN_CODE"), "FUTURE_UNKNOWN_CODE");

      // 15c: errorReasonMessage 兜底路径不泄漏（错误）后缀
      mod.forceLanguage("zh");
      assert.equal(mod.errorReasonMessage(undefined, "NOT_CONNECTED"), "未连接");
      assert.equal(mod.errorReasonMessage("custom_reason", "NOT_CONNECTED"), "未连接 (custom_reason)");
      assert.equal(mod.t("拒绝"), "拒绝");
      assert.equal(mod.t("拒绝", "ai.audit.decision"), "拒绝");
      assert.equal(mod.t("拒绝", "ai.approval.action"), "拒绝");
      assert.equal(mod.t("拒绝", "unknown.context"), "拒绝");
      assert.equal(mod.t("未连接"), "未连接");
      assert.equal(mod.t("未连接", "ai.errorCode"), "未连接");
      assert.equal(mod.t("未连接", "ai.target"), "未连接");

      mod.forceLanguage("en");
      assert.equal(mod.errorReasonMessage(undefined, "NOT_CONNECTED"), "Not Connected");
      assert.equal(mod.errorReasonMessage("custom_reason", "NOT_CONNECTED"), "Not Connected (custom_reason)");
      assert.equal(mod.t("拒绝"), "Reject");
      assert.equal(mod.t("拒绝", "ai.approval.action"), "Reject");
      assert.equal(mod.t("拒绝", "ai.audit.decision"), "Denied");
      assert.equal(mod.t("拒绝", "unknown.context"), "Reject");
      assert.equal(mod.t("未连接"), "Disconnected");
      assert.equal(mod.t("未连接", "ai.target"), "Disconnected");
      assert.equal(mod.t("未连接", "ai.errorCode"), "Not Connected");

      // 15d: 整页渲染回归——同时包含审批拒绝按钮、目标未连接、NOT_CONNECTED 报错横幅与全 4 种审计决策徽章
      const status = makeStatus({ commState: "disconnected", host: "" });
      const snap = makeSnapshot({
        policy: { level: "askBeforeAct", guardrails: mod.presetGuardrails("askBeforeAct") },
        target: null,
        safety: { connected: false, loopback: false },
        pending: [
          {
            id: "req-398-1",
            request: { session: "s-1", method: "enable", target: "127.0.0.1", params: { mode: "teleop", duration: 5 }, leaseId: null },
            rawParamsJson: '{"duration":5,"mode":"teleop"}',
            rawRequestJson: '{"leaseId":null,"method":"enable","params":{"duration":5,"mode":"teleop"},"session":"s-1","target":"127.0.0.1"}',
            secondsRemaining: 20,
            untrusted: true,
          },
        ],
      });
      const host = {
        snapshot: snap,
        loading: false,
        stale: false,
        staleSeconds: 0,
        lastUpdatedAt: Date.now(),
        loadError: null,
        actionError: { code: "NOT_CONNECTED", reason: "robot_connection_lost" },
        busy: false,
        refresh: async () => undefined,
        applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(),
        clearActionError: () => undefined,
      };
      const auditPage = {
        nextBefore: null,
        records: [
          { seq: 4, time: 1797240004, session: "s-1", action: "input.set", params: null, decision: "allowed" },
          { seq: 3, time: 1797240003, session: "s-1", action: "enable", params: { duration: 5 }, decision: "denied", errorCode: "NOT_CONNECTED", reason: "robot_connection_lost" },
          { seq: 2, time: 1797240002, session: "s-1", action: "nt.set", params: null, decision: "failed", errorCode: "TIMEOUT", reason: "timeout" },
          { seq: 1, time: 1797240001, session: "-", action: "desktop.listen", params: null, decision: "event" },
        ],
      };

      const zhPage = render(mod.AIControlPage, {
        status,
        derived: mod.derive(status),
        hostOverride: host,
        fixtures: { auditPage, cliHealth: makeCLIHealth() },
      }, "zh");
      assert.equal(zhPage.html.includes("拒绝（审计）"), false, "中文页面不得出现「拒绝（审计）」");
      assert.equal(zhPage.html.includes("未连接（错误）"), false, "中文页面不得出现「未连接（错误）」");
      assert.equal(zhPage.html.includes("ai.audit.decision"), false, "中文页面不得暴露内部上下文键");
      assert.equal(zhPage.html.includes("ai.errorCode"), false, "中文页面不得暴露内部上下文键");
      assert.ok(zhPage.html.includes("操作被拒绝 · 未连接"), "中文 NOT_CONNECTED 报错横幅应显示「操作被拒绝 · 未连接」");
      assert.equal(zhPage.byTestId.get("ai-target-peer")?.props.children, "未连接");
      assert.ok(zhPage.html.includes("data-testid=\"ai-reject-0\"") && zhPage.html.includes("拒绝</button>"));
      const zhDeniedRowHtml = zhPage.html.split('data-testid="ai-audit-row-3"')[1]?.split("</tr>")[0] ?? "";
      assert.ok(zhDeniedRowHtml.includes(">拒绝<"), `中文 denied 审计行应显示「拒绝」徽章：${zhDeniedRowHtml}`);
      assert.equal(zhDeniedRowHtml.includes("拒绝（审计）"), false);

      const enPage = render(mod.AIControlPage, {
        status,
        derived: mod.derive(status),
        hostOverride: host,
        fixtures: { auditPage, cliHealth: makeCLIHealth() },
      }, "en");
      assert.equal(mod.hasCJK(enPage.html), false, "英文页面不得泄漏任何中文字符");
      assert.equal(enPage.html.includes("ai.audit.decision"), false);
      assert.equal(enPage.html.includes("ai.errorCode"), false);
      assert.ok(enPage.html.includes("Action Refused · Not Connected"), "英文 NOT_CONNECTED 报错横幅应显示 Not Connected");
      assert.equal(enPage.byTestId.get("ai-target-peer")?.props.children, "Disconnected", "英文目标未连接应显示 Disconnected");
      assert.ok(enPage.html.includes("Reject</button>"), "英文审批拒绝按钮应显示 Reject");
      const enDeniedRowHtml = enPage.html.split('data-testid="ai-audit-row-3"')[1]?.split("</tr>")[0] ?? "";
      assert.ok(enDeniedRowHtml.includes(">Denied<"), `英文 denied 审计行应显示 Denied 徽章：${enDeniedRowHtml}`);
      assert.equal(enDeniedRowHtml.includes(">Reject<"), false, "英文审计徽章不得串译为 Reject");
    });

    await t.test("16. #397 空闲撤权倒计时真实快照契约、旧快照兼容、自定义落点、200ms 刷新次数与切页/断联/恢复生命周期", async () => {
      // 16a: 可控假时钟（同时统计 200ms 定时器活跃数与触发次数）
      let fakeNow = 100_000;
      let nextIntervalId = 1;
      const activeIntervals = new Map();
      let ticks200 = 0;
      let created200 = 0;
      let cleared200 = 0;

      const origDateNow = Date.now;
      const origSetInterval = globalThis.window.setInterval;
      const origClearInterval = globalThis.window.clearInterval;

      Date.now = () => fakeNow;
      globalThis.window.setInterval = (fn, ms) => {
        const id = nextIntervalId++;
        const intervalMs = Number(ms);
        activeIntervals.set(id, { fn, ms: intervalMs, nextAt: fakeNow + intervalMs });
        if (intervalMs === 200) created200 += 1;
        return id;
      };
      globalThis.window.clearInterval = (id) => {
        const entry = activeIntervals.get(id);
        if (entry && entry.ms === 200) cleared200 += 1;
        activeIntervals.delete(id);
      };

      const countActive200 = () => [...activeIntervals.values()].filter((e) => e.ms === 200).length;

      const advanceClock = async (ms, mountedPage = null) => {
        const target = fakeNow + ms;
        while (true) {
          let dueId = null;
          let dueAt = target + 1;
          for (const [id, entry] of activeIntervals.entries()) {
            if (entry.nextAt <= target && entry.nextAt < dueAt) {
              dueAt = entry.nextAt;
              dueId = id;
            }
          }
          if (dueId === null) break;
          fakeNow = dueAt;
          const entry = activeIntervals.get(dueId);
          if (!entry) continue;
          entry.nextAt = fakeNow + entry.ms;
          if (entry.ms === 200) ticks200 += 1;
          if (mountedPage) {
            await mountedPage.act(() => {
              entry.fn();
            });
          } else {
            entry.fn();
          }
        }
        fakeNow = target;
      };

      // 构造与 DSCore AIDesktopControl.snapshot / AILeaseGuard.Summary.json 逐字段一致的原始载荷并经 parseAISnapshot 解析
      const parseRawHostSnapshot = ({
        configuredLevel = "off",
        effectiveLevel = configuredLevel,
        idleDowngraded = false,
        idleSecondsRemaining = undefined,
        includeExplicitNullIdle = false,
        activeLease = undefined,
        leaseSecondsRemaining = undefined,
        hardStopSecondsRemaining = undefined,
        breakerCoolingSecondsRemaining = undefined,
        breakerRejectionsInWindow = 0,
        pending = [],
        listening = configuredLevel !== "off",
        paused = false,
        connected = true,
        loopback = true,
        target = connected ? "127.0.0.1" : null,
        owner = activeLease ? "s-1" : null,
        idleRevokeSeconds = 2,
      } = {}) => {
        const guardrails = {
          ...mod.presetGuardrails(configuredLevel),
          idleRevokeSeconds,
        };
        const leaseObj = {
          configuredLevel,
          effectiveLevel,
          idleDowngraded,
          breakerRejectionsInWindow,
        };
        if (activeLease !== undefined) leaseObj.activeLease = activeLease;
        if (leaseSecondsRemaining !== undefined) leaseObj.leaseSecondsRemaining = leaseSecondsRemaining;
        if (hardStopSecondsRemaining !== undefined) leaseObj.hardStopSecondsRemaining = hardStopSecondsRemaining;
        if (includeExplicitNullIdle) {
          leaseObj.idleSecondsRemaining = null;
        } else if (idleSecondsRemaining !== undefined) {
          leaseObj.idleSecondsRemaining = idleSecondsRemaining;
        }
        if (breakerCoolingSecondsRemaining !== undefined) {
          leaseObj.breakerCoolingSecondsRemaining = breakerCoolingSecondsRemaining;
        }
        const raw = {
          policy: {
            level: configuredLevel,
            levelSummary: configuredLevel,
            guardrails,
            allows: {
              attach: configuredLevel !== "off",
              read: configuredLevel !== "off",
              control: effectiveLevel === "simOnly" || effectiveLevel === "askBeforeAct",
              realRobot: false,
            },
          },
          lease: leaseObj,
          paused,
          sessions: listening && owner ? [{ id: owner, client: { untrusted: true, source: "log.metadata", truncated: false, originalByteCount: 6, text: "ai-cli" } }] : [],
          listening,
          owner,
          lastCommand: null,
          lastStop: idleDowngraded ? "idle_revoked" : null,
          pending,
          target,
          safety: {
            enabled: Boolean(activeLease),
            connected,
            mode: 0,
            lease: activeLease ?? null,
            lastEnd: null,
            virtualInput: { neutral: true, activeSlots: [] },
            globalStopReady: true,
            estop: false,
            remoteEstop: false,
            watchdogHealthy: true,
            monitored: true,
            loopback: connected && loopback,
            paused,
          },
          virtualInput: { neutral: true, activeSlots: [] },
          inputHistory: [],
          ntWrites: [],
          arbitration: "neutral",
        };
        const parsed = mod.parseAISnapshot(raw);
        assert.ok(parsed, "真实宿主快照载荷必须被 parseAISnapshot 正常解析");
        return parsed;
      };

      const makeLiveHost = (snap, overrides = {}) => ({
        snapshot: snap,
        loading: false,
        stale: false,
        staleSeconds: 0,
        lastUpdatedAt: fakeNow,
        loadError: null,
        actionError: null,
        busy: false,
        stopping: false,
        refresh: async () => undefined,
        applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(),
        clearActionError: () => undefined,
        ...overrides,
      });

      const status = makeStatus();
      const derived = mod.derive(status);

      setInvokeHandler((command) => {
        if (command === "ai_audit_page") return Promise.resolve({ ok: true, data: { records: [], nextBefore: null } });
        if (command === "ai_cli_health") return Promise.resolve({ ok: true, data: makeCLIHealth({ listening: false, tokenReady: false, authenticatedSessions: 0 }) });
        return Promise.resolve({ ok: true, data: makeSnapshot() });
      });

      try {
        // 16b: 契约与旧快照兼容、自定义 idleRevokeTarget 静态判据核对
        const offNew = parseRawHostSnapshot({ configuredLevel: "off" });
        const offNull = parseRawHostSnapshot({ configuredLevel: "off", includeExplicitNullIdle: true });
        const offLegacy = parseRawHostSnapshot({ configuredLevel: "off", idleSecondsRemaining: 600 });
        assert.equal(offNew.lease.idleSecondsRemaining, undefined);
        assert.equal(offNull.lease.idleSecondsRemaining, undefined);
        assert.equal(mod.activeIdleSecondsRemaining(offNew.lease), null);
        assert.equal(mod.activeIdleSecondsRemaining(offLegacy.lease), null, "旧快照 Off 带 600s 也必须被拦截");
        assert.equal(mod.hasActiveCountdownTimers(offNew), false);
        assert.equal(mod.hasActiveCountdownTimers(offLegacy), false);

        const roDefault = parseRawHostSnapshot({ configuredLevel: "readOnly" });
        const roNull = parseRawHostSnapshot({ configuredLevel: "readOnly", includeExplicitNullIdle: true });
        assert.equal(mod.activeIdleSecondsRemaining(roDefault.lease), null);
        assert.equal(mod.activeIdleSecondsRemaining(roNull.lease), null);
        assert.equal(mod.hasActiveCountdownTimers(roDefault), false);

        // 自定义 idleRevokeTarget = "off" 时 Read-Only 档确实带有效倒计时，不能误隐藏
        const roCustomTarget = parseRawHostSnapshot({ configuredLevel: "readOnly", effectiveLevel: "readOnly", idleDowngraded: false, idleSecondsRemaining: 2 });
        assert.equal(mod.activeIdleSecondsRemaining(roCustomTarget.lease), 2, "自定义 idleRevokeTarget=off 下 Read-Only 真实倒计时不得被误隐藏");
        assert.equal(mod.hasActiveCountdownTimers(roCustomTarget), true);
        const roCustomDowngradedLegacy = parseRawHostSnapshot({ configuredLevel: "readOnly", effectiveLevel: "off", idleDowngraded: true, idleSecondsRemaining: 0 });
        assert.equal(mod.activeIdleSecondsRemaining(roCustomDowngradedLegacy.lease), null, "自定义落点降级到 Off 后即使旧快照带 0.0 也必须隐藏");
        assert.equal(mod.hasActiveCountdownTimers(roCustomDowngradedLegacy), false);

        // 已闲置降级（新快照缺键 + 旧快照带 0.0）
        const downgradedNew = parseRawHostSnapshot({ configuredLevel: "simOnly", effectiveLevel: "readOnly", idleDowngraded: true });
        const downgradedLegacy = parseRawHostSnapshot({ configuredLevel: "simOnly", effectiveLevel: "readOnly", idleDowngraded: true, idleSecondsRemaining: 0 });
        assert.equal(mod.activeIdleSecondsRemaining(downgradedNew.lease), null);
        assert.equal(mod.activeIdleSecondsRemaining(downgradedLegacy.lease), null);
        assert.equal(mod.hasActiveCountdownTimers(downgradedNew), false);
        assert.equal(mod.hasActiveCountdownTimers(downgradedLegacy), false);

        // 持有活跃租约时即使旧快照混入多余 idleSecondsRemaining 也不显示空闲倒计时
        const activeLeaseObj = { id: 9, mode: "teleop", target: "127.0.0.1", startedAt: 10, renewalDeadline: 11, hardStopAt: 15, requestedDuration: 5 };
        const leasedWithStrayIdle = parseRawHostSnapshot({
          configuredLevel: "simOnly",
          activeLease: activeLeaseObj,
          leaseSecondsRemaining: 1,
          hardStopSecondsRemaining: 5,
          idleSecondsRemaining: 600,
        });
        assert.equal(mod.activeIdleSecondsRemaining(leasedWithStrayIdle.lease), null);
        assert.equal(mod.hasActiveCountdownTimers(leasedWithStrayIdle), true);

        // 16c: 挂载真实 AIControlPage（非 reference 模式），用可控时钟测量各状态实际显示与 200ms 刷新次数
        const page = mount(mod.AIControlPage, { status, derived, hostOverride: makeLiveHost(offNew) }, "zh");
        await page.act(async () => undefined);

        // 状态 1：Off -> 无空闲倒计时卡、显示无活跃控制租约、0 次 200ms 刷新
        assert.equal(page.byTestId.has("ai-idle-timer-card"), false, "Off 不得显示空闲自动撤权卡片");
        assert.equal(page.byTestId.has("ai-lease-timers"), false);
        assert.ok(page.byTestId.has("ai-no-active-lease") && page.html.includes("当前无活跃控制租约"));
        assert.equal(countActive200(), 0, "Off 不得启动 200ms 定时器");
        ticks200 = 0;
        await advanceClock(2000, page);
        assert.equal(ticks200, 0, "Off 持续 2 秒内 200ms 刷新次数必须为 0");

        // 状态 1b：旧快照 Off 带 600s -> 同样 0 刷新、不显示假倒计时
        page.rerender({ status, derived, hostOverride: makeLiveHost(offLegacy) });
        assert.equal(page.byTestId.has("ai-idle-timer-card"), false);
        assert.ok(page.byTestId.has("ai-no-active-lease"));
        assert.equal(countActive200(), 0);
        await advanceClock(1000, page);
        assert.equal(ticks200, 0, "旧快照 Off 200ms 刷新次数必须为 0");

        // 状态 2：默认 Read-Only -> 无空闲倒计时卡、显示无活跃控制租约、0 次 200ms 刷新
        page.rerender({ status, derived, hostOverride: makeLiveHost(roDefault) });
        assert.equal(page.byTestId.has("ai-idle-timer-card"), false, "默认 Read-Only 不得显示空闲自动撤权卡片");
        assert.ok(page.byTestId.has("ai-no-active-lease") && page.html.includes("当前无活跃控制租约"));
        assert.equal(countActive200(), 0, "默认 Read-Only 不得启动 200ms 定时器");
        ticks200 = 0;
        await advanceClock(2000, page);
        assert.equal(ticks200, 0, "默认 Read-Only 持续 2 秒内 200ms 刷新次数必须为 0");

        // 状态 2b：自定义 idleRevokeTarget = "off" 的 Read-Only -> 显示真实倒计时并正常 200ms 递减，到点停止
        page.rerender({ status, derived, hostOverride: makeLiveHost(roCustomTarget) });
        assert.ok(page.byTestId.has("ai-idle-timer-card"), "自定义落点 Off 的 Read-Only 应显示空闲倒计时卡片");
        assert.ok(page.html.includes("剩余 2.0s"));
        assert.equal(countActive200(), 1, "有效空闲倒计时应启动 1 个 200ms 定时器");
        ticks200 = 0;
        await advanceClock(600, page);
        assert.equal(ticks200, 3, "600ms 应恰好触发 3 次 200ms 刷新");
        assert.ok(page.html.includes("剩余 1.4s"), `自定义落点倒计时应推进到 1.4s：${page.html.match(/剩余 [0-9.]+s/)?.[0]}`);

        // 状态 3：高权限空闲（Sim-Only，idleRevokeSeconds=2s）-> 显示并递减
        const simIdle = parseRawHostSnapshot({ configuredLevel: "simOnly", idleSecondsRemaining: 2, idleRevokeSeconds: 2 });
        page.rerender({ status, derived, hostOverride: makeLiveHost(simIdle) });
        assert.ok(page.byTestId.has("ai-idle-timer-card"));
        assert.ok(page.html.includes("剩余 2.0s"));
        assert.equal(countActive200(), 1);
        ticks200 = 0;
        await advanceClock(1000, page);
        assert.equal(ticks200, 5, "Sim-Only 高权限空闲 1000ms 内应触发 5 次 200ms 刷新");
        assert.ok(page.html.includes("剩余 1.0s"));

        // 到点那一拍（idleSecondsRemaining=0, idleDowngraded=false）：显示 0.0s 且不再空转刷新
        const simAtBoundary = parseRawHostSnapshot({ configuredLevel: "simOnly", idleSecondsRemaining: 0, idleDowngraded: false, idleRevokeSeconds: 2 });
        page.rerender({ status, derived, hostOverride: makeLiveHost(simAtBoundary) });
        assert.ok(page.byTestId.has("ai-idle-timer-card") && page.html.includes("剩余 0.0s"));
        assert.equal(countActive200(), 0, "已到 0.0s 的边界拍不再空转 200ms 定时器");
        ticks200 = 0;
        await advanceClock(1000, page);
        assert.equal(ticks200, 0);

        // 状态 4：刚闲置降级（新快照缺键 & 旧快照带 0.0）-> 空闲卡消失、不停留 0.0s、显式提示无活跃租约、0 刷新
        for (const dgSnap of [downgradedNew, downgradedLegacy]) {
          page.rerender({ status, derived, hostOverride: makeLiveHost(dgSnap) });
          assert.equal(page.byTestId.has("ai-idle-timer-card"), false, "已闲置降级后不得显示空闲自动撤权卡片");
          assert.equal(page.html.includes("0.0s"), false, "已闲置降级后不得停留在 0.0s");
          assert.ok(page.byTestId.has("ai-idle-downgrade-banner"), "已闲置降级横幅应保留");
          assert.ok(page.byTestId.has("ai-no-active-lease") && page.html.includes("当前无活跃控制租约"));
          assert.equal(countActive200(), 0, "已闲置降级后必须撤销 200ms 定时器");
          ticks200 = 0;
          await advanceClock(2000, page);
          assert.equal(ticks200, 0, "已闲置降级持续 2 秒内 200ms 刷新次数必须为 0");
        }

        // 状态 5：重新授权（重新应用 Sim-Only）-> 横幅消失、空闲倒计时恢复并继续 200ms 刷新
        const reauthorized = parseRawHostSnapshot({ configuredLevel: "simOnly", effectiveLevel: "simOnly", idleDowngraded: false, idleSecondsRemaining: 2, idleRevokeSeconds: 2 });
        page.rerender({ status, derived, hostOverride: makeLiveHost(reauthorized) });
        assert.equal(page.byTestId.has("ai-idle-downgrade-banner"), false);
        assert.ok(page.byTestId.has("ai-idle-timer-card") && page.html.includes("剩余 2.0s"));
        assert.equal(countActive200(), 1);
        ticks200 = 0;
        await advanceClock(400, page);
        assert.equal(ticks200, 2);
        assert.ok(page.html.includes("剩余 1.6s"));

        // 状态 6：持有活跃租约（续期 + 硬停正常递减，即使旧快照混入 idleSecondsRemaining 也不画空闲卡）
        page.rerender({ status, derived, hostOverride: makeLiveHost(leasedWithStrayIdle) });
        assert.ok(page.byTestId.has("ai-lease-renewal-card") && page.byTestId.has("ai-lease-hardstop-card"));
        assert.equal(page.byTestId.has("ai-idle-timer-card"), false, "持有租约时不得显示空闲倒计时卡片");
        assert.equal(countActive200(), 1);
        ticks200 = 0;
        await advanceClock(400, page);
        assert.equal(ticks200, 2);
        assert.ok(page.html.includes("剩余 0.6 秒") && page.html.includes("剩余 4.6s"));

        // 状态 7：熔断冷却（独立于已闲置降级运行，归零后不留空 .ai-timers 容器且撤销 200ms 定时器）
        const downgradedWithBreaker = parseRawHostSnapshot({
          configuredLevel: "simOnly",
          effectiveLevel: "readOnly",
          idleDowngraded: true,
          breakerCoolingSecondsRemaining: 0.6,
          breakerRejectionsInWindow: 6,
        });
        page.rerender({ status, derived, hostOverride: makeLiveHost(downgradedWithBreaker) });
        assert.ok(page.byTestId.has("ai-breaker-banner") && page.byTestId.has("ai-breaker-timer-card"));
        assert.equal(page.byTestId.has("ai-idle-timer-card"), false);
        assert.equal(countActive200(), 1, "已降级但存在熔断冷却时 200ms 定时器必须继续运行");
        ticks200 = 0;
        await advanceClock(400, page);
        assert.equal(ticks200, 2);
        assert.ok(page.html.includes("0.2 秒"));
        await advanceClock(200, page);
        assert.equal(ticks200, 3);
        assert.equal(page.byTestId.has("ai-breaker-timer-card"), false, "冷却归零后应隐藏熔断卡片");
        assert.equal(page.byTestId.has("ai-lease-timers"), false, "冷却归零且无其他卡片时不得残留空的 ai-lease-timers 容器");
        assert.ok(page.byTestId.has("ai-no-active-lease"), "冷却归零后应恢复显示无活跃控制租约提示");
        assert.equal(countActive200(), 0, "所有倒计时归零后必须自动撤销 200ms 定时器");
        await advanceClock(1000, page);
        assert.equal(ticks200, 3, "冷却归零后不再产生多余刷新");

        // 状态 8：审批到期计时器 + 多计时器叠加（一个结束另一个仍在时继续刷新，全部结束才撤销）
        const pendingWithIdle = parseRawHostSnapshot({
          configuredLevel: "askBeforeAct",
          idleSecondsRemaining: 1.2,
          idleRevokeSeconds: 2,
          pending: [{
            id: "req-397-1",
            request: { session: "s-1", method: "enable", target: "127.0.0.1", params: { duration: 3, mode: "teleop" }, leaseId: null },
            rawParamsJson: '{"duration":3,"mode":"teleop"}',
            rawRequestJson: '{"leaseId":null,"method":"enable","params":{"duration":3,"mode":"teleop"},"session":"s-1","target":"127.0.0.1"}',
            secondsRemaining: 0.6,
            untrusted: true,
          }],
        });
        page.rerender({ status, derived, hostOverride: makeLiveHost(pendingWithIdle) });
        assert.ok(page.byTestId.has("ai-approval-card-0") && page.byTestId.has("ai-idle-timer-card"));
        assert.equal(countActive200(), 1);
        ticks200 = 0;
        await advanceClock(600, page);
        assert.equal(ticks200, 3);
        assert.ok(page.html.includes("审批已过期"), "0.6s 后审批卡应标记已过期");
        assert.equal(countActive200(), 1, "审批过期但空闲撤权仍有 0.6s 时 200ms 定时器必须继续走");
        await advanceClock(600, page);
        assert.equal(ticks200, 6);
        assert.equal(countActive200(), 0, "空闲撤权也到 0.0s 后必须撤销 200ms 定时器");

        // 状态 9：断联恢复（快照过期停止刷新，重连收到降级快照维持 0 刷新，重连重新授权恢复刷新）
        const staleSim = parseRawHostSnapshot({ configuredLevel: "simOnly", idleSecondsRemaining: 0.4, idleRevokeSeconds: 2, connected: false, loopback: false });
        page.rerender({ status, derived, hostOverride: makeLiveHost(staleSim, { stale: true, staleSeconds: 5 }) });
        assert.ok(page.byTestId.has("ai-stale-banner"));
        assert.equal(countActive200(), 1);
        ticks200 = 0;
        await advanceClock(400, page);
        assert.equal(ticks200, 2);
        assert.equal(countActive200(), 0, "断联快照本地归零后停止空转");
        await advanceClock(1000, page);
        assert.equal(ticks200, 2, "断联期间本地归零后不再空转");
        page.rerender({ status, derived, hostOverride: makeLiveHost(downgradedNew, { stale: false, staleSeconds: 0 }) });
        assert.equal(page.byTestId.has("ai-stale-banner"), false);
        assert.equal(page.byTestId.has("ai-idle-timer-card"), false);
        assert.ok(page.byTestId.has("ai-no-active-lease") && page.byTestId.has("ai-idle-downgrade-banner"));
        assert.equal(countActive200(), 0);
        page.rerender({ status, derived, hostOverride: makeLiveHost(reauthorized, { stale: false, staleSeconds: 0 }) });
        assert.equal(countActive200(), 1, "断联恢复后重新授权应重启 200ms 定时器");

        // 状态 10：快速切换状态不泄漏定时器
        const rapidSequence = [offNew, simIdle, roDefault, leasedWithStrayIdle, downgradedNew, reauthorized, roDefault, simIdle, offNew];
        for (const nextSnap of rapidSequence) {
          page.rerender({ status, derived, hostOverride: makeLiveHost(nextSnap) });
          assert.ok(countActive200() <= 1, `快速切换后活跃 200ms 定时器最多 1 个，当前 ${countActive200()}`);
        }
        assert.equal(countActive200(), 0, "快速切换最终回到 Off 后 200ms 定时器必须清零");

        // 状态 11：切页 / 离开页面卸载立即清除活跃 200ms 定时器，切回后按当前状态正确启停
        page.rerender({ status, derived, hostOverride: makeLiveHost(simIdle) });
        assert.equal(countActive200(), 1);
        page.unmount();
        assert.equal(countActive200(), 0, "离开 AI 控制页卸载时必须立即 clearInterval");
        ticks200 = 0;
        await advanceClock(2000, null);
        assert.equal(ticks200, 0, "离开页面后 2 秒内 200ms 刷新次数必须为 0");

        // 重新进入页面：默认 Read-Only 0 定时器；切回 Sim-Only 重启 1 个定时器
        const pageReturned = mount(mod.AIControlPage, { status, derived, hostOverride: makeLiveHost(roDefault) }, "zh");
        assert.equal(countActive200(), 0, "切回页面处于 Read-Only 时不应创建 200ms 定时器");
        pageReturned.rerender({ status, derived, hostOverride: makeLiveHost(simIdle) });
        assert.equal(countActive200(), 1, "切回页面处于 Sim-Only 时应正常创建 200ms 定时器");
        pageReturned.unmount();
        assert.equal(countActive200(), 0);
        assert.equal(created200, cleared200, `所有创建的 200ms 定时器都必须成对清理（created=${created200}, cleared=${cleared200}）`);

        // 状态 12：中英文双语核对（Off / Read-Only / 已闲置降级 / 自定义落点 / 高权限空闲 / 熔断冷却）
        for (const [label, snapCase, expectIdleCard] of [
          ["off", offNew, false],
          ["readOnly", roDefault, false],
          ["idleDowngraded", downgradedNew, false],
          ["customTargetReadOnly", roCustomTarget, true],
          ["simOnlyIdle", simIdle, true],
          ["downgradedWithBreaker", downgradedWithBreaker, false],
        ]) {
          const enView = render(mod.AIControlPage, {
            status,
            derived: mod.derive(status),
            hostOverride: makeLiveHost(snapCase),
            fixtures: { auditPage: { records: [], nextBefore: null }, cliHealth: makeCLIHealth() },
          }, "en");
          assert.equal(mod.hasCJK(enView.html), false, `英文模式 (${label}) 不得泄漏中文`);
          assert.equal(enView.byTestId.has("ai-idle-timer-card"), expectIdleCard, `英文模式 (${label}) 空闲卡片可见性`);
          if (!expectIdleCard && label !== "downgradedWithBreaker") {
            assert.ok(enView.html.includes("No active control lease"), `英文模式 (${label}) 应显示 No active control lease`);
          }
          if (label === "idleDowngraded") {
            assert.ok(enView.html.includes("Idle auto-revoke active"), "英文已闲置降级横幅");
            assert.equal(enView.html.includes("0.0s"), false, "英文已闲置降级不得停留 0.0s");
          }
        }
      } finally {
        Date.now = origDateNow;
        globalThis.window.setInterval = origSetInterval;
        globalThis.window.clearInterval = origClearInterval;
      }
    });

    await t.test("17. 信息精简改版：默认折叠/按需展开、异常自动展开、本页审计筛选不破坏整页锚定导出与无待审批去冗余", async () => {
      invokeCalls.length = 0;
      const sampleRecords = [
        { seq: 20, time: 1797240020, session: "s-1", action: "input.set", params: { slot: 0 }, decision: "allowed" },
        { seq: 19, time: 1797240019, session: "s-1", action: "enable", params: { duration: 5 }, decision: "denied", errorCode: "DENIED_BY_POLICY", reason: "simulation_only" },
        { seq: 18, time: 1797240018, session: "s-1", action: "nt.set", params: { topic: "/Tuning/kP" }, decision: "failed", errorCode: "TIMEOUT", reason: "timeout" },
        { seq: 17, time: 1797240017, session: "-", action: "desktop.listen", params: {}, decision: "event" },
      ];
      setInvokeHandler(async (cmd) => {
        if (cmd === "ai_audit_page") {
          return { ok: true, data: { records: sampleRecords, nextBefore: null } };
        }
        if (cmd === "ai_audit_export") {
          return {
            ok: true,
            data: {
              jsonl: sampleRecords.map((r) => `${JSON.stringify(r)}\n`).join(""),
              nextBefore: null,
            },
          };
        }
        if (cmd === "ai_cli_health") {
          return { ok: true, data: makeCLIHealth() };
        }
        return { ok: true, data: makeSnapshot() };
      });

      const snap = makeSnapshot({ pending: [] });
      const host = {
        snapshot: snap, loading: false, stale: false, staleSeconds: 0, lastUpdatedAt: Date.now(),
        loadError: null, actionError: null, busy: false,
        refresh: async () => undefined, applySnapshotResult: () => true,
        runSnapshotAction: async (action) => action(), clearActionError: () => undefined,
      };
      const status = makeStatus();
      const page = mount(mod.AIControlPage, { status, derived: mod.derive(status), hostOverride: host }, "zh");
      await page.act(async () => undefined);

      // 默认状态：三个详细抽屉均折叠，无待审批时不渲染审批队列卡片，物理安全底线与停机按钮常驻可见
      assert.equal(page.byTestId.get("ai-disclosure-guardrails")?.props.open, false, "详细安全护栏默认折叠");
      assert.equal(page.byTestId.get("ai-disclosure-audit")?.props.open, false, "审计日志默认折叠");
      assert.equal(page.byTestId.get("ai-disclosure-cli")?.props.open, false, "CLI 安装与健康默认折叠");
      assert.equal(page.byTestId.has("ai-approval-list"), false, "无待审批时不渲染多余审批队列占位卡片");
      assert.ok(page.byTestId.has("ai-safety-floor"), "物理安全底线常驻可见");
      assert.ok(page.byTestId.has("ai-pause") && page.byTestId.has("ai-cutoff"), "暂停与紧急切断常驻可见");

      // 手动点击展开与收起
      const noopEvent = { preventDefault() {} };
      await page.act(() => {
        page.byTestId.get("ai-toggle-guardrails").props.onClick(noopEvent);
        page.byTestId.get("ai-toggle-audit").props.onClick(noopEvent);
        page.byTestId.get("ai-toggle-cli").props.onClick(noopEvent);
      });
      assert.equal(page.byTestId.get("ai-disclosure-guardrails")?.props.open, true);
      assert.equal(page.byTestId.get("ai-disclosure-audit")?.props.open, true);
      assert.equal(page.byTestId.get("ai-disclosure-cli")?.props.open, true);

      // 审计本页判定筛选：只展示 denied 1 条，但导出仍精准锚定并导出当前后端整页 4 条，不触发失配
      assert.equal(page.auditRows.length, 4);
      await page.act(() => {
        page.byTestId.get("ai-audit-filter-denied").props.onClick();
      });
      assert.equal(page.auditRows.length, 1);
      assert.equal(page.auditRows[0].seq, 19);
      assert.ok(page.html.includes("显示 1 / 4 条"));
      await page.act(async () => {
        await page.byTestId.get("ai-audit-export").props.onClick();
      });
      assert.equal(page.byTestId.has("ai-audit-export-error"), false, "筛选本页后导出仍与后端页一致，不误报失配");
      assert.ok(page.html.includes("已导出 4 行 JSONL"));

      // 恢复全部筛选并收起护栏；输入非法数值后护栏应自动展开
      await page.act(() => {
        page.byTestId.get("ai-audit-filter-all").props.onClick();
        page.byTestId.get("ai-toggle-guardrails").props.onClick(noopEvent);
      });
      assert.equal(page.auditRows.length, 4);
      assert.equal(page.byTestId.get("ai-disclosure-guardrails")?.props.open, false);
      await page.act(() => {
        page.byTestId.get("ai-guard-max-duration").props.onChange({ target: { value: "9999" } });
      });
      assert.equal(page.byTestId.get("ai-disclosure-guardrails")?.props.open, true, "护栏校验失败时必须自动展开");
      page.unmount();

      // CLI 存在路径异常时自动展开 CLI 抽屉；安全门未就绪时物理安全底线直接显示「前往权限与帮助」
      const alertView = render(mod.AIControlPage, {
        status,
        derived: mod.derive(status),
        onNavigate: () => {},
        hostOverride: {
          ...host,
          snapshot: makeSnapshot({ safety: { globalStopReady: false } }),
        },
        fixtures: {
          auditPage: { records: [], nextBefore: null },
          cliHealth: makeCLIHealth({ healthy: false, installed: false, pathIssue: "occupied_by_file" }),
        },
      }, "zh");
      assert.equal(alertView.byTestId.get("ai-disclosure-cli")?.props.open, true, "CLI 路径异常时自动展开");
      assert.ok(alertView.byTestId.has("ai-open-permissions"), "全局急停未就绪时底线区直接提供权限入口");
    });

  });
}

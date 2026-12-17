import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// Issue #281 回归测试：核对 Tauri 本机监测页的内存与本机网络数据真实性、跨平台降级、采样失败与恢复。
const modules = new URL("../../node_modules/", import.meta.url);
const canRender = ["esbuild", "react-dom"].every(name => existsSync(new URL(name, modules)));
const renderTest = canRender || process.env.MDS_REQUIRE_WEB_RENDER_TESTS === "1" ? test : test.skip;

async function loadHarness() {
  const { build } = await import("esbuild");
  const { outputFiles } = await build({
    stdin: {
      contents: `
        import { renderToStaticMarkup } from "react-dom/server";
        import { MacPage } from "./pages/MacPage";
        import { forceLanguage } from "./i18n";
        import { idleStatus } from "./hooks";
        import { derive } from "./status";
        import {
          fetchHostMonitorSnapshot,
          formatHostMemoryBytes,
          parseHostMonitorSnapshot,
          reduceHostMonitorSample,
        } from "./hostMonitor";
        export {
          fetchHostMonitorSnapshot,
          formatHostMemoryBytes,
          parseHostMonitorSnapshot,
          reduceHostMonitorSample,
        };
        export function render(values, lang, props = {}) {
          forceLanguage(lang);
          const status = { ...idleStatus, ...values };
          return renderToStaticMarkup(<MacPage status={status} derived={derive(status)} {...props} />);
        }
      `,
      resolveDir: fileURLToPath(new URL("../src/", import.meta.url)),
      loader: "tsx",
    },
    bundle: true,
    write: false,
    platform: "node",
    format: "esm",
    jsx: "automatic",
    banner: {
      js: 'import {createRequire} from "node:module"; const require = createRequire(' + JSON.stringify(import.meta.url) + ');',
    },
    loader: { ".css": "empty" },
    plugins: [{
      name: "no-symbol-assets",
      setup(build) {
        build.onLoad({ filter: /\/symbols\/Symbol\.tsx$/ }, () => ({
          contents: "export function Symbol() { return null; }",
        }));
      },
    }],
  });
  return import("data:text/javascript;base64," + Buffer.from(outputFiles[0].contents).toString("base64"));
}

let harness;
async function renderPanels(values, lang = "zh", props = {}) {
  const mod = await (harness ??= loadHarness());
  const html = mod.render(values, lang, props);
  const strip = (s) => s.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
  const extract = (heading) => {
    const escaped = heading.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const match = html.match(new RegExp(`<section[^>]*>\\s*<div[^>]*><h2[^>]*>${escaped}</h2>[\\s\\S]*?</section>`));
    assert.ok(match, `面板 "${heading}" 应存在`);
    return { html: match[0], text: strip(match[0]) };
  };
  return {
    html,
    cpu: extract("CPU"),
    memory: extract(lang === "zh" ? "内存" : "Memory"),
    network: extract(lang === "zh" ? "本机网络" : "Local Network"),
  };
}

test("MacPage 源码不引用 status.host、不硬编码 0 MB、不引用机器人 cpuCores", () => {
  const macSource = readFileSync(new URL("../src/pages/MacPage.tsx", import.meta.url), "utf8");
  const withoutComments = macSource.replace(/\/\*[\s\S]*?\*\/|\/\/.*$/gm, "");
  assert.doesNotMatch(withoutComments, /\bstatus\.host\b/, "MacPage 不得把机器人 status.host 当作本机网络");
  assert.doesNotMatch(withoutComments, /["']0\s*MB["']/, "MacPage 不得硬编码 0 MB");
  assert.doesNotMatch(withoutComments, /\bcpuCores\b/, "MacPage 不得引用机器人 cpuCores");
});

renderTest("已连接机器人但没有本机网络或内存采样时，明确显示暂不可用且不泄露机器人地址或 0 MB", async () => {
  const robotConnected = {
    commState: "connected",
    host: "10.12.34.2",
    cpuCores: [[88, 5, 2, 0]],
  };
  for (const [lang, expected] of [
    ["zh", { mem: "暂不可用", netSub: "暂不可用", netTitle: "本机网络数据暂不可用" }],
    ["en", { mem: "Unavailable", netSub: "Unavailable", netTitle: "Local network data unavailable" }],
  ]) {
    const { cpu, memory, network } = await renderPanels(robotConnected, lang, { hostMonitor: null });
    assert.ok(memory.text.includes(expected.mem), memory.text);
    assert.doesNotMatch(memory.text, /\b0\s*MB\b/);
    assert.ok(network.text.includes(expected.netSub), network.text);
    assert.ok(network.text.includes(expected.netTitle), network.text);
    assert.doesNotMatch(network.text, /10\.12\.34\.2/);
    assert.doesNotMatch(cpu.text, /88%|95%/);
  }
});

renderTest("未连接机器人但存在真实本机采样时，正确展示真实内存与多网卡（含长网卡名、IPv4、IPv6）", async () => {
  const snapshot = {
    platform: "macos",
    processMemory: { status: "available", residentBytes: 148 * 1024 * 1024, reason: null },
    network: {
      status: "available",
      reason: null,
      interfaces: [
        {
          name: "en0",
          isUp: true,
          isRunning: true,
          ipv4: ["192.168.1.42"],
          ipv6: ["2001:db8:85a3::8a2e:370:7334", "fe80::1c2d:3e4f:5a6b:7c8d"],
        },
        {
          name: "enx00e04c6801a2_usb_gigabit_adapter_long_name",
          isUp: true,
          isRunning: false,
          ipv4: ["10.12.34.5"],
          ipv6: [],
        },
      ],
    },
  };
  for (const [lang, expected] of [
    ["zh", { count: "2 个活动接口", running: "运行中", up: "已启用" }],
    ["en", { count: "2 active interfaces", running: "Running", up: "Up" }],
  ]) {
    const { memory, network } = await renderPanels({ commState: "idle", host: null }, lang, { hostMonitor: snapshot });
    assert.ok(memory.text.includes("148 MB"), memory.text);
    assert.doesNotMatch(memory.text, /\b0\s*MB\b/);
    assert.ok(network.text.includes(expected.count), network.text);
    assert.ok(network.text.includes("en0"), network.text);
    assert.ok(network.text.includes("192.168.1.42"), network.text);
    assert.ok(network.text.includes("2001:db8:85a3::8a2e:370:7334"), network.text);
    assert.ok(network.text.includes("fe80::1c2d:3e4f:5a6b:7c8d"), network.text);
    assert.ok(network.text.includes("enx00e04c6801a2_usb_gigabit_adapter_long_name"), network.text);
    assert.ok(network.text.includes("10.12.34.5"), network.text);
    assert.ok(network.text.includes(expected.running), network.text);
    assert.ok(network.text.includes(expected.up), network.text);
  }
});

renderTest("机器人地址变化或断线时，本机网络和内存展示不受污染", async () => {
  const snapshot = {
    platform: "linux",
    processMemory: { status: "available", residentBytes: Math.round(1.25 * 1024 * 1024 * 1024), reason: null },
    network: {
      status: "available",
      reason: null,
      interfaces: [{ name: "eth0", isUp: true, isRunning: true, ipv4: ["192.168.50.10"], ipv6: [] }],
    },
  };
  const states = [
    { commState: "connected", host: "10.12.34.2" },
    { commState: "connected", host: "172.22.11.2" },
    { commState: "searching", host: "127.0.0.1" },
    { commState: "idle", host: null },
  ];
  const outputs = [];
  for (const state of states) {
    const { memory, network } = await renderPanels(state, "zh", { hostMonitor: snapshot });
    assert.ok(memory.text.includes("1.25 GB"), memory.text);
    assert.ok(network.text.includes("eth0"), network.text);
    assert.ok(network.text.includes("192.168.50.10"), network.text);
    assert.doesNotMatch(network.text, /10\.12\.34\.2|172\.22\.11\.2|127\.0\.0\.1/);
    outputs.push(`${memory.html}|${network.html}`);
  }
  assert.equal(new Set(outputs).size, 1, "机器人目标地址或连接状态变化不得改变本机采样渲染");
});

renderTest("真实内存格式化与异常/零值/缺失数据安全降级，绝不冒充 0 MB", async () => {
  const mod = await (harness ??= loadHarness());
  assert.equal(mod.formatHostMemoryBytes(6.4 * 1024 * 1024), "6.4 MB");
  assert.equal(mod.formatHostMemoryBytes(256 * 1024 * 1024), "256 MB");
  assert.equal(mod.formatHostMemoryBytes(1536 * 1024 * 1024), "1.50 GB");
  for (const bad of [0, -100, Number.NaN, Number.POSITIVE_INFINITY, null, undefined]) {
    assert.equal(mod.formatHostMemoryBytes(bad), null);
    const { memory } = await renderPanels({}, "zh", {
      hostMonitor: {
        platform: "windows",
        processMemory: { status: "available", residentBytes: bad, reason: null },
        network: { status: "unavailable", interfaces: [], reason: "platformUnsupported" },
      },
    });
    assert.ok(memory.text.includes("暂不可用"), memory.text);
    assert.doesNotMatch(memory.text, /\b0\s*MB\b|NaN|Infinity/);
  }
});

renderTest("无活动本机网络接口时明确区分无网络与暂不可用", async () => {
  const emptyNet = {
    platform: "macos",
    processMemory: { status: "available", residentBytes: 92 * 1024 * 1024, reason: null },
    network: { status: "available", interfaces: [], reason: null },
  };
  for (const [lang, expected] of [
    ["zh", { sub: "无活动接口", title: "未检测到活动的本机网络接口" }],
    ["en", { sub: "No active interfaces", title: "No active local network interfaces detected" }],
  ]) {
    const { memory, network } = await renderPanels({ commState: "connected", host: "10.12.34.2" }, lang, {
      hostMonitor: emptyNet,
    });
    assert.ok(memory.text.includes("92 MB"), memory.text);
    assert.ok(network.text.includes(expected.sub), network.text);
    assert.ok(network.text.includes(expected.title), network.text);
    assert.doesNotMatch(network.text, /10\.12\.34\.2/);
  }
});

renderTest("本机采样失败及恢复：失败时清除旧值并显示采样失败，恢复后展示新采样", async () => {
  const mod = await (harness ??= loadHarness());
  const firstRaw = {
    platform: "macos",
    processMemory: { status: "available", residentBytes: 120 * 1024 * 1024, reason: null },
    network: {
      status: "available",
      reason: null,
      interfaces: [{ name: "en0", isUp: true, isRunning: true, ipv4: ["192.168.1.20"], ipv6: [] }],
    },
  };
  const recoveredRaw = {
    platform: "macos",
    processMemory: { status: "available", residentBytes: 135 * 1024 * 1024, reason: null },
    network: {
      status: "available",
      reason: null,
      interfaces: [{ name: "en0", isUp: true, isRunning: true, ipv4: ["192.168.1.21"], ipv6: [] }],
    },
  };

  // 1) 首次采样成功
  const snap1 = await mod.fetchHostMonitorSnapshot(async () => firstRaw);
  let state = mod.reduceHostMonitorSample({ ok: true, snapshot: snap1 });
  let view = await renderPanels({}, "zh", { hostMonitor: state.snapshot, hostMonitorFailed: state.failed });
  assert.ok(view.memory.text.includes("120 MB"), view.memory.text);
  assert.ok(view.network.text.includes("192.168.1.20"), view.network.text);

  // 2) 采样失败：清除陈旧快照，不得继续显示旧值或 0 MB
  await assert.rejects(() => mod.fetchHostMonitorSnapshot(async () => { throw new Error("ipc failed"); }));
  state = mod.reduceHostMonitorSample({ ok: false });
  assert.equal(state.snapshot, null);
  assert.equal(state.failed, true);
  for (const [lang, expected] of [
    ["zh", { label: "采样失败", netTitle: "本机网络采样失败" }],
    ["en", { label: "Sampling failed", netTitle: "Failed to sample local network" }],
  ]) {
    view = await renderPanels({ commState: "connected", host: "10.12.34.2" }, lang, {
      hostMonitor: state.snapshot,
      hostMonitorFailed: state.failed,
    });
    assert.ok(view.memory.text.includes(expected.label), view.memory.text);
    assert.doesNotMatch(view.memory.text, /120 MB|\b0\s*MB\b/);
    assert.ok(view.network.text.includes(expected.netTitle), view.network.text);
    assert.doesNotMatch(view.network.text, /192\.168\.1\.20|10\.12\.34\.2/);
  }

  // 3) 采样恢复：重新展示最新真实值
  const snap2 = await mod.fetchHostMonitorSnapshot(async () => recoveredRaw);
  state = mod.reduceHostMonitorSample({ ok: true, snapshot: snap2 });
  assert.equal(state.failed, false);
  view = await renderPanels({}, "zh", { hostMonitor: state.snapshot, hostMonitorFailed: state.failed });
  assert.ok(view.memory.text.includes("135 MB"), view.memory.text);
  assert.ok(view.network.text.includes("192.168.1.21"), view.network.text);
});

renderTest("英文模式下 MacPage 全页零中文泄漏（覆盖正常、无网络、失败与暂不可用）", async () => {
  const cases = [
    { hostMonitor: null, hostMonitorFailed: false },
    { hostMonitor: null, hostMonitorFailed: true },
    {
      hostMonitor: {
        platform: "macos",
        processMemory: { status: "available", residentBytes: 110 * 1024 * 1024, reason: null },
        network: { status: "available", interfaces: [], reason: null },
      },
    },
    {
      hostMonitor: {
        platform: "macos",
        processMemory: { status: "available", residentBytes: 110 * 1024 * 1024, reason: null },
        network: {
          status: "available",
          reason: null,
          interfaces: [{ name: "en0", isUp: true, isRunning: true, ipv4: ["192.168.1.10"], ipv6: ["fe80::1"] }],
        },
      },
    },
  ];
  for (const props of cases) {
    const { html } = await renderPanels({ commState: "connected", host: "10.12.34.2" }, "en", props);
    const plain = html.replace(/<[^>]+>/g, " ");
    assert.doesNotMatch(plain, /[\u4e00-\u9fff]/, `英文模式存在中文泄漏: ${plain}`);
  }
});

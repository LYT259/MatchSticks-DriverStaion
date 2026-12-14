import test from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// 和其他页面测试一样，编译真实组件并检查渲染结果。无需启动 Tauri 或连接机器人。
const modules = new URL("../../node_modules/", import.meta.url);
const canRender = ["esbuild", "react-dom"].every(name => existsSync(new URL(name, modules)));
const renderTest = canRender || process.env.MDS_REQUIRE_WEB_RENDER_TESTS === "1" ? test : test.skip;

async function loadRobotPage() {
  const { build } = await import("esbuild");
  const { outputFiles } = await build({
    stdin: {
      contents: `
        import { renderToStaticMarkup } from "react-dom/server";
        import { RobotPage } from "./pages/RobotPage";
        import { forceLanguage } from "./i18n";
        import { idleStatus } from "./hooks";
        export { idleStatus };
        export function render(values, lang) {
          forceLanguage(lang);
          const status = { ...idleStatus, commState: "connected", ...values };
          return renderToStaticMarkup(<RobotPage status={status} />);
        }
      `,
      resolveDir: fileURLToPath(new URL("../src/", import.meta.url)), loader: "tsx",
    },
    bundle: true, write: false, platform: "node", format: "esm", jsx: "automatic",
    banner: { js: 'import {createRequire} from "node:module"; const require = createRequire(' + JSON.stringify(import.meta.url) + ');' },
    loader: { ".css": "empty" },
    plugins: [{
      name: "no-symbol-assets",
      setup(build) {
        build.onLoad({ filter: /\/symbols\/Symbol\.tsx$/ }, () => ({ contents: "export function Symbol() { return null; }" }));
      },
    }],
  });
  return import("data:text/javascript;base64," + Buffer.from(outputFiles[0].contents).toString("base64"));
}

let frontend;
async function resources(values, lang = "zh") {
  const { render } = await (frontend ??= loadRobotPage());
  const html = render(values, lang);
  const card = html.match(/<section[^>]*>\s*<div[^>]*><h2[^>]*>(?:机器人资源|Robot Resources)<\/h2>[\s\S]*?<\/section>/)?.[0];
  assert.ok(card, "机器人资源卡应存在");
  return { card, text: card.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim() };
}

async function canBus(values, lang = "zh") {
  const { render } = await (frontend ??= loadRobotPage());
  const html = render(values, lang);
  const card = html.match(/<section[^>]*>\s*<div[^>]*><h2[^>]*>(?:CAN 总线|CAN Bus)<\/h2>[\s\S]*?<\/section>/)?.[0];
  assert.ok(card, "CAN 总线卡应存在");
  return { card, text: card.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim() };
}

const samples = [
  ["roboRIO 1.0", "02417e6dd4000000000000000040974a6e417500200000000000000000407893b3", 0x0f972000, 21, 19, 262],
  ["roboRIO 2.0", "0242afd6b7000000000000000040f864de42872909000000000000000040e889c5", 0x02758000, 96, 75, 41],
];

for (const [name, hex, ramFreeBytes, first, second, mb] of samples) {
  renderTest(name + " 的双语资源卡按核求和，内存只读 Free Space", async () => {
    const bytes = Buffer.from(hex, "hex");
    const cpuCores = Array.from({ length: bytes[0] }, (_, i) =>
      Array.from({ length: 4 }, (_, j) => bytes.readFloatBE(1 + 16 * i + 4 * j)));
    for (const lang of ["zh", "en"]) {
      const { card, text } = await resources({
        cpuCores, ramBlock: 0, ramFreeBytes, ramUsedBytes: 123000000, ramTotalBytes: 999000000,
      }, lang);
      assert.ok(text.includes("CPU 0 " + first + "%") && text.includes("CPU 1 " + second + "%"), text);
      assert.ok(text.includes((lang === "zh" ? "空闲内存 " : "Free Memory ") + mb + " MB"), text);
      assert.doesNotMatch(text, /123|999|\//);
      assert.equal((card.match(/role="progressbar"/g) ?? []).length, 2);
    }
  });
}

renderTest("内存独立轮转，能区分未收到、零字节与断联", async () => {
  const { idleStatus } = await (frontend ??= loadRobotPage());
  assert.equal(idleStatus.ramFreeBytes, null);
  assert.equal(idleStatus.ramBlock, null);
  assert.match((await resources({ ramTotalBytes: 999000000 })).text, /等待控制器/);
  const zero = await resources({ ramFreeBytes: 0, ramBlock: 17 });
  assert.match(zero.text, /空闲内存 0 MB/);
  assert.doesNotMatch(zero.card, /progressbar|等待控制器/);
  assert.match((await resources({ ramFreeBytes: 1 })).text, /&lt;1 MB/);
  const offline = await resources({ commState: "searching", ramFreeBytes: 42000000, cpuCores: [[60, 0, 0, 0]] }, "en");
  assert.match(offline.text, /No robot connected/);
  assert.doesNotMatch(offline.text, /42 MB|60%/);
});

renderTest("仅有 CPU 时保持原百分比刻度，越界受限，缺失值不画条", async () => {
  const { text, card } = await resources({
    cpuCores: [[0.75, 0, 0, 0], [60, 10, 5, 5], [95, 5, 2, 0], [0, 0, 0, 0], [NaN, 0, 0, 0]],
  });
  assert.match(text, /CPU 0 1%.*CPU 1 80%.*CPU 2 100%.*CPU 3 0%.*CPU 4 —/);
  assert.match(text, /空闲内存 —/);
  assert.equal((card.match(/role="progressbar"/g) ?? []).length, 4);
  assert.match(card, /aria-valuenow="0.75"/);
  assert.match(card, /aria-valuenow="100"/);
  assert.doesNotMatch(card, /NaN|Infinity/);
});

renderTest("CAN 利用率把 0、0.5、1 与真实 0x0E 比例换算为 0.0%、50.0%、100.0%、29.8%，且不影响 CPU 0–100 刻度", async () => {
  const rio2CanRatio = Buffer.from("3e98af70", "hex").readFloatBE(0);
  for (const [ratio, expected] of [[0, "0.0%"], [0.5, "50.0%"], [1, "100.0%"], [rio2CanRatio, "29.8%"]]) {
    for (const [lang, label] of [["zh", "总线利用率 "], ["en", "Bus Utilization "]]) {
      const { text } = await canBus({
        canUtilizationPercent: ratio, canBusOffCount: 2, canTxFullCount: 3,
      }, lang);
      assert.ok(text.includes(label + expected), text);
      if (ratio === 0.5) assert.doesNotMatch(text, /\b0\.5%/);
      if (ratio === 1) assert.doesNotMatch(text, /\b1\.0%/);
      assert.ok(text.includes("2") && text.includes("3"), text);
    }
  }
  // 同帧携带 0x05 CPU（0–100）与 0x0E CAN（0–1）时各自独立换算，CPU 不重复乘 100。
  const joint = { cpuCores: [[95.68168, 0, 0, 0], [75, 0, 0, 0]], canUtilizationPercent: 0.5, canBusOffCount: 0, canTxFullCount: 0 };
  const cpu = await resources(joint, "zh");
  const can = await canBus(joint, "zh");
  assert.ok(cpu.text.includes("CPU 0 96%") && cpu.text.includes("CPU 1 75%"), cpu.text);
  assert.ok(can.text.includes("总线利用率 50.0%"), can.text);
});

renderTest("CAN 覆盖缺失样本、断联与越界/非有限异常值", async () => {
  const { idleStatus } = await (frontend ??= loadRobotPage());
  assert.equal(idleStatus.canUtilizationPercent, null);
  const missing = await canBus({ canUtilizationPercent: null, canBusOffCount: null, canTxFullCount: null }, "zh");
  assert.match(missing.text, /总线利用率 —.*总线离线次数 —.*发送缓冲区已满 —/);
  assert.doesNotMatch(missing.text, /0\.0%/);

  const offline = await canBus({ commState: "searching", canUtilizationPercent: 0.5, canBusOffCount: 4, canTxFullCount: 5 }, "en");
  assert.match(offline.text, /Bus Utilization —.*Bus-off Count —.*TX Buffer Full —/);
  assert.doesNotMatch(offline.text, /50\.0%|0\.5%/);

  assert.match((await canBus({ canUtilizationPercent: -0.25 }, "zh")).text, /总线利用率 0\.0%/);
  assert.match((await canBus({ canUtilizationPercent: -0 }, "zh")).text, /总线利用率 0\.0%/);
  assert.doesNotMatch((await canBus({ canUtilizationPercent: -0 }, "zh")).text, /-0\.0%/);
  assert.match((await canBus({ canUtilizationPercent: 1.5 }, "zh")).text, /总线利用率 100\.0%/);

  for (const invalid of [Number.NaN, Number.POSITIVE_INFINITY, Number.NEGATIVE_INFINITY]) {
    const res = await canBus({ canUtilizationPercent: invalid, canBusOffCount: 6, canTxFullCount: 7 }, "zh");
    assert.match(res.text, /总线利用率 —.*总线离线次数 6.*发送缓冲区已满 7/);
    assert.doesNotMatch(res.card, /NaN|Infinity/);
  }
});

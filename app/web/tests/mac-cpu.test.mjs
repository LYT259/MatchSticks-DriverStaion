import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// 编译真实 MacPage 组件并核对渲染输出，确保本机 CPU 与机器人 0x05 CPU 遥测严格隔离。
const modules = new URL("../../node_modules/", import.meta.url);
const canRender = ["esbuild", "react-dom"].every(name => existsSync(new URL(name, modules)));
const renderTest = canRender || process.env.MDS_REQUIRE_WEB_RENDER_TESTS === "1" ? test : test.skip;

async function loadMacPage() {
  const { build } = await import("esbuild");
  const { outputFiles } = await build({
    stdin: {
      contents: `
        import { renderToStaticMarkup } from "react-dom/server";
        import { MacPage } from "./pages/MacPage";
        import { forceLanguage } from "./i18n";
        import { idleStatus } from "./hooks";
        import { derive } from "./status";
        export { idleStatus };
        export function render(values, lang, hostCpu) {
          forceLanguage(lang);
          const status = { ...idleStatus, ...values };
          return renderToStaticMarkup(<MacPage status={status} derived={derive(status)} hostCpu={hostCpu} />);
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
async function cpuPanel(values, lang = "zh", hostCpu = undefined) {
  const { render } = await (frontend ??= loadMacPage());
  const html = render(values, lang, hostCpu);
  const card = html.match(/<section[^>]*>\s*<div[^>]*><h2[^>]*>CPU<\/h2>[\s\S]*?<\/section>/)?.[0];
  assert.ok(card, "CPU 面板应存在");
  return { card, text: card.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim() };
}

test("MacPage 源码不读取机器人 cpuCores 遥测字段", () => {
  const macSource = readFileSync(new URL("../src/pages/MacPage.tsx", import.meta.url), "utf8");
  const withoutComments = macSource.replace(/\/\*[\s\S]*?\*\/|\/\/.*$/gm, "");
  assert.doesNotMatch(withoutComments, /\bcpuCores\b/, "MacPage 不得引用 CoreStatus.cpuCores");
});

renderTest("机器人两核 0x05 遥测不会渗入 Mac 页，缺本机采样时明确显示不可用且不填假零值", async () => {
  const robotPayload = {
    commState: "connected",
    host: "10.12.34.2",
    cpuCores: [[95.68168, 0, 0, 0], [60, 10, 5, 0]],
  };
  for (const [lang, expected] of [
    ["zh", { subtitle: "不可用", title: "本机 CPU 数据不可用", detail: "当前没有可用的本机 CPU 采样接口。" }],
    ["en", { subtitle: "Unavailable", title: "Host CPU data unavailable", detail: "No local host CPU sampling source is available." }],
  ]) {
    const { card, text } = await cpuPanel(robotPayload, lang);
    assert.ok(text.includes(expected.subtitle), text);
    assert.ok(text.includes(expected.title), text);
    assert.ok(text.includes(expected.detail), text);
    assert.ok(text.includes("—"), text);
    assert.doesNotMatch(text, /4 个核心|4 cores|0 个核心|0 cores/);
    assert.doesNotMatch(text, /\b(0|5|10|19|60|75|96)%/);
    assert.doesNotMatch(text, /CPU [0-3]|正在采集|正在积累|Collecting|Building up/);
    assert.equal((card.match(/role="progressbar"/g) ?? []).length, 0);
  }
});

renderTest("未连接空状态同样明确显示本机 CPU 不可用，不显示 0 核心或 0%", async () => {
  for (const [lang, expected] of [
    ["zh", "本机 CPU 数据不可用"],
    ["en", "Host CPU data unavailable"],
  ]) {
    const { card, text } = await cpuPanel({ commState: "idle", cpuCores: [] }, lang);
    assert.ok(text.includes(expected), text);
    assert.ok(text.includes("—"), text);
    assert.doesNotMatch(text, /0 个核心|0 cores|\b0%|正在采集|Collecting/);
    assert.equal((card.match(/role="progressbar"/g) ?? []).length, 0);
  }
});

renderTest("接入真实本机采样时只展示本机核心与总占用，不受机器人 cpuCores 干扰", async () => {
  const hostCpu = { systemPercent: 34.6, corePercentages: [20, 49.4, 34.4] };
  const robotPayload = { commState: "connected", cpuCores: [[60, 10, 5, 0]] };
  for (const [lang, coresLabel] of [["zh", "3 个核心"], ["en", "3 cores"]]) {
    const { card, text } = await cpuPanel(robotPayload, lang, hostCpu);
    assert.ok(text.includes(coresLabel), text);
    assert.match(text, /35%.*CPU 0 20%.*CPU 1 49%.*CPU 2 34%/);
    assert.doesNotMatch(text, /4 个核心|4 cores|19%|60%/);
    assert.doesNotMatch(card, />CPU 3<\/span>/);
    assert.equal((card.match(/role="progressbar"/g) ?? []).length, 3);
  }
});

renderTest("真实本机采样支持真实零值、首帧等待逐核与异常值兜底", async () => {
  const zero = await cpuPanel({}, "zh", { systemPercent: 0, corePercentages: [0, 0] });
  assert.ok(zero.text.includes("2 个核心"), zero.text);
  assert.match(zero.text, /0%.*CPU 0 0%.*CPU 1 0%/);
  assert.equal((zero.card.match(/aria-valuenow="0"/g) ?? []).length, 2);

  const collecting = await cpuPanel({}, "en", { systemPercent: 12.2, corePercentages: [] });
  assert.ok(collecting.text.includes("12%"), collecting.text);
  assert.ok(collecting.text.includes("Collecting per-core CPU data"), collecting.text);
  assert.doesNotMatch(collecting.text, /0 cores/);

  const abnormal = await cpuPanel({}, "zh", {
    systemPercent: Number.NaN,
    corePercentages: [-5, 125, Number.NaN, Number.POSITIVE_INFINITY, -0],
  });
  assert.ok(abnormal.text.includes("5 个核心"), abnormal.text);
  assert.match(abnormal.text, /总占用 —.*CPU 0 0%.*CPU 1 100%.*CPU 2 —.*CPU 3 —.*CPU 4 0%/);
  assert.equal((abnormal.card.match(/role="progressbar"/g) ?? []).length, 3);
  assert.doesNotMatch(abnormal.card, /NaN|Infinity|-0%/);
});

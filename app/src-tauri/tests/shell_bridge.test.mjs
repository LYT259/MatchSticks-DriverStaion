// tests/shell_bridge.test.mjs — 注入脚本 src/shell_bridge.js 的按键判定与心跳桥（node --test）。
//
// 脚本不含界面，只做 UI 线程与壳层安全命令之间的桥；这里用假 window / 假 __TAURI_INTERNALS__ 驱动它，
// 断言「拦不拦按键」与「向壳层报什么」。真正的停机动作由后端 CoreBridge.handleStopKey 裁决
// （Tests/DSCoreTests/CoreBridgeSafetyTests.swift）。
// 运行：node --test tests/shell_bridge.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// app/package.json 是 "type": "module"，.js 会被 Node 当 ES 模块加载；这里按 CommonJS 求值脚本正文，
// 拿到它的导出（不往 globalThis 上装任何东西）。webview 里没有 module，脚本走 install(window)。
const script = readFileSync(new URL("../src/shell_bridge.js", import.meta.url), "utf8");
const module = { exports: {} };
new Function("module", "exports", script)(module, module.exports);
const bridge = module.exports;
assert.equal(typeof bridge.install, "function", "shell_bridge.js 须导出 { install, ... }");

const INPUT = { tagName: "INPUT" };
const TEXTAREA = { tagName: "TEXTAREA" };
const EDITABLE = { tagName: "DIV", isContentEditable: true };
const BUTTON = { tagName: "BUTTON" };

/** 装好桥接脚本的假 webview window。 */
/** calls 只记安全命令；心跳（core_heartbeat）单独计数，免得每条用例都要把它滤掉。 */
function harness(activeElement = null) {
  const calls = [];
  let beats = 0;
  const handlers = {};
  const listeners = [];
  const window = {
    document: { activeElement },
    __TAURI_INTERNALS__: {
      invoke(command, args) {
        if (command === "core_heartbeat") beats += 1;
        else calls.push({ command, args });
        return Promise.resolve(0);
      },
    },
    addEventListener(type, handler, options) {
      listeners.push({ type, options });
      (handlers[type] ||= []).push(handler);
    },
  };
  const count = bridge.install(window);
  const key = (init) => ({
    code: "", key: "", metaKey: false, ctrlKey: false, altKey: false, shiftKey: false, repeat: false,
    prevented: false, stopped: false,
    preventDefault() { this.prevented = true; },
    stopImmediatePropagation() { this.stopped = true; },
    ...init,
  });
  const fire = (type, event) => {
    for (const handler of handlers[type] || []) handler.call(window, event);
    return event;
  };
  const commands = () => calls.map((call) => call.command);
  return {
    window, calls, listeners, key, fire, commands, count,
    beats: () => beats,
    active(element) { window.document.activeElement = element; },
  };
}

const IDLE = { enabled: false, practice: false, autonomous: false, mode: 0, alliance: 0 };
const DRIVING = { enabled: true, practice: false, autonomous: false, mode: 0, alliance: 0 };
const keydown = (h, init) => h.fire("keydown", h.key(init));

test("install 在捕获阶段监听 keydown / keyup / blur / load，重复调用不叠加", () => {
  const h = harness();
  assert.deepEqual(h.listeners.map((l) => l.type).sort(), ["blur", "keydown", "keyup", "load"]);
  assert.ok(h.listeners.filter((l) => l.type === "keydown" || l.type === "keyup").every((l) => l.options?.capture === true),
    "按键必须在捕获阶段先于应用拿到按键");
  assert.equal(h.count, 4);
  assert.equal(bridge.install(h.window), 4, "再次 install 不新增监听");
  assert.equal(h.listeners.length, 4);
});

test("页面加载后上报 core_page_loaded：URL 与 #root 是否已挂载（冒烟的正向证据）", async () => {
  const h = harness();
  h.window.document.getElementById = (id) => (id === "root" ? { firstElementChild: {} } : null);
  h.window.location = { href: "tauri://localhost/" };
  h.fire("load", {});
  await new Promise((resolve) => setTimeout(resolve, 1700));
  assert.deepEqual(h.calls, [{ command: "core_page_loaded", args: { phase: "load", url: "tauri://localhost/", mounted: true } }]);
});

test("页面没挂载时如实报 mounted = false", async () => {
  const h = harness();
  h.window.document.getElementById = () => ({ firstElementChild: null });
  h.window.location = { href: "http://tauri.localhost/index.html" };
  h.fire("load", {});
  await new Promise((resolve) => setTimeout(resolve, 1700));
  assert.deepEqual(h.calls, [{ command: "core_page_loaded", args: { phase: "load", url: "http://tauri.localhost/index.html", mounted: false } }]);
});

test("心跳戳在 UI 线程上打 core_heartbeat，并带上驾驶状态", () => {
  const h = harness();
  h.window.__MDS_UI_BEAT__(DRIVING);
  h.window.__MDS_UI_BEAT__(DRIVING);
  assert.equal(h.beats(), 2, "每次戳都在 UI 线程上打一次 core_heartbeat");
  assert.deepEqual(h.commands(), [], "戳只打心跳，不发别的命令");
  // 状态更新后按键判定立即用新状态
  const event = keydown(h, { code: "Space", key: " " });
  assert.equal(event.prevented, true, "驾驶中 Space 被拦截");
});

test("没有状态戳之前按空闲处理", () => {
  const h = harness();
  keydown(h, { code: "Space", key: " " });
  assert.deepEqual(h.commands(), ["core_stop_key"], "空闲 + 无输入焦点：前台 Space 是本地急停快捷键");
});

test("前台判定与 CoreBridge.stopAction（前台来源）同真值表", () => {
  const KEYS = [bridge.KEY.SPACE, bridge.KEY.ENTER, bridge.KEY.BACKSPACE];
  // 原生 SafetyShortcut.action 的判定原样抄在这里（source = local）
  const native = (key, enabled, practice, autonomous, textFocused, commandModified) => {
    if (!enabled && !practice && (textFocused || commandModified)) return 0;
    if (key === bridge.KEY.SPACE) return bridge.KEY.SPACE;
    if (key === bridge.KEY.ENTER) return bridge.KEY.ENTER;
    return enabled && autonomous ? bridge.KEY.BACKSPACE : 0;
  };
  let compared = 0;
  for (const key of KEYS) {
    for (let bits = 0; bits < 16; bits++) {
      const enabled = (bits & 1) !== 0, practice = (bits & 2) !== 0, autonomous = (bits & 4) !== 0, textFocused = (bits & 8) !== 0;
      for (const commandModified of [false, true]) {
        const mine = bridge.foregroundDecision(key, enabled || practice, enabled && autonomous, textFocused, commandModified);
        assert.equal(mine, native(key, enabled, practice, autonomous, textFocused, commandModified),
          `key=${key} enabled=${enabled} practice=${practice} autonomous=${autonomous} text=${textFocused} cmd=${commandModified}`);
        compared++;
      }
    }
  }
  assert.equal(compared, 3 * 16 * 2);
});

test("驾驶中输入框聚焦：Space 仍然拦截并上报急停（textFocused = true 由后端裁决）", () => {
  const h = harness(INPUT);
  h.window.__MDS_UI_BEAT__(DRIVING);
  const event = keydown(h, { code: "Space", key: " " });
  assert.equal(event.prevented, true, "拦下按键：不让它点击聚焦的按钮或输入空格");
  assert.equal(event.stopped, true, "不再传给应用自己的处理器");
  assert.deepEqual(h.calls, [{ command: "core_stop_key", args: { key: 1, source: 0, textFocused: true, commandModified: false } }]);
});

test("驾驶中输入框聚焦：Enter / 带 ⌘ 的 Space 照常上报", () => {
  for (const [init, expectedKey] of [
    [{ code: "Enter", key: "Enter" }, 2],
    [{ code: "NumpadEnter", key: "Enter" }, 2],
    [{ code: "Space", key: " ", metaKey: true, ctrlKey: true, altKey: true }, 1],
  ]) {
    const h = harness(TEXTAREA);
    h.window.__MDS_UI_BEAT__(DRIVING);
    const event = keydown(h, init);
    assert.equal(event.prevented, true);
    assert.equal(h.calls.length, 1);
    assert.equal(h.calls[0].args.key, expectedKey);
    assert.equal(h.calls[0].args.textFocused, true);
  }
});

test("Practice 延迟阶段（未使能）与使能态同等对待", () => {
  const h = harness(EDITABLE);
  h.window.__MDS_UI_BEAT__({ ...IDLE, practice: true });
  const event = keydown(h, { code: "Space", key: " " });
  assert.equal(event.prevented, true);
  assert.deepEqual(h.calls.map((c) => c.args), [{ key: 1, source: 0, textFocused: true, commandModified: false }]);
});

test("空闲 + 输入框聚焦：按键归输入框，不上报", () => {
  for (const init of [{ code: "Space", key: " " }, { code: "Enter", key: "Enter" }, { code: "Backspace", key: "Backspace" }]) {
    const h = harness(INPUT);
    h.window.__MDS_UI_BEAT__(IDLE);
    const event = keydown(h, init);
    assert.equal(event.prevented, false, JSON.stringify(init));
    assert.equal(event.stopped, false);
    assert.deepEqual(h.commands(), [], "在文本框里打字不得触发任何安全命令");
  }
});

test("空闲 + ⌘ / ⌃ / ⌥：归应用（菜单快捷键），不上报", () => {
  for (const modifier of ["metaKey", "ctrlKey", "altKey"]) {
    for (const init of [{ code: "Space", key: " " }, { code: "Enter", key: "Enter" }]) {
      const h = harness();
      h.window.__MDS_UI_BEAT__(IDLE);
      const event = keydown(h, { ...init, [modifier]: true });
      assert.equal(event.prevented, false, `${modifier} ${init.code}`);
      assert.deepEqual(h.commands(), []);
    }
  }
});

test("空闲 + 无输入焦点：Space / Enter 是本地快捷键（上报并拦截）", () => {
  for (const [init, expectedKey] of [[{ code: "Space", key: " " }, 1], [{ code: "Enter", key: "Enter" }, 2]]) {
    const h = harness(BUTTON);
    h.window.__MDS_UI_BEAT__(IDLE);
    const event = keydown(h, init);
    assert.equal(event.prevented, true, "空闲时聚焦按钮上的 Space 不得变成点击");
    assert.deepEqual(h.calls.map((c) => c.args), [{ key: expectedKey, source: 0, textFocused: false, commandModified: false }]);
  }
});

test("Backspace = A-Stop：只在已使能的 Autonomous 下上报；其他情况不拦（不劫持退格 / 后退）", () => {
  const autonomous = { ...DRIVING, autonomous: true, mode: 2 };
  const h = harness();
  h.window.__MDS_UI_BEAT__(autonomous);
  const event = keydown(h, { code: "Backspace", key: "Backspace" });
  assert.equal(event.prevented, true);
  assert.deepEqual(h.calls.map((c) => c.args.key), [3]);

  for (const state of [IDLE, DRIVING, { ...IDLE, practice: true }]) {
    const other = harness();
    other.window.__MDS_UI_BEAT__(state);
    const untouched = keydown(other, { code: "Backspace", key: "Backspace" });
    assert.equal(untouched.prevented, false, JSON.stringify(state));
    assert.deepEqual(other.commands(), []);
  }
});

test("其他按键与 code 缺失的合成事件：不上报", () => {
  const h = harness();
  h.window.__MDS_UI_BEAT__(DRIVING);
  for (const init of [{ code: "KeyA", key: "a" }, { code: "Escape", key: "Escape" }, { code: "Tab", key: "Tab" }]) {
    const event = keydown(h, init);
    assert.equal(event.prevented, false, init.code);
  }
  assert.deepEqual(h.commands(), []);
});

test("Esc + I → core_clear_estop：输入框聚焦时同样生效；缺任一键不触发", () => {
  const h = harness(INPUT);
  keydown(h, { code: "Escape", key: "Escape" });
  keydown(h, { code: "KeyI", key: "i" });
  assert.deepEqual(h.commands(), ["core_clear_estop"]);

  // 先松开 Esc 再按 I：不是和弦
  const released = harness();
  keydown(released, { code: "Escape", key: "Escape" });
  released.fire("keyup", released.key({ code: "Escape", key: "Escape" }));
  keydown(released, { code: "KeyI", key: "i" });
  assert.deepEqual(released.commands(), []);

  // 只按 I
  const alone = harness();
  keydown(alone, { code: "KeyI", key: "i" });
  assert.deepEqual(alone.commands(), []);

  // 大写 I（Shift）同样是 I
  const shifted = harness();
  keydown(shifted, { code: "Escape", key: "Escape" });
  keydown(shifted, { code: "KeyI", key: "I", shiftKey: true });
  assert.deepEqual(shifted.commands(), ["core_clear_estop"]);
});

test("使能和弦 [ + ] + \\ ：无输入焦点时经 core_set_control 请求使能（后端门禁裁决）", () => {
  const h = harness(BUTTON);
  h.window.__MDS_UI_BEAT__({ ...IDLE, mode: 2, alliance: 4 });
  keydown(h, { code: "BracketLeft", key: "[" });
  keydown(h, { code: "BracketRight", key: "]" });
  assert.deepEqual(h.commands(), [], "和弦未完成不上报");
  const event = keydown(h, { code: "Backslash", key: "\\" });
  assert.equal(event.prevented, true);
  assert.deepEqual(h.calls, [{ command: "core_set_control", args: { enabled: true, estop: false, mode: 2, alliance: 4 } }]);
});

test("使能和弦在输入框聚焦或带修饰键时不生效（打字不会使能机器人，与原生一致）", () => {
  const focused = harness(INPUT);
  focused.window.__MDS_UI_BEAT__(IDLE);
  keydown(focused, { code: "BracketLeft", key: "[" });
  keydown(focused, { code: "BracketRight", key: "]" });
  keydown(focused, { code: "Backslash", key: "\\" });
  assert.deepEqual(focused.commands(), []);

  const modified = harness(BUTTON);
  modified.window.__MDS_UI_BEAT__(IDLE);
  keydown(modified, { code: "BracketLeft", key: "[" });
  keydown(modified, { code: "BracketRight", key: "]" });
  keydown(modified, { code: "Backslash", key: "\\", altKey: true });
  assert.deepEqual(modified.commands(), []);
});

test("keyup 与失焦清掉和弦状态（旧按键不会拼成新的和弦）", () => {
  const h = harness(BUTTON);
  h.window.__MDS_UI_BEAT__(IDLE);
  keydown(h, { code: "BracketLeft", key: "[" });
  h.fire("blur");
  keydown(h, { code: "BracketRight", key: "]" });
  keydown(h, { code: "Backslash", key: "\\" });
  assert.deepEqual(h.commands(), [], "失焦后 BracketLeft 已清，不构成和弦");

  const k = harness(BUTTON);
  k.window.__MDS_UI_BEAT__(IDLE);
  keydown(k, { code: "BracketLeft", key: "[" });
  k.fire("keyup", k.key({ code: "BracketLeft", key: "[" }));
  keydown(k, { code: "BracketRight", key: "]" });
  keydown(k, { code: "Backslash", key: "\\" });
  assert.deepEqual(k.commands(), []);
});

test("重复的 keydown（按住）不重复上报停机键", () => {
  const h = harness();
  h.window.__MDS_UI_BEAT__(DRIVING);
  keydown(h, { code: "Space", key: " " });
  keydown(h, { code: "Space", key: " ", repeat: true });
  assert.equal(h.calls.length, 1);
});

test("不在 Tauri 里（没有 __TAURI_INTERNALS__）：心跳与按键都静默空操作，不抛异常", () => {
  const calls = [];
  const handlers = {};
  const window = {
    document: { activeElement: null },
    addEventListener(type, handler) { (handlers[type] ||= []).push(handler); },
  };
  bridge.install(window);
  assert.doesNotThrow(() => window.__MDS_UI_BEAT__(DRIVING));
  assert.doesNotThrow(() => handlers.keydown[0].call(window, { code: "Space", key: " ", preventDefault() {}, stopImmediatePropagation() {} }));
  assert.deepEqual(calls, []);
});

test("invoke 失败（命令被拒 / IPC 断开）不抛到 UI 线程", async () => {
  const handlers = {};
  const window = {
    document: { activeElement: null },
    __TAURI_INTERNALS__: { invoke() { return Promise.reject(new Error("ipc closed")); } },
    addEventListener(type, handler) { (handlers[type] ||= []).push(handler); },
  };
  bridge.install(window);
  window.__MDS_UI_BEAT__(DRIVING);
  handlers.keydown[0].call(window, { code: "Space", key: " ", preventDefault() {}, stopImmediatePropagation() {} });
  await new Promise((resolve) => setImmediate(resolve));
});

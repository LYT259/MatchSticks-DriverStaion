// shell_bridge.js — Rust 壳注入 webview 的初始化脚本（ADR-0021）。
//
// 不含任何界面，只做 UI 线程与壳层安全命令之间的桥：
// 1) 心跳：壳层的状态泵每 20ms 在 UI 线程上调用一次 window.__MDS_UI_BEAT__(state)，它经 Tauri 命令
//    core_heartbeat 打点。UI 线程卡住时这次调用不会执行，心跳停发，看门狗触发。不用 JS 定时器：
//    WebKit 在窗口被遮挡 / 隐藏时会节流定时器，会把「窗口被挡住」误判成「前端卡死」。
// 2) 前台停机键：webview 里有焦点时的 Space / Enter / Backspace。拦不拦按缓存的状态即时判定（不等后端），
//    真正的动作由后端 CoreBridge.handleStopKey 裁决。
// 3) Esc + I 复位急停（core_clear_estop）；[ + ] + \ 请求使能（core_set_control，由后端门禁裁决）。
// 4) 诊断上报：页面的 CSP 违规（core_csp_violation）与页面加载完成（core_page_loaded）。
//
// 文件是纯脚本（不是 ES 模块）：Tauri 的 initialization_script 与 node --test（CommonJS）都要能直接加载。
(function (root, factory) {
  "use strict";
  var api = factory();
  if (typeof module === "object" && module.exports) module.exports = api;
  else api.install(root);
})(typeof window !== "undefined" ? window : globalThis, function () {
  "use strict";

  var KEY = { SPACE: 1, ENTER: 2, BACKSPACE: 3 }; // CoreBridge.StopKey
  var SOURCE_FOREGROUND = 0; // CoreBridge.StopKeySource.foreground
  var IDLE = { enabled: false, practice: false, autonomous: false, mode: 0, alliance: 0 };

  /** 按键 → CoreBridge.StopKey；不是停机键返回 0。按物理键位（code）判，合成事件缺 code 时退回 key。 */
  function stopKeyForEvent(event) {
    var code = event.code;
    if (code === "Space") return KEY.SPACE;
    if (code === "Enter" || code === "NumpadEnter") return KEY.ENTER;
    if (code === "Backspace") return KEY.BACKSPACE;
    if (!code) {
      if (event.key === " " || event.key === "Spacebar") return KEY.SPACE;
      if (event.key === "Enter") return KEY.ENTER;
      if (event.key === "Backspace") return KEY.BACKSPACE;
    }
    return 0;
  }

  /**
   * 与 CoreBridge.stopAction（前台来源）同真值表的预判：只决定「拦不拦、报不报」，返回 0 = 不拦。
   * driving = 已使能或 Practice 进行中；aStop = 已使能且 Autonomous 模式。
   * 驾驶中修饰键不屏蔽停机；空闲时输入框内、带 ⌘ / ⌃ / ⌥ 的按键归操作员的应用。
   */
  function foregroundDecision(key, driving, aStop, textFocused, commandModified) {
    if (!driving && (textFocused || commandModified)) return 0;
    if (key === KEY.SPACE || key === KEY.ENTER) return key;
    return aStop ? key : 0;
  }

  function isTextInput(element) {
    if (!element) return false;
    var tag = (element.tagName || "").toLowerCase();
    return tag === "input" || tag === "textarea" || tag === "select" || element.isContentEditable === true;
  }

  /** 装到 window 上；返回登记的监听数（没装上返回 0）。重复调用不叠加。 */
  function install(window) {
    if (!window) return 0;
    if (window.__MDS_SHELL_BRIDGE__) return 4;
    window.__MDS_SHELL_BRIDGE__ = true;
    var state = IDLE;
    var pressed = {}; // 和弦用：当前按住的 e.code

    function invoke(command, args) {
      try {
        var internals = window.__TAURI_INTERNALS__;
        var pending = internals && internals.invoke(command, args);
        // IPC 断开 / 命令被拒：按键已经拦下；心跳停发时后端看门狗自会失能。不把异常抛到 UI 线程。
        if (pending && typeof pending.catch === "function") pending.catch(function () {});
      } catch (error) {
        /* 同上 */
      }
    }

    function beat(next) {
      if (next && typeof next === "object") state = next;
      invoke("core_heartbeat", {});
    }
    window.__MDS_UI_BEAT__ = beat;

    function onKeyDown(event) {
      if (!event) return;
      var textFocused = isTextInput(window.document && window.document.activeElement);
      var commandModified = !!(event.metaKey || event.ctrlKey || event.altKey);
      var key = stopKeyForEvent(event);
      if (key) {
        if (foregroundDecision(key, !!(state.enabled || state.practice), !!(state.enabled && state.autonomous),
                                textFocused, commandModified)) {
          if (event.preventDefault) event.preventDefault();
          if (event.stopImmediatePropagation) event.stopImmediatePropagation();
          if (!event.repeat) invoke("core_stop_key", { key: key, source: SOURCE_FOREGROUND, textFocused: textFocused, commandModified: commandModified });
          return;
        }
      }
      // Esc + I 复位急停：解除锁存的动作，不受输入焦点限制。
      var code = event.code;
      if (code === "Escape") pressed.Escape = true;
      if (code === "KeyI" && pressed.Escape) {
        if (event.preventDefault) event.preventDefault();
        if (!event.repeat) invoke("core_clear_estop", {});
        return;
      }
      // [ + ] + \ 请求使能：输入框聚焦或带 ⌘ / ⌃ / ⌥ 时归应用——在文本框里敲括号不得使能机器人（与原生一致）。
      if (textFocused || commandModified || event.repeat) return;
      pressed[code] = true;
      if ((code === "Backslash" || code === "IntlBackslash") && pressed.BracketLeft && pressed.BracketRight) {
        if (event.preventDefault) event.preventDefault();
        invoke("core_set_control", { enabled: true, estop: false, mode: state.mode, alliance: state.alliance });
      }
    }

    function onKeyUp(event) {
      if (event && event.code) delete pressed[event.code];
    }

    function onBlur() {
      pressed = {};
    }

    // 页面的 CSP 违规只记录不处理：用来证明严格 CSP 没有拦住界面自己的资源（冒烟断言为空）。
    if (window.document && typeof window.document.addEventListener === "function") {
      window.document.addEventListener("securitypolicyviolation", function (event) {
        invoke("core_csp_violation", { directive: String(event.effectiveDirective || ""), blockedUri: String(event.blockedURI || "") });
      });
    }

    // 页面加载完成的正向证据（冒烟据此确认严格 CSP 下页面真的起来了，而不只是「没有违规」）。
    // 上报延后 1.5s：给 React 挂载留时间，mounted 才有意义。
    var reportLoaded = function (phase) {
      var document = window.document;
      var root = document && document.getElementById ? document.getElementById("root") : null;
      invoke("core_page_loaded", {
        phase: phase,
        url: String((window.location && window.location.href) || ""),
        mounted: !!(root && root.firstElementChild),
      });
    };
    var onLoaded = function () {
      setTimeout(function () { reportLoaded("load"); }, 1500);
    };

    window.addEventListener("keydown", onKeyDown, { capture: true });
    window.addEventListener("keyup", onKeyUp, { capture: true });
    window.addEventListener("blur", onBlur);
    window.addEventListener("load", onLoaded);
    return 4;
  }

  return { KEY: KEY, stopKeyForEvent: stopKeyForEvent, foregroundDecision: foregroundDecision, install: install };
});

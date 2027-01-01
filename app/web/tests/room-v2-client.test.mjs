// app/web/tests/room-v2-client.test.mjs — 显式门控 MSRM v2 房间前端客户端（roomV2Client.ts）回归测试。
//
// 覆盖：15 条 room_v2_* IPC 契约与 Rust Tauri 元数据 1:1 对齐、严格输入校验（无效载荷零 IPC 副作用）、
// 严格响应解析（fail-closed）、v2GateDisabled 错误分类与双语提示、P7 导出助手、以及零全局/v1 界面副作用。
//
// 运行：node --test app/web/tests/room-v2-client.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APP_DIR = path.resolve(__dirname, "..", "..");
const WEB_SRC = path.join(APP_DIR, "web", "src");
const NODE_MODULES = path.join(APP_DIR, "node_modules");

const REQUIRE_RENDER = process.env.MDS_REQUIRE_WEB_RENDER_TESTS === "1";
const HAS_ESBUILD = existsSync(path.join(NODE_MODULES, "esbuild", "lib", "main.js"));

if (REQUIRE_RENDER && !HAS_ESBUILD) {
  throw new Error("MDS_REQUIRE_WEB_RENDER_TESTS=1 但缺少 app/node_modules/esbuild（请先在 app/ 执行 npm ci）");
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

function parseAsyncRoomV2Commands(src) {
  const commands = new Map();
  const re = /#\[tauri::command\(async\)\]\s*pub\s+fn\s+(room_v2_\w+)\s*\(([^)]*)\)/g;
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

async function loadRoomV2Harness() {
  const esbuild = await import(pathToFileURL(path.join(NODE_MODULES, "esbuild", "lib", "main.js")).href);

  const invokeCalls = [];
  let invokeHandler = () => Promise.resolve({ ok: false, code: "v2GateDisabled", detail: "MSRM v2 runtime gate is disabled" });

  globalThis.__MDS_ROOM_V2_TEST_HOST__ = {
    invoke(command, args) {
      invokeCalls.push({ command, args });
      return invokeHandler(command, args);
    },
  };

  const result = await esbuild.build({
    entryPoints: [path.join(WEB_SRC, "roomV2Client.ts")],
    bundle: true,
    write: false,
    format: "esm",
    platform: "node",
    plugins: [
      {
        name: "mds-room-v2-stubs",
        setup(build) {
          build.onResolve({ filter: /^@tauri-apps\/api\/core$/ }, () => ({
            path: "tauri-core",
            namespace: "mds-v2-stub",
          }));
          build.onLoad({ filter: /.*/, namespace: "mds-v2-stub" }, () => ({
            contents: `export const invoke = (...a) => globalThis.__MDS_ROOM_V2_TEST_HOST__.invoke(...a);`,
            loader: "js",
          }));
        },
      },
    ],
  });

  const code = result.outputFiles[0].text;
  const mod = await import(`data:text/javascript;base64,${Buffer.from(code, "utf8").toString("base64")}`);

  return {
    mod,
    invokeCalls,
    setInvokeHandler(fn) {
      invokeHandler =
        fn ?? (() => Promise.resolve({ ok: false, code: "v2GateDisabled", detail: "MSRM v2 runtime gate is disabled" }));
    },
  };
}

function makeValidSafetySnapshot(overrides = {}) {
  return {
    schemaVersion: 2,
    sessionStage: "hosting",
    roomID: "9007199254740999",
    localMemberID: 1,
    roomEmergencyArmed: true,
    localEmergencyState: "notLatched",
    localEmergencyEvidence: "localDirect",
    activeLatchOriginMemberID: null,
    activeLatchIncidentSequence: null,
    activeLatchRoomID: null,
    deliveryStatus: "none",
    localMatchState: "idle",
    localMatchID: null,
    assignedStation: null,
    readyConsent: false,
    canEnableLocalRobot: false,
    canSetReady: false,
    seenIncidentCount: 0,
    pendingReplayCount: 0,
    localLatchTransitionCount: 0,
    localSafetyActuationCount: 0,
    manualResetCount: 0,
    stopSemantics: {
      lastStopSemantic: null,
      lastStopDetail: null,
      localDisableActive: false,
      hostAbortedMatchActive: false,
      roomGlobalEmergencyLatched: false,
      roomLinkLossActive: false,
      localSafetyGateLossActive: false,
      robotReportedEmergencyActive: false,
    },
    peerEmergencies: [],
    ...overrides,
  };
}

function makeValidP7Summary(overrides = {}) {
  return {
    directory: "/tmp/p7-bundle",
    lineCount: 12,
    truncated: false,
    clockAnomalies: 0,
    droppedEventCount: 0,
    deviceSHA256: "a".repeat(64),
    eventsSHA256: "b".repeat(64),
    writtenAt: "2027-01-01T00:00:00Z",
    ...overrides,
  };
}

// ============================================================================
// ① 静态源码守卫（无依赖，任何环境必跑）
// ============================================================================

test("静态守卫：roomV2Client.ts 覆盖 room.rs / lib.rs 全部 15 条门控 room_v2_* 命令且不触碰单机控制与 v1 UI", () => {
  const rustRoomSrc = readFileSync(path.join(APP_DIR, "src-tauri", "src", "room.rs"), "utf8");
  const rustLibSrc = readFileSync(path.join(APP_DIR, "src-tauri", "src", "lib.rs"), "utf8");
  const clientSrc = readFileSync(path.join(WEB_SRC, "roomV2Client.ts"), "utf8");

  const rustV2Commands = parseAsyncRoomV2Commands(rustRoomSrc);
  assert.equal(rustV2Commands.size, 15, "room.rs 应声明精确 15 条 room_v2_* 命令");

  for (const cmd of rustV2Commands.keys()) {
    assert.ok(rustLibSrc.includes(`room::${cmd},`), `lib.rs 缺少注册 room::${cmd}`);
    assert.ok(clientSrc.includes(`"${cmd}"`), `roomV2Client.ts 缺少对 ${cmd} 的类型化封装`);
  }

  // 严禁接触单机机器人控制或引入导入期副作用
  for (const forbidden of [
    "core_set_control",
    "core_trigger_disable",
    "core_clear_estop",
    "core_configure",
    "core_start",
    "core_practice_start",
    "registerTranslations",
    "localStorage",
    "document.",
    "window.",
    "setInterval",
    "setTimeout",
  ]) {
    assert.ok(!clientSrc.includes(forbidden), `roomV2Client.ts 不应包含 ${forbidden}`);
  }

  // 零改动默认 v1 UI 界面与单机控制页
  for (const untouched of ["room.ts", "App.tsx", path.join("pages", "PracticeRoomPage.tsx"), path.join("pages", "OperationPage.tsx")]) {
    const src = readFileSync(path.join(WEB_SRC, untouched), "utf8");
    assert.ok(!src.includes("roomV2Client"), `${untouched} 不应被改动以接入实验性 v2 客户端`);
    assert.ok(!src.includes("room_v2_"), `${untouched} 不应直接调用门控 room_v2_* 命令`);
  }
});

// ============================================================================
// ② 编译后类型化客户端契约、序列化、校验与 fail-closed 错误传播测试
// ============================================================================

test("MSRM v2 类型化前端客户端契约与 fail-closed 测试", { skip: !HAS_ESBUILD && "缺少 app/node_modules/esbuild" }, async (t) => {
  const { mod, invokeCalls, setInvokeHandler } = await loadRoomV2Harness();
  const rustV2Commands = parseAsyncRoomV2Commands(
    readFileSync(path.join(APP_DIR, "src-tauri", "src", "room.rs"), "utf8"),
  );

  await t.test("0. 导入模块零副作用（不自动触发任何 IPC 调用）", () => {
    assert.equal(invokeCalls.length, 0, "导入 roomV2Client.ts 不得产生任何 invoke 副作用");
    assert.equal(mod.ROOM_V2_ALL_COMMANDS.length, 15);
  });

  await t.test("1. 全部 15 条 room_v2_* IPC 命令入参键名与 Rust Tauri 元数据 1:1 一致，保留前导零与 64 位 ID", async () => {
    invokeCalls.length = 0;
    setInvokeHandler((command) => {
      if (command === "room_v2_export_p7_bundle") {
        return Promise.resolve({ ok: true, p7Export: makeValidP7Summary(), v2Safety: makeValidSafetySnapshot() });
      }
      return Promise.resolve({
        ok: true,
        roomID: "18446744073709551615",
        pathKind: "wifi",
        pathInstanceID: "9007199254740993",
        v2Safety: makeValidSafetySnapshot(),
      });
    });

    const client = mod.roomV2Client;
    await client.hostCreate({
      displayName: "Host A",
      roomCode: "004200",
      interface: "en0",
      port: 19801,
      loopback: true,
      startTransport: false,
    });
    await client.memberJoin({
      roomCode: "004200",
      displayName: "Member B",
      hostAddress: "127.0.0.1",
      port: 19801,
      pathKind: "wifi",
      interface: "en1",
      loopback: true,
    });
    await client.memberAddPath({
      pathKind: "ethernet",
      hostAddress: "192.168.1.20",
      port: 19795,
      interface: "en0",
      loopback: false,
    });
    await client.memberDropPath({
      pathKind: "bluetooth",
      instanceId: "18446744073709551615",
      all: false,
    });
    await client.assignStation({ memberId: 2, station: 4 });
    await client.setReady({ ready: true });
    await client.startMatch({ matchId: 3, phase: "countdown" });
    await client.abortMatch();
    await client.returnToLobby();
    await client.triggerSpaceEstop({ scope: "global" });
    await client.triggerReturnDisable({ scope: "foreground" });
    await client.resetLocalEstop();
    await client.poll({ force: true, now: 42.5 });
    const exportOutcome = await client.exportP7Bundle({
      directory: "/tmp/p7-bundle",
      overwrite: true,
      writtenAt: "2027-01-01T00:00:00Z",
    });
    assert.equal(exportOutcome.ok, true);
    assert.equal(exportOutcome.summary.lineCount, 12);
    await client.stop();

    assert.equal(invokeCalls.length, 15, "应发出精确 15 条 room_v2_* 调用");
    const seen = new Set();
    for (const call of invokeCalls) {
      seen.add(call.command);
      const expectedKeys = rustV2Commands.get(call.command);
      assert.ok(expectedKeys, `未知 v2 房间命令：${call.command}`);
      const actualKeys = call.args ? Object.keys(call.args) : [];
      assert.deepEqual([...actualKeys].sort(), [...expectedKeys].sort(), `${call.command} 参数键与 Rust 定义不一致`);
    }
    assert.equal(seen.size, 15);

    // 关键边界字段逐值核对
    const hcCall = invokeCalls.find((c) => c.command === "room_v2_host_create");
    assert.strictEqual(hcCall.args.roomCode, "004200");
    assert.strictEqual(hcCall.args.port, 19801);
    assert.strictEqual(hcCall.args.startTransport, false);

    const dropCall = invokeCalls.find((c) => c.command === "room_v2_member_drop_path");
    assert.strictEqual(dropCall.args.instanceId, "18446744073709551615");

    // 可选字段省略、空串忽略、station: null 显式保留、drop all: true
    invokeCalls.length = 0;
    await client.hostCreate({ displayName: "Host Min", interface: "   " });
    await client.memberJoin({ roomCode: "000001", displayName: "Member Min", hostAddress: "", interface: "" });
    await client.memberDropPath({ all: true });
    await client.assignStation({ memberId: 2, station: null });
    await client.startMatch();
    await client.triggerSpaceEstop();
    await client.triggerReturnDisable();
    await client.poll();

    assert.deepEqual(invokeCalls[0].args, { displayName: "Host Min" });
    assert.deepEqual(invokeCalls[1].args, { roomCode: "000001", displayName: "Member Min" });
    assert.deepEqual(invokeCalls[2].args, { all: true });
    assert.deepEqual(invokeCalls[3].args, { memberId: 2, station: null });
    assert.equal(invokeCalls[4].args, undefined);
    assert.equal(invokeCalls[5].args, undefined);
    assert.equal(invokeCalls[6].args, undefined);
    assert.equal(invokeCalls[7].args, undefined);
  });

  await t.test("2. 默认门控关闭（v2GateDisabled）错误在全部 15 条命令上清晰传播且分类正确", async () => {
    invokeCalls.length = 0;
    setInvokeHandler((command) =>
      Promise.resolve({
        ok: false,
        code: "v2GateDisabled",
        detail: "MSRM v2 runtime gate is disabled",
        room: { role: "none", stage: "idle", lastError: { operation: command.replace(/^room_/, ""), code: "v2GateDisabled" } },
      }),
    );

    const client = mod.roomV2Client;
    const replies = [
      await client.hostCreate({ displayName: "Host A" }),
      await client.memberJoin({ roomCode: "004200", displayName: "Member B" }),
      await client.memberAddPath({ pathKind: "ethernet" }),
      await client.memberDropPath({ all: true }),
      await client.assignStation({ memberId: 2, station: 0 }),
      await client.setReady({ ready: true }),
      await client.startMatch(),
      await client.abortMatch(),
      await client.returnToLobby(),
      await client.triggerSpaceEstop(),
      await client.triggerReturnDisable(),
      await client.resetLocalEstop(),
      await client.poll(),
      await client.stop(),
    ];
    for (const reply of replies) {
      assert.equal(reply.ok, false);
      assert.equal(reply.code, "v2GateDisabled");
      assert.equal(mod.isV2GateDisabledReply(reply), true);
      assert.deepEqual(mod.classifyRoomV2Error(reply), {
        category: "gateDisabled",
        code: "v2GateDisabled",
        gateDisabled: true,
        retryable: false,
      });
    }

    const p7Outcome = await mod.exportRoomV2P7Bundle({ directory: "/tmp/p7-disabled" });
    assert.equal(p7Outcome.ok, false);
    assert.equal(p7Outcome.gateDisabled, true);
    assert.equal(p7Outcome.code, "v2GateDisabled");
    assert.equal(invokeCalls.length, 15);

    const zhMsg = mod.roomV2ErrorMessage("v2GateDisabled", "zh");
    const enMsg = mod.roomV2ErrorMessage("v2GateDisabled", "en");
    assert.ok(zhMsg.includes("MSRM v2") && !zhMsg.includes("detail"));
    assert.ok(enMsg.includes("MSRM v2") && enMsg.includes("fail-closed"));
  });

  await t.test("3. 严格输入校验在发起 IPC 前 fail-closed 拦截（0 次 invoke 副作用）", async () => {
    invokeCalls.length = 0;
    const client = mod.createRoomV2Client((cmd, args) => {
      invokeCalls.push({ command: cmd, args });
      return Promise.resolve({ ok: true });
    });

    assert.equal((await client.hostCreate({ displayName: " Host" })).code, "invalidName");
    assert.equal((await client.hostCreate({ displayName: "a".repeat(33) })).code, "invalidName");
    assert.equal((await client.hostCreate({ displayName: "Host", roomCode: "12345" })).code, "invalidRoomCode");
    assert.equal((await client.hostCreate({ displayName: "Host", port: 70000 })).code, "invalidArgument");
    assert.equal((await client.hostCreate({ displayName: "Host", port: -1 })).code, "invalidArgument");
    assert.equal((await client.memberJoin({ roomCode: "abc123", displayName: "M" })).code, "invalidRoomCode");
    assert.equal((await client.memberJoin({ roomCode: "004200", displayName: "M\n1" })).code, "invalidName");
    assert.equal(
      (await client.memberJoin({ roomCode: "004200", displayName: "M", hostAddress: "host.local" })).code,
      "invalidAddress",
    );
    assert.equal(
      (await client.memberJoin({ roomCode: "004200", displayName: "M", port: 19795 })).code,
      "invalidAddress",
    );
    assert.equal(
      (await client.memberJoin({ roomCode: "004200", displayName: "M", hostAddress: "127.0.0.1", port: 0 })).code,
      "invalidArgument",
    );
    assert.equal(
      (await client.memberJoin({ roomCode: "004200", displayName: "M", pathKind: "bluetooth" })).code,
      "v2InvalidPathKind",
    );
    assert.equal((await client.memberAddPath({ pathKind: "bluetooth" })).code, "v2InvalidPathKind");
    assert.equal((await client.memberAddPath({ pathKind: "wifi", port: 0 })).code, "invalidArgument");
    assert.equal((await client.memberDropPath({ pathKind: "udp", instanceId: "1" })).code, "v2InvalidPathKind");
    assert.equal((await client.memberDropPath({ pathKind: "wifi", instanceId: "0" })).code, "invalidArgument");
    assert.equal((await client.memberDropPath({ pathKind: "wifi", instanceId: "01" })).code, "invalidArgument");
    assert.equal(
      (await client.memberDropPath({ pathKind: "wifi", instanceId: "18446744073709551616" })).code,
      "invalidArgument",
    );
    assert.equal((await client.assignStation({ memberId: 0, station: 1 })).code, "invalidMember");
    assert.equal((await client.assignStation({ memberId: 2, station: 6 })).code, "invalidStation");
    assert.equal((await client.assignStation({ memberId: 2, station: -1 })).code, "invalidStation");
    assert.equal((await client.setReady({ ready: "yes" })).code, "invalidArgument");
    assert.equal((await client.startMatch({ matchId: 0 })).code, "invalidArgument");
    assert.equal((await client.startMatch({ phase: "teleop" })).code, "invalidPhase");
    assert.equal((await client.triggerSpaceEstop({ scope: "background" })).code, "invalidArgument");
    assert.equal((await client.triggerReturnDisable({ scope: "any" })).code, "invalidArgument");
    assert.equal((await client.poll({ now: Number.NaN })).code, "invalidArgument");
    assert.equal((await client.poll({ now: Number.POSITIVE_INFINITY })).code, "invalidArgument");
    assert.equal((await client.exportP7Bundle({ directory: "   " })).code, "invalidArgument");
    assert.equal((await client.exportP7Bundle({ directory: "/tmp/a\0b" })).code, "invalidArgument");
    assert.equal((await client.exportP7Bundle({ directory: "/tmp/p7", writtenAt: "  " })).code, "invalidArgument");

    assert.equal(invokeCalls.length, 0, "任何校验失败的请求都不应触发底层 IPC");
  });

  await t.test("4. 畸形响应、IPC 异常与 P7 导出缺摘要一律 fail-closed 为 bridgeError", async () => {
    const throwingClient = mod.createRoomV2Client(() => Promise.reject(new Error("ipc disconnected")));
    const thrown = await throwingClient.stop();
    assert.equal(thrown.ok, false);
    assert.equal(thrown.code, "bridgeError");
    assert.equal(mod.isV2GateDisabledReply(thrown), false);
    assert.equal(mod.classifyRoomV2Error(thrown).category, "bridge");

    const malformedPayloads = [
      null,
      [],
      "not-an-object",
      { ok: "true" },
      { ok: true, roomID: "18446744073709551616" },
      { ok: true, pathInstanceID: "not-a-uint64" },
      { ok: true, v2Safety: { schemaVersion: 2 } },
      { ok: true, p7Export: makeValidP7Summary({ deviceSHA256: "short" }) },
    ];
    for (const bad of malformedPayloads) {
      const parsed = mod.parseRoomV2Reply(bad);
      assert.equal(parsed.ok, false, `畸形响应必须 fail-closed：${JSON.stringify(bad)}`);
      assert.equal(parsed.code, "bridgeError");
    }

    // P7 导出返回 ok: true 但缺少 p7Export 摘要时必须拒绝
    const missingSummaryClient = mod.createRoomV2Client(() => Promise.resolve({ ok: true }));
    const missingSummary = await missingSummaryClient.exportP7Bundle({ directory: "/tmp/p7" });
    assert.equal(missingSummary.ok, false);
    assert.equal(missingSummary.gateDisabled, false);
    assert.equal(missingSummary.code, "bridgeError");

    // P7 未挂载采集器与导出失败错误分类
    const notAttachedClient = mod.createRoomV2Client(() =>
      Promise.resolve({ ok: false, code: "v2P7NotAttached", detail: "no exporter" }),
    );
    const notAttached = await notAttachedClient.exportP7Bundle({ directory: "/tmp/p7" });
    assert.equal(notAttached.ok, false);
    assert.equal(notAttached.gateDisabled, false);
    assert.equal(notAttached.code, "v2P7NotAttached");
    assert.equal(mod.classifyRoomV2Error(notAttached.reply).category, "p7Export");
    assert.equal(mod.classifyRoomV2Error(notAttached.reply).retryable, false);

    const exportFailed = mod.classifyRoomV2Error({ ok: false, code: "v2P7ExportFailed" });
    assert.equal(exportFailed.category, "p7Export");
    assert.equal(exportFailed.retryable, true);
    assert.equal(mod.classifyRoomV2Error({ ok: false, code: "v1Active" }).category, "v1Conflict");
    assert.equal(mod.classifyRoomV2Error({ ok: false, code: "v2WrongRole" }).category, "sessionState");
  });
});

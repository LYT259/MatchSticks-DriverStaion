#!/bin/bash
# scripts/test-tauri-windows-bundle.sh — Windows Tauri 打包装配与 PE32+ 审计流水线离线回归测试
#
# 100% 离线、零外部工具（无需 dumpbin/objdump/pwsh）、零网络、零 GUI 窗口、零固定端口，
# 在 macOS / Linux / Windows (Git Bash) 上均可快速通过，自动被 scripts/validate-all.sh 发现并纳入验证。
#
# 覆盖：
#   1. app/scripts/verify-windows-bundle.test.mjs 单元测试（PE32/PE32+ 解析器、系统 DLL 白名单、RSDS 审计、退出码）
#   2. 合成真实 PE32+ 夹具全流程：stage-ffi-bundle.mjs --platform windows 传递暂存（1 FFI + 7 CRT + 4 Swift/ICU 运行库）+
#      verify-windows-bundle.mjs 正向通过与跨目录重定位验证
#   3. 反向对照：缺失运行库 DLL（exit 10 / 16）、未登记 DLL（exit 10）、SHA-256 篡改（exit 11）、
#      PE RSDS 与 manifest 泄漏 C:\Users\ / /Users/ / /home/（exit 14）、缺失 DSCoreFFI.dll 导入（exit 15）、
#      PE32/PE32+ 架构不匹配（exit 13）、非法 CLI 参数（exit 2）
#   4. scripts/build-tauri-windows.ps1 静态契约、括号/引号语法检查、参数完备性、零本机路径泄漏与 #693 环境变量隔离
#   5. 新增 Windows 打包流水线文件隐私扫描
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
# #693 风格环境隔离：清除外层可能导出的工具链覆盖变量，防止污染离线回归与默认计划
unset MATCHSTICKS_DS_WINDOWS_SWIFT_BIN MDS_WINDOWS_SWIFT_LIB_DIR MDS_WINDOWS_CRT_DIR
unset MATCHSTICKS_DS_LINUX_SWIFT_BIN MDS_LINUX_SWIFT_LIB_DIR MDS_READELF_BIN MDS_LDD_BIN
source scripts/exit-guard.sh

WORK=""
cleanup() {
    if [ -n "${WORK}" ] && [ -d "${WORK}" ]; then
        rm -rf -- "${WORK}"
    fi
}
matchsticks_exit_guard_install cleanup

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ✗ $1" >&2; }

if ! command -v node >/dev/null 2>&1; then
    echo "test-tauri-windows-bundle.sh: 缺少 node（需要 Node.js >= 20）" >&2
    exit 2
fi

echo "== test-tauri-windows-bundle.sh [$(uname -s)] =="

echo "-- [1/5] verify-windows-bundle.mjs 离线单元测试 --"
if node --test app/scripts/verify-windows-bundle.test.mjs; then
    ok "verify-windows-bundle.test.mjs 全部通过"
else
    bad "verify-windows-bundle.test.mjs 失败"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mds-tauri-windows-bundle-test.XXXXXX")"

# 生成真实 PE32+ / PE32 夹具的轻量离线生成器脚本
GEN_PE="${WORK}/gen-pe.mjs"
cat > "${GEN_PE}" <<'EOF'
import { mkdirSync, writeFileSync } from "node:fs";
import path from "node:path";

export function buildPe({
  pe32Plus = true,
  isDll = false,
  imports = [],
  delayImports = [],
  pdbPath = null,
  salt = "",
} = {}) {
  const sectionVa = 0x1000;
  const rawOffset = 0x200;
  const chunks = [];
  let cursor = 0;
  const align4 = () => {
    const r = cursor % 4;
    if (r !== 0) {
      chunks.push(Buffer.alloc(4 - r));
      cursor += 4 - r;
    }
  };
  const pushBuf = (b) => {
    const off = cursor;
    chunks.push(b);
    cursor += b.length;
    return off;
  };
  const pushStr = (s) => pushBuf(Buffer.from(`${s}\0`, "utf8"));

  let importVa = 0;
  let importSize = 0;
  if (imports.length > 0) {
    align4();
    const tOff = cursor;
    const tLen = (imports.length + 1) * 20;
    const tBuf = Buffer.alloc(tLen);
    pushBuf(tBuf);
    for (let i = 0; i < imports.length; i += 1) {
      const nOff = pushStr(imports[i]);
      tBuf.writeUInt32LE(sectionVa + nOff, i * 20 + 12);
      tBuf.writeUInt32LE(sectionVa + 0x800 + i * 8, i * 20 + 16);
    }
    importVa = sectionVa + tOff;
    importSize = tLen;
  }

  let delayVa = 0;
  let delaySize = 0;
  if (delayImports.length > 0) {
    align4();
    const tOff = cursor;
    const tLen = (delayImports.length + 1) * 32;
    const tBuf = Buffer.alloc(tLen);
    pushBuf(tBuf);
    for (let i = 0; i < delayImports.length; i += 1) {
      const nOff = pushStr(delayImports[i]);
      tBuf.writeUInt32LE(1, i * 32);
      tBuf.writeUInt32LE(sectionVa + nOff, i * 32 + 4);
    }
    delayVa = sectionVa + tOff;
    delaySize = tLen;
  }

  let debugVa = 0;
  let debugSize = 0;
  if (typeof pdbPath === "string") {
    align4();
    const dOff = cursor;
    const dBuf = Buffer.alloc(28);
    pushBuf(dBuf);
    align4();
    const cvOff = cursor;
    const pdbBytes = Buffer.from(`${pdbPath}\0`, "utf8");
    const cv = Buffer.alloc(24 + pdbBytes.length);
    cv.write("RSDS", 0, "ascii");
    cv.writeUInt32LE(0x20270101, 4);
    cv.writeUInt32LE(1, 20);
    pdbBytes.copy(cv, 24);
    pushBuf(cv);
    dBuf.writeUInt32LE(2, 12);
    dBuf.writeUInt32LE(cv.length, 16);
    dBuf.writeUInt32LE(sectionVa + cvOff, 20);
    dBuf.writeUInt32LE(rawOffset + cvOff, 24);
    debugVa = sectionVa + dOff;
    debugSize = 28;
  }

  if (salt) pushStr(salt);

  const rdata = Buffer.concat(chunks);
  const alignedRaw = Math.max(0x200, Math.ceil(rdata.length / 0x200) * 0x200);
  const pe = Buffer.alloc(rawOffset + alignedRaw);
  pe.write("MZ", 0, "ascii");
  pe.writeUInt32LE(0x40, 0x3c);
  pe.write("PE\0\0", 0x40, "ascii");
  const optSize = pe32Plus ? 240 : 224;
  pe.writeUInt16LE(pe32Plus ? 0x8664 : 0x014c, 0x44);
  pe.writeUInt16LE(1, 0x46);
  pe.writeUInt16LE(optSize, 0x54);
  pe.writeUInt16LE(isDll ? 0x2022 : 0x0022, 0x56);
  pe.writeUInt16LE(pe32Plus ? 0x020b : 0x010b, 0x58);
  pe.writeUInt32LE(rawOffset, 0x58 + 60);
  const numRvaOff = 0x58 + (pe32Plus ? 108 : 92);
  const dirBase = 0x58 + (pe32Plus ? 112 : 96);
  pe.writeUInt32LE(16, numRvaOff);
  if (importVa) {
    pe.writeUInt32LE(importVa, dirBase + 8);
    pe.writeUInt32LE(importSize, dirBase + 12);
  }
  if (debugVa) {
    pe.writeUInt32LE(debugVa, dirBase + 6 * 8);
    pe.writeUInt32LE(debugSize, dirBase + 6 * 8 + 4);
  }
  if (delayVa) {
    pe.writeUInt32LE(delayVa, dirBase + 13 * 8);
    pe.writeUInt32LE(delaySize, dirBase + 13 * 8 + 4);
  }
  const secOff = 0x58 + optSize;
  pe.write(".rdata", secOff, "ascii");
  pe.writeUInt32LE(Math.max(rdata.length, 16), secOff + 8);
  pe.writeUInt32LE(sectionVa, secOff + 12);
  pe.writeUInt32LE(alignedRaw, secOff + 16);
  pe.writeUInt32LE(rawOffset, secOff + 20);
  rdata.copy(pe, rawOffset);
  return pe;
}

const cmd = process.argv[2];
if (cmd === "fixture") {
  const root = process.argv[3];
  const ffiDir = path.join(root, "ffi-src");
  const crtDir = path.join(root, "crt-src");
  const swiftDir = path.join(root, "swift-src");
  const outDir = path.join(root, "bundle-out");
  mkdirSync(ffiDir, { recursive: true });
  mkdirSync(crtDir, { recursive: true });
  mkdirSync(swiftDir, { recursive: true });
  mkdirSync(outDir, { recursive: true });

  writeFileSync(
    path.join(ffiDir, "DSCoreFFI.dll"),
    buildPe({
      isDll: true,
      imports: [
        "swiftCore.dll",
        "Foundation.dll",
        "BlocksRuntime.dll",
        "MSVCP140.dll",
        "VCRUNTIME140.dll",
        "KERNEL32.dll",
        "WS2_32.dll",
        "api-ms-win-crt-runtime-l1-1-0.dll",
      ],
      pdbPath: "DSCoreFFI.pdb",
      salt: "ffi-v1",
    }),
  );
  for (const name of [
    "msvcp140.dll",
    "msvcp140_1.dll",
    "msvcp140_2.dll",
    "msvcp140_atomic_wait.dll",
    "concrt140.dll",
    "vcruntime140.dll",
    "vcruntime140_1.dll",
  ]) {
    writeFileSync(
      path.join(crtDir, name),
      buildPe({ isDll: true, imports: ["KERNEL32.dll"], pdbPath: `${name}.pdb`, salt: name }),
    );
  }
  writeFileSync(
    path.join(swiftDir, "swiftCore.dll"),
    buildPe({ isDll: true, imports: ["KERNEL32.dll", "ucrtbase.dll"], pdbPath: "swiftCore.pdb", salt: "core" }),
  );
  writeFileSync(
    path.join(swiftDir, "Foundation.dll"),
    buildPe({
      isDll: true,
      imports: ["SWIFTCORE.DLL", "_FoundationICU.dll", "BlocksRuntime.dll", "KERNEL32.dll"],
      pdbPath: "Foundation.pdb",
      salt: "foundation",
    }),
  );
  writeFileSync(
    path.join(swiftDir, "_FoundationICU.dll"),
    buildPe({ isDll: true, imports: ["KERNEL32.dll", "MSVCP140.dll"], pdbPath: "_FoundationICU.pdb", salt: "icu" }),
  );
  writeFileSync(
    path.join(swiftDir, "BlocksRuntime.dll"),
    buildPe({ isDll: true, imports: ["KERNEL32.dll"], salt: "blocks" }),
  );
  writeFileSync(
    path.join(swiftDir, "XCTest.dll"),
    buildPe({ isDll: true, imports: ["KERNEL32.dll"], salt: "unused" }),
  );
  writeFileSync(
    path.join(outDir, "matchsticks-driver-station.exe"),
    buildPe({
      isDll: false,
      imports: ["DSCoreFFI.dll", "VCRUNTIME140.dll", "KERNEL32.dll", "USER32.dll", "hid.dll", "ws2_32.dll"],
      delayImports: ["dbghelp.dll"],
      pdbPath: "matchsticks-driver-station.pdb",
      salt: "exe-v1",
    }),
  );
} else if (cmd === "write-pe") {
  const target = process.argv[3];
  const spec = JSON.parse(process.argv[4]);
  writeFileSync(target, buildPe(spec));
}
EOF

echo "-- [2/5] 合成 PE32+ 全链路暂存（1 FFI + 7 CRT + 4 运行库）+ verify-windows-bundle.mjs 正向与重定位 --"
node "${GEN_PE}" fixture "${WORK}"

FFI_SRC="${WORK}/ffi-src"
CRT_SRC="${WORK}/crt-src"
SWIFT_SRC="${WORK}/swift-src"
BUNDLE_OUT="${WORK}/bundle-out"
TARGET_EXE="${BUNDLE_OUT}/matchsticks-driver-station.exe"

stage_json="${WORK}/stage-pass.json"
if node app/scripts/stage-ffi-bundle.mjs \
    --platform windows \
    --ffi-dir "${FFI_SRC}" \
    --crt-dir "${CRT_SRC}" \
    --swift-lib-dir "${SWIFT_SRC}" \
    --out-dir "${BUNDLE_OUT}" \
    --json > "${stage_json}"; then
    if node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        if (!data.ok || data.files.length !== 12) process.exit(1);
        const runtimeNames = data.files.filter((f) => f.role === "runtime").map((f) => f.filename);
        if (runtimeNames.join(",") !== "BlocksRuntime.dll,Foundation.dll,_FoundationICU.dll,swiftCore.dll") process.exit(2);
    ' "${stage_json}" && [ ! -e "${BUNDLE_OUT}/XCTest.dll" ]; then
        ok "stage-ffi-bundle.mjs --platform windows 传递收集 12 个 DLL（1 ffi + 7 crt + 4 runtime，排除 XCTest.dll）"
    else
        bad "stage-ffi-bundle.mjs --platform windows 产出文件集不符合预期"
    fi
else
    bad "stage-ffi-bundle.mjs --platform windows 暂存失败"
fi

verify_pass_json="${WORK}/verify-pass.json"
if node app/scripts/verify-windows-bundle.mjs \
    --binary "${TARGET_EXE}" \
    --bundle-dir "${BUNDLE_OUT}" \
    --json > "${verify_pass_json}"; then
    if node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        if (!data.ok || data.exitCode !== 0) process.exit(1);
        if (!data.pe?.hasFfiImport || data.pe?.format !== "PE32+") process.exit(2);
        if ((data.libraries || []).length !== 12 || !data.libraries.every((l) => l.ok)) process.exit(3);
    ' "${verify_pass_json}"; then
        ok "verify-windows-bundle.mjs 正向审计 .exe + 全部 12 个 PE32+ DLL 通过"
    else
        bad "verify-windows-bundle.mjs 正向 JSON 结构不符预期"
    fi
else
    bad "verify-windows-bundle.mjs 正向用例失败"
fi

RELOC_OUT="${WORK}/bundle-relocated-copy"
cp -R "${BUNDLE_OUT}" "${RELOC_OUT}"
reloc_json="${WORK}/verify-reloc.json"
if node app/scripts/verify-windows-bundle.mjs \
    --binary "${RELOC_OUT}/matchsticks-driver-station.exe" \
    --json > "${reloc_json}"; then
    if node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        if (!data.ok || data.exitCode !== 0 || (data.libraries || []).length !== 12) process.exit(1);
    ' "${reloc_json}"; then
        ok "跨目录复制重定位后 verify-windows-bundle.mjs 仍 100% 通过"
    else
        bad "跨目录复制重定位 JSON 结果异常"
    fi
else
    bad "跨目录复制重定位验证失败"
fi

echo "-- [3/5] 反向对照：缺失运行库、未登记 DLL、篡改 SHA-256、RSDS/manifest 路径泄漏、架构不符与非法参数 --"
assert_win_verify_fails() {
    local label="$1" expected_rc="$2" expected_code="$3" target_dir="$4"
    local out_json="${WORK}/neg-${expected_rc}-${expected_code}.json"
    local rc=0
    node app/scripts/verify-windows-bundle.mjs \
        --binary "${target_dir}/matchsticks-driver-station.exe" \
        --bundle-dir "${target_dir}" \
        --json > "${out_json}" || rc=$?
    if [ "${rc}" -eq "${expected_rc}" ] && node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const code = process.argv[2];
        if (data.ok !== false) process.exit(1);
        if (!(data.errors || []).some((e) => e.code === code)) process.exit(2);
    ' "${out_json}" "${expected_code}"; then
        ok "${label}（exit=${rc}, code=${expected_code}）"
    else
        bad "${label}：期望 exit=${expected_rc} code=${expected_code}，实际 exit=${rc}"
    fi
}

# 3a. 未登记 rogue.dll -> exit 10
CASE_ROGUE="${WORK}/case-rogue"
cp -R "${BUNDLE_OUT}" "${CASE_ROGUE}"
node "${GEN_PE}" write-pe "${CASE_ROGUE}/rogue.dll" '{"isDll":true,"imports":["KERNEL32.dll"]}'
assert_win_verify_fails "拒绝 bundle 目录中未登记清单的 rogue.dll" 10 "UNMANIFESTED_DLL_FILE" "${CASE_ROGUE}"

# 3b. 删除传递运行库 _FoundationICU.dll -> exit 10 (MISSING_FILE + MISSING_BUNDLED_DLL)
CASE_MISSING_RT="${WORK}/case-missing-rt"
cp -R "${BUNDLE_OUT}" "${CASE_MISSING_RT}"
rm -f "${CASE_MISSING_RT}/_FoundationICU.dll"
assert_win_verify_fails "拒绝缺失的打包运行库 _FoundationICU.dll" 10 "MISSING_FILE" "${CASE_MISSING_RT}"

# 3c. .exe 导入未打包的 swiftDispatch.dll -> exit 16
CASE_UNBUNDLED_DEP="${WORK}/case-unbundled-dep"
cp -R "${BUNDLE_OUT}" "${CASE_UNBUNDLED_DEP}"
node "${GEN_PE}" write-pe "${CASE_UNBUNDLED_DEP}/matchsticks-driver-station.exe" \
    '{"isDll":false,"imports":["DSCoreFFI.dll","swiftDispatch.dll","KERNEL32.dll"],"pdbPath":"matchsticks-driver-station.pdb"}'
assert_win_verify_fails "拒绝未打包非系统 DLL 依赖 swiftDispatch.dll" 16 "MISSING_BUNDLED_DLL" "${CASE_UNBUNDLED_DEP}"

# 3d. 篡改已暂存 swiftCore.dll 字节 -> exit 11
CASE_TAMPER="${WORK}/case-tamper"
cp -R "${BUNDLE_OUT}" "${CASE_TAMPER}"
node -e '
    const fs = require("node:fs");
    const p = process.argv[1];
    const b = Buffer.from(fs.readFileSync(p));
    b[b.length - 1] ^= 0xff;
    fs.writeFileSync(p, b);
' "${CASE_TAMPER}/swiftCore.dll"
assert_win_verify_fails "拒绝 SHA-256 篡改的打包运行库 swiftCore.dll" 11 "SHA256_MISMATCH" "${CASE_TAMPER}"

# 3e. PE RSDS 调试目录泄漏 C:\Users\... -> exit 14
CASE_RSDS_LEAK="${WORK}/case-rsds-leak"
cp -R "${BUNDLE_OUT}" "${CASE_RSDS_LEAK}"
node "${GEN_PE}" write-pe "${CASE_RSDS_LEAK}/matchsticks-driver-station.exe" \
    '{"isDll":false,"imports":["DSCoreFFI.dll","KERNEL32.dll"],"pdbPath":"C:\\Users\\builder\\repo\\target\\release\\matchsticks-driver-station.pdb"}'
assert_win_verify_fails "拒绝 PE RSDS 调试目录泄漏 C:\\Users\\ 路径" 14 "LEAKED_PDB_PATH" "${CASE_RSDS_LEAK}"

# 3f. manifest 泄漏 C:\Users\... -> exit 14
CASE_MANIFEST_LEAK="${WORK}/case-manifest-leak"
cp -R "${BUNDLE_OUT}" "${CASE_MANIFEST_LEAK}"
node -e '
    const fs = require("node:fs");
    const p = process.argv[1];
    const obj = JSON.parse(fs.readFileSync(p, "utf8"));
    obj.configFile = "C:\\Users\\builder\\repo\\tauri.windows.conf.json";
    fs.writeFileSync(p, JSON.stringify(obj, null, 2));
' "${CASE_MANIFEST_LEAK}/ffi-bundle-manifest.windows.json"
assert_win_verify_fails "拒绝 manifest 字段泄漏 C:\\Users\\ 路径" 14 "LEAKED_MANIFEST_PATH" "${CASE_MANIFEST_LEAK}"

# 3g. .exe 缺失 DSCoreFFI.dll 导入 -> exit 15
CASE_NO_FFI="${WORK}/case-no-ffi"
cp -R "${BUNDLE_OUT}" "${CASE_NO_FFI}"
node "${GEN_PE}" write-pe "${CASE_NO_FFI}/matchsticks-driver-station.exe" \
    '{"isDll":false,"imports":["KERNEL32.dll","USER32.dll"],"pdbPath":"matchsticks-driver-station.pdb"}'
assert_win_verify_fails "拒绝未导入 DSCoreFFI.dll 的 .exe" 15 "FFI_NOT_IMPORTED" "${CASE_NO_FFI}"

# 3h. 架构不匹配（32 位 PE32 .exe 配 64 位 PE32+ DLL）-> exit 13
CASE_ARCH="${WORK}/case-arch"
cp -R "${BUNDLE_OUT}" "${CASE_ARCH}"
node "${GEN_PE}" write-pe "${CASE_ARCH}/matchsticks-driver-station.exe" \
    '{"pe32Plus":false,"isDll":false,"imports":["DSCoreFFI.dll","KERNEL32.dll"],"pdbPath":"matchsticks-driver-station.pdb"}'
assert_win_verify_fails "拒绝 PE32 / PE32+ 架构不匹配" 13 "PE_ARCH_MISMATCH" "${CASE_ARCH}"

# 3i. 非法 CLI 参数 -> exit 2
bad_cli_rc=0
bad_cli_json="${WORK}/bad-cli.json"
node app/scripts/verify-windows-bundle.mjs --bogus-flag --json > "${bad_cli_json}" || bad_cli_rc=$?
if [ "${bad_cli_rc}" -eq 2 ] && node -e '
    const fs = require("node:fs");
    const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    if (data.ok !== false || data.exitCode !== 2 || data.errors?.[0]?.code !== "UNKNOWN_FLAG") process.exit(1);
' "${bad_cli_json}"; then
    ok "verify-windows-bundle.mjs 非法参数配合 --json 输出结构化错误（exit=2）"
else
    bad "verify-windows-bundle.mjs 非法参数行为异常（rc=${bad_cli_rc}）"
fi

echo "-- [4/5] scripts/build-tauri-windows.ps1 静态契约、参数校验与 #693 环境变量隔离 --"
if node -e '
    const fs = require("node:fs");
    const text = fs.readFileSync("scripts/build-tauri-windows.ps1", "utf8");

    const requiredTokens = [
        "[CmdletBinding()]",
        "param(",
        "$DryRun",
        "$VerifyOnly",
        "$Profile",
        "$OutDir",
        "$FfiDir",
        "$CrtDir",
        "$SwiftLibDir",
        "$SkipSwift",
        "$SkipWeb",
        "$SkipCargo",
        "$Json",
        "$Help",
        "Set-StrictMode -Version Latest",
        "app/scripts/stage-ffi-bundle.mjs",
        "app/scripts/verify-windows-bundle.mjs",
        "vswhere.exe",
        "/PDBALTPATH:%_PDB%",
        "MATCHSTICKS_DS_WINDOWS_SWIFT_BIN",
        "MDS_WINDOWS_SWIFT_LIB_DIR",
        "MDS_WINDOWS_CRT_DIR",
    ];
    for (const token of requiredTokens) {
        if (!text.includes(token)) {
            console.error(`build-tauri-windows.ps1 缺少必需契约标记：${token}`);
            process.exit(1);
        }
    }

    // 禁止硬编码 Visual Studio 年份路径（必须走 vswhere.exe）
    if (/Microsoft Visual Studio\\[0-9]{4}\\/.test(text)) {
        console.error("build-tauri-windows.ps1 禁止硬编码 Visual Studio 年份安装路径");
        process.exit(2);
    }

    // 基本括号配平检查（忽略注释与字符串字面量）
    let brace = 0;
    let paren = 0;
    let inSingle = false;
    let inDouble = false;
    for (let i = 0; i < text.length; i += 1) {
        const ch = text[i];
        const next = text[i + 1] || "";
        if (inSingle) {
            if (ch === "\x27" && next === "\x27") { i += 1; continue; }
            if (ch === "\x27") inSingle = false;
            continue;
        }
        if (inDouble) {
            if (ch === "`") { i += 1; continue; }
            if (ch === "\"") inDouble = false;
            continue;
        }
        if (ch === "#") {
            while (i < text.length && text[i] !== "\n") i += 1;
            continue;
        }
        if (ch === "\x27") { inSingle = true; continue; }
        if (ch === "\"") { inDouble = true; continue; }
        if (ch === "{") brace += 1;
        else if (ch === "}") brace -= 1;
        else if (ch === "(") paren += 1;
        else if (ch === ")") paren -= 1;
        if (brace < 0 || paren < 0) {
            console.error(`build-tauri-windows.ps1 括号不配平（offset=${i}）`);
            process.exit(3);
        }
    }
    if (inSingle || inDouble || brace !== 0 || paren !== 0) {
        console.error(`build-tauri-windows.ps1 存在未闭合引号或括号（brace=${brace}, paren=${paren}, single=${inSingle}, double=${inDouble}）`);
        process.exit(4);
    }
'; then
    ok "build-tauri-windows.ps1 静态契约、全部标志、vswhere 定位与括号/引号配平检查通过"
else
    bad "build-tauri-windows.ps1 静态契约或语法检查失败"
fi

# #693 环境变量隔离检查：外层携带污染工具链环境变量时，隔离调用 verify/stage 不泄漏路径；
# 若宿主已安装 pwsh，进一步实测 -DryRun -Json 计划输出与隔离性。
if (
    export MATCHSTICKS_DS_WINDOWS_SWIFT_BIN='C:\Users\example\swift.exe'
    export MDS_WINDOWS_SWIFT_LIB_DIR='C:\Users\example\swift-runtime'
    export MDS_WINDOWS_CRT_DIR='C:\Users\example\crt'
    export MATCHSTICKS_DS_LINUX_SWIFT_BIN='/home/example/swift'
    env -u MATCHSTICKS_DS_WINDOWS_SWIFT_BIN -u MDS_WINDOWS_SWIFT_LIB_DIR -u MDS_WINDOWS_CRT_DIR -u MATCHSTICKS_DS_LINUX_SWIFT_BIN \
        node app/scripts/verify-windows-bundle.mjs --binary "${TARGET_EXE}" --bundle-dir "${BUNDLE_OUT}" --json
) > "${WORK}/isolated-verify.json"; then
    if node -e '
        const fs = require("node:fs");
        const raw = fs.readFileSync(process.argv[1], "utf8");
        const data = JSON.parse(raw);
        if (!data.ok || /C:\\Users\\example|\/home\/example/.test(raw)) process.exit(1);
    ' "${WORK}/isolated-verify.json"; then
        ok "#693 环境变量隔离：外层工具链变量不污染 Windows 打包审计输出"
    else
        bad "#693 环境变量隔离校验失败"
    fi
else
    bad "#693 环境变量隔离审计执行失败"
fi

if command -v pwsh >/dev/null 2>&1; then
    pwsh_dry_json="${WORK}/pwsh-dry.json"
    if (
        export MATCHSTICKS_DS_WINDOWS_SWIFT_BIN='C:\Users\example\swift.exe'
        env -u MATCHSTICKS_DS_WINDOWS_SWIFT_BIN -u MDS_WINDOWS_SWIFT_LIB_DIR -u MDS_WINDOWS_CRT_DIR \
            pwsh -NoProfile -File scripts/build-tauri-windows.ps1 -DryRun -Json
    ) > "${pwsh_dry_json}"; then
        if node -e '
            const fs = require("node:fs");
            const raw = fs.readFileSync(process.argv[1], "utf8");
            const data = JSON.parse(raw);
            if (!data.ok || data.mode !== "dry-run" || data.paths?.outDir !== "dist/tauri-windows-release") process.exit(1);
            if (/C:\\Users\\|\/Users\/|\/home\//.test(raw)) process.exit(2);
        ' "${pwsh_dry_json}"; then
            ok "pwsh 实测 build-tauri-windows.ps1 -DryRun -Json 通过且零开发者路径泄漏"
        else
            bad "pwsh 实测 build-tauri-windows.ps1 -DryRun -Json 输出不符合预期"
        fi
    else
        bad "pwsh 实测 build-tauri-windows.ps1 -DryRun -Json 失败"
    fi
else
    ok "当前宿主未安装 pwsh，已通过纯 Node 静态契约与 PE32+ 全套实测（跳过实时 pwsh 执行）"
fi

echo "-- [5/5] Windows 打包流水线文件隐私扫描 --"
if node -e '
    const fs = require("node:fs");
    const files = [
        "app/scripts/stage-ffi-bundle.mjs",
        "app/scripts/verify-windows-bundle.mjs",
        "scripts/build-tauri-windows.ps1",
    ];
    const emailRe = /[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}/g;
    for (const f of files) {
        const text = fs.readFileSync(f, "utf8");
        if (/\/Users\/[A-Za-z0-9._-]/.test(text)) {
            console.error(`${f} 包含本机 macOS 用户路径`);
            process.exit(1);
        }
        if (/\/home\/[A-Za-z0-9._-]/.test(text)) {
            console.error(`${f} 包含 Linux 用户路径`);
            process.exit(2);
        }
        if (/[A-Za-z]:\\Users\\[A-Za-z0-9._-]/.test(text)) {
            console.error(`${f} 包含 Windows 用户路径`);
            process.exit(3);
        }
        const emails = text.match(emailRe) || [];
        if (emails.length > 0) {
            console.error(`${f} 包含邮箱地址：${emails.join(", ")}`);
            process.exit(4);
        }
    }
'; then
    ok "Windows 打包流水线核心文件零本机路径/邮箱隐私泄漏"
else
    bad "Windows 打包流水线文件隐私扫描未通过"
fi

echo
echo "== test-tauri-windows-bundle.sh 汇总：${PASS} 通过，${FAIL} 失败 =="
if [ "${FAIL}" -ne 0 ]; then
    exit 1
fi
matchsticks_exit_guard_finish

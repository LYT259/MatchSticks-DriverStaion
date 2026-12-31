#!/bin/bash
# scripts/test-tauri-linux-bundle.sh — Linux Tauri 打包装配与链接审计流水线离线回归测试
#
# 100% 离线、零 SSH、零网络、零 GUI 窗口、零固定端口，在 macOS 与 Linux 上均可快速通过，
# 自动被 scripts/validate-all.sh 发现并纳入验证。
#
# 覆盖：
#   1. app/scripts/verify-linux-bundle.test.mjs 单元测试（解析器、泄漏路径检测、符号链接、空 rpath、退出码）
#   2. scripts/build-tauri-linux.sh --help 与 --dry-run（文本 + JSON 计划、零落盘、无隐私路径泄漏）
#   3. 完整暂存 + SHA-256 + mock readelf/ldd 正向通过（含 --verify-only 复用）
#   4. 反向对照：SHA-256 篡改（exit 11）、缺失 libDSCoreFFI.so（exit 10）、缺失 $ORIGIN rpath（exit 13）、
#      RUNPATH / ldd 泄漏 /home/ 与 /Users/ 绝对开发者路径（exit 14）、DT_NEEDED / ldd 缺失 libDSCoreFFI.so（exit 15）、
#      缺失其他 .so 依赖（exit 16）、非法参数与缺值参数（exit 2，含 --json 错误输出）
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
# 隔离外层环境（如 validate-all.sh 导出的 Linux 远端工具链路径），避免污染离线测试与默认 --dry-run 计划
unset MATCHSTICKS_DS_LINUX_SWIFT_BIN MDS_READELF_BIN MDS_LDD_BIN
source scripts/exit-guard.sh

run_build_isolated() {
    env -u MATCHSTICKS_DS_LINUX_SWIFT_BIN -u MDS_READELF_BIN -u MDS_LDD_BIN \
        bash scripts/build-tauri-linux.sh "$@"
}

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
    echo "test-tauri-linux-bundle.sh: 缺少 node（需要 Node.js >= 20）" >&2
    exit 2
fi

echo "== test-tauri-linux-bundle.sh [$(uname -s)] =="

echo "-- [1/5] verify-linux-bundle.mjs 离线单元测试 --"
if node --test app/scripts/verify-linux-bundle.test.mjs; then
    ok "verify-linux-bundle.test.mjs 全部通过"
else
    bad "verify-linux-bundle.test.mjs 失败"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mds-tauri-linux-bundle-test.XXXXXX")"
MOCK_BIN="${WORK}/mock-bin"
mkdir -p "${MOCK_BIN}"

write_mock() {
    local name="$1"
    cat > "${MOCK_BIN}/${name}"
    chmod 0755 "${MOCK_BIN}/${name}"
}

write_mock readelf-pass <<'EOF'
#!/bin/sh
if [ "${1:-}" != "-d" ]; then echo "expected -d" >&2; exit 2; fi
cat <<'OUT'
Dynamic section at offset 0x2000 contains 20 entries:
  Tag        Type                         Name/Value
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             Shared library: [libwebkit2gtk-4.1.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
EOF

write_mock readelf-no-origin <<'EOF'
#!/bin/sh
cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [/usr/lib/matchsticks-driver-station]
OUT
EOF

write_mock readelf-leak-home <<'EOF'
#!/bin/sh
cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x000000000000001d (RUNPATH)            Library runpath: [/home/builder/project/.build/release:$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
EOF

write_mock readelf-leak-users <<'EOF'
#!/bin/sh
cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x000000000000001d (RUNPATH)            Library runpath: [/Users/builder/project/.build/release:$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
EOF

write_mock readelf-missing-ffi <<'EOF'
#!/bin/sh
cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libwebkit2gtk-4.1.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
EOF

write_mock ldd-pass <<'EOF'
#!/bin/sh
if [ -n "${LD_LIBRARY_PATH:-}" ]; then
    echo "LD_LIBRARY_PATH was not stripped" >&2
    exit 9
fi
bin_dir="$(cd "$(dirname "$1")" && pwd)"
staged_so="${bin_dir}/../lib/matchsticks-driver-station/libDSCoreFFI.so"
cat <<OUT
	linux-vdso.so.1 (0x00007ffd00000000)
	libDSCoreFFI.so => ${staged_so} (0x00007f0000100000)
	libwebkit2gtk-4.1.so.0 => /lib/x86_64-linux-gnu/libwebkit2gtk-4.1.so.0 (0x00007f0000200000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
EOF

write_mock ldd-leak-home <<'EOF'
#!/bin/sh
cat <<'OUT'
	linux-vdso.so.1 (0x00007ffd00000000)
	libDSCoreFFI.so => /home/builder/repo/.build/release/libDSCoreFFI.so (0x00007f0000100000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
OUT
EOF

write_mock ldd-ffi-not-found <<'EOF'
#!/bin/sh
cat <<'OUT'
	linux-vdso.so.1 (0x00007ffd00000000)
	libDSCoreFFI.so => not found
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
OUT
EOF

write_mock ldd-missing-webkit <<'EOF'
#!/bin/sh
cat <<'OUT'
	linux-vdso.so.1 (0x00007ffd00000000)
	libDSCoreFFI.so => /usr/lib/matchsticks-driver-station/libDSCoreFFI.so (0x00007f0000100000)
	libwebkit2gtk-4.1.so.0 => not found
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
OUT
EOF

echo "-- [2/5] build-tauri-linux.sh --help 与 --dry-run 计划 / JSON 输出 --"
help_out="${WORK}/help.txt"
if bash scripts/build-tauri-linux.sh --help > "${help_out}" 2>&1; then
    if grep -Fq -- "--dry-run" "${help_out}" \
        && grep -Fq -- "--profile" "${help_out}" \
        && grep -Fq -- "--skip-swift" "${help_out}" \
        && grep -Fq -- "--skip-web" "${help_out}" \
        && grep -Fq -- "--skip-cargo" "${help_out}" \
        && grep -Fq -- "--verify-only" "${help_out}" \
        && grep -Fq -- "--out-dir" "${help_out}" \
        && grep -Fq -- "--json" "${help_out}"; then
        ok "--help 完整列出全部 CLI 标志"
    else
        bad "--help 缺少必要 CLI 标志说明"
    fi
else
    bad "--help 非零退出"
fi

dry_out_dir="${WORK}/never-created-dry-run-dir"
dry_json="${WORK}/dry-run.json"
if run_build_isolated --dry-run --profile debug --skip-web --out-dir "${dry_out_dir}" --json > "${dry_json}"; then
    if [ ! -e "${dry_out_dir}" ] && node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const byId = Object.fromEntries(data.stages.map((s) => [s.id, s.status]));
        if (data.schemaVersion !== 1 || data.ok !== true || data.mode !== "dry-run") process.exit(1);
        if (data.profile !== "debug" || data.flags.dryRun !== true || data.flags.skipWeb !== true) process.exit(1);
        if (byId.swift !== "planned" || byId["stage-ffi"] !== "planned" || byId.web !== "skipped" || byId.cargo !== "planned" || byId.verify !== "planned") process.exit(1);
    ' "${dry_json}"; then
        ok "--dry-run --json 输出稳定计划且不创建输出目录"
    else
        bad "--dry-run --json 结构不符合预期或错误创建了输出目录"
    fi
else
    bad "--dry-run --json 非零退出"
fi

dry_default_json="${WORK}/dry-default.json"
if run_build_isolated --dry-run --json > "${dry_default_json}"; then
    if node -e '
        const fs = require("node:fs");
        const raw = fs.readFileSync(process.argv[1], "utf8");
        const data = JSON.parse(raw);
        if (data.paths.outDir !== "dist/tauri-linux-release") process.exit(1);
        if (/\/Users\/|\/home\//.test(raw)) process.exit(2);
    ' "${dry_default_json}"; then
        ok "默认 --dry-run --json 仅含相对路径，零本机开发者路径泄漏"
    else
        bad "默认 --dry-run --json 含非预期绝对路径或默认值不符"
    fi
else
    bad "默认 --dry-run --json 失败"
fi

dry_isolated_json="${WORK}/dry-isolated.json"
if (
    export MATCHSTICKS_DS_LINUX_SWIFT_BIN="/home/example/swift"
    export MDS_READELF_BIN="/home/example/readelf"
    export MDS_LDD_BIN="/home/example/ldd"
    run_build_isolated --dry-run --json
) > "${dry_isolated_json}"; then
    if node -e '
        const fs = require("node:fs");
        const raw = fs.readFileSync(process.argv[1], "utf8");
        const data = JSON.parse(raw);
        const byId = Object.fromEntries(data.stages.map((s) => [s.id, s.command]));
        if (data.ok !== true || data.mode !== "dry-run") process.exit(1);
        if (byId.swift !== "swift build -c release --product DSCoreFFI") process.exit(2);
        if (!byId.verify.includes("--readelf readelf --ldd ldd")) process.exit(3);
        if (/\/Users\/|\/home\//.test(raw)) process.exit(4);
    ' "${dry_isolated_json}"; then
        ok "外层含 /home/example/* 工具链变量时，隔离默认 --dry-run --json 不受污染"
    else
        bad "隔离默认 --dry-run --json 仍受外层工具链环境变量污染"
    fi
else
    bad "隔离默认 --dry-run --json 回归用例失败"
fi

dry_override_json="${WORK}/dry-override.json"
if MATCHSTICKS_DS_LINUX_SWIFT_BIN="/opt/custom-swift/bin/swift" \
    MDS_READELF_BIN="/opt/custom-binutils/bin/readelf" \
    MDS_LDD_BIN="/opt/custom-libc/bin/ldd" \
    bash scripts/build-tauri-linux.sh --dry-run --json > "${dry_override_json}"; then
    if node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const byId = Object.fromEntries(data.stages.map((s) => [s.id, s.command]));
        if (data.ok !== true || data.mode !== "dry-run") process.exit(1);
        if (byId.swift !== "/opt/custom-swift/bin/swift build -c release --product DSCoreFFI") process.exit(2);
        if (!byId.verify.includes("--readelf /opt/custom-binutils/bin/readelf --ldd /opt/custom-libc/bin/ldd")) process.exit(3);
    ' "${dry_override_json}"; then
        ok "显式向 build-tauri-linux.sh 传入 MATCHSTICKS_DS_LINUX_SWIFT_BIN/MDS_READELF_BIN/MDS_LDD_BIN 仍正常生效"
    else
        bad "显式工具链环境变量覆盖未在 build-tauri-linux.sh --dry-run --json 中生效"
    fi
else
    bad "显式工具链环境变量覆盖 --dry-run --json 失败"
fi

echo "-- [3/5] 暂存 + SHA-256 + mock readelf/ldd 正向闭环与 --verify-only --"
FFI_SRC="${WORK}/ffi-src"
BUNDLE_OUT="${WORK}/bundle-out"
mkdir -p "${FFI_SRC}" "${BUNDLE_OUT}/bin"
printf '%s' 'ELF-synthetic-libDSCoreFFI-release-bytes-v1' > "${FFI_SRC}/libDSCoreFFI.so"
printf '%s' 'ELF-synthetic-tauri-linux-binary-v1' > "${BUNDLE_OUT}/bin/matchsticks-driver-station"
chmod 0755 "${BUNDLE_OUT}/bin/matchsticks-driver-station"

stage_pass_json="${WORK}/stage-pass.json"
if LD_LIBRARY_PATH="/home/builder/should-be-stripped" bash scripts/build-tauri-linux.sh \
    --profile release \
    --skip-swift \
    --skip-web \
    --skip-cargo \
    --ffi-dir "${FFI_SRC}" \
    --out-dir "${BUNDLE_OUT}" \
    --readelf "${MOCK_BIN}/readelf-pass" \
    --ldd "${MOCK_BIN}/ldd-pass" \
    --json > "${stage_pass_json}"; then
    if node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const byId = Object.fromEntries(data.stages.map((s) => [s.id, s.status]));
        if (!data.ok || data.exitCode !== 0) process.exit(1);
        if (byId.swift !== "skipped" || byId["stage-ffi"] !== "passed" || byId.verify !== "passed") process.exit(1);
        if (!data.verification?.ok || !data.verification?.dynamic?.hasFfiNeeded || !data.verification?.ldd?.ffiResolved) process.exit(1);
    ' "${stage_pass_json}"; then
        ok "暂存 + SHA-256 + mock readelf/ldd 正向通过（且 ldd 自动剥离 LD_LIBRARY_PATH）"
    else
        bad "正向 JSON 报告字段不完整"
    fi
else
    bad "暂存 + mock 审计正向用例失败"
fi

verify_only_json="${WORK}/verify-only.json"
if bash scripts/build-tauri-linux.sh \
    --verify-only \
    --out-dir "${BUNDLE_OUT}" \
    --readelf "${MOCK_BIN}/readelf-pass" \
    --ldd "${MOCK_BIN}/ldd-pass" \
    --json > "${verify_only_json}"; then
    if node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const byId = Object.fromEntries(data.stages.map((s) => [s.id, s.status]));
        if (!data.ok || data.mode !== "verify-only") process.exit(1);
        if (byId["stage-ffi"] !== "skipped" || byId.verify !== "passed") process.exit(1);
    ' "${verify_only_json}"; then
        ok "--verify-only 正向复用已有暂存与清单通过"
    else
        bad "--verify-only 正向 JSON 不符预期"
    fi
else
    bad "--verify-only 正向用例失败"
fi

echo "-- [4/5] 反向对照：篡改哈希、缺失 FFI、缺失 \$ORIGIN rpath、开发者路径泄漏与缺失 .so --"
assert_verify_fails_with() {
    local label="$1" expected_rc="$2" expected_code="$3" readelf_mock="$4" ldd_mock="$5"
    local out_json="${WORK}/neg-${expected_rc}-${expected_code}.json"
    local rc=0
    bash scripts/build-tauri-linux.sh \
        --verify-only \
        --out-dir "${BUNDLE_OUT}" \
        --readelf "${MOCK_BIN}/${readelf_mock}" \
        --ldd "${MOCK_BIN}/${ldd_mock}" \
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

# 4a. 缺失 $ORIGIN rpath -> exit 13
assert_verify_fails_with "拒绝缺失 \$ORIGIN 的 RPATH/RUNPATH" 13 "RPATH_MISSING_ORIGIN" "readelf-no-origin" "ldd-pass"

# 4b. RUNPATH 泄漏 /home/ 与 /Users/ -> exit 14
assert_verify_fails_with "拒绝 RUNPATH 泄漏 /home/ 开发者路径" 14 "LEAKED_DEV_PATH" "readelf-leak-home" "ldd-pass"
assert_verify_fails_with "拒绝 RUNPATH 泄漏 /Users/ 开发者路径" 14 "LEAKED_DEV_PATH" "readelf-leak-users" "ldd-pass"

# 4c. ldd 解析到 bundle 外的 /home/ 开发者路径 -> exit 14
assert_verify_fails_with "拒绝 ldd 解析到 /home/ 开发者路径" 14 "LEAKED_DEV_PATH" "readelf-pass" "ldd-leak-home"

# 4d. DT_NEEDED / ldd 缺失 libDSCoreFFI.so -> exit 15
assert_verify_fails_with "拒绝 DT_NEEDED 缺失 libDSCoreFFI.so" 15 "FFI_NOT_NEEDED" "readelf-missing-ffi" "ldd-pass"
assert_verify_fails_with "拒绝 ldd 报告 libDSCoreFFI.so => not found" 15 "FFI_LDD_NOT_FOUND" "readelf-pass" "ldd-ffi-not-found"

# 4e. ldd 缺失其他 .so 依赖 -> exit 16
assert_verify_fails_with "拒绝 ldd 报告缺失 WebKitGTK .so 依赖" 16 "MISSING_SO_DEP" "readelf-pass" "ldd-missing-webkit"

# 4f. 篡改已暂存 libDSCoreFFI.so -> exit 11 (SHA256_MISMATCH)
STAGED_SO="${BUNDLE_OUT}/lib/matchsticks-driver-station/libDSCoreFFI.so"
printf '%s' 'ELF-synthetic-libDSCoreFFI-release-bytes-v2' > "${STAGED_SO}"
assert_verify_fails_with "拒绝 SHA-256 篡改的 libDSCoreFFI.so" 11 "SHA256_MISMATCH" "readelf-pass" "ldd-pass"

# 4g. 删除已暂存 libDSCoreFFI.so -> exit 10 (MISSING_FILE)
rm -f "${STAGED_SO}"
assert_verify_fails_with "拒绝缺失的已暂存 libDSCoreFFI.so" 10 "MISSING_FILE" "readelf-pass" "ldd-pass"

echo "-- [5/5] 非法参数拒绝（exit 2，含 JSON 错误格式）--"
assert_cli_rejected() {
    local label="$1"
    shift
    local out_file="${WORK}/cli-err.json"
    local rc=0
    bash scripts/build-tauri-linux.sh "$@" > "${out_file}" 2>&1 || rc=$?
    if [ "${rc}" -eq 2 ]; then
        ok "${label}（exit=2）"
    else
        bad "${label}：期望 exit=2，实际 exit=${rc}"
    fi
}

assert_cli_rejected "拒绝未知标志 --bogus-flag" --bogus-flag
assert_cli_rejected "拒绝非法 --profile staging" --profile staging --dry-run
assert_cli_rejected "拒绝缺值 --out-dir" --out-dir
assert_cli_rejected "拒绝缺值 --profile" --profile

bad_json_rc=0
bad_json_file="${WORK}/bad-flag.json"
bash scripts/build-tauri-linux.sh --bogus-flag --json > "${bad_json_file}" || bad_json_rc=$?
if [ "${bad_json_rc}" -eq 2 ] && node -e '
    const fs = require("node:fs");
    const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    if (data.ok !== false || data.exitCode !== 2 || data.errors?.[0]?.code !== "UNKNOWN_FLAG") process.exit(1);
' "${bad_json_file}"; then
    ok "非法参数配合 --json 输出结构化错误 JSON（exit=2）"
else
    bad "非法参数配合 --json 未输出预期错误 JSON（rc=${bad_json_rc}）"
fi

echo
echo "== test-tauri-linux-bundle.sh 汇总：${PASS} 通过，${FAIL} 失败 =="
if [ "${FAIL}" -ne 0 ]; then
    exit 1
fi
matchsticks_exit_guard_finish

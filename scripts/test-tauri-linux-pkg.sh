#!/bin/bash
# scripts/test-tauri-linux-pkg.sh — Linux Tauri `.deb` 打包与校验流水线离线回归测试
#
# 100% 离线、零 SSH、零网络、零 GUI 窗口、零固定端口，在 macOS 与 Linux 上均可快速通过，
# 自动被 scripts/validate-all.sh 发现并纳入验证。
#
# 覆盖：
#   1. app/scripts/verify-linux-deb.test.mjs 离线单元测试
#   2. scripts/package-tauri-linux.sh --help 与 --dry-run --json（零落盘、appimagetool 缺失不报错、#693 环境隔离）
#   3. --stage-only 装配标准 FHS 包根目录 + verify-linux-deb.mjs --root 正向闭环（含 --verify-only 与 mock dpkg-deb --deb 闭环）
#   4. 反向对照：缺失 .desktop（exit 24）、缺失 PNG 图标（exit 25）、缺失 DEBIAN/control 字段（exit 21）、
#      缺失 Depends 漂移（exit 22，含显式 tauri.linux.conf.json depends 漂移）、泄漏 /home/ 路径与邮箱（exit 14）、
#      委托 verify-linux-bundle.mjs 的 SHA-256 篡改（exit 11）与 RUNPATH 泄漏（exit 14）
#   5. 非法 CLI 参数拒绝（exit 2，含 JSON 结构化报错）
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
# 隔离外层环境（如 validate-all.sh 导出的 Linux 远端工具链路径），保持 #693 环境清洁
unset MATCHSTICKS_DS_LINUX_SWIFT_BIN MDS_LINUX_SWIFT_LIB_DIR MDS_READELF_BIN MDS_LDD_BIN MDS_DPKG_DEB_BIN MDS_APPIMAGETOOL_BIN
source scripts/exit-guard.sh

run_pkg_isolated() {
    env -u MATCHSTICKS_DS_LINUX_SWIFT_BIN \
        -u MDS_LINUX_SWIFT_LIB_DIR \
        -u MDS_READELF_BIN \
        -u MDS_LDD_BIN \
        -u MDS_DPKG_DEB_BIN \
        -u MDS_APPIMAGETOOL_BIN \
        bash scripts/package-tauri-linux.sh "$@"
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
    echo "test-tauri-linux-pkg.sh: 缺少 node（需要 Node.js >= 20）" >&2
    exit 2
fi

echo "== test-tauri-linux-pkg.sh [$(uname -s)] =="

echo "-- [1/5] verify-linux-deb.mjs 离线单元测试 --"
if node --test app/scripts/verify-linux-deb.test.mjs; then
    ok "verify-linux-deb.test.mjs 全部通过"
else
    bad "verify-linux-deb.test.mjs 失败"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mds-tauri-linux-pkg-test.XXXXXX")"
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
case "$(basename "$2")" in
    libDSCoreFFI.so)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libswiftCore.so]
 0x0000000000000001 (NEEDED)             Shared library: [libFoundation.so]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
OUT
        ;;
    libFoundation.so)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libswiftCore.so]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
OUT
        ;;
    libswiftCore.so)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libstdc++.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
OUT
        ;;
    *)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x0000000000000001 (NEEDED)             Shared library: [libwebkit2gtk-4.1.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
        ;;
esac
EOF

write_mock readelf-leak-home <<'EOF'
#!/bin/sh
case "$(basename "$2")" in
    *.so) exec "$(dirname "$0")/readelf-pass" "$@" ;;
    *)
        cat <<'OUT'
 0x0000000000000001 (NEEDED)             Shared library: [libDSCoreFFI.so]
 0x000000000000001d (RUNPATH)            Library runpath: [/home/builder/project/.build/release:$ORIGIN:$ORIGIN/../lib/matchsticks-driver-station]
OUT
        ;;
esac
EOF

write_mock ldd-pass <<'EOF'
#!/bin/sh
if [ -n "${LD_LIBRARY_PATH:-}" ]; then
    echo "LD_LIBRARY_PATH was not stripped" >&2
    exit 9
fi
target_dir="$(cd "$(dirname "$1")" && pwd)"
case "$(basename "$1")" in
    libDSCoreFFI.so)
        cat <<OUT
	linux-vdso.so.1 (0x00007ffd00000000)
	libswiftCore.so => ${target_dir}/libswiftCore.so (0x00007f0000110000)
	libFoundation.so => ${target_dir}/libFoundation.so (0x00007f0000120000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
        ;;
    libFoundation.so)
        cat <<OUT
	linux-vdso.so.1 (0x00007ffd00000000)
	libswiftCore.so => ${target_dir}/libswiftCore.so (0x00007f0000110000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
        ;;
    libswiftCore.so)
        cat <<'OUT'
	linux-vdso.so.1 (0x00007ffd00000000)
	libstdc++.so.6 => /lib/x86_64-linux-gnu/libstdc++.so.6 (0x00007f0000310000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
        ;;
    *)
        lib_dir="$(cd "${target_dir}/../lib/matchsticks-driver-station" && pwd)"
        cat <<OUT
	linux-vdso.so.1 (0x00007ffd00000000)
	libDSCoreFFI.so => ${lib_dir}/libDSCoreFFI.so (0x00007f0000100000)
	libswiftCore.so => ${lib_dir}/libswiftCore.so (0x00007f0000110000)
	libFoundation.so => ${lib_dir}/libFoundation.so (0x00007f0000120000)
	libwebkit2gtk-4.1.so.0 => /lib/x86_64-linux-gnu/libwebkit2gtk-4.1.so.0 (0x00007f0000200000)
	libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000300000)
	/lib64/ld-linux-x86-64.so.2 (0x00007f0000400000)
OUT
        ;;
esac
EOF

# Mock dpkg-deb：用 tar 打包/解包并在文件头写入标准 Debian ar 魔数，离线演练完整 --build / -x / -e 链路
write_mock dpkg-deb-mock <<'EOF'
#!/bin/sh
set -eu
if [ "${1:-}" = "--root-owner-group" ] && [ "${2:-}" = "--build" ]; then
    src="$3"
    out="$4"
    tmp_tar="${out}.tar"
    tar -cf "${tmp_tar}" -C "${src}" .
    printf '!<arch>\n' > "${out}"
    cat "${tmp_tar}" >> "${out}"
    rm -f "${tmp_tar}"
    exit 0
fi
if [ "${1:-}" = "-x" ]; then
    deb="$2"
    dest="$3"
    tmp_extract="${dest}.full.$$"
    mkdir -p "${tmp_extract}" "${dest}"
    tail -c +9 "${deb}" | tar -xf - -C "${tmp_extract}"
    cp -R "${tmp_extract}/usr" "${dest}/usr"
    rm -rf "${tmp_extract}"
    exit 0
fi
if [ "${1:-}" = "-e" ]; then
    deb="$2"
    dest="$3"
    tmp_extract="${dest}.ctrl.$$"
    mkdir -p "${tmp_extract}" "${dest}"
    tail -c +9 "${deb}" | tar -xf - -C "${tmp_extract}"
    cp -R "${tmp_extract}/DEBIAN/." "${dest}/"
    rm -rf "${tmp_extract}"
    exit 0
fi
echo "unexpected dpkg-deb-mock args: $*" >&2
exit 2
EOF

echo "-- [2/5] package-tauri-linux.sh --help 与 --dry-run --json（含 #693 环境隔离）--"
help_out="${WORK}/help.txt"
if bash scripts/package-tauri-linux.sh --help > "${help_out}" 2>&1; then
    if grep -Fq -- "--dry-run" "${help_out}" \
        && grep -Fq -- "--from-bundle" "${help_out}" \
        && grep -Fq -- "--build" "${help_out}" \
        && grep -Fq -- "--profile" "${help_out}" \
        && grep -Fq -- "--out-dir" "${help_out}" \
        && grep -Fq -- "--arch" "${help_out}" \
        && grep -Fq -- "--stage-only" "${help_out}" \
        && grep -Fq -- "--verify-only" "${help_out}" \
        && grep -Fq -- "--json" "${help_out}"; then
        ok "--help 完整列出全部 CLI 标志"
    else
        bad "--help 缺少必要 CLI 标志说明"
    fi
else
    bad "--help 非零退出"
fi

dry_out_dir="${WORK}/never-created-pkg-dir"
dry_json="${WORK}/dry-run.json"
if run_pkg_isolated --dry-run --build --profile debug --arch arm64 --out-dir "${dry_out_dir}" --appimagetool nonexistent-appimagetool-bin --json > "${dry_json}"; then
    if [ ! -e "${dry_out_dir}" ] && node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const byId = Object.fromEntries(data.stages.map((s) => [s.id, s.status]));
        if (data.schemaVersion !== 1 || data.ok !== true || data.mode !== "dry-run") process.exit(1);
        if (data.profile !== "debug" || data.arch !== "arm64" || data.flags.build !== true) process.exit(2);
        if (byId.build !== "planned" || byId["stage-fhs"] !== "planned" || byId["build-deb"] !== "planned" || byId.verify !== "planned") process.exit(3);
        if (data.tools?.appimagetool?.available !== false || data.tools?.appimagetool?.required !== false) process.exit(4);
        if (data.package?.name !== "matchsticks-driver-station" || data.package?.version !== "0.1.0") process.exit(5);
    ' "${dry_json}"; then
        ok "--dry-run --json 输出稳定计划、不落盘且 appimagetool 缺失不报错"
    else
        bad "--dry-run --json 结构异常或错误创建了输出目录"
    fi
else
    bad "--dry-run --json 非零退出"
fi

# #693 环境隔离回归：外层导出 /home/example/swift 时默认 --dry-run --json 零本机开发者路径泄漏
dry_env_json="${WORK}/dry-env-hygiene.json"
if (
    export MATCHSTICKS_DS_LINUX_SWIFT_BIN="/home/example/swift"
    export MDS_LINUX_SWIFT_LIB_DIR="/home/example/swift-lib"
    bash scripts/package-tauri-linux.sh --dry-run --build --json
) > "${dry_env_json}"; then
    if node -e '
        const fs = require("node:fs");
        const raw = fs.readFileSync(process.argv[1], "utf8");
        const data = JSON.parse(raw);
        if (!data.ok || data.paths.outDir !== "dist/tauri-linux-pkg-release") process.exit(1);
        if (/\/Users\/|\/home\//.test(raw)) process.exit(2);
    ' "${dry_env_json}"; then
        ok "外层导出 MATCHSTICKS_DS_LINUX_SWIFT_BIN=/home/example/swift 时 --dry-run --json 零开发者路径泄漏（#693）"
    else
        bad "默认 --dry-run --json 泄漏了外层环境变量路径"
    fi
else
    bad "#693 环境隔离 --dry-run --json 失败"
fi

echo "-- [3/5] 装配 PR #700 夹具 bundle -> --stage-only + verify-linux-deb.mjs --root 与 mock --deb 闭环 --"
FFI_SRC="${WORK}/ffi-src"
SWIFT_LIB_SRC="${WORK}/swift-lib-src"
BUNDLE_SRC="${WORK}/bundle-src"
PKG_OUT="${WORK}/pkg-out"
mkdir -p "${FFI_SRC}" "${SWIFT_LIB_SRC}" "${BUNDLE_SRC}/bin"
printf '%s' 'ELF-synthetic-libDSCoreFFI-release-v1' > "${FFI_SRC}/libDSCoreFFI.so"
printf '%s' 'ELF-synthetic-libswiftCore-v1' > "${SWIFT_LIB_SRC}/libswiftCore.so"
printf '%s' 'ELF-synthetic-libFoundation-v1' > "${SWIFT_LIB_SRC}/libFoundation.so"
printf '%s' 'ELF-synthetic-tauri-linux-binary-v1' > "${BUNDLE_SRC}/bin/matchsticks-driver-station"
chmod 0755 "${BUNDLE_SRC}/bin/matchsticks-driver-station"

if node app/scripts/stage-ffi-bundle.mjs \
    --platform linux \
    --ffi-dir "${FFI_SRC}" \
    --runtime-lib-dir "${SWIFT_LIB_SRC}" \
    --readelf "${MOCK_BIN}/readelf-pass" \
    --out-dir "${BUNDLE_SRC}/lib/matchsticks-driver-station" \
    --json > "${WORK}/stage-ffi.json"; then
    ok "合成 PR #700 可重定位输入 bundle（1 FFI + 2 传递 Swift 运行库）就绪"
else
    bad "合成输入 bundle 失败"
fi

stage_only_json="${WORK}/stage-only.json"
if LD_LIBRARY_PATH="/home/builder/should-be-stripped" run_pkg_isolated \
    --stage-only \
    --from-bundle "${BUNDLE_SRC}" \
    --out-dir "${PKG_OUT}" \
    --arch amd64 \
    --readelf "${MOCK_BIN}/readelf-pass" \
    --ldd "${MOCK_BIN}/ldd-pass" \
    --appimagetool nonexistent-appimagetool-bin \
    --no-desktop-file-validate \
    --json > "${stage_only_json}"; then
    if node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        const byId = Object.fromEntries(data.stages.map((s) => [s.id, s.status]));
        if (!data.ok || data.exitCode !== 0 || data.mode !== "stage-only") process.exit(1);
        if (byId["stage-fhs"] !== "passed" || byId["build-deb"] !== "skipped" || byId.verify !== "passed") process.exit(2);
        if (!data.verification?.ok || data.verification.mode !== "root") process.exit(3);
        if ((data.verification.icons || []).length !== 3 || !data.verification.icons.every((i) => i.ok)) process.exit(4);
        if ((data.verification.bundle?.libraries || []).length !== 3) process.exit(5);
        if (data.verification.control?.dependsOk !== true) process.exit(6);
    ' "${stage_only_json}"; then
        ok "--stage-only 装配 FHS 包根并通过 verify-linux-deb.mjs --root 全项审计（3 图标 + 3 共享库）"
    else
        bad "--stage-only JSON 报告字段不完整"
    fi
else
    bad "--stage-only 正向用例失败"
fi

# 独立调用 verify-linux-deb.mjs --root 与 package-tauri-linux.sh --verify-only --stage-only
STAGE_ROOT="${PKG_OUT}/pkg-root"
if node app/scripts/verify-linux-deb.mjs \
    --root "${STAGE_ROOT}" \
    --arch amd64 \
    --readelf "${MOCK_BIN}/readelf-pass" \
    --ldd "${MOCK_BIN}/ldd-pass" \
    --no-desktop-file-validate \
    --json > "${WORK}/direct-root-verify.json"; then
    ok "直接运行 verify-linux-deb.mjs --root 校验已装配 FHS 包根通过"
else
    bad "直接运行 verify-linux-deb.mjs --root 失败"
fi

# Mock dpkg-deb 完整 .deb 打包 + --deb 解包校验 + --verify-only 复用校验
DEB_OUT="${WORK}/deb-out"
mock_deb_json="${WORK}/mock-deb-build.json"
if run_pkg_isolated \
    --from-bundle "${BUNDLE_SRC}" \
    --out-dir "${DEB_OUT}" \
    --arch amd64 \
    --dpkg-deb "${MOCK_BIN}/dpkg-deb-mock" \
    --readelf "${MOCK_BIN}/readelf-pass" \
    --ldd "${MOCK_BIN}/ldd-pass" \
    --appimagetool nonexistent-appimagetool-bin \
    --no-desktop-file-validate \
    --json > "${mock_deb_json}"; then
    BUILT_DEB="${DEB_OUT}/matchsticks-driver-station_0.1.0_amd64.deb"
    if [ -f "${BUILT_DEB}" ] && [ -f "${DEB_OUT}/SHA256SUMS.deb" ] && node -e '
        const fs = require("node:fs");
        const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        if (!data.ok || data.mode !== "package-deb") process.exit(1);
        if (data.verification?.mode !== "deb" || !data.verification?.ok) process.exit(2);
        if (!/^[0-9a-f]{64}$/.test(data.package?.debSha256 || "")) process.exit(3);
        const sums = fs.readFileSync(process.argv[2], "utf8");
        if (!sums.includes(`${data.package.debSha256}  matchsticks-driver-station_0.1.0_amd64.deb`)) process.exit(4);
    ' "${mock_deb_json}" "${DEB_OUT}/SHA256SUMS.deb"; then
        ok "mock dpkg-deb 完整打包 .deb + SHA256SUMS.deb + --deb 临时解包复审通过"
    else
        bad "mock dpkg-deb 产物或 SHA256SUMS.deb 不符合预期"
    fi
else
    bad "mock dpkg-deb 完整打包正向用例失败"
fi

if run_pkg_isolated \
    --verify-only \
    --deb "${DEB_OUT}/matchsticks-driver-station_0.1.0_amd64.deb" \
    --dpkg-deb "${MOCK_BIN}/dpkg-deb-mock" \
    --readelf "${MOCK_BIN}/readelf-pass" \
    --ldd "${MOCK_BIN}/ldd-pass" \
    --no-desktop-file-validate \
    --json > "${WORK}/verify-only-deb.json"; then
    ok "package-tauri-linux.sh --verify-only --deb 独立复验通过"
else
    bad "package-tauri-linux.sh --verify-only --deb 失败"
fi

echo "-- [4/5] 反向对照：缺失 .desktop / 图标 / control 字段、Depends 漂移、/home/ 泄漏与委托 ELF 失败 --"
assert_root_fails_with() {
    local label="$1" mutated_root="$2" expected_rc="$3" expected_code="$4" readelf_mock="$5" extra_flag="${6:-}"
    local out_json="${WORK}/neg-${expected_rc}-${expected_code}.json"
    local rc=0
    local extra_args=()
    if [ -n "${extra_flag}" ]; then
        extra_args+=(--linux-config "${extra_flag}")
    fi
    node app/scripts/verify-linux-deb.mjs \
        --root "${mutated_root}" \
        --readelf "${MOCK_BIN}/${readelf_mock}" \
        --ldd "${MOCK_BIN}/ldd-pass" \
        --no-desktop-file-validate \
        ${extra_args[@]+"${extra_args[@]}"} \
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

make_copy() {
    local name="$1"
    local dst="${WORK}/mut-${name}"
    rm -rf "${dst}"
    cp -R "${STAGE_ROOT}" "${dst}"
    printf '%s\n' "${dst}"
}

# 4a. 缺失 .desktop -> exit 24
m_desktop="$(make_copy missing-desktop)"
rm -f "${m_desktop}/usr/share/applications/matchsticks-driver-station.desktop"
assert_root_fails_with "拒绝缺失 .desktop 桌面项" "${m_desktop}" 24 "DESKTOP_MISSING" "readelf-pass"

# 4b. 缺失 128x128 PNG 图标 -> exit 25
m_icon="$(make_copy missing-icon)"
rm -f "${m_icon}/usr/share/icons/hicolor/128x128/apps/matchsticks-driver-station.png"
assert_root_fails_with "拒绝缺失 128x128 PNG 图标" "${m_icon}" 25 "ICON_MISSING" "readelf-pass"

# 4c. 缺失 DEBIAN/control 必填字段 Section -> exit 21
m_ctrl="$(make_copy missing-section)"
grep -v '^Section:' "${STAGE_ROOT}/DEBIAN/control" > "${m_ctrl}/DEBIAN/control"
assert_root_fails_with "拒绝缺失 Section 字段的 DEBIAN/control" "${m_ctrl}" 21 "CONTROL_MISSING_FIELD" "readelf-pass"

# 4d. 缺失 Depends 中的 libwebkit2gtk-4.1-0（基线漂移）-> exit 22
m_dep="$(make_copy missing-depends)"
sed 's/libwebkit2gtk-4\.1-0, //' "${STAGE_ROOT}/DEBIAN/control" > "${m_dep}/DEBIAN/control"
assert_root_fails_with "拒绝缺失 libwebkit2gtk-4.1-0 的 Depends 漂移" "${m_dep}" 22 "CONTROL_DEPENDS_DRIFT" "readelf-pass"

# 4e. 显式 tauri.linux.conf.json 新增 depends 而 control 未同步 -> exit 22
m_cfg_repo="${WORK}/custom-cfg-repo"
mkdir -p "${m_cfg_repo}/app/src-tauri"
node -e '
    const fs = require("node:fs");
    const cfg = JSON.parse(fs.readFileSync("app/src-tauri/tauri.linux.conf.json", "utf8"));
    cfg.bundle.linux.deb.depends = ["libwebkit2gtk-4.1-0", "libgtk-3-0 | libgtk-3-0t64", "libayatana-appindicator3-1 | libappindicator3-1", "libudev1", "libxdo3"];
    fs.writeFileSync(process.argv[1], JSON.stringify(cfg, null, 2) + "\n", "utf8");
' "${m_cfg_repo}/app/src-tauri/tauri.linux.conf.json"
assert_root_fails_with "拒绝与 tauri.linux.conf.json 显式 depends 漂移的 control" "${STAGE_ROOT}" 22 "CONTROL_DEPENDS_DRIFT" "readelf-pass" "${m_cfg_repo}/app/src-tauri/tauri.linux.conf.json"

# 4f. DEBIAN/control 泄漏 /home/ 路径 -> exit 14
m_leak="$(make_copy leaked-home)"
printf ' Built in /home/builder/workspace\n' >> "${m_leak}/DEBIAN/control"
assert_root_fails_with "拒绝 DEBIAN/control 泄漏 /home/ 开发者路径" "${m_leak}" 14 "LEAKED_DEV_PATH" "readelf-pass"

# 4g. 委托 verify-linux-bundle.mjs：SHA-256 篡改 -> exit 11；ELF RUNPATH 泄漏 /home/ -> exit 14
m_sha="$(make_copy sha-tamper)"
printf '%s' 'ELF-synthetic-libDSCoreFFI-release-v2' > "${m_sha}/usr/lib/matchsticks-driver-station/libDSCoreFFI.so"
assert_root_fails_with "委托 verify-linux-bundle.mjs 拒绝 SHA-256 篡改的 libDSCoreFFI.so" "${m_sha}" 11 "SHA256_MISMATCH" "readelf-pass"
assert_root_fails_with "委托 verify-linux-bundle.mjs 拒绝 ELF RUNPATH 泄漏 /home/" "${STAGE_ROOT}" 14 "LEAKED_DEV_PATH" "readelf-leak-home"

echo "-- [5/5] 非法参数拒绝（exit 2，含 JSON 错误格式）--"
assert_cli_rejected() {
    local label="$1"
    shift
    local out_file="${WORK}/cli-err.txt"
    local rc=0
    bash scripts/package-tauri-linux.sh "$@" > "${out_file}" 2>&1 || rc=$?
    if [ "${rc}" -eq 2 ]; then
        ok "${label}（exit=2）"
    else
        bad "${label}：期望 exit=2，实际 exit=${rc}"
    fi
}

assert_cli_rejected "拒绝未知标志 --bogus-flag" --bogus-flag
assert_cli_rejected "拒绝非法 --arch i386" --arch i386 --dry-run
assert_cli_rejected "拒绝冲突参数 --build --verify-only" --build --verify-only --dry-run
assert_cli_rejected "拒绝缺值 --from-bundle" --from-bundle

bad_json_rc=0
bad_json_file="${WORK}/bad-flag.json"
bash scripts/package-tauri-linux.sh --arch mips --json > "${bad_json_file}" || bad_json_rc=$?
if [ "${bad_json_rc}" -eq 2 ] && node -e '
    const fs = require("node:fs");
    const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    if (data.ok !== false || data.exitCode !== 2 || data.errors?.[0]?.code !== "INVALID_ARCH") process.exit(1);
' "${bad_json_file}"; then
    ok "非法参数配合 --json 输出结构化错误 JSON（exit=2）"
else
    bad "非法参数配合 --json 未输出预期错误 JSON（rc=${bad_json_rc}）"
fi

echo
echo "== test-tauri-linux-pkg.sh 汇总：${PASS} 通过，${FAIL} 失败 =="
if [ "${FAIL}" -ne 0 ]; then
    exit 1
fi
matchsticks_exit_guard_finish

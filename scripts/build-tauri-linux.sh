#!/bin/bash
# scripts/build-tauri-linux.sh — 确定性 Linux Tauri 桌面装配与链接验证流水线
#
# 顺序编排并校验 Linux Tauri 装配的五个阶段：
#   1. swift      : 以相对 $ORIGIN rpath 构建 DSCoreFFI 共享库（libDSCoreFFI.so，禁止嵌入工具链绝对路径）
#   2. stage-ffi  : 调用 node app/scripts/stage-ffi-bundle.mjs --platform linux 暂存 libDSCoreFFI.so 与
#                   非系统 Swift 运行库 .so（排除 glibc/libstdc++/libgcc_s 等系统基座库）并校验 SHA-256 清单
#   3. web        : 构建 app/web Vite 生产前端产物
#   4. cargo      : 构建 app/src-tauri 可执行文件（tauri/custom-protocol）并装配至 <out-dir>/bin/
#   5. verify     : 调用 node app/scripts/verify-linux-bundle.mjs 审计 SHA-256、readelf -d 相对 $ORIGIN rpath
#                   与 ldd 解析（同时覆盖 Tauri 二进制、libDSCoreFFI.so 及全部打包 Swift 运行库 .so），
#                   拒绝绝对开发者路径泄漏、非 $ORIGIN 解析与缺失 .so 依赖
#
# 用法：
#   bash scripts/build-tauri-linux.sh [选项]
#
# 选项：
#   --dry-run                仅输出确定性执行计划（不执行构建、不写输出目录；macOS / Linux 均可离线运行）
#   --profile <debug|release> 构建档位（默认：release）
#   --skip-swift             跳过 Swift DSCoreFFI 编译（需已有 --ffi-dir 或 .build/<profile>/libDSCoreFFI.so）
#   --skip-web               跳过 app/web Vite 前端构建
#   --skip-cargo             跳过 app/src-tauri Cargo 编译
#   --verify-only            跳过全部编译与复制阶段，仅校验已有暂存目录与目标二进制
#   --out-dir <dir>          输出装配根目录（默认：dist/tauri-linux-<profile>）
#   --ffi-dir <dir>          覆盖 libDSCoreFFI.so 源目录（默认：.build/<profile>）
#   --swift-lib-dir <dir>    覆盖 Linux Swift 运行库目录（--runtime-lib-dir 别名，或环境变量 MDS_LINUX_SWIFT_LIB_DIR）
#   --no-bundle-swift-runtime 跳过收集非系统 Swift 运行库 .so（仅用于离线单文件夹具调试）
#   --binary <path>          覆盖待审计二进制路径（默认：<out-dir>/bin/matchsticks-driver-station）
#   --readelf <bin>          覆盖 readelf 可执行文件（或环境变量 MDS_READELF_BIN）
#   --ldd <bin>              覆盖 ldd 可执行文件（或环境变量 MDS_LDD_BIN）
#   --swift-bin <bin>        覆盖 swift 可执行文件（或环境变量 MATCHSTICKS_DS_LINUX_SWIFT_BIN）
#   --allow-ld-library-path  调用 ldd 时不剥离 LD_LIBRARY_PATH（默认剥离以防掩盖缺失 rpath）
#   --json                   以机器可读 JSON 输出结果（stdout 仅输出单个 JSON 对象）
#   -h, --help               显示本帮助
#
# 退出码：
#   0      全部所选阶段与校验通过（或 --dry-run / --help）
#   1      构建阶段（swift / stage-ffi / web / cargo）或环境前置失败
#   2      命令行参数错误
#   10-17  verify-linux-bundle.mjs 透传的精确校验失败码（10=FFI缺失/无效 11=SHA-256不匹配
#          12=目标二进制无效 13=$ORIGIN rpath 缺失/非法 14=开发者路径泄漏
#          15=缺失 libDSCoreFFI.so 链接 16=缺失其他 .so 依赖 17=readelf/ldd 工具失败）
set -euo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT="${PWD}"
source scripts/exit-guard.sh
if [ -f scripts/build-tuning.sh ]; then
    source scripts/build-tuning.sh
fi

WORK_TMP=""
cleanup() {
    if [ -n "${WORK_TMP}" ] && [ -d "${WORK_TMP}" ]; then
        rm -rf -- "${WORK_TMP}"
    fi
}
matchsticks_exit_guard_install cleanup

DRY_RUN=0
PROFILE="release"
SKIP_SWIFT=0
SKIP_WEB=0
SKIP_CARGO=0
VERIFY_ONLY=0
JSON_MODE=0
ALLOW_LD_LIBRARY_PATH=0
BUNDLE_SWIFT_RUNTIME=1
OUT_DIR=""
FFI_DIR=""
SWIFT_LIB_DIR="${MDS_LINUX_SWIFT_LIB_DIR:-}"
BINARY_OVERRIDE=""
READELF_BIN="${MDS_READELF_BIN:-readelf}"
LDD_BIN="${MDS_LDD_BIN:-ldd}"
SWIFT_BIN="${MATCHSTICKS_DS_LINUX_SWIFT_BIN:-swift}"
HOST_OS="$(uname -s)"

print_help() {
    sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!s/^# \{0,1\}//p;}' "$0"
}

emit_cli_error() {
    local code="$1" msg="$2"
    if [ "${JSON_MODE}" -eq 1 ]; then
        MDS_ERR_CODE="${code}" MDS_ERR_MSG="${msg}" node -e '
            const payload = {
                schemaVersion: 1,
                ok: false,
                mode: "cli",
                exitCode: 2,
                errors: [{ code: process.env.MDS_ERR_CODE, message: process.env.MDS_ERR_MSG }],
            };
            process.stdout.write(JSON.stringify(payload, null, 2) + "\n");
        '
    else
        echo "build-tauri-linux.sh: ${msg}" >&2
    fi
    exit 2
}

# 预扫描 --json，保证参数解析报错时也能输出合法 JSON
for raw_arg in "$@"; do
    if [ "${raw_arg}" = "--json" ]; then
        JSON_MODE=1
        break
    fi
done

require_flag_value() {
    local flag="$1" val="$2"
    if [ -z "${val}" ]; then
        emit_cli_error "EMPTY_FLAG_VALUE" "参数 ${flag} 不能为空"
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            print_help
            matchsticks_exit_guard_exit 0
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --skip-swift)
            SKIP_SWIFT=1
            shift
            ;;
        --skip-web)
            SKIP_WEB=1
            shift
            ;;
        --skip-cargo)
            SKIP_CARGO=1
            shift
            ;;
        --verify-only)
            VERIFY_ONLY=1
            shift
            ;;
        --json)
            JSON_MODE=1
            shift
            ;;
        --allow-ld-library-path)
            ALLOW_LD_LIBRARY_PATH=1
            shift
            ;;
        --no-bundle-swift-runtime)
            BUNDLE_SWIFT_RUNTIME=0
            shift
            ;;
        --swift-lib-dir|--runtime-lib-dir)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 $1 需要目录路径"
            require_flag_value "$1" "$2"
            SWIFT_LIB_DIR="$2"
            shift 2
            ;;
        --swift-lib-dir=*)
            SWIFT_LIB_DIR="${1#--swift-lib-dir=}"
            require_flag_value "--swift-lib-dir" "${SWIFT_LIB_DIR}"
            shift
            ;;
        --runtime-lib-dir=*)
            SWIFT_LIB_DIR="${1#--runtime-lib-dir=}"
            require_flag_value "--runtime-lib-dir" "${SWIFT_LIB_DIR}"
            shift
            ;;
        --profile)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --profile 需要指定 debug 或 release"
            require_flag_value "--profile" "$2"
            PROFILE="$2"
            shift 2
            ;;
        --profile=*)
            PROFILE="${1#--profile=}"
            require_flag_value "--profile" "${PROFILE}"
            shift
            ;;
        --out-dir)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --out-dir 需要目录路径"
            require_flag_value "--out-dir" "$2"
            OUT_DIR="$2"
            shift 2
            ;;
        --out-dir=*)
            OUT_DIR="${1#--out-dir=}"
            require_flag_value "--out-dir" "${OUT_DIR}"
            shift
            ;;
        --ffi-dir)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --ffi-dir 需要目录路径"
            require_flag_value "--ffi-dir" "$2"
            FFI_DIR="$2"
            shift 2
            ;;
        --ffi-dir=*)
            FFI_DIR="${1#--ffi-dir=}"
            require_flag_value "--ffi-dir" "${FFI_DIR}"
            shift
            ;;
        --binary)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --binary 需要文件路径"
            require_flag_value "--binary" "$2"
            BINARY_OVERRIDE="$2"
            shift 2
            ;;
        --binary=*)
            BINARY_OVERRIDE="${1#--binary=}"
            require_flag_value "--binary" "${BINARY_OVERRIDE}"
            shift
            ;;
        --readelf)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --readelf 需要可执行路径"
            require_flag_value "--readelf" "$2"
            READELF_BIN="$2"
            shift 2
            ;;
        --readelf=*)
            READELF_BIN="${1#--readelf=}"
            require_flag_value "--readelf" "${READELF_BIN}"
            shift
            ;;
        --ldd)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --ldd 需要可执行路径"
            require_flag_value "--ldd" "$2"
            LDD_BIN="$2"
            shift 2
            ;;
        --ldd=*)
            LDD_BIN="${1#--ldd=}"
            require_flag_value "--ldd" "${LDD_BIN}"
            shift
            ;;
        --swift-bin)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --swift-bin 需要可执行路径"
            require_flag_value "--swift-bin" "$2"
            SWIFT_BIN="$2"
            shift 2
            ;;
        --swift-bin=*)
            SWIFT_BIN="${1#--swift-bin=}"
            require_flag_value "--swift-bin" "${SWIFT_BIN}"
            shift
            ;;
        *)
            emit_cli_error "UNKNOWN_FLAG" "未知参数：$1（见 --help）"
            ;;
    esac
done

case "${PROFILE}" in
    debug|release) ;;
    *) emit_cli_error "INVALID_PROFILE" "不支持的 --profile 值：${PROFILE}（仅支持 debug 或 release）" ;;
esac

if [ -z "${OUT_DIR}" ]; then
    OUT_DIR="dist/tauri-linux-${PROFILE}"
fi
if [ -z "${FFI_DIR}" ]; then
    FFI_DIR=".build/${PROFILE}"
fi

OUT_DIR="${OUT_DIR%/}"
FFI_DIR="${FFI_DIR%/}"
FFI_STAGE_DIR="${OUT_DIR}/lib/matchsticks-driver-station"
MANIFEST_PATH="${FFI_STAGE_DIR}/ffi-bundle-manifest.linux.json"
BIN_DIR="${OUT_DIR}/bin"
if [ -n "${BINARY_OVERRIDE}" ]; then
    TARGET_BINARY="${BINARY_OVERRIDE}"
else
    TARGET_BINARY="${BIN_DIR}/matchsticks-driver-station"
fi

if [ "${VERIFY_ONLY}" -eq 1 ]; then
    RUN_SWIFT=0
    RUN_STAGE=0
    RUN_WEB=0
    RUN_CARGO=0
    MODE="verify-only"
else
    RUN_SWIFT=$((1 - SKIP_SWIFT))
    RUN_STAGE=1
    RUN_WEB=$((1 - SKIP_WEB))
    RUN_CARGO=$((1 - SKIP_CARGO))
    MODE="build"
fi
if [ "${DRY_RUN}" -eq 1 ]; then
    MODE="dry-run"
fi

SWIFT_CMD_TEXT="${SWIFT_BIN} build -c ${PROFILE} --product DSCoreFFI --disable-local-rpath -Xswiftc -no-stdlib-rpath -Xswiftc -no-toolchain-stdlib-rpath -Xlinker -rpath -Xlinker '\$ORIGIN'"
if [ "${BUNDLE_SWIFT_RUNTIME}" -eq 1 ] && [ -n "${SWIFT_LIB_DIR}" ]; then
    STAGE_CMD_TEXT="node app/scripts/stage-ffi-bundle.mjs --platform linux --ffi-dir ${FFI_DIR} --runtime-lib-dir ${SWIFT_LIB_DIR} --readelf ${READELF_BIN} --out-dir ${FFI_STAGE_DIR} && node app/scripts/stage-ffi-bundle.mjs --check --platform linux --out-dir ${FFI_STAGE_DIR}"
else
    STAGE_CMD_TEXT="node app/scripts/stage-ffi-bundle.mjs --platform linux --ffi-dir ${FFI_DIR} --readelf ${READELF_BIN} --out-dir ${FFI_STAGE_DIR} && node app/scripts/stage-ffi-bundle.mjs --check --platform linux --out-dir ${FFI_STAGE_DIR}"
fi
WEB_CMD_TEXT="npm --prefix app run build"
if [ "${PROFILE}" = "release" ]; then
    CARGO_CMD_TEXT="cargo build --manifest-path app/src-tauri/Cargo.toml --release --features tauri/custom-protocol"
else
    CARGO_CMD_TEXT="cargo build --manifest-path app/src-tauri/Cargo.toml --features tauri/custom-protocol"
fi
VERIFY_CMD_TEXT="node app/scripts/verify-linux-bundle.mjs --binary ${TARGET_BINARY} --ffi-out-dir ${FFI_STAGE_DIR} --bundle-root ${OUT_DIR} --readelf ${READELF_BIN} --ldd ${LDD_BIN}"

STAGE_SWIFT_STATUS="skipped"
STAGE_STAGE_STATUS="skipped"
STAGE_WEB_STATUS="skipped"
STAGE_CARGO_STATUS="skipped"
STAGE_VERIFY_STATUS="planned"
if [ "${RUN_SWIFT}" -eq 1 ]; then STAGE_SWIFT_STATUS="planned"; fi
if [ "${RUN_STAGE}" -eq 1 ]; then STAGE_STAGE_STATUS="planned"; fi
if [ "${RUN_WEB}" -eq 1 ]; then STAGE_WEB_STATUS="planned"; fi
if [ "${RUN_CARGO}" -eq 1 ]; then STAGE_CARGO_STATUS="planned"; fi

VERIFY_JSON_FILE=""
STAGE_JSON_FILE=""
PIPELINE_ERR_CODE=""
PIPELINE_ERR_MSG=""

emit_report_json() {
    local ok_flag="$1" exit_code="$2"
    MDS_OK="${ok_flag}" \
    MDS_EXIT_CODE="${exit_code}" \
    MDS_MODE="${MODE}" \
    MDS_PROFILE="${PROFILE}" \
    MDS_HOST_OS="${HOST_OS}" \
    MDS_DRY_RUN="${DRY_RUN}" \
    MDS_VERIFY_ONLY="${VERIFY_ONLY}" \
    MDS_SKIP_SWIFT="${SKIP_SWIFT}" \
    MDS_SKIP_WEB="${SKIP_WEB}" \
    MDS_SKIP_CARGO="${SKIP_CARGO}" \
    MDS_BUNDLE_SWIFT_RUNTIME="${BUNDLE_SWIFT_RUNTIME}" \
    MDS_OUT_DIR="${OUT_DIR}" \
    MDS_FFI_DIR="${FFI_DIR}" \
    MDS_FFI_STAGE_DIR="${FFI_STAGE_DIR}" \
    MDS_MANIFEST_PATH="${MANIFEST_PATH}" \
    MDS_BINARY_PATH="${TARGET_BINARY}" \
    MDS_SWIFT_STATUS="${STAGE_SWIFT_STATUS}" \
    MDS_SWIFT_CMD="${SWIFT_CMD_TEXT}" \
    MDS_STAGE_STATUS="${STAGE_STAGE_STATUS}" \
    MDS_STAGE_CMD="${STAGE_CMD_TEXT}" \
    MDS_WEB_STATUS="${STAGE_WEB_STATUS}" \
    MDS_WEB_CMD="${WEB_CMD_TEXT}" \
    MDS_CARGO_STATUS="${STAGE_CARGO_STATUS}" \
    MDS_CARGO_CMD="${CARGO_CMD_TEXT}" \
    MDS_VERIFY_STATUS="${STAGE_VERIFY_STATUS}" \
    MDS_VERIFY_CMD="${VERIFY_CMD_TEXT}" \
    MDS_STAGE_JSON_FILE="${STAGE_JSON_FILE}" \
    MDS_VERIFY_JSON_FILE="${VERIFY_JSON_FILE}" \
    MDS_ERR_CODE="${PIPELINE_ERR_CODE}" \
    MDS_ERR_MSG="${PIPELINE_ERR_MSG}" \
    node -e '
        const fs = require("node:fs");
        const readJsonIfPresent = (p) => {
            if (!p) return null;
            try { return JSON.parse(fs.readFileSync(p, "utf8")); } catch { return null; }
        };
        const verification = readJsonIfPresent(process.env.MDS_VERIFY_JSON_FILE);
        const staging = readJsonIfPresent(process.env.MDS_STAGE_JSON_FILE);
        const errors = [];
        if (process.env.MDS_ERR_CODE) {
            errors.push({ code: process.env.MDS_ERR_CODE, message: process.env.MDS_ERR_MSG });
        }
        if (verification && Array.isArray(verification.errors)) {
            for (const e of verification.errors) errors.push(e);
        } else if (staging && !staging.ok && Array.isArray(staging.errors)) {
            for (const e of staging.errors) errors.push(e);
        }
        const payload = {
            schemaVersion: 1,
            ok: process.env.MDS_OK === "1",
            exitCode: Number(process.env.MDS_EXIT_CODE),
            mode: process.env.MDS_MODE,
            profile: process.env.MDS_PROFILE,
            hostOs: process.env.MDS_HOST_OS,
            flags: {
                dryRun: process.env.MDS_DRY_RUN === "1",
                verifyOnly: process.env.MDS_VERIFY_ONLY === "1",
                skipSwift: process.env.MDS_SKIP_SWIFT === "1",
                skipWeb: process.env.MDS_SKIP_WEB === "1",
                skipCargo: process.env.MDS_SKIP_CARGO === "1",
                bundleSwiftRuntime: process.env.MDS_BUNDLE_SWIFT_RUNTIME === "1",
            },
            paths: {
                outDir: process.env.MDS_OUT_DIR,
                ffiSourceDir: process.env.MDS_FFI_DIR,
                ffiStageDir: process.env.MDS_FFI_STAGE_DIR,
                manifestPath: process.env.MDS_MANIFEST_PATH,
                binaryPath: process.env.MDS_BINARY_PATH,
            },
            stages: [
                { id: "swift", status: process.env.MDS_SWIFT_STATUS, command: process.env.MDS_SWIFT_CMD },
                { id: "stage-ffi", status: process.env.MDS_STAGE_STATUS, command: process.env.MDS_STAGE_CMD },
                { id: "web", status: process.env.MDS_WEB_STATUS, command: process.env.MDS_WEB_CMD },
                { id: "cargo", status: process.env.MDS_CARGO_STATUS, command: process.env.MDS_CARGO_CMD },
                { id: "verify", status: process.env.MDS_VERIFY_STATUS, command: process.env.MDS_VERIFY_CMD },
            ],
            staging,
            verification,
            errors,
        };
        process.stdout.write(JSON.stringify(payload, null, 2) + "\n");
    '
}

log_info() {
    if [ "${JSON_MODE}" -eq 0 ]; then
        printf '%s\n' "$*"
    fi
}

fail_pipeline() {
    local code="$1" exit_code="$2" msg="$3"
    PIPELINE_ERR_CODE="${code}"
    PIPELINE_ERR_MSG="${msg}"
    if [ "${JSON_MODE}" -eq 1 ]; then
        emit_report_json 0 "${exit_code}"
    else
        echo "build-tauri-linux.sh: [${code}] ${msg}" >&2
    fi
    exit "${exit_code}"
}

if ! command -v node >/dev/null 2>&1; then
    echo "build-tauri-linux.sh: 缺少 node（需要 Node.js >= 20）" >&2
    exit 1
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    if [ "${JSON_MODE}" -eq 1 ]; then
        emit_report_json 1 0
    else
        echo "== build-tauri-linux.sh [dry-run] profile=${PROFILE} host=${HOST_OS} =="
        echo "  out-dir      : ${OUT_DIR}"
        echo "  ffi-source   : ${FFI_DIR}"
        echo "  ffi-stage    : ${FFI_STAGE_DIR}"
        echo "  manifest     : ${MANIFEST_PATH}"
        echo "  binary       : ${TARGET_BINARY}"
        echo "  stages:"
        echo "    [1] swift     (${STAGE_SWIFT_STATUS}) : ${SWIFT_CMD_TEXT}"
        echo "    [2] stage-ffi (${STAGE_STAGE_STATUS}) : ${STAGE_CMD_TEXT}"
        echo "    [3] web       (${STAGE_WEB_STATUS}) : ${WEB_CMD_TEXT}"
        echo "    [4] cargo     (${STAGE_CARGO_STATUS}) : ${CARGO_CMD_TEXT}"
        echo "    [5] verify    (${STAGE_VERIFY_STATUS}) : ${VERIFY_CMD_TEXT}"
    fi
    matchsticks_exit_guard_exit 0
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/mds-build-tauri-linux.XXXXXX")"
STAGE_JSON_FILE="${WORK_TMP}/stage-ffi.json"
VERIFY_JSON_FILE="${WORK_TMP}/verify-linux.json"

run_stage_cmd() {
    if [ "${JSON_MODE}" -eq 1 ]; then
        "$@" >&2
    else
        "$@"
    fi
}

resolve_swift_runtime_lib_dir() {
    local candidate="" target_info="" resolved_bin=""
    if [ -n "${SWIFT_LIB_DIR}" ]; then
        printf '%s\n' "${SWIFT_LIB_DIR%/}"
        return 0
    fi
    if command -v "${SWIFT_BIN}" >/dev/null 2>&1; then
        target_info="$("${SWIFT_BIN}" -print-target-info 2>/dev/null || true)"
        if [ -n "${target_info}" ]; then
            candidate="$(MDS_TARGET_INFO="${target_info}" node -e '
                const fs = require("node:fs");
                const path = require("node:path");
                try {
                    const info = JSON.parse(process.env.MDS_TARGET_INFO || "{}");
                    const dirs = info?.paths?.runtimeLibraryPaths;
                    if (Array.isArray(dirs)) {
                        for (const d of dirs) {
                            if (typeof d === "string" && fs.existsSync(path.join(d, "libswiftCore.so"))) {
                                process.stdout.write(d);
                                break;
                            }
                        }
                    }
                } catch {}
            ' 2>/dev/null || true)"
            if [ -n "${candidate}" ] && [ -d "${candidate}" ]; then
                printf '%s\n' "${candidate%/}"
                return 0
            fi
        fi
        resolved_bin="$(command -v "${SWIFT_BIN}")"
        resolved_bin="$(node -e '
            const fs = require("node:fs");
            try { process.stdout.write(fs.realpathSync(process.argv[1])); }
            catch { process.stdout.write(process.argv[1]); }
        ' "${resolved_bin}" 2>/dev/null || printf '%s' "${resolved_bin}")"
        candidate="$(dirname "${resolved_bin}")/../lib/swift/linux"
        if [ -d "${candidate}" ] && [ -f "${candidate}/libswiftCore.so" ]; then
            (cd "${candidate}" && pwd -P)
            return 0
        fi
    fi
    for candidate in /usr/lib/swift/linux /usr/local/lib/swift/linux; do
        if [ -d "${candidate}" ] && [ -f "${candidate}/libswiftCore.so" ]; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

# ---- Stage 1: Swift DSCoreFFI ----
if [ "${RUN_SWIFT}" -eq 1 ]; then
    log_info "== [1/5] Swift DSCoreFFI (${PROFILE}, relocatable \$ORIGIN rpath) =="
    if [ "${HOST_OS}" != "Linux" ]; then
        STAGE_SWIFT_STATUS="failed"
        fail_pipeline "UNSUPPORTED_HOST_OS" 1 "编译 Linux libDSCoreFFI.so 需要在 Linux 主机执行（当前宿主：${HOST_OS}；离线调试请使用 --dry-run、--skip-swift 或 --verify-only）"
    fi
    command -v "${SWIFT_BIN}" >/dev/null 2>&1 || {
        STAGE_SWIFT_STATUS="failed"
        fail_pipeline "MISSING_SWIFT" 1 "找不到 swift 可执行文件：${SWIFT_BIN}"
    }
    swift_build_args=(
        build
        -c "${PROFILE}"
        --product DSCoreFFI
        --disable-local-rpath
        -Xswiftc -no-stdlib-rpath
        -Xswiftc -no-toolchain-stdlib-rpath
        -Xlinker -rpath -Xlinker '$ORIGIN'
    )
    swift_exec_path="${PATH}"
    case "${SWIFT_BIN}" in
        */*) swift_exec_path="$(dirname "${SWIFT_BIN}"):${PATH}" ;;
    esac
    if ! (export PATH="${swift_exec_path}"; run_stage_cmd "${SWIFT_BIN}" "${swift_build_args[@]}"); then
        STAGE_SWIFT_STATUS="failed"
        fail_pipeline "SWIFT_BUILD_FAILED" 1 "swift build -c ${PROFILE} --product DSCoreFFI 失败"
    fi
    swift_bin_dir="$(PATH="${swift_exec_path}" "${SWIFT_BIN}" build --show-bin-path -c "${PROFILE}" | tail -1)"
    if [ -n "${swift_bin_dir}" ] && [ -f "${swift_bin_dir}/libDSCoreFFI.so" ]; then
        FFI_DIR="${swift_bin_dir}"
    fi
    STAGE_SWIFT_STATUS="passed"
fi

# ---- Stage 2: Stage FFI + Swift runtime .so + SHA-256 manifest ----
if [ "${RUN_STAGE}" -eq 1 ]; then
    log_info "== [2/5] Stage FFI & Swift runtime .so (stage-ffi-bundle.mjs --platform linux) =="
    effective_swift_lib_dir="${SWIFT_LIB_DIR}"
    if [ "${BUNDLE_SWIFT_RUNTIME}" -eq 1 ] && [ -z "${effective_swift_lib_dir}" ] && [ "${HOST_OS}" = "Linux" ]; then
        if ! effective_swift_lib_dir="$(resolve_swift_runtime_lib_dir)"; then
            STAGE_STAGE_STATUS="failed"
            fail_pipeline "MISSING_SWIFT_LIB_DIR" 1 "找不到 Linux Swift 运行库目录（请通过 --swift-lib-dir 或 MDS_LINUX_SWIFT_LIB_DIR 指定含 libswiftCore.so 的目录）"
        fi
    fi
    stage_args=(
        app/scripts/stage-ffi-bundle.mjs
        --platform linux
        --ffi-dir "${FFI_DIR}"
        --out-dir "${FFI_STAGE_DIR}"
        --json
    )
    if [ "${BUNDLE_SWIFT_RUNTIME}" -eq 1 ] && [ -n "${effective_swift_lib_dir}" ]; then
        stage_args+=(--runtime-lib-dir "${effective_swift_lib_dir}" --readelf "${READELF_BIN}")
    fi
    stage_rc=0
    node "${stage_args[@]}" > "${STAGE_JSON_FILE}" || stage_rc=$?
    if [ "${stage_rc}" -ne 0 ]; then
        STAGE_STAGE_STATUS="failed"
        if [ "${JSON_MODE}" -eq 0 ] && [ -s "${STAGE_JSON_FILE}" ]; then
            cat "${STAGE_JSON_FILE}" >&2
        fi
        fail_pipeline "STAGE_FFI_FAILED" 1 "stage-ffi-bundle.mjs 暂存失败（退出码 ${stage_rc}）"
    fi
    check_rc=0
    node app/scripts/stage-ffi-bundle.mjs \
        --check \
        --platform linux \
        --out-dir "${FFI_STAGE_DIR}" \
        --json > "${STAGE_JSON_FILE}" || check_rc=$?
    if [ "${check_rc}" -ne 0 ]; then
        STAGE_STAGE_STATUS="failed"
        if [ "${JSON_MODE}" -eq 0 ] && [ -s "${STAGE_JSON_FILE}" ]; then
            cat "${STAGE_JSON_FILE}" >&2
        fi
        fail_pipeline "STAGE_FFI_CHECK_FAILED" 1 "stage-ffi-bundle.mjs --check 校验失败（退出码 ${check_rc}）"
    fi
    if [ "${JSON_MODE}" -eq 0 ]; then
        staged_summary="$(node -e '
            const fs = require("node:fs");
            const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
            const files = data.files || [];
            const runtime = files.filter((f) => f.role === "runtime").length;
            const ffi = files.length - runtime;
            process.stdout.write(`${files.length} file(s): ${ffi} ffi + ${runtime} runtime`);
        ' "${STAGE_JSON_FILE}" 2>/dev/null || echo "verified")"
        log_info "  staged: ${FFI_STAGE_DIR} (${staged_summary}, manifest verified)"
    fi
    STAGE_STAGE_STATUS="passed"
fi

# ---- Stage 3: Web frontend build ----
if [ "${RUN_WEB}" -eq 1 ]; then
    log_info "== [3/5] Web Vite production build =="
    command -v npm >/dev/null 2>&1 || {
        STAGE_WEB_STATUS="failed"
        fail_pipeline "MISSING_NPM" 1 "找不到 npm，无法构建 app/web 前端"
    }
    if [ ! -d "${REPO_ROOT}/app/node_modules" ]; then
        STAGE_WEB_STATUS="failed"
        fail_pipeline "MISSING_NODE_MODULES" 1 "缺少 app/node_modules（请先执行 cd app && npm ci）"
    fi
    if ! run_stage_cmd npm --prefix app run build; then
        STAGE_WEB_STATUS="failed"
        fail_pipeline "WEB_BUILD_FAILED" 1 "app/web 前端生产构建失败"
    fi
    STAGE_WEB_STATUS="passed"
fi

# ---- Stage 4: Cargo build (app/src-tauri) ----
if [ "${RUN_CARGO}" -eq 1 ]; then
    log_info "== [4/5] Cargo build app/src-tauri (${PROFILE}) =="
    if [ "${HOST_OS}" != "Linux" ]; then
        STAGE_CARGO_STATUS="failed"
        fail_pipeline "UNSUPPORTED_HOST_OS" 1 "编译 Linux Tauri 二进制需要在 Linux 主机执行（当前宿主：${HOST_OS}；离线调试请使用 --dry-run、--skip-cargo 或 --verify-only）"
    fi
    command -v cargo >/dev/null 2>&1 || {
        STAGE_CARGO_STATUS="failed"
        fail_pipeline "MISSING_CARGO" 1 "找不到 cargo 工具链"
    }
    if [ ! -d "${FFI_STAGE_DIR}" ]; then
        STAGE_CARGO_STATUS="failed"
        fail_pipeline "MISSING_FFI_STAGE_DIR" 1 "缺少已暂存的 FFI 目录：${FFI_STAGE_DIR}"
    fi
    abs_ffi_stage_dir="$(cd "${FFI_STAGE_DIR}" && pwd -P)"
    cargo_args=(build --features tauri/custom-protocol)
    if [ "${PROFILE}" = "release" ]; then
        cargo_args=(build --release --features tauri/custom-protocol)
    fi
    if ! (cd "${REPO_ROOT}/app/src-tauri" && DSCORE_FFI_DIR="${abs_ffi_stage_dir}" run_stage_cmd cargo "${cargo_args[@]}"); then
        STAGE_CARGO_STATUS="failed"
        fail_pipeline "CARGO_BUILD_FAILED" 1 "app/src-tauri cargo build 失败"
    fi
    cargo_target_root="${CARGO_TARGET_DIR:-${REPO_ROOT}/app/src-tauri/target}"
    built_binary="${cargo_target_root}/${PROFILE}/matchsticks-driver-station"
    if [ ! -f "${built_binary}" ] || [ ! -x "${built_binary}" ]; then
        STAGE_CARGO_STATUS="failed"
        fail_pipeline "CARGO_BINARY_MISSING" 1 "找不到刚构建的 Tauri 二进制：${built_binary}"
    fi
    mkdir -p "${BIN_DIR}"
    tmp_bin="${BIN_DIR}/matchsticks-driver-station.stage.$$.tmp"
    cp -f "${built_binary}" "${tmp_bin}"
    chmod 0755 "${tmp_bin}"
    mv -f "${tmp_bin}" "${BIN_DIR}/matchsticks-driver-station"
    STAGE_CARGO_STATUS="passed"
fi

# ---- Stage 5: FFI SHA-256 + ELF dynamic link & rpath audit ----
log_info "== [5/5] Verify Linux bundle (SHA-256 + readelf -d + ldd) =="
verify_args=(
    app/scripts/verify-linux-bundle.mjs
    --binary "${TARGET_BINARY}"
    --ffi-out-dir "${FFI_STAGE_DIR}"
    --bundle-root "${OUT_DIR}"
    --readelf "${READELF_BIN}"
    --ldd "${LDD_BIN}"
    --json
)
if [ "${ALLOW_LD_LIBRARY_PATH}" -eq 1 ]; then
    verify_args+=(--allow-ld-library-path)
fi

verify_rc=0
node "${verify_args[@]}" > "${VERIFY_JSON_FILE}" || verify_rc=$?
if [ "${verify_rc}" -ne 0 ]; then
    STAGE_VERIFY_STATUS="failed"
    if [ "${JSON_MODE}" -eq 1 ]; then
        emit_report_json 0 "${verify_rc}"
    else
        echo "build-tauri-linux.sh: Linux 打包链接审计失败（退出码 ${verify_rc}）：" >&2
        if [ -s "${VERIFY_JSON_FILE}" ]; then
            node -e '
                const fs = require("node:fs");
                const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
                for (const err of data.errors || []) {
                    process.stderr.write(`  - [${err.code}] ${err.message}\n`);
                }
            ' "${VERIFY_JSON_FILE}" || cat "${VERIFY_JSON_FILE}" >&2
        fi
    fi
    exit "${verify_rc}"
fi

STAGE_VERIFY_STATUS="passed"
if [ "${JSON_MODE}" -eq 1 ]; then
    emit_report_json 1 0
else
    log_info "== build-tauri-linux.sh 通过（mode=${MODE} profile=${PROFILE} out-dir=${OUT_DIR}）=="
fi
matchsticks_exit_guard_finish

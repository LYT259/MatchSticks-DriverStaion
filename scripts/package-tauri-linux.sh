#!/bin/bash
# scripts/package-tauri-linux.sh — 确定性 Linux `.deb` 打包与全链路校验流水线
#
# 基于 PR #700 产出的可重定位 Linux Tauri 装配目录（<bundle>/bin/matchsticks-driver-station +
# <bundle>/lib/matchsticks-driver-station/{libDSCoreFFI.so, Swift runtime .so, ffi-bundle-manifest.linux.json}），
# 装配标准 Debian FHS 包根目录、生成与 tauri.conf.json / tauri.linux.conf.json 对齐的
# DEBIAN/control 与 Freedesktop .desktop 桌面项及 hicolor PNG 图标，调用 dpkg-deb --root-owner-group --build
# 生成可安装的 .deb 包，检测并报告 appimagetool 可用性（缺失不报错），最后委托
# app/scripts/verify-linux-deb.mjs（含 verify-linux-bundle.mjs 的 SHA-256 / $ORIGIN RUNPATH / ldd 审计）
# 完成闭环校验。
#
# 用法：
#   bash scripts/package-tauri-linux.sh [选项]
#
# 选项：
#   --dry-run                  仅输出确定性执行计划（不构建、不写盘；macOS / Linux 均可离线运行）
#   --from-bundle <dir>        PR #700 可重定位装配源目录（默认：dist/tauri-linux-<profile>）
#   --build                    打包前先调用 scripts/build-tauri-linux.sh 构建可重定位装配目录
#   --profile <debug|release>  构建档位（默认：release）
#   --out-dir <dir>            输出目录（默认：dist/tauri-linux-pkg-<profile>）
#   --arch <amd64|arm64>       Debian 目标架构（默认：Linux 自动探测，非 Linux 默认 amd64）
#   --stage-only               仅装配并校验 FHS 包根目录（不调用 dpkg-deb，适用于 macOS 离线回归）
#   --verify-only              跳过构建与装配，仅校验已有 .deb（或配合 --stage-only / --root 校验 FHS 目录）
#   --deb <file>               --verify-only 模式下覆盖待审计 .deb 路径
#   --root <dir>               --verify-only 模式下覆盖待审计 FHS 包根目录
#   --base-config <file>       覆盖 app/src-tauri/tauri.conf.json（离线测试夹具用）
#   --linux-config <file>      覆盖 app/src-tauri/tauri.linux.conf.json（--config 别名）
#   --dpkg-deb <bin>           覆盖 dpkg-deb 可执行文件（或环境变量 MDS_DPKG_DEB_BIN）
#   --appimagetool <bin>       覆盖 appimagetool 探测命令（或环境变量 MDS_APPIMAGETOOL_BIN）
#   --readelf <bin>            覆盖 readelf 可执行文件（或环境变量 MDS_READELF_BIN）
#   --ldd <bin>                覆盖 ldd 可执行文件（或环境变量 MDS_LDD_BIN）
#   --swift-bin <bin>          --build 模式下显式透传给 build-tauri-linux.sh 的 swift 路径
#   --swift-lib-dir <dir>      --build 模式下显式透传给 build-tauri-linux.sh 的 Swift 运行库目录
#   --desktop-file-validate <bin> 显式指定 desktop-file-validate 可执行文件
#   --no-desktop-file-validate 跳过外部 desktop-file-validate 检查（保留内置 schema 校验）
#   --allow-ld-library-path    调用 ldd 时不剥离 LD_LIBRARY_PATH（默认剥离）
#   --json                     以机器可读 JSON 输出结果（stdout 仅输出单个 JSON 对象）
#   -h, --help                 显示本帮助
#
# 退出码：
#   0      全部所选阶段与校验通过（或 --dry-run / --help）
#   1      构建、装配或 dpkg-deb 打包阶段失败
#   2      命令行参数错误
#   10-17  verify-linux-bundle.mjs 透传的 ELF/FFI/隐私泄漏失败码
#   20-26  verify-linux-deb.mjs 透传的 .deb/control/Depends/.desktop/图标/FHS 校验失败码
set -euo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT="${PWD}"
source scripts/exit-guard.sh

WORK_TMP=""
STAGE_TMP_DIR=""
TMP_DEB=""
cleanup() {
    if [ -n "${TMP_DEB}" ] && [ -e "${TMP_DEB}" ]; then
        rm -f -- "${TMP_DEB}"
    fi
    if [ -n "${STAGE_TMP_DIR}" ] && [ -d "${STAGE_TMP_DIR}" ]; then
        rm -rf -- "${STAGE_TMP_DIR}"
    fi
    if [ -n "${WORK_TMP}" ] && [ -d "${WORK_TMP}" ]; then
        rm -rf -- "${WORK_TMP}"
    fi
}
matchsticks_exit_guard_install cleanup

DRY_RUN=0
DO_BUILD=0
STAGE_ONLY=0
VERIFY_ONLY=0
JSON_MODE=0
ALLOW_LD_LIBRARY_PATH=0
NO_DESKTOP_VALIDATE=0
ARCH_EXPLICIT=0
PROFILE="release"
BUNDLE_DIR=""
OUT_DIR=""
ARCH=""
DEB_OVERRIDE=""
ROOT_OVERRIDE=""
BASE_CONFIG=""
LINUX_CONFIG=""
DPKG_DEB_BIN="${MDS_DPKG_DEB_BIN:-dpkg-deb}"
APPIMAGETOOL_BIN="${MDS_APPIMAGETOOL_BIN:-appimagetool}"
READELF_BIN="${MDS_READELF_BIN:-readelf}"
LDD_BIN="${MDS_LDD_BIN:-ldd}"
SWIFT_BIN_EXPLICIT=""
SWIFT_LIB_DIR_EXPLICIT=""
DESKTOP_VALIDATE_BIN=""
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
        echo "package-tauri-linux.sh: ${msg}" >&2
    fi
    exit 2
}

# 预扫描 --json，保证参数错误时也能输出合法 JSON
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
        --build)
            DO_BUILD=1
            shift
            ;;
        --stage-only)
            STAGE_ONLY=1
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
        --no-desktop-file-validate)
            NO_DESKTOP_VALIDATE=1
            shift
            ;;
        --from-bundle)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --from-bundle 需要目录路径"
            require_flag_value "--from-bundle" "$2"
            BUNDLE_DIR="$2"
            shift 2
            ;;
        --from-bundle=*)
            BUNDLE_DIR="${1#--from-bundle=}"
            require_flag_value "--from-bundle" "${BUNDLE_DIR}"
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
        --arch)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --arch 需要指定 amd64 或 arm64"
            require_flag_value "--arch" "$2"
            ARCH="$2"
            ARCH_EXPLICIT=1
            shift 2
            ;;
        --arch=*)
            ARCH="${1#--arch=}"
            require_flag_value "--arch" "${ARCH}"
            ARCH_EXPLICIT=1
            shift
            ;;
        --deb)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --deb 需要文件路径"
            require_flag_value "--deb" "$2"
            DEB_OVERRIDE="$2"
            shift 2
            ;;
        --deb=*)
            DEB_OVERRIDE="${1#--deb=}"
            require_flag_value "--deb" "${DEB_OVERRIDE}"
            shift
            ;;
        --root)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --root 需要目录路径"
            require_flag_value "--root" "$2"
            ROOT_OVERRIDE="$2"
            shift 2
            ;;
        --root=*)
            ROOT_OVERRIDE="${1#--root=}"
            require_flag_value "--root" "${ROOT_OVERRIDE}"
            shift
            ;;
        --base-config)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --base-config 需要文件路径"
            require_flag_value "--base-config" "$2"
            BASE_CONFIG="$2"
            shift 2
            ;;
        --base-config=*)
            BASE_CONFIG="${1#--base-config=}"
            require_flag_value "--base-config" "${BASE_CONFIG}"
            shift
            ;;
        --linux-config|--config)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 $1 需要文件路径"
            require_flag_value "$1" "$2"
            LINUX_CONFIG="$2"
            shift 2
            ;;
        --linux-config=*)
            LINUX_CONFIG="${1#--linux-config=}"
            require_flag_value "--linux-config" "${LINUX_CONFIG}"
            shift
            ;;
        --config=*)
            LINUX_CONFIG="${1#--config=}"
            require_flag_value "--config" "${LINUX_CONFIG}"
            shift
            ;;
        --dpkg-deb)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --dpkg-deb 需要可执行路径"
            require_flag_value "--dpkg-deb" "$2"
            DPKG_DEB_BIN="$2"
            shift 2
            ;;
        --dpkg-deb=*)
            DPKG_DEB_BIN="${1#--dpkg-deb=}"
            require_flag_value "--dpkg-deb" "${DPKG_DEB_BIN}"
            shift
            ;;
        --appimagetool)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --appimagetool 需要可执行路径"
            require_flag_value "--appimagetool" "$2"
            APPIMAGETOOL_BIN="$2"
            shift 2
            ;;
        --appimagetool=*)
            APPIMAGETOOL_BIN="${1#--appimagetool=}"
            require_flag_value "--appimagetool" "${APPIMAGETOOL_BIN}"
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
            SWIFT_BIN_EXPLICIT="$2"
            shift 2
            ;;
        --swift-bin=*)
            SWIFT_BIN_EXPLICIT="${1#--swift-bin=}"
            require_flag_value "--swift-bin" "${SWIFT_BIN_EXPLICIT}"
            shift
            ;;
        --swift-lib-dir)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --swift-lib-dir 需要目录路径"
            require_flag_value "--swift-lib-dir" "$2"
            SWIFT_LIB_DIR_EXPLICIT="$2"
            shift 2
            ;;
        --swift-lib-dir=*)
            SWIFT_LIB_DIR_EXPLICIT="${1#--swift-lib-dir=}"
            require_flag_value "--swift-lib-dir" "${SWIFT_LIB_DIR_EXPLICIT}"
            shift
            ;;
        --desktop-file-validate)
            [ "$#" -ge 2 ] || emit_cli_error "MISSING_FLAG_VALUE" "参数 --desktop-file-validate 需要可执行路径"
            require_flag_value "--desktop-file-validate" "$2"
            DESKTOP_VALIDATE_BIN="$2"
            shift 2
            ;;
        --desktop-file-validate=*)
            DESKTOP_VALIDATE_BIN="${1#--desktop-file-validate=}"
            require_flag_value "--desktop-file-validate" "${DESKTOP_VALIDATE_BIN}"
            shift
            ;;
        *)
            emit_cli_error "UNKNOWN_FLAG" "未知参数：${1}（见 --help）"
            ;;
    esac
done

case "${PROFILE}" in
    debug|release) ;;
    *) emit_cli_error "INVALID_PROFILE" "不支持的 --profile 值：${PROFILE}（仅支持 debug 或 release）" ;;
esac

if [ "${DO_BUILD}" -eq 1 ] && [ "${VERIFY_ONLY}" -eq 1 ]; then
    emit_cli_error "CONFLICTING_FLAGS" "参数 --build 与 --verify-only 不可同时使用"
fi

if [ -n "${DEB_OVERRIDE}" ] && [ -n "${ROOT_OVERRIDE}" ]; then
    emit_cli_error "CONFLICTING_FLAGS" "参数 --deb 与 --root 不可同时使用"
fi

if [ -z "${ARCH}" ]; then
    if [ "${HOST_OS}" = "Linux" ]; then
        detected_arch=""
        if command -v dpkg >/dev/null 2>&1; then
            detected_arch="$(dpkg --print-architecture 2>/dev/null || true)"
        fi
        if [ -z "${detected_arch}" ]; then
            case "$(uname -m)" in
                x86_64) detected_arch="amd64" ;;
                aarch64|arm64) detected_arch="arm64" ;;
                *) detected_arch="amd64" ;;
            esac
        fi
        ARCH="${detected_arch}"
    else
        ARCH="amd64"
    fi
fi

case "${ARCH}" in
    amd64|arm64) ;;
    *) emit_cli_error "INVALID_ARCH" "不支持的 --arch 值：${ARCH}（仅支持 amd64 或 arm64）" ;;
esac

if ! command -v node >/dev/null 2>&1; then
    echo "package-tauri-linux.sh: 缺少 node（需要 Node.js >= 20）" >&2
    exit 1
fi

if [ -z "${BUNDLE_DIR}" ]; then
    BUNDLE_DIR="dist/tauri-linux-${PROFILE}"
fi
if [ -z "${OUT_DIR}" ]; then
    OUT_DIR="dist/tauri-linux-pkg-${PROFILE}"
fi
BUNDLE_DIR="${BUNDLE_DIR%/}"
OUT_DIR="${OUT_DIR%/}"

# 从 tauri.conf.json 与 tauri.linux.conf.json 读取确定性包名与版本
META_JSON=""
if ! META_JSON="$(MDS_BASE_CFG="${BASE_CONFIG}" MDS_LINUX_CFG="${LINUX_CONFIG}" node --input-type=module -e '
    import { loadDebPackageExpectations } from "./app/scripts/verify-linux-deb.mjs";
    const exp = loadDebPackageExpectations({
        baseConfigPath: process.env.MDS_BASE_CFG || null,
        linuxConfigPath: process.env.MDS_LINUX_CFG || null,
    });
    process.stdout.write(JSON.stringify({
        packageName: exp.packageName,
        version: exp.version,
        section: exp.section,
        priority: exp.priority,
        maintainer: exp.maintainer,
        expectedDepends: exp.expectedDepends,
        dependsSource: exp.dependsSource,
        ffiInstallDir: exp.ffiInstallDir,
    }));
')"; then
    emit_cli_error "INVALID_CONFIG" "读取 tauri.conf.json / tauri.linux.conf.json 失败"
fi

PKG_NAME="$(MDS_META="${META_JSON}" node -e 'process.stdout.write(JSON.parse(process.env.MDS_META).packageName)')"
PKG_VERSION="$(MDS_META="${META_JSON}" node -e 'process.stdout.write(JSON.parse(process.env.MDS_META).version)')"

STAGE_ROOT="${ROOT_OVERRIDE:-${OUT_DIR}/pkg-root}"
DEB_PATH="${DEB_OVERRIDE:-${OUT_DIR}/${PKG_NAME}_${PKG_VERSION}_${ARCH}.deb}"
SHA256_PATH="${OUT_DIR}/SHA256SUMS.deb"

# 探测外部打包工具可用性（缺失 appimagetool 仅记录，不判失败）
DPKG_DEB_AVAILABLE=0
if command -v "${DPKG_DEB_BIN}" >/dev/null 2>&1; then
    DPKG_DEB_AVAILABLE=1
fi
APPIMAGETOOL_AVAILABLE=0
if command -v "${APPIMAGETOOL_BIN}" >/dev/null 2>&1; then
    APPIMAGETOOL_AVAILABLE=1
fi
DESKTOP_VALIDATE_AVAILABLE=0
if [ -n "${DESKTOP_VALIDATE_BIN}" ]; then
    if command -v "${DESKTOP_VALIDATE_BIN}" >/dev/null 2>&1; then
        DESKTOP_VALIDATE_AVAILABLE=1
    fi
elif command -v desktop-file-validate >/dev/null 2>&1; then
    DESKTOP_VALIDATE_AVAILABLE=1
fi

VERIFY_TARGET_MODE="deb"
if [ "${STAGE_ONLY}" -eq 1 ] || [ -n "${ROOT_OVERRIDE}" ]; then
    VERIFY_TARGET_MODE="root"
fi

if [ "${VERIFY_ONLY}" -eq 1 ]; then
    RUN_BUILD=0
    RUN_STAGE_FHS=0
    RUN_BUILD_DEB=0
    MODE="verify-only"
elif [ "${STAGE_ONLY}" -eq 1 ]; then
    RUN_BUILD="${DO_BUILD}"
    RUN_STAGE_FHS=1
    RUN_BUILD_DEB=0
    MODE="stage-only"
else
    RUN_BUILD="${DO_BUILD}"
    RUN_STAGE_FHS=1
    RUN_BUILD_DEB=1
    MODE="package-deb"
fi
if [ "${DRY_RUN}" -eq 1 ]; then
    MODE="dry-run"
fi

BUILD_CMD_TEXT="bash scripts/build-tauri-linux.sh --profile ${PROFILE} --out-dir ${BUNDLE_DIR}"
if [ -n "${SWIFT_BIN_EXPLICIT}" ]; then
    BUILD_CMD_TEXT="${BUILD_CMD_TEXT} --swift-bin ${SWIFT_BIN_EXPLICIT}"
fi
if [ -n "${SWIFT_LIB_DIR_EXPLICIT}" ]; then
    BUILD_CMD_TEXT="${BUILD_CMD_TEXT} --swift-lib-dir ${SWIFT_LIB_DIR_EXPLICIT}"
fi
STAGE_FHS_CMD_TEXT="stage FHS tree from ${BUNDLE_DIR} -> ${STAGE_ROOT} (usr/bin, usr/lib, .desktop, icons, DEBIAN/control)"
BUILD_DEB_CMD_TEXT="${DPKG_DEB_BIN} --root-owner-group --build ${STAGE_ROOT} ${DEB_PATH}"
if [ "${VERIFY_TARGET_MODE}" = "root" ]; then
    VERIFY_CMD_TEXT="node app/scripts/verify-linux-deb.mjs --root ${STAGE_ROOT} --arch ${ARCH} --readelf ${READELF_BIN} --ldd ${LDD_BIN}"
else
    VERIFY_CMD_TEXT="node app/scripts/verify-linux-deb.mjs --deb ${DEB_PATH} --arch ${ARCH} --dpkg-deb ${DPKG_DEB_BIN} --readelf ${READELF_BIN} --ldd ${LDD_BIN}"
fi

STAGE_BUILD_STATUS="skipped"
STAGE_FHS_STATUS="skipped"
STAGE_DEB_STATUS="skipped"
STAGE_APPIMAGE_STATUS="checked"
STAGE_VERIFY_STATUS="planned"
if [ "${RUN_BUILD}" -eq 1 ]; then STAGE_BUILD_STATUS="planned"; fi
if [ "${RUN_STAGE_FHS}" -eq 1 ]; then STAGE_FHS_STATUS="planned"; fi
if [ "${RUN_BUILD_DEB}" -eq 1 ]; then STAGE_DEB_STATUS="planned"; fi
if [ "${DRY_RUN}" -eq 1 ]; then STAGE_APPIMAGE_STATUS="checked"; fi

VERIFY_JSON_FILE=""
DEB_SHA256=""
DEB_BYTES=""
INSTALLED_SIZE_KB=""
PIPELINE_ERR_CODE=""
PIPELINE_ERR_MSG=""

emit_report_json() {
    local ok_flag="$1" exit_code="$2"
    MDS_OK="${ok_flag}" \
    MDS_EXIT_CODE="${exit_code}" \
    MDS_MODE="${MODE}" \
    MDS_PROFILE="${PROFILE}" \
    MDS_ARCH="${ARCH}" \
    MDS_HOST_OS="${HOST_OS}" \
    MDS_DRY_RUN="${DRY_RUN}" \
    MDS_DO_BUILD="${DO_BUILD}" \
    MDS_STAGE_ONLY="${STAGE_ONLY}" \
    MDS_VERIFY_ONLY="${VERIFY_ONLY}" \
    MDS_BUNDLE_DIR="${BUNDLE_DIR}" \
    MDS_OUT_DIR="${OUT_DIR}" \
    MDS_STAGE_ROOT="${STAGE_ROOT}" \
    MDS_DEB_PATH="${DEB_PATH}" \
    MDS_SHA256_PATH="${SHA256_PATH}" \
    MDS_META_JSON="${META_JSON}" \
    MDS_DPKG_DEB_AVAIL="${DPKG_DEB_AVAILABLE}" \
    MDS_APPIMAGETOOL_AVAIL="${APPIMAGETOOL_AVAILABLE}" \
    MDS_DESKTOP_VAL_AVAIL="${DESKTOP_VALIDATE_AVAILABLE}" \
    MDS_BUILD_STATUS="${STAGE_BUILD_STATUS}" \
    MDS_BUILD_CMD="${BUILD_CMD_TEXT}" \
    MDS_FHS_STATUS="${STAGE_FHS_STATUS}" \
    MDS_FHS_CMD="${STAGE_FHS_CMD_TEXT}" \
    MDS_DEB_STATUS="${STAGE_DEB_STATUS}" \
    MDS_DEB_CMD="${BUILD_DEB_CMD_TEXT}" \
    MDS_APPIMAGE_STATUS="${STAGE_APPIMAGE_STATUS}" \
    MDS_VERIFY_STATUS="${STAGE_VERIFY_STATUS}" \
    MDS_VERIFY_CMD="${VERIFY_CMD_TEXT}" \
    MDS_VERIFY_JSON_FILE="${VERIFY_JSON_FILE}" \
    MDS_DEB_SHA256="${DEB_SHA256}" \
    MDS_DEB_BYTES="${DEB_BYTES}" \
    MDS_INSTALLED_SIZE_KB="${INSTALLED_SIZE_KB}" \
    MDS_ERR_CODE="${PIPELINE_ERR_CODE}" \
    MDS_ERR_MSG="${PIPELINE_ERR_MSG}" \
    node -e '
        const fs = require("node:fs");
        const readJsonIfPresent = (p) => {
            if (!p) return null;
            try { return JSON.parse(fs.readFileSync(p, "utf8")); } catch { return null; }
        };
        const meta = JSON.parse(process.env.MDS_META_JSON);
        const verification = readJsonIfPresent(process.env.MDS_VERIFY_JSON_FILE);
        const errors = [];
        if (process.env.MDS_ERR_CODE) {
            errors.push({ code: process.env.MDS_ERR_CODE, message: process.env.MDS_ERR_MSG });
        }
        if (verification && Array.isArray(verification.errors)) {
            for (const e of verification.errors) errors.push(e);
        }
        const appimageAvail = process.env.MDS_APPIMAGETOOL_AVAIL === "1";
        const dpkgAvail = process.env.MDS_DPKG_DEB_AVAIL === "1";
        const desktopValAvail = process.env.MDS_DESKTOP_VAL_AVAIL === "1";
        const payload = {
            schemaVersion: 1,
            ok: process.env.MDS_OK === "1",
            exitCode: Number(process.env.MDS_EXIT_CODE),
            mode: process.env.MDS_MODE,
            profile: process.env.MDS_PROFILE,
            arch: process.env.MDS_ARCH,
            hostOs: process.env.MDS_HOST_OS,
            flags: {
                dryRun: process.env.MDS_DRY_RUN === "1",
                build: process.env.MDS_DO_BUILD === "1",
                stageOnly: process.env.MDS_STAGE_ONLY === "1",
                verifyOnly: process.env.MDS_VERIFY_ONLY === "1",
            },
            package: {
                name: meta.packageName,
                version: meta.version,
                architecture: process.env.MDS_ARCH,
                section: meta.section,
                priority: meta.priority,
                maintainer: meta.maintainer,
                dependsSource: meta.dependsSource,
                expectedDepends: meta.expectedDepends,
                installedSizeKb: process.env.MDS_INSTALLED_SIZE_KB ? Number(process.env.MDS_INSTALLED_SIZE_KB) : null,
                debSha256: process.env.MDS_DEB_SHA256 || null,
                debBytes: process.env.MDS_DEB_BYTES ? Number(process.env.MDS_DEB_BYTES) : null,
            },
            paths: {
                bundleDir: process.env.MDS_BUNDLE_DIR,
                outDir: process.env.MDS_OUT_DIR,
                stageRoot: process.env.MDS_STAGE_ROOT,
                debPath: process.env.MDS_DEB_PATH,
                sha256Path: process.env.MDS_SHA256_PATH,
            },
            tools: {
                dpkgDeb: {
                    available: dpkgAvail,
                    requiredForDeb: true,
                },
                appimagetool: {
                    available: appimageAvail,
                    required: false,
                    note: appimageAvail
                        ? "appimagetool detected; AppImage packaging is optionally available"
                        : "appimagetool not installed; skipped without error (.deb packaging unaffected)",
                },
                desktopFileValidate: {
                    available: desktopValAvail,
                    required: false,
                },
            },
            stages: [
                { id: "build", status: process.env.MDS_BUILD_STATUS, command: process.env.MDS_BUILD_CMD },
                { id: "stage-fhs", status: process.env.MDS_FHS_STATUS, command: process.env.MDS_FHS_CMD },
                { id: "build-deb", status: process.env.MDS_DEB_STATUS, command: process.env.MDS_DEB_CMD },
                {
                    id: "appimage-probe",
                    status: process.env.MDS_APPIMAGE_STATUS,
                    available: appimageAvail,
                },
                { id: "verify", status: process.env.MDS_VERIFY_STATUS, command: process.env.MDS_VERIFY_CMD },
            ],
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
        echo "package-tauri-linux.sh: [${code}] ${msg}" >&2
    fi
    exit "${exit_code}"
}

if [ "${DRY_RUN}" -eq 1 ]; then
    if [ "${JSON_MODE}" -eq 1 ]; then
        emit_report_json 1 0
    else
        echo "== package-tauri-linux.sh [dry-run] profile=${PROFILE} arch=${ARCH} host=${HOST_OS} =="
        echo "  package       : ${PKG_NAME} ${PKG_VERSION} (${ARCH})"
        echo "  from-bundle   : ${BUNDLE_DIR}"
        echo "  out-dir       : ${OUT_DIR}"
        echo "  stage-root    : ${STAGE_ROOT}"
        echo "  deb-path      : ${DEB_PATH}"
        echo "  tools         : dpkg-deb=$([ "${DPKG_DEB_AVAILABLE}" -eq 1 ] && echo available || echo missing), appimagetool=$([ "${APPIMAGETOOL_AVAILABLE}" -eq 1 ] && echo available || echo absent-ok), desktop-file-validate=$([ "${DESKTOP_VALIDATE_AVAILABLE}" -eq 1 ] && echo available || echo absent-ok)"
        echo "  stages:"
        echo "    [1] build          (${STAGE_BUILD_STATUS}) : ${BUILD_CMD_TEXT}"
        echo "    [2] stage-fhs      (${STAGE_FHS_STATUS}) : ${STAGE_FHS_CMD_TEXT}"
        echo "    [3] build-deb      (${STAGE_DEB_STATUS}) : ${BUILD_DEB_CMD_TEXT}"
        echo "    [4] appimage-probe (${STAGE_APPIMAGE_STATUS}) : available=${APPIMAGETOOL_AVAILABLE}"
        echo "    [5] verify         (${STAGE_VERIFY_STATUS}) : ${VERIFY_CMD_TEXT}"
    fi
    matchsticks_exit_guard_exit 0
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/mds-package-tauri-linux.XXXXXX")"
VERIFY_JSON_FILE="${WORK_TMP}/verify-deb.json"

run_stage_cmd() {
    if [ "${JSON_MODE}" -eq 1 ]; then
        "$@" >&2
    else
        "$@"
    fi
}

# ---- Stage 1: Optional PR #700 relocatable Linux bundle build ----
if [ "${RUN_BUILD}" -eq 1 ]; then
    log_info "== [1/5] Build relocatable Linux bundle (scripts/build-tauri-linux.sh) =="
    build_args=(
        scripts/build-tauri-linux.sh
        --profile "${PROFILE}"
        --out-dir "${BUNDLE_DIR}"
        --readelf "${READELF_BIN}"
        --ldd "${LDD_BIN}"
    )
    if [ -n "${SWIFT_BIN_EXPLICIT}" ]; then
        build_args+=(--swift-bin "${SWIFT_BIN_EXPLICIT}")
    fi
    if [ -n "${SWIFT_LIB_DIR_EXPLICIT}" ]; then
        build_args+=(--swift-lib-dir "${SWIFT_LIB_DIR_EXPLICIT}")
    fi
    if [ "${ALLOW_LD_LIBRARY_PATH}" -eq 1 ]; then
        build_args+=(--allow-ld-library-path)
    fi
    if ! run_stage_cmd bash "${build_args[@]}"; then
        STAGE_BUILD_STATUS="failed"
        fail_pipeline "BUILD_BUNDLE_FAILED" 1 "scripts/build-tauri-linux.sh 构建可重定位装配目录失败"
    fi
    STAGE_BUILD_STATUS="passed"
fi

# ---- Stage 2: Stage deterministic FHS package tree ----
if [ "${RUN_STAGE_FHS}" -eq 1 ]; then
    log_info "== [2/5] Stage Debian FHS tree (${STAGE_ROOT}) =="
    mkdir -p "${OUT_DIR}" "$(dirname "${STAGE_ROOT}")"
    STAGE_TMP_DIR="$(mktemp -d "$(dirname "${STAGE_ROOT}")/.pkg-root-stage.XXXXXX")"
    chmod 0755 "${STAGE_TMP_DIR}"

    stage_err_file="${WORK_TMP}/stage-fhs.err"
    stage_out_file="${WORK_TMP}/stage-fhs.out"
    stage_rc=0
    MDS_BUNDLE_DIR="${BUNDLE_DIR}" \
    MDS_STAGE_TMP="${STAGE_TMP_DIR}" \
    MDS_ARCH="${ARCH}" \
    MDS_BASE_CFG="${BASE_CONFIG}" \
    MDS_LINUX_CFG="${LINUX_CONFIG}" \
    MDS_REPO_ROOT="${REPO_ROOT}" \
    node --input-type=module -e '
        import {
            chmodSync,
            copyFileSync,
            lstatSync,
            mkdirSync,
            readdirSync,
            readFileSync,
            writeFileSync,
        } from "node:fs";
        import path from "node:path";
        import { checkFfiBundle, SRC_TAURI_DIR } from "./app/scripts/stage-ffi-bundle.mjs";
        import {
            loadDebPackageExpectations,
            renderDebianControl,
            renderDesktopEntry,
        } from "./app/scripts/verify-linux-deb.mjs";

        const bundleDir = path.resolve(process.env.MDS_BUNDLE_DIR);
        const stageRoot = path.resolve(process.env.MDS_STAGE_TMP);
        const arch = process.env.MDS_ARCH;
        const baseConfigPath = process.env.MDS_BASE_CFG || null;
        const linuxConfigPath = process.env.MDS_LINUX_CFG || null;
        const repoRoot = linuxConfigPath ? null : path.resolve(process.env.MDS_REPO_ROOT);

        const fail = (msg) => {
            process.stderr.write(msg + "\n");
            process.exit(1);
        };

        const statRegular = (filePath, label) => {
            let st;
            try {
                st = lstatSync(filePath);
            } catch {
                fail(`缺少 ${label}：${filePath}`);
            }
            if (st.isSymbolicLink()) fail(`拒绝符号链接 ${label}：${filePath}`);
            if (!st.isFile()) fail(`${label} 不是普通文件：${filePath}`);
            if (st.size <= 0) fail(`${label} 为空文件（0 字节）：${filePath}`);
            return st;
        };

        const exp = loadDebPackageExpectations({ baseConfigPath, linuxConfigPath, repoRoot });

        // 1. 校验源 bundle 二进制
        const srcBin = path.join(bundleDir, "bin", exp.packageName);
        statRegular(srcBin, "Tauri Linux 二进制");

        // 2. 校验源 bundle 的 FFI + Swift 运行库 SHA-256 清单
        const ffiRelUnderUsr = exp.ffiInstallDir.replace(/^\/usr\//, "");
        const srcFfiDir = path.join(bundleDir, ffiRelUnderUsr);
        const srcManifestPath = path.join(srcFfiDir, "ffi-bundle-manifest.linux.json");
        statRegular(srcManifestPath, "FFI 清单 ffi-bundle-manifest.linux.json");

        const ffiCheck = checkFfiBundle({
            platform: "linux",
            outDir: srcFfiDir,
            manifestPath: srcManifestPath,
            configPath: linuxConfigPath,
            repoRoot,
        });
        if (!ffiCheck.ok) {
            const detail = ffiCheck.errors.map((e) => `[${e.code}] ${e.message}`).join("; ");
            fail(`源 bundle FFI 清单校验失败：${detail}`);
        }

        // 3. 构造标准 FHS 目录树
        const dstDebian = path.join(stageRoot, "DEBIAN");
        const dstBin = path.join(stageRoot, exp.binaryInstallPath.replace(/^\//, ""));
        const dstFfiDir = path.join(stageRoot, exp.ffiInstallDir.replace(/^\//, ""));
        const dstDesktop = path.join(stageRoot, exp.desktopInstallPath.replace(/^\//, ""));

        mkdirSync(dstDebian, { recursive: true, mode: 0o755 });
        mkdirSync(path.dirname(dstBin), { recursive: true, mode: 0o755 });
        mkdirSync(dstFfiDir, { recursive: true, mode: 0o755 });
        mkdirSync(path.dirname(dstDesktop), { recursive: true, mode: 0o755 });

        let totalPayloadBytes = 0;

        copyFileSync(srcBin, dstBin);
        chmodSync(dstBin, 0o755);
        totalPayloadBytes += lstatSync(dstBin).size;

        // 仅复制清单登记的 .so 与 manifest 本身，杜绝杂散未登记文件进入 .deb
        for (const fileEntry of ffiCheck.files) {
            const srcLib = path.join(srcFfiDir, fileEntry.filename);
            statRegular(srcLib, `已登记共享库 ${fileEntry.filename}`);
            const dstLib = path.join(dstFfiDir, fileEntry.filename);
            copyFileSync(srcLib, dstLib);
            chmodSync(dstLib, 0o644);
            totalPayloadBytes += lstatSync(dstLib).size;
        }
        const dstManifest = path.join(dstFfiDir, "ffi-bundle-manifest.linux.json");
        copyFileSync(srcManifestPath, dstManifest);
        chmodSync(dstManifest, 0o644);
        totalPayloadBytes += lstatSync(dstManifest).size;

        // 4. 写入 Freedesktop .desktop
        const desktopContent = renderDesktopEntry(exp);
        writeFileSync(dstDesktop, desktopContent, { encoding: "utf8", mode: 0o644 });
        chmodSync(dstDesktop, 0o644);
        totalPayloadBytes += Buffer.byteLength(desktopContent, "utf8");

        // 5. 复制 32x32 / 128x128 / 256x256 hicolor PNG 图标
        const iconsBaseDir = baseConfigPath ? path.dirname(path.resolve(baseConfigPath)) : SRC_TAURI_DIR;
        for (const iconSpec of exp.iconPaths) {
            const srcIcon = path.join(iconsBaseDir, iconSpec.sourceRel);
            statRegular(srcIcon, `${iconSpec.size}x${iconSpec.size} PNG 图标`);
            const dstIcon = path.join(stageRoot, iconSpec.installPath.replace(/^\//, ""));
            mkdirSync(path.dirname(dstIcon), { recursive: true, mode: 0o755 });
            copyFileSync(srcIcon, dstIcon);
            chmodSync(dstIcon, 0o644);
            totalPayloadBytes += lstatSync(dstIcon).size;
        }

        // 6. 写入确定性 DEBIAN/control（Installed-Size 按实际载荷字节向上取 KiB，跨文件系统完全一致）
        const installedSizeKb = Math.max(1, Math.ceil(totalPayloadBytes / 1024));
        const controlContent = renderDebianControl(exp, { arch, installedSizeKb });
        const dstControl = path.join(dstDebian, "control");
        writeFileSync(dstControl, controlContent, { encoding: "utf8", mode: 0o644 });
        chmodSync(dstControl, 0o644);

        // 统一将所有目录权限显式设为 0755（不受进程 umask 0077 影响，符合 Debian Policy §10.9）
        const normalizeDirModes = (dir) => {
            chmodSync(dir, 0o755);
            for (const entry of readdirSync(dir)) {
                const full = path.join(dir, entry);
                if (lstatSync(full).isDirectory()) {
                    normalizeDirModes(full);
                }
            }
        };
        normalizeDirModes(stageRoot);

        process.stdout.write(JSON.stringify({
            installedSizeKb,
            totalPayloadBytes,
            stagedLibraries: ffiCheck.files.length,
        }));
    ' > "${stage_out_file}" 2> "${stage_err_file}" || stage_rc=$?

    if [ "${stage_rc}" -ne 0 ]; then
        STAGE_FHS_STATUS="failed"
        err_msg="$(tr '\n' ' ' < "${stage_err_file}" | sed 's/[[:space:]]*$//')"
        fail_pipeline "STAGE_FHS_FAILED" 1 "装配 Debian FHS 目录树失败：${err_msg:-exit ${stage_rc}}"
    fi

    INSTALLED_SIZE_KB="$(node -e 'const fs = require("node:fs"); process.stdout.write(String(JSON.parse(fs.readFileSync(process.argv[1], "utf8")).installedSizeKb));' "${stage_out_file}")"

    # 原子替换目标 STAGE_ROOT，避免旧残留文件混入
    rm -rf -- "${STAGE_ROOT}"
    mv "${STAGE_TMP_DIR}" "${STAGE_ROOT}"
    STAGE_TMP_DIR=""
    STAGE_FHS_STATUS="passed"
    log_info "  staged FHS root: ${STAGE_ROOT} (Installed-Size=${INSTALLED_SIZE_KB} KiB)"
fi

# ---- Stage 3: Build .deb archive with dpkg-deb --root-owner-group --build ----
if [ "${RUN_BUILD_DEB}" -eq 1 ]; then
    log_info "== [3/5] Build Debian .deb archive (${DEB_PATH}) =="
    if [ "${DPKG_DEB_AVAILABLE}" -ne 1 ]; then
        STAGE_DEB_STATUS="failed"
        fail_pipeline "MISSING_DPKG_DEB" 1 "找不到 dpkg-deb 可执行文件：${DPKG_DEB_BIN}（macOS 离线验证请使用 --stage-only）"
    fi
    mkdir -p "$(dirname "${DEB_PATH}")"
    TMP_DEB="$(dirname "${DEB_PATH}")/.$(basename "${DEB_PATH}").stage.$$.tmp"
    if ! run_stage_cmd "${DPKG_DEB_BIN}" --root-owner-group --build "${STAGE_ROOT}" "${TMP_DEB}"; then
        STAGE_DEB_STATUS="failed"
        fail_pipeline "DPKG_DEB_BUILD_FAILED" 1 "dpkg-deb --root-owner-group --build 失败"
    fi
    mv -f "${TMP_DEB}" "${DEB_PATH}"
    TMP_DEB=""

    deb_meta_json="$(node -e '
        const fs = require("node:fs");
        const crypto = require("node:crypto");
        const p = process.argv[1];
        const buf = fs.readFileSync(p);
        const sha = crypto.createHash("sha256").update(buf).digest("hex");
        process.stdout.write(JSON.stringify({ sha256: sha, bytes: buf.length }));
    ' "${DEB_PATH}")"
    DEB_SHA256="$(MDS_DM="${deb_meta_json}" node -e 'process.stdout.write(JSON.parse(process.env.MDS_DM).sha256)')"
    DEB_BYTES="$(MDS_DM="${deb_meta_json}" node -e 'process.stdout.write(String(JSON.parse(process.env.MDS_DM).bytes))')"

    tmp_sums="${SHA256_PATH}.stage.$$.tmp"
    printf '%s  %s\n' "${DEB_SHA256}" "$(basename "${DEB_PATH}")" > "${tmp_sums}"
    mv -f "${tmp_sums}" "${SHA256_PATH}"

    STAGE_DEB_STATUS="passed"
    log_info "  built: ${DEB_PATH} (${DEB_BYTES} bytes, sha256=${DEB_SHA256})"
fi

# ---- Stage 4: Optional appimagetool availability probe (non-fatal) ----
if [ "${APPIMAGETOOL_AVAILABLE}" -eq 1 ]; then
    log_info "== [4/5] AppImage tool probe: appimagetool available (optional) =="
else
    log_info "== [4/5] AppImage tool probe: appimagetool not installed (non-fatal; .deb unaffected) =="
fi

# ---- Stage 5: Verify .deb or staged FHS root via verify-linux-deb.mjs ----
log_info "== [5/5] Verify Linux package (app/scripts/verify-linux-deb.mjs) =="
verify_args=(
    app/scripts/verify-linux-deb.mjs
    --readelf "${READELF_BIN}"
    --ldd "${LDD_BIN}"
    --json
)
if [ "${VERIFY_ONLY}" -eq 0 ] || [ "${ARCH_EXPLICIT}" -eq 1 ]; then
    verify_args+=(--arch "${ARCH}")
fi
if [ "${VERIFY_TARGET_MODE}" = "root" ]; then
    verify_args+=(--root "${STAGE_ROOT}")
else
    verify_args+=(--deb "${DEB_PATH}" --dpkg-deb "${DPKG_DEB_BIN}")
fi
if [ -n "${BASE_CONFIG}" ]; then
    verify_args+=(--base-config "${BASE_CONFIG}")
fi
if [ -n "${LINUX_CONFIG}" ]; then
    verify_args+=(--linux-config "${LINUX_CONFIG}")
fi
if [ -n "${DESKTOP_VALIDATE_BIN}" ]; then
    verify_args+=(--desktop-file-validate "${DESKTOP_VALIDATE_BIN}")
fi
if [ "${NO_DESKTOP_VALIDATE}" -eq 1 ]; then
    verify_args+=(--no-desktop-file-validate)
fi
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
        echo "package-tauri-linux.sh: Linux .deb 校验失败（退出码 ${verify_rc}）：" >&2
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
    log_info "== package-tauri-linux.sh 通过（mode=${MODE} profile=${PROFILE} arch=${ARCH}）=="
fi
matchsticks_exit_guard_finish

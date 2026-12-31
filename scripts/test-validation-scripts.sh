#!/bin/bash
# 三端验证脚本的离线回归：结构断言、ss 样例与全 mock 的 validate-all 流程。
# 可由 validate-all.sh 自动发现；不会连接 SSH/GitHub，不会启动 App。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
ROOT="$PWD"
mkdir -p "$ROOT/.build"
WORK="$(mktemp -d "$ROOT/.build/validation-script-tests.XXXXXX")"
matchsticks_exit_guard_install 'rm -rf "$WORK"'
PASS=0
FAIL=0
ok() { echo "  ✓ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ✗ $1"; FAIL=$((FAIL + 1)); }
assert_contains() { # $1=描述 $2=文件 $3=文本
    if grep -Fq -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1"; fi
}
assert_absent() { # $1=描述 $2=文件 $3=文本
    if grep -Fq -- "$3" "$2" 2>/dev/null; then bad "$1"; else ok "$1"; fi
}
SHA="1111111111111111111111111111111111111111"
CHANGED_SHA="2222222222222222222222222222222222222222"
REMOTE_DIR="/tmp/matchsticks-driver-staion-validation.abc123"

make_fixture() { # $1=名称；向 stdout 输出临时夹具目录
    local dir="$WORK/$1"
    mkdir -p "$dir/scripts" "$dir/bin" "$dir/.github/workflows" "$dir/tmp" "$dir/app/node_modules"
    cp scripts/validate-all.sh scripts/validation_state.py scripts/exit-guard.sh scripts/build-tuning.sh "$dir/scripts/"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$dir/scripts/test-core.sh"
    printf '%s\n' '#!/bin/sh' 'printf "tauri-step-ran\n" >> "$VALIDATION_TEST_LOG"' 'exit 0' > "$dir/scripts/test-tauri-shell.sh"
    : > "$dir/Package.swift"
    printf '%s\n' "$SHA" > "$dir/head"
    printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' > "$dir/df.txt"
    printf '%s\n' '/dev/root 1000000 1000 2097152 1% /' >> "$dir/df.txt"
    printf '%s\n' 'tmpfs 1000000 1000 2097152 1% /tmp' >> "$dir/df.txt"
    printf '%s\n' 'name: Full validation (Windows)' > "$dir/.github/workflows/full-validation.yml"
    local step
    for step in test-ui test-icon test-icon-gate test-icon-geometry test-star-link test-update test-e2e; do
        printf '%s\n' '#!/bin/sh' 'exit 0' > "$dir/scripts/$step.sh"
    done
    cat > "$dir/scripts/test-auto-discovery.sh" <<'EOF'
#!/bin/bash
printf 'auto-discovered\n' >> "$VALIDATION_TEST_LOG"
# 后三行写到 stderr：一行普通输出，另两行长得像 bash 的报错但都不是本脚本自己的（作业通报、别的目录下同名脚本的报错）
echo "auto-discovered-stderr-marker" >&2
echo "scripts/test-auto-discovery.sh: line 9:  4242 Terminated: 15  some/background-job" >&2
echo "$PWD/scripts/test-core.sh: line 1: TYPO: unbound variable" >&2
EOF

    cat > "$dir/bin/git" <<'EOF'
#!/bin/bash
set -euo pipefail
printf 'git-prompt=%s\n' "${GIT_TERMINAL_PROMPT:-unset}" >> "$VALIDATION_TEST_LOG"
printf 'git\t%s\n' "$*" >> "$VALIDATION_TEST_LOG"
branch="${VALIDATION_TEST_BRANCH:-beta}"
case "$*" in
    'rev-parse --git-common-dir') echo "${VALIDATION_TEST_COMMON:-$PWD}" ;;
    'rev-parse --is-inside-work-tree') echo true ;;
    'status --porcelain') ;;
    'rev-parse --verify HEAD') cat "$VALIDATION_TEST_HEAD" ;;
    'rev-parse --abbrev-ref HEAD') echo "$branch" ;;
    'check-ref-format --branch '*) ;;
    "ls-remote --exit-code --heads origin refs/heads/$branch")
        printf '%s\trefs/heads/%s\n' "$VALIDATION_TEST_SHA" "$branch" ;;
    archive*) ;;
    *) echo "unexpected git args: $*" >&2; exit 44 ;;
esac
EOF

    cat > "$dir/bin/swift" <<'EOF'
#!/bin/bash
printf 'swift\t%s\n' "$*" >> "$VALIDATION_TEST_LOG"
EOF

    cat > "$dir/bin/ssh" <<'EOF'
#!/bin/bash
set -euo pipefail
printf 'ssh\t%s\n' "$*" >> "$VALIDATION_TEST_LOG"
if [ -n "${VALIDATION_TEST_SSH_OFFLINE:-}" ]; then
    exit 255
fi
if [[ "$*" == *'uname=$(uname -s)'* ]]; then
    printf '%s\n' 'uname=Linux' 'bash=/bin/bash' 'tar=/bin/tar' 'mktemp=/usr/bin/mktemp' 'swift=Swift version 6.4.2'
elif [[ "$*" == *'mktemp -d'* ]]; then
    printf '%s\n' "$VALIDATION_TEST_REMOTE_DIR"
elif [[ "$*" == *'df -Pk /tmp /'* ]]; then
    cat "$VALIDATION_TEST_DF"
elif [[ "$*" == *'tar -xf -'* ]]; then
    cat >/dev/null
elif [[ "$*" == *'scripts/test-core.sh'* ]]; then
    if [ -f bin/barrier ]; then bash bin/barrier Linux; fi
elif [[ "$*" == *'rm -rf --'* ]]; then
    :
else
    echo "unexpected ssh args: $*" >&2
    exit 45
fi
EOF

    cat > "$dir/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
printf 'gh\t%s\n' "$*" >> "$VALIDATION_TEST_LOG"
case "$*" in
    'auth status') ;;
    'workflow list '*) printf '.github/workflows/full-validation.yml\tactive\n' ;;
    'workflow run '*) touch "$PWD/dispatched"; echo 'https://example.invalid/actions/runs/2' ;;
    'run view '*)
        if [ -z "${VALIDATION_TEST_SKIP_WINDOWS:-}" ]; then
            printf '%s\tWindows · DSCoreTests\n' "$VALIDATION_TEST_SHA"
            printf 'timing\tWindows · DSCoreTests\t2026-12-28T19:50:35Z\t2026-12-28T19:50:38Z\t2026-12-28T20:20:28Z\n'
        fi
        if [ -z "${VALIDATION_TEST_SKIP_LINUX:-}" ]; then
            printf '%s\tLinux · DSCoreTests (approved fallback)\n' "$VALIDATION_TEST_SHA"
        fi ;;
    'run list '*)
        # 有 run-name 时，name 是提交标题。不能用它过滤工作流（#618）。
        case "$*" in
            *",workflowName,"*".workflowName,"*) ;;
            *) echo "必须查询并选择 workflowName" >&2; exit 47 ;;
        esac
        if [ -f bin/barrier ]; then bash bin/barrier Windows; fi
        if [ -f "$PWD/dispatched" ]; then
            printf '1\tpush\t%s\tcompleted/success\tbeta\tFull validation (Windows)\thttps://example.invalid/run/1\tfalse\n' "$VALIDATION_TEST_SHA"
            printf '3\tworkflow_dispatch\t%s\tcompleted/failure\tbeta\tFull validation (Windows)\thttps://example.invalid/run/3\n' "$VALIDATION_TEST_SHA"
            printf '2\tworkflow_dispatch\t%s\tcompleted/success\tbeta\tFull validation (Windows)\thttps://example.invalid/run/2\n' "$VALIDATION_TEST_SHA"
            exit 0
        fi
        if [ -n "${VALIDATION_TEST_CHANGE_ON_RUN_LIST:-}" ]; then
            printf '%s\n' "$VALIDATION_TEST_CHANGED_SHA" > "$VALIDATION_TEST_HEAD"
        fi
        printf '1\tpush\t%s\tcompleted/success\tbeta\tFull validation (Windows)\thttps://example.invalid/run/1\n' "$VALIDATION_TEST_SHA" ;;
    *) echo "unexpected gh args: $*" >&2; exit 46 ;;
esac
EOF

    local ttool
    for ttool in cargo node npx npm; do
        cat > "$dir/bin/$ttool" <<EOF_TOOL
#!/bin/bash
printf '${ttool}\\t%s\\n' "\$*" >> "\$VALIDATION_TEST_LOG"
exit 0
EOF_TOOL
    done
    printf '%s\n' '#!/bin/bash' 'case "$1" in 5|10|15) exit 0 ;; esac; /bin/sleep "$@"' > "$dir/bin/sleep"
    chmod +x "$dir/bin/"*
    printf '%s\n' "$dir"
}

# 只清导出的控制变量，不动 exit-guard 的非导出运行态；调用方在子壳里调用后再用 env 显式设夹具默认值与单例覆盖值。
clear_fixture_env() {
    local name
    for name in $(compgen -e MATCHSTICKS_DS_ || true) \
                $(compgen -e MATCHSTICKS_DMG_ || true) \
                $(compgen -e MATCHSTICKS_DRIVER_STAION_ || true); do
        unset "$name"
    done
    unset MATCHSTICKS_EXIT_GUARD_UNDER_TEST WINDOWS_REF
}

run_validation() { # $1=夹具目录；$2...=本用例显式覆盖的环境变量（KEY=VALUE，覆盖下方夹具默认值）
    local dir="$1" options=()
    shift
    case "${1:-}" in --fresh|--core|--stable) options=("$1"); shift ;; esac
    (
        cd "$dir"
        clear_fixture_env
        env \
            PATH="$dir/bin:$PATH" \
            MATCHSTICKS_DS_LINUX_SSH_HOST=fixture-host \
            MATCHSTICKS_DS_LINUX_SWIFT_BIN=/opt/swift/bin/swift \
            MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
            MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin \
            GIT_TERMINAL_PROMPT=1 \
            VALIDATION_TEST_HEAD="$dir/head" \
            VALIDATION_TEST_LOG="$dir/commands.log" \
            VALIDATION_TEST_DF="$dir/df.txt" \
            VALIDATION_TEST_SHA="$SHA" \
            VALIDATION_TEST_CHANGED_SHA="$CHANGED_SHA" \
            VALIDATION_TEST_REMOTE_DIR="$REMOTE_DIR" \
            TMPDIR="$dir/tmp" \
            ${@+"$@"} \
            bash scripts/validate-all.sh ${options[@]+"${options[@]}"} >"$dir/stdout" 2>&1
    )
}

echo "== 调度分级与持久化 =="
python3 -IB scripts/validation_batch_tests.py

# 模拟关机后恢复已到期的普通批次。Git 历史来自夹具，验证替身仅写本地标记。
timer_case="$WORK/timer"
mkdir -p "$timer_case/scripts" "$timer_case/bin"
cp scripts/{validate-beta.sh,validation_batch.py,validation_state.py,exit-guard.sh} "$timer_case/scripts/"
cat > "$timer_case/bin/git" <<'EOF'
#!/bin/bash
set -eu
case "$*" in
    'rev-parse --git-common-dir') echo "$PWD/.git" ;;
    'rev-parse --verify HEAD') echo "$TIMER_HEAD" ;;
    'status --porcelain') ;;
    'ls-remote --exit-code --heads origin refs/heads/beta') printf '%s\trefs/heads/beta\n' "$TIMER_HEAD" ;;
    'log --first-parent '*) printf '%s 12345\n%s 12344\n' "$TIMER_HEAD" "$TIMER_BASE" ;;
    'diff '*'--raw '*) printf ':100644 100644 0000000 1111111 M\0app/web/src/pages/MessagesPage.tsx\0' ;;
    'diff '*'-U0 '*) echo '+title' ;;
    *) exit 40 ;;
esac
EOF
chmod +x "$timer_case/bin/git"
cat > "$timer_case/scripts/validate-all.sh" <<'EOF'
#!/bin/bash
# #624 用信号触发标记，避免回归时卡在 wait。只对自己的测试替身发信号。
trap 'echo full >> "$PWD/ran"; exit 0' INT
kill -INT "$$"
exit 1
EOF
(
    cd "$timer_case"
    export PATH="$PWD/bin:$PATH" TIMER_HEAD="$SHA" TIMER_BASE="$CHANGED_SHA"
    python3 -IB - <<'PY'
import json, os
from pathlib import Path
p = Path(".git/matchsticks-validation-v1")
p.mkdir(parents=True)
(p / "beta.json").write_text(json.dumps(dict(
    head=os.environ["TIMER_HEAD"], base=os.environ["TIMER_BASE"],
    checked=os.environ["TIMER_HEAD"], checkout=os.getcwd(), count=1, due=26745,
    timer={"pid": 1, "start": "expired"})))
PY
    bash scripts/validate-beta.sh --watch </dev/null &
    wait "$!"
    bash scripts/validate-beta.sh --watch
    bash scripts/validate-beta.sh --status > status.json
)
assert_contains "到期计时任务纳入最新登记的 SHA" "$timer_case/status.json" "\"base\": \"$SHA\""
if [ "$(cat "$timer_case/ran")" = full ]; then ok "失效计时者恢复后到期仅全量一次"
else bad "计时任务触发次数有误"; fi
echo "== workflow：checkout 必须验证 PR 的精确 head，而非 merge ref =="
checkout_block="$(sed -n '/uses: actions\/checkout@/,/      - name:/p' .github/workflows/full-validation.yml)"
if grep -Fq 'ref: ${{ github.event.pull_request.head.sha || github.sha }}' <<< "$checkout_block"; then
    ok "checkout ref 使用 PR head SHA，非 PR 回退 github.sha"
else
    bad "checkout 缺少精确 ref：github.event.pull_request.head.sha || github.sha"
fi
# GitHub 只认固定的步骤级键；把动作输入（如 checkout 的 ref）写在步骤级会让整个 workflow
# 被判为 workflow file issue：任何事件都不产生 job（PR 也没有 check），Windows 端形同未运行。
echo "== workflow：步骤级只允许 GitHub Actions 认可的键；动作输入（checkout 的 ref）必须在 with: 之下 =="
step_key_violations="$(awk '
    /^[^ \t#]/ { steps_indent = -1 }
    match($0, /^ *steps:[ \t]*$/) { steps_indent = match($0, /[^ ]/) - 1; step_indent = -1; next }
    steps_indent < 0 { next }
    {
        if (!match($0, /[^ ]/)) next
        indent = RSTART - 1
        if (indent <= steps_indent || substr($0, RSTART, 1) == "#") next
        if (indent == steps_indent + 2 && substr($0, indent + 1, 2) == "- ") {
            step_indent = indent
            key = substr($0, indent + 3)
        } else if (step_indent >= 0 && indent == step_indent + 2) {
            key = substr($0, RSTART)
        } else {
            next
        }
        sub(/:.*/, "", key)
        if (key !~ /^(name|id|if|uses|run|shell|working-directory|env|with|continue-on-error|timeout-minutes)$/) print NR ": " key
    }' .github/workflows/full-validation.yml)"
if [ -z "$step_key_violations" ]; then
    ok "步骤级键均在 GitHub Actions 允许集合内"
else
    bad "步骤级出现未知键，GitHub 判 workflow file issue、整个 workflow 不运行：$step_key_violations"
fi
if awk '
    {
        if (prev_is_with) {
            match(prev, /^ */); w = RLENGTH
            match($0, /^ */); n = RLENGTH
            if (n == w + 2 && $0 ~ /^ *ref: \$\{\{ github\.event\.pull_request\.head\.sha \|\| github\.sha \}\}[ \t]*$/) ok = 1
        }
        prev = $0
        prev_is_with = (prev ~ /^ *with:[ \t]*$/)
    }
    END { exit ok ? 0 : 1 }' <<< "$checkout_block"; then
    ok "checkout 的 ref 作为 with: 输入传入（紧随 with: 之下）"
else
    bad "checkout 的 ref 不是 with: 输入（写在步骤级会被 GitHub 拒绝）"
fi
# windows-2025 标签 2026-11-24 实测已切到 VS 2026 镜像（windows-2025-vs2026）：写死 VS 年份/版本路径会让
# vcvarsall.bat 找不到。Visual Studio 一律经镜像自带的 vswhere 定位；Swift 的 Windows SDK 由同一安装器装到
# <安装根>\Platforms\<版本>\Windows.platform\Developer\SDKs\Windows.sdk 并写入 SDKROOT 环境变量，当前进程
# 不会刷新，必须从注册表读或按安装布局找（旧实现只找 <root>\usr\Platforms，永远找不到）。
echo "== workflow：Visual Studio 经 vswhere 定位；SDKROOT 取自安装器写入的环境或安装布局 =="
if grep -Eq 'Microsoft Visual Studio\\[0-9]{4}\\' .github/workflows/full-validation.yml; then
    bad "写死了 Visual Studio 年份/版本的安装路径（runner 镜像换 VS 版本即 vcvarsall.bat 找不到）"
else
    ok "未写死 Visual Studio 年份/版本安装路径"
fi
assert_contains "用镜像自带的 vswhere 定位 Visual Studio" .github/workflows/full-validation.yml 'vswhere.exe'
assert_contains "vswhere 要求 x64 C++ 工具集并取 installationPath" .github/workflows/full-validation.yml \
    '-requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath'
assert_contains "构建步骤调用定位到的 vcvarsall（经 GITHUB_ENV 传出）" .github/workflows/full-validation.yml \
    'call "%VCVARSALL%" x64'
assert_contains "SDKROOT 从安装器写入的环境读取" .github/workflows/full-validation.yml \
    "GetEnvironmentVariable('SDKROOT'"
assert_contains "SDKROOT 回退到安装布局 Platforms\…\Windows.sdk" .github/workflows/full-validation.yml \
    'Windows.platform\Developer\SDKs\Windows.sdk'
# 安装器写进注册表的目录属性带末尾反斜杠（…\Windows.sdk\）：导出前统一去掉。
assert_contains "SDKROOT 导出前去掉末尾反斜杠" .github/workflows/full-validation.yml ".TrimEnd('\')"
# SwiftPM 的清单编译在 Windows 上可能无任何诊断地非零退出（日志只剩「Invalid manifest」「Missing or empty
# JSON output」）；test-core.sh 失败后必须补打 verbose 输出与最小编译/运行探针，并且仍以非零码退出。
assert_contains "test-core 成功即以 0 退出，失败才进入诊断分支" .github/workflows/full-validation.yml \
    'scripts/test-core.sh && exit /b 0'
assert_contains "诊断分支输出 verbose SwiftPM" .github/workflows/full-validation.yml 'swift build --verbose --product DSCoreTests'
assert_contains "诊断分支编译并运行最小 Foundation 程序" .github/workflows/full-validation.yml 'msds-hello.exe'
# 新编译出的可执行文件（SwiftPM 清单程序、DSCoreTests.exe）在运行期需要安装器放在
# <安装根>\Runtimes\<版本>\usr\bin 的 swiftCore.dll 与 VC++ 运行库；安装器只把该目录追加进用户 PATH，
# 当前进程看不到。不把它加进 PATH，可执行文件一启动就是 STATUS_DLL_NOT_FOUND（0xC0000135）。
assert_contains "定位运行期目录 Runtimes\…\usr\bin" .github/workflows/full-validation.yml 'Runtimes\$toolchainVersion\usr\bin'
assert_contains "运行期目录校验 swiftCore.dll 存在" .github/workflows/full-validation.yml "'swiftCore.dll'"
assert_contains "运行期目录经 GITHUB_ENV 传出" .github/workflows/full-validation.yml 'SWIFT_RUNTIME_BIN='
assert_contains "构建步骤把运行期目录加进 PATH" .github/workflows/full-validation.yml \
    'set "PATH=%SWIFT_ROOT%\bin;%SWIFT_RUNTIME_BIN%;%PATH%"'
build_block="$(sed -n '/- name: Build and run DSCoreTests (native Winsock, Git Bash)/,/- name: Coverage/p' .github/workflows/full-validation.yml | sed '$d')"
build_last_line="$(printf '%s\n' "$build_block" | grep -v -E '^[[:space:]]*$' | tail -1 | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
if [ "$build_last_line" = "exit /b 1" ]; then
    ok "构建步骤以 exit /b 1 收尾（失败不被诊断分支吞掉）"
else
    bad "构建步骤没有以 exit /b 1 收尾（实际最后一行：${build_last_line}）"
fi

echo "== workflow：Linux fallback 仅在明确批准后运行 =="
assert_contains "Linux job 存在" .github/workflows/full-validation.yml 'linux-core:'
assert_contains "workflow_dispatch 输入明确写允许" .github/workflows/full-validation.yml "github.event.inputs.linux_approval == '允许'"
assert_contains "PR 仅在批准提交信息下触发 Linux fallback" .github/workflows/full-validation.yml \
    "github.event.pull_request.head_commit.message, '允许使用 GitHub Linux 验证'"
assert_contains "Linux fallback 使用 GitHub 托管 Ubuntu" .github/workflows/full-validation.yml 'runs-on: ubuntu-24.04'
assert_contains "云端结果不冒充实体验证" .github/workflows/full-validation.yml '不冒充实体 SSH 主机验证'
assert_contains "Linux fallback 通过 GITHUB_PATH 追加 Swift 工具链目录（#613）" .github/workflows/full-validation.yml '>> "$GITHUB_PATH"'
assert_absent "Linux fallback 不得用 env.PATH 覆写系统 PATH（#613）" .github/workflows/full-validation.yml '${{ env.PATH }}'

echo "== test-core：ss UDP 样例只按 Local Address:Port（第 4 列）过滤 =="
ss_sample="UNCONN 0      0                                 0.0.0.0:4000 0.0.0.0:1150
UNCONN 0      0                               127.0.0.1:323  0.0.0.0:*
UNCONN 0      0                                    [::]:1110 [::]:*
UNCONN 0      0      [fe80::452f:1aad:8a3e:3f3c]%wlp1s0:1150     [::]:*"
ss_expected="UNCONN 0      0                                    [::]:1110 [::]:*
UNCONN 0      0      [fe80::452f:1aad:8a3e:3f3c]%wlp1s0:1150     [::]:*"
ss_status=0
ss_actual="$(printf '%s\n' "$ss_sample" | bash scripts/test-core.sh --filter-ss)" || ss_status=$?
if [ "$ss_status" -eq 0 ] && [ "$ss_actual" = "$ss_expected" ]; then
    ok "保留本地 1150/1110（含 IPv6），忽略本地 4000 与 Peer 1150"
else
    bad "ss UDP 过滤结果错误（退出码 ${ss_status}）：$ss_actual"
fi
assert_contains "ports_busy 复用 ss UDP 过滤器" scripts/test-core.sh 'ss -Hlun 2>/dev/null || true; } | ss_udp_filter'

echo "== test-port-lock：无 .build 的隔离目录可独立运行 =="
port_lock_case="$WORK/port-lock-clean-tree"
mkdir -p "$port_lock_case/scripts"
cp scripts/exit-guard.sh scripts/port-lock.sh scripts/test-port-lock.sh \
    scripts/test-core.sh scripts/test-e2e.sh scripts/test-update.sh \
    scripts/test-tauri-shell.sh scripts/test-background-performance.sh \
    "$port_lock_case/scripts/"
if [ -e "$port_lock_case/.build" ]; then
    bad "port-lock 隔离夹具不应预先包含 .build"
elif (cd "$port_lock_case" && clear_fixture_env \
    && MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin \
    bash scripts/test-port-lock.sh >run.log 2>&1); then
    ok "test-port-lock 在无 .build 的隔离目录中通过"
else
    bad "test-port-lock 在无 .build 的隔离目录中失败：$(cat "$port_lock_case/run.log")"
fi

# test-core.sh 离线夹具：桩 swift / 桩 DSCoreTests 可执行文件。
# 桩 runner 支持探针（0 匹配与单个已知套件），主运行输出由 MOCK_CORE_MAIN_MODE 控制。
make_core_runner_mock() { # $1=输出文件路径
    cat > "$1" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ -n "${VALIDATION_TEST_CORE_LOG:-}" ]; then
    printf 'swift' >> "$VALIDATION_TEST_CORE_LOG"
    printf '|%s' "$@" >> "$VALIDATION_TEST_CORE_LOG"
    printf '\n' >> "$VALIDATION_TEST_CORE_LOG"
fi
for arg in "$@"; do
    if [ "$arg" = "--release" ]; then
        echo "error: Unknown option '--release'" >&2
        exit 64
    fi
done
if [ "${1:-}" = "--version" ]; then
    echo "Swift version 6.0 (fixture)"
    exit 0
fi
if [ "${1:-}" = "build" ] && [ "${2:-}" = "--show-bin-path" ]; then
    printf '%s\n' "$VALIDATION_TEST_CORE_BIN"
    exit 0
fi
if [ "${1:-}" = "build" ]; then
    exit 0
fi
filter="${MATCHSTICKS_DRIVER_STAION_TEST_ONLY-}"
if [ "$filter" = "__mds_zero_match_probe_428__" ]; then
    printf 'DSCore 协议回归测试\n\n1 checks, 0 failures\n'
    exit "${MOCK_ZERO_PROBE_RC:-1}"
fi
if [ "$filter" = "controlPacketGoldenMin" ]; then
    if [ -n "${MOCK_ONE_PROBE_BAD:-}" ]; then
        printf 'DSCore 协议回归测试\n\n1 checks, 1 failures\n'
        exit 1
    fi
    printf 'DSCore 协议回归测试\n  PASS  controlPacketGoldenMin\n\n2 checks, 0 failures\n'
    exit 0
fi
if [ -n "${VALIDATION_TEST_CORE_LOG:-}" ]; then
    printf 'MAIN_RAN filter=%s\n' "$filter" >> "$VALIDATION_TEST_CORE_LOG"
fi
case "${MOCK_CORE_MAIN_MODE:-ok-full}" in
    ok-full)
        for ((i = 1; i <= 240; i++)); do echo "  PASS  suite$i"; done
        printf '\n16500 checks, 0 failures\n'
        exit 0 ;;
    ok-filtered)
        printf '  PASS  controlPacketGoldenMin\n\n2 checks, 0 failures\n'
        exit 0 ;;
    fake-one-check)
        printf 'DSCore 协议回归测试\n\n1 checks, 0 failures\n'
        exit 0 ;;
    no-summary)
        printf '  PASS  suite1\n'
        exit 0 ;;
    low-checks)
        for ((i = 1; i <= 5; i++)); do echo "  PASS  suite$i"; done
        printf '\n20 checks, 0 failures\n'
        exit 0 ;;
    failed-run)
        printf '  FAIL  suite1\n\n100 checks, 2 failures\n'
        exit 7 ;;
esac
exit 0
EOF
    chmod +x "$1"
}

make_core_fixture() { # $1=夹具目录
    local dir="$1"
    mkdir -p "$dir/scripts" "$dir/bin" "$dir/tmp" "$dir/mock-bin"
    cp scripts/test-core.sh scripts/exit-guard.sh scripts/test-exit-guard.sh "$dir/scripts/"
    cat > "$dir/scripts/port-lock.sh" <<'EOF'
matchsticks_test_port_lock_acquire() { :; }
matchsticks_test_port_lock_release() { :; }
EOF
    make_core_runner_mock "$dir/bin/swift"
    cat > "$dir/mock-bin/DSCoreTests" <<'EOF'
#!/bin/bash
if [ "${1:-}" = --filter ]; then echo scripts/test-core.sh >&2; exit 64; fi
exec "$(dirname "$0")/../bin/swift" run DSCoreTests
EOF
    chmod +x "$dir/mock-bin/DSCoreTests"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$dir/bin/lsof"
    chmod +x "$dir/bin/"*
}

run_core_fixture() { # $1=目录 $2=模式（exec- 前缀走可执行文件分支）$3=TEST_ONLY（__UNSET__ 表示不设）；$4... 透传
    local dir="$1" mode="$2" filter="$3"
    shift 3
    local bin_dir="$dir/no-binary"
    case "$mode" in
        exec-*) bin_dir="$dir/mock-bin"; mode="${mode#exec-}" ;;
    esac
    mkdir -p "$dir/tmp"
    (
        cd "$dir" || exit 1
        clear_fixture_env
        if [ "$filter" = "__UNSET__" ]; then
            env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY \
                PATH="$dir/bin:$PATH" TMPDIR="$dir/tmp" \
                VALIDATION_TEST_CORE_LOG="$dir/swift.log" VALIDATION_TEST_CORE_BIN="$bin_dir" \
                MOCK_CORE_MAIN_MODE="$mode" MOCK_ZERO_PROBE_RC="${MOCK_ZERO_PROBE_RC:-1}" \
                MOCK_ONE_PROBE_BAD="${MOCK_ONE_PROBE_BAD:-}" \
                MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
                bash scripts/test-core.sh "$@"
        else
            env MATCHSTICKS_DRIVER_STAION_TEST_ONLY="$filter" \
                PATH="$dir/bin:$PATH" TMPDIR="$dir/tmp" \
                VALIDATION_TEST_CORE_LOG="$dir/swift.log" VALIDATION_TEST_CORE_BIN="$bin_dir" \
                MOCK_CORE_MAIN_MODE="$mode" MOCK_ZERO_PROBE_RC="${MOCK_ZERO_PROBE_RC:-1}" \
                MOCK_ONE_PROBE_BAD="${MOCK_ONE_PROBE_BAD:-}" \
                MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
                bash scripts/test-core.sh "$@"
        fi
    ) >"$dir/stdout" 2>&1
}

echo "== test-core：--release 转换为 SwiftPM 的 -c release =="
core_dir="$WORK/test-core-release"
make_core_fixture "$core_dir"
core_status=0
run_core_fixture "$core_dir" ok-full __UNSET__ --release || core_status=$?
if [ "$core_status" -eq 0 ]; then
    ok "Release 参数经桩运行成功"
else
    bad "Release 参数经桩运行失败（退出码 ${core_status}）：$(cat "$core_dir/stdout")"
fi
assert_contains "CLI 构建收到 -c release" "$core_dir/swift.log" \
    'swift|build|--product|MatchSticksDriverStaionCLI|-c|release'
assert_contains "DSCoreTests 构建收到 -c release" "$core_dir/swift.log" \
    'swift|build|--product|DSCoreTests|-c|release'
assert_contains "show-bin-path 收到 -c release" "$core_dir/swift.log" \
    'swift|build|--show-bin-path|-c|release'
assert_contains "swift run DSCoreTests 收到 -c release" "$core_dir/swift.log" \
    'swift|run|DSCoreTests|-c|release'
assert_absent "SwiftPM 不再收到原始 --release" "$core_dir/swift.log" '|--release'
assert_contains "test-core 在构建之前先跑退出状态保护的回归（#386）" "$core_dir/stdout" 'exit-guard 回归全部通过'

echo "== test-core：结果行与全量下限防假绿（#428）=="
# 上方 --release 用例已完整验证过真实 scripts/test-exit-guard.sh；本节 14 个过滤/汇总/探针边界复用同一夹具，
# 替换夹具内 test-exit-guard.sh 为轻桩，避免重复跑 14 遍完全相同的 8s 退出保护套（下方环境变量泄漏用例仍跑真实套）。
printf '%s\n' '#!/bin/bash' 'echo "exit-guard 回归全部通过（fixture）"' > "$core_dir/scripts/test-exit-guard.sh"
chmod +x "$core_dir/scripts/test-exit-guard.sh"
core_case_status() { # $1=模式 $2=过滤值 $3=描述 $4=期望（ok | nonzero）
    local mode="$1" filter="$2" desc="$3" expected="$4"
    : > "$core_dir/swift.log"
    local rc=0
    run_core_fixture "$core_dir" "$mode" "$filter" || rc=$?
    if { [ "$expected" = ok ] && [ "$rc" -eq 0 ]; } || { [ "$expected" = nonzero ] && [ "$rc" -ne 0 ]; }; then
        ok "${desc}（rc=${rc}）"
    else
        bad "${desc}（期望 ${expected}，实际 rc=${rc}）：$(tail -n 8 "$core_dir/stdout")"
    fi
}

core_case_status ok-full __UNSET__ "不设过滤时全量结果正常通过" ok
core_case_status ok-full "" "空串过滤按全量处理并通过" ok
core_case_status ok-full "   " "纯空白过滤按全量处理并通过" ok
core_case_status fake-one-check __UNSET__ "不设过滤却只有「1 checks, 0 failures」判失败（#428 原样）" nonzero
core_case_status fake-one-check "" "空串过滤跑出「1 checks, 0 failures」判失败" nonzero
core_case_status fake-one-check "   " "纯空白过滤跑出「1 checks, 0 failures」判失败" nonzero
core_case_status ok-filtered "controlPacketGoldenMin" "非空过滤命中少量套件时不套全量下限" ok
core_case_status fake-one-check "__mds_no_such_suite__" "非空过滤 0 套件匹配即使退出 0 也判失败" nonzero
core_case_status no-summary __UNSET__ "有 PASS 行但缺结果行判失败" nonzero
core_case_status low-checks __UNSET__ "全量 checks 低于下限判失败" nonzero
core_case_status failed-run __UNSET__ "runner 非零退出时失败不被吞掉（swift run 分支）" nonzero
core_case_status exec-failed-run __UNSET__ "runner 非零退出时失败不被 tee 吞掉（可执行文件分支）" nonzero
core_case_status exec-ok-full __UNSET__ "可执行文件分支全量正常通过" ok

MOCK_ZERO_PROBE_RC=0 core_case_status exec-ok-full __UNSET__ "0 匹配却退出 0 的坏 runner 被探针拦截且不跑主测试" nonzero
assert_absent "0 匹配探针坏 runner 不进入主测试运行" "$core_dir/swift.log" 'MAIN_RAN'

MOCK_ONE_PROBE_BAD=1 core_case_status exec-ok-full __UNSET__ "已知套件探针失败的坏 runner 被探针拦截且不跑主测试" nonzero
assert_absent "已知套件探针失败时不进入主测试运行" "$core_dir/swift.log" 'MAIN_RAN'

if [ -z "$(ls -A "$core_dir/tmp")" ]; then
    ok "test-core 临时运行日志在成功与失败路径均已清理"
else
    bad "test-core 临时运行日志有残留：$(ls -A "$core_dir/tmp" | tr '\n' ' ')"
fi

echo "== DSCoreTests：@testable import 必须在 #if DEBUG 下（Release 打包构建防回归，#484）=="
# build-app.sh 的不带 --product universal release 构建会连带编 DSCoreTests，而 Release 下 DSCore 不带 -enable-testing；
# 任何裸 @testable 都会让 build-app.sh 与 test-update.sh 编不过（f96f8a8 后 #437 的 4497c51 再次踩中）。
cat > "$WORK/testable-debug-guard.py" <<'PY'
import glob
import os
import sys

root = sys.argv[1]
violations = []
scanned = 0
for path in sorted(glob.glob(os.path.join(root, "*.swift"))):
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().splitlines()
    for idx, line in enumerate(lines):
        stripped = line.strip()
        if not stripped.startswith("@testable") or "import" not in stripped:
            continue
        scanned += 1
        prev = lines[idx - 1].strip() if idx > 0 else ""
        if prev != "#if DEBUG":
            violations.append("%s:%d（上一行是 %r，不是 #if DEBUG）" % (os.path.basename(path), idx + 1, prev))
if scanned == 0:
    print("一个 @testable import 都没扫到，扫描规则失效", file=sys.stderr)
    sys.exit(2)
print("扫描了 %d 处 @testable import" % scanned)
for item in violations:
    print("未包 #if DEBUG：%s" % item)
sys.exit(1 if violations else 0)
PY
guard_status=0
python3 "$WORK/testable-debug-guard.py" Tests/DSCoreTests > "$WORK/testable-guard.out" 2>&1 || guard_status=$?
if [ "$guard_status" -eq 0 ]; then
    ok "DSCoreTests 全部 @testable import 均在 #if DEBUG 下（$(tail -n 1 "$WORK/testable-guard.out")）"
else
    bad "DSCoreTests 存在未包 #if DEBUG 的 @testable import（退出码 ${guard_status}）：$(tr '\n' ' ' < "$WORK/testable-guard.out")"
fi
# 阳性对照：已知坏样例必须被扫描器抓到，防空断言假绿
mkdir -p "$WORK/testable-guard-sample"
printf 'import Foundation\n@testable import DSCore\n' > "$WORK/testable-guard-sample/Bad.swift"
if python3 "$WORK/testable-debug-guard.py" "$WORK/testable-guard-sample" >/dev/null 2>&1; then
    bad "@testable 扫描器漏掉了已知裸用样例"
else
    ok "@testable 扫描器能抓到已知裸用样例"
fi

echo "== validate-all：固定 SHA、磁盘预检、缓存隔离、PATH 与自动发现 =="
case_dir="$(make_fixture full)"
if run_validation "$case_dir"; then
    ok "全 mock 三端流程通过"
else
    bad "全 mock 三端流程失败：$(cat "$case_dir/stdout")"
fi
assert_contains "Mac 前固定并禁止 git 终端凭据提示" "$case_dir/commands.log" 'git-prompt=0'
assert_contains "Linux 归档使用显式固定 SHA" "$case_dir/commands.log" "git	archive --format=tar $SHA"
assert_absent "Linux 不归档可变 HEAD" "$case_dir/commands.log" 'git	archive --format=tar HEAD'
assert_contains "远端 PATH 前置已验证的 Swift bin" "$case_dir/commands.log" "PATH='/opt/swift/bin':\$PATH"
assert_contains "SwiftPM cache 指向本次远端目录" "$case_dir/commands.log" "SWIFTPM_CACHE_PATH='$REMOTE_DIR/swiftpm-cache'"
assert_contains "manifest cache 固定在本次包的 build 目录" "$case_dir/commands.log" 'SWIFTPM_MANIFEST_CACHE=local'
assert_contains "Clang module cache 指向本次远端目录" "$case_dir/commands.log" "CLANG_MODULE_CACHE_PATH='$REMOTE_DIR/clang-module-cache'"
assert_contains "全部 test-*.sh 仍自动发现并执行" "$case_dir/commands.log" 'auto-discovered'
assert_contains "Mac 脚本的 stderr 照常透传" "$case_dir/stdout" 'auto-discovered-stderr-marker'
assert_contains "清单中的 test-tauri-shell 空壳被执行" "$case_dir/commands.log" 'tauri-step-ran'
assert_contains "commands.log 以制表符分隔命令名（工具断言阳性对照）" "$case_dir/commands.log" $'git\t'
assert_absent "预检只静态查 cargo 而不执行它" "$case_dir/commands.log" $'cargo\t'
assert_absent "预检只静态查 node/npx 而不执行它们" "$case_dir/commands.log" $'node\t'
assert_absent "预检不自动调用 npm" "$case_dir/commands.log" $'npm\t'
# 下面两条先证明两行对照确实到了 validate-all 的输出里；「全 mock 三端流程通过」才说明它们没被当成被吞掉的错误
assert_contains "对照：作业被信号结束的通报确实在输出里" "$case_dir/stdout" '4242 Terminated: 15'
assert_contains "对照：别的目录下同名脚本的报错确实在输出里" "$case_dir/stdout" 'TYPO: unbound variable'
if [ -z "$(ls -A "$case_dir/tmp")" ]; then
    ok "stderr 副本的临时目录跑完不残留"
else
    bad "stderr 副本的临时目录有残留：$(ls -A "$case_dir/tmp" | tr '\n' ' ')"
fi

echo "== #599：三端屏障、跨工作树订阅、取消与失败传播 =="
# 三个端都报到后才放行；按串行执行必然超时。两个独立夹具仅共享 Git 元数据目录。
wait_for_text() {
    local n=0
    while ! grep -Fq "$2" "$1" 2>/dev/null; do
        [ "$n" -lt 160 ] || return 1
        sleep 0.1
        n=$((n + 1))
    done
}
for outcome in success failure cancel; do
    a="$(make_fixture "leader-$outcome")"
    b="$(make_fixture "subscriber-$outcome")"
    printf '%s\n' 'bash bin/barrier Mac' > "$a/scripts/test-core.sh"
    cat > "$a/bin/barrier" <<'EOF'
#!/bin/bash
set -eu
touch "$1.ready"
# 失败或取消故意发生在释放之前或之后。
for i in {1..200}; do
    if [ -f Mac.ready ] && [ -f Linux.ready ] && [ -f Windows.ready ] && [ -f release ]; then
        if [ "$1" = Linux ] && [ -f fail-linux ]; then exit 31; fi
        exit 0
    fi
    sleep 0.1
done
exit 32
EOF
    if [ "$outcome" = failure ]; then touch "$a/fail-linux"; fi
    run_validation "$a" "VALIDATION_TEST_COMMON=$a" &
    leader=$!
    if wait_for_text "$a/stdout" '本轮 full 验证'; then
        run_validation "$b" "VALIDATION_TEST_COMMON=$a" "PATH=$a/bin:$PATH" &
        subscriber=$!
        wait_for_text "$b/stdout" '订阅进行中' || bad "订阅未发生 $outcome"
        for platform in Mac Linux Windows; do
            until_count=0
            while [ ! -e "$a/$platform.ready" ] && [ "$until_count" -lt 100 ]; do
                sleep 0.1
                until_count=$((until_count + 1))
            done
            [ -e "$a/$platform.ready" ] || bad "$platform 未到达并行屏障"
        done
        if [ "$outcome" = cancel ] && grep -Fq "订阅进行中" "$b/stdout"; then
            # 只向这个夹具自己创建的 Bash 持有者发 TERM。
            owner="$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["pid"])' "$a"/matchsticks-validation-v1/*/owner.json)"
            kill -TERM "$owner" || bad "未能取消夹具"
        else
            touch "$a/release"
        fi
        lead_rc=0; follow_rc=0
        wait "$leader" || lead_rc=$?
        wait "$subscriber" || follow_rc=$?
        if [ "$outcome" = success ]; then
            if [ "$lead_rc" = 0 ] && [ "$follow_rc" = 0 ]; then
                ok "三端通过同一同步屏障，两个工作树共享结果"
            else
                bad "屏障或订阅失败 $lead_rc/$follow_rc $(tail -n 5 "$a/stdout")"
            fi
            assert_contains "记录 Mac 步骤耗时" "$a/stdout" 'Mac scripts/test-core.sh 耗时'
            assert_contains "订阅者收到原始汇总" "$b/stdout" "三端 commit 一致：$SHA"
        else
            if [ "$lead_rc" != 0 ] && [ "$follow_rc" != 0 ]; then
                ok "失败或取消同时传给订阅者 $outcome"
            else
                bad "错误放行 $outcome $lead_rc/$follow_rc"
            fi
            assert_absent "失败不可产生通过证据" "$b/stdout" '三端 commit 一致'
        fi
        assert_absent "订阅者不再启动 Mac" "$b/commands.log" $'swift\tbuild'
        assert_absent "订阅者不再归档" "$b/commands.log" $'git\tarchive'
        assert_absent "订阅者不触发 Actions" "$b/commands.log" $'gh\tworkflow run'
        assert_contains "只清理自己的远端目录" "$a/commands.log" "fixture-host rm -rf -- '$REMOTE_DIR'"
    else
        wait "$leader" || true
        bad "调度夹具未启动"
    fi
done
case_dir="$(make_fixture filter-refused)"
if run_validation "$case_dir" MATCHSTICKS_DRIVER_STAION_TEST_ONLY=single; then
    bad "过滤后的结果被当作全量"
else
    assert_contains "拒绝外部过滤器" "$case_dir/stdout" "拒绝过滤"
fi

case_dir="$(make_fixture no-windows)"
if run_validation "$case_dir" VALIDATION_TEST_SKIP_WINDOWS=1; then
    bad "漏跑 Windows 作业仍然通过"
else
    assert_contains "核对实际 Windows 作业" "$case_dir/stdout" '缺少实际通过的 Windows 作业'
fi

case_dir="$(make_fixture core-only)"
rm -rf "$case_dir/app/node_modules"
printf '%s\n' 'echo CORE_RAN >> "$VALIDATION_TEST_LOG"' > "$case_dir/scripts/test-core.sh"
run_validation "$case_dir" --core || bad "核心专项失败"
assert_contains "核心专项跑 Mac 核心" "$case_dir/commands.log" "CORE_RAN"
assert_contains "核心专项跑实体归档" "$case_dir/commands.log" "git"$'\t'"archive --format=tar $SHA"
assert_contains "核心专项查 Windows" "$case_dir/commands.log" "gh"$'\t'"run view 1"
assert_absent "已识别自定义标题的 push，不再触发工作流" "$case_dir/commands.log" "workflow run"
assert_contains "报告 Actions 排队与执行时间边界" "$case_dir/stdout" '创建 2026-12-28T19:50:35Z · 开始 2026-12-28T19:50:38Z · 完成 2026-12-28T20:20:28Z'
assert_absent "核心专项不启动 Tauri" "$case_dir/commands.log" "tauri-step-ran"
assert_contains "核心专项明确标注不可当全量" "$case_dir/stdout" "非全量验收"

for mode in --fresh --stable; do
    case_dir="$(make_fixture "new-$mode")"
    run_validation "$case_dir" "$mode" || bad "$mode 独立复验未通过"
    assert_contains "$mode 新 dispatch" "$case_dir/commands.log" "gh"$'\t'"workflow run"
    assert_contains "$mode 验证新作业" "$case_dir/commands.log" "gh"$'\t'"run view 2"
    assert_absent "$mode 不复用旧作业" "$case_dir/commands.log" "gh"$'\t'"run view 1"
done

echo "== validate-all：下级脚本失败、或者把 bash 报的错吞掉，整轮都必须失败（#386）=="
case_dir="$(make_fixture step-fails)"
printf '%s\n' '#!/bin/bash' 'echo "step-stderr-before-failure" >&2' 'exit 7' > "$case_dir/scripts/test-auto-discovery.sh"
if run_validation "$case_dir"; then
    bad "下级脚本以非零退出，validate-all 仍然通过"
else
    ok "下级脚本以非零退出时 validate-all 失败"
fi
assert_contains "失败说明点名失败的脚本" "$case_dir/stdout" 'scripts/test-auto-discovery.sh 失败'
assert_contains "失败脚本的 stderr 照常透传" "$case_dir/stdout" 'step-stderr-before-failure'
if grep -E -q '^  Mac +失败 ' "$case_dir/stdout"; then
    ok "汇总里 Mac 记为失败"
else
    bad "汇总里没有把 Mac 记为失败：$(grep -E '^  Mac ' "$case_dir/stdout")"
fi
assert_absent "Mac 失败时不得报告全绿" "$case_dir/stdout" "三端 commit 一致"
if [ -z "$(ls -A "$case_dir/tmp")" ]; then
    ok "失败路径上 stderr 副本的临时目录也不残留"
else
    bad "失败路径上 stderr 副本的临时目录有残留：$(ls -A "$case_dir/tmp" | tr '\n' ' ')"
fi

echo "== validate-all：自动发现数到的脚本少于必需清单时，预检就停（不带着残缺的清单往下跑）=="
case_dir="$(make_fixture discovery-broken)"
# 让夹具里的发现这一步自己出错（换成匹配不到任何文件的模式），其余照旧
python3 -I - "$case_dir/scripts/validate-all.sh" <<'PYX'
import io, sys
p = sys.argv[1]
s = io.open(p, encoding="utf-8").read()
old = 'for path in scripts/test-*.sh; do'
assert s.count(old) == 1, s.count(old)
io.open(p, "w", encoding="utf-8").write(s.replace(old, 'for path in scripts/test-zz-*.sh; do'))
PYX
if run_validation "$case_dir"; then
    bad "自动发现数到 0 个脚本，validate-all 仍然通过"
else
    ok "自动发现数到的脚本少于必需清单时 validate-all 预检失败"
fi
assert_contains "预检说明指出清单不完整" "$case_dir/stdout" '清单不完整，不继续'
assert_absent "这时一个 Mac 测试都不跑" "$case_dir/commands.log" 'auto-discovered'

case_dir="$(make_fixture step-swallows-error)"
cat > "$case_dir/scripts/test-auto-discovery.sh" <<'EOF'
#!/bin/bash
# 模拟展开错误出在 "$(...)" 里时的下场（各版本 bash 都这样）：bash 报了错，脚本却接着跑到末尾、以 0 退出
echo 'scripts/test-auto-discovery.sh: line 4: TYPO_A: unbound variable' >&2
exit 0
EOF
if run_validation "$case_dir"; then
    bad "下级脚本以 0 退出却留下 bash 报的错，validate-all 仍然通过"
else
    ok "下级脚本以 0 退出却留下 bash 报的错时 validate-all 失败"
fi
assert_contains "失败说明指出错误被吞掉" "$case_dir/stdout" '错误被吞掉了'
assert_contains "被吞掉的那一行跟着打印出来" "$case_dir/stdout" 'TYPO_A: unbound variable'
assert_absent "吞错时不得报告全绿" "$case_dir/stdout" "三端 commit 一致"

echo "== validate-all：磁盘空间不足时明确失败，不归档也不跑 Linux 测试 =="
case_dir="$(make_fixture low-disk)"
printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' > "$case_dir/df.txt"
printf '%s\n' '/dev/root 1000000 1000 675840 61% /' >> "$case_dir/df.txt"
printf '%s\n' 'tmpfs 1000000 1000 2097152 1% /tmp' >> "$case_dir/df.txt"
if run_validation "$case_dir"; then
    bad "根分区空间不足仍然通过"
else
    ok "根分区空间不足时失败"
fi
assert_contains "失败说明包含可用空间与未运行测试" "$case_dir/stdout" '未运行 DSCoreTests'
assert_absent "空间不足时不执行 git archive" "$case_dir/commands.log" 'git	archive'
assert_absent "空间不足时不执行远端 test-core" "$case_dir/commands.log" 'scripts/test-core.sh'
assert_contains "失败路径仍只清理本次远端目录" "$case_dir/commands.log" "fixture-host rm -rf -- '$REMOTE_DIR'"

echo "== validate-all：Windows 等待期间 HEAD 改变也必须失败 =="
case_dir="$(make_fixture changed-head)"
if run_validation "$case_dir" VALIDATION_TEST_CHANGE_ON_RUN_LIST=1; then
    bad "HEAD 已改变仍然输出三端通过"
else
    ok "结束时复核 HEAD 并拒绝变化"
fi
assert_contains "失败报告包含原 SHA 与新 SHA" "$case_dir/stdout" "$SHA"
assert_contains "失败报告包含变化后的 SHA" "$case_dir/stdout" "$CHANGED_SHA"

echo "== validate-all：实体 Linux 不可达且未批准会立即停止 =="
case_dir="$(make_fixture offline-unapproved)"
if run_validation "$case_dir" VALIDATION_TEST_SSH_OFFLINE=1; then
    bad "SSH 不可达且未批准仍然通过"
else
    ok "SSH 不可达且未批准会失败"
fi
assert_contains "失败时询问是否允许 GitHub Linux" "$case_dir/stdout" '是否允许使用 GitHub 提供的 Linux 环境进行验证'
assert_contains "提示批准的明确环境变量" "$case_dir/stdout" 'MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许'
assert_absent "未批准不执行 Linux 归档" "$case_dir/commands.log" 'git\tarchive'
assert_absent "未批准不启动 Mac 构建" "$case_dir/commands.log" 'swift\t'
assert_absent "未批准不触发云端 dispatch" "$case_dir/commands.log" 'workflow run'

echo "== validate-all：明确批准后才允许 GitHub Linux fallback =="
case_dir="$(make_fixture offline-approved)"
if run_validation "$case_dir" VALIDATION_TEST_SSH_OFFLINE=1 MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许; then
    ok "明确批准后 Linux fallback 可完成"
else
    bad "明确批准后 Linux fallback 仍失败：$(cat "$case_dir/stdout")"
fi
assert_contains "云端结果明确标为 GitHub Ubuntu" "$case_dir/stdout" 'Linux GitHub Actions ubuntu-24.04 DSCoreTests'
assert_contains "云端结果不冒充实体验证" "$case_dir/stdout" '用户已批准'
assert_absent "批准 fallback 后不跑实体 Linux 测试" "$case_dir/commands.log" 'scripts/test-core.sh'
assert_contains "云端仅补测 Linux" "$case_dir/commands.log" "windows_run_id=1"
assert_contains "补测时核实原 Windows push 作业" "$case_dir/commands.log" "run view 1"
assert_contains "补测时核实实际 Linux 作业" "$case_dir/commands.log" "run view 2"

case_dir="$(make_fixture offline-skipped)"
if run_validation "$case_dir" VALIDATION_TEST_SSH_OFFLINE=1 MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许 VALIDATION_TEST_SKIP_LINUX=1; then
    bad "缺少实际通过的 Linux job 仍报告成功"
else
    assert_contains "不接受 skipped Linux" "$case_dir/stdout" "缺少实际通过的 Linux fallback 作业"
fi

echo "== #490 validate-all：清单含 test-tauri-shell.sh 时预检先查 app/node_modules 与 cargo/node/npx =="
mark_all_steps_logging() { # $1=夹具目录：所有 Mac 测试桩都只记 STEP_RAN 并退出 0
    local script
    for script in "$1"/scripts/test-*.sh; do
        printf '%s\n' '#!/bin/sh' 'printf "STEP_RAN %s\n" "$0" >> "$VALIDATION_TEST_LOG"' 'exit 0' > "$script"
    done
}

prepare_tauri_minbin() { # $1=夹具目录 $2...=额外保留的 Tauri 工具（从夹具 bin 复制）
    local dir="$1" minbin="$1/minbin" tool src
    shift
    rm -rf "$minbin"
    mkdir -p "$minbin"
    for tool in git swift ssh gh; do
        cp "$dir/bin/$tool" "$minbin/$tool"
    done
    for tool in python3 date mkfifo mktemp rm rmdir dirname sort cat tr sed awk grep head tail sh bash wc sleep; do
        src="$(command -v "$tool" 2>/dev/null || true)"
        if [ -n "$src" ]; then ln -sf "$src" "$minbin/$tool"; fi
    done
    for tool in ${@+"$@"}; do
        [ -n "$tool" ] || continue
        cp "$dir/bin/$tool" "$minbin/$tool"
    done
}

run_validation_with_path() { # $1=夹具目录 $2=PATH；$3...=本用例显式覆盖的环境变量（KEY=VALUE）
    local dir="$1" path_value="$2"
    shift 2
    (
        cd "$dir"
        clear_fixture_env
        env \
            PATH="$path_value" \
            MATCHSTICKS_DS_LINUX_SSH_HOST=fixture-host \
            MATCHSTICKS_DS_LINUX_SWIFT_BIN=/opt/swift/bin/swift \
            MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
            MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin \
            GIT_TERMINAL_PROMPT=1 \
            VALIDATION_TEST_HEAD="$dir/head" \
            VALIDATION_TEST_LOG="$dir/commands.log" \
            VALIDATION_TEST_DF="$dir/df.txt" \
            VALIDATION_TEST_SHA="$SHA" \
            VALIDATION_TEST_CHANGED_SHA="$CHANGED_SHA" \
            VALIDATION_TEST_REMOTE_DIR="$REMOTE_DIR" \
            TMPDIR="$dir/tmp" \
            ${@+"$@"} \
            /bin/bash scripts/validate-all.sh >"$dir/stdout" 2>&1
    )
}

assert_tauri_preflight_zero_side_effects() { # $1=夹具目录 $2=描述前缀
    assert_absent "$2：0 个测试脚本被执行" "$1/commands.log" 'STEP_RAN'
    assert_absent "$2：0 次 swift 调用（Mac 构建未开始）" "$1/commands.log" $'swift\t'
    assert_absent "$2：0 条 SSH" "$1/commands.log" $'ssh\t'
    assert_absent "$2：0 次 gh 调用" "$1/commands.log" $'gh\t'
    assert_absent "$2：0 次 scp 调用" "$1/commands.log" 'scp'
    assert_absent "$2：未到 git ls-remote（预检最早阶段即停）" "$1/commands.log" 'ls-remote'
    assert_absent "$2：未调用 cargo 桩" "$1/commands.log" $'cargo\t'
    assert_absent "$2：未调用 node 桩" "$1/commands.log" $'node\t'
    assert_absent "$2：未调用 npm 自动安装" "$1/commands.log" $'npm\t'
}

# 负向 1：缺 app/node_modules（工具齐全）——预检立刻失败且指引 npm ci，绝不自动跑 npm ci
case_dir="$(make_fixture tauri-no-nm)"
mark_all_steps_logging "$case_dir"
rm -rf "$case_dir/app/node_modules"
pf_rc=0
run_validation_with_path "$case_dir" "$case_dir/bin:$PATH" || pf_rc=$?
if [ "$pf_rc" -ne 0 ]; then ok "缺 app/node_modules 时预检立即非零失败（rc=${pf_rc}）"
else bad "缺 app/node_modules 时预检仍通过（#490 原样）"; fi
assert_contains "缺 node_modules 报错点名 app/node_modules" "$case_dir/stdout" 'app/node_modules'
assert_contains "缺 node_modules 报错给出 cd app && npm ci 指引" "$case_dir/stdout" 'cd app && npm ci'
assert_contains "缺 node_modules 报错属预检失败且声明未跑测试/SSH/Actions" "$case_dir/stdout" '预检失败'
assert_contains "缺 node_modules 报错点名 scripts/test-tauri-shell.sh" "$case_dir/stdout" 'scripts/test-tauri-shell.sh'
assert_tauri_preflight_zero_side_effects "$case_dir" "缺 app/node_modules"

# 负向 2：node_modules 在，但缺 cargo 与 node —— 一次性列全缺失项后立即失败
case_dir="$(make_fixture tauri-no-tools)"
mark_all_steps_logging "$case_dir"
prepare_tauri_minbin "$case_dir" npx   # minbin 只有 npx，没有 cargo 与 node
pf_rc=0
run_validation_with_path "$case_dir" "$case_dir/minbin" || pf_rc=$?
if [ "$pf_rc" -ne 0 ]; then ok "缺 cargo/node 时预检立即非零失败（rc=${pf_rc}）"
else bad "缺 cargo/node 时预检仍通过"; fi
assert_contains "缺工具报错点名 cargo" "$case_dir/stdout" 'cargo'
assert_contains "缺工具报错点名 node" "$case_dir/stdout" 'node'
assert_absent "node_modules 存在时不误报缺 app/node_modules" "$case_dir/stdout" '前置缺失（app/node_modules'
assert_tauri_preflight_zero_side_effects "$case_dir" "缺 cargo/node"

# 负向 3：只缺 npx（cargo、node、node_modules 都在）——同样被预检拦下
case_dir="$(make_fixture tauri-no-npx)"
mark_all_steps_logging "$case_dir"
prepare_tauri_minbin "$case_dir" cargo node
pf_rc=0
run_validation_with_path "$case_dir" "$case_dir/minbin" || pf_rc=$?
if [ "$pf_rc" -ne 0 ]; then ok "只缺 npx 时预检也拦截（rc=${pf_rc}）"
else bad "只缺 npx 时预检仍放行"; fi
assert_contains "缺 npx 报错点名 npx" "$case_dir/stdout" 'npx'
assert_absent "cargo 存在时不误报 cargo 缺失（缺项括号内）" "$case_dir/stdout" '前置缺失（cargo'
assert_tauri_preflight_zero_side_effects "$case_dir" "只缺 npx"

# 条件跳过 1：清单不含 test-tauri-shell.sh（删掉该脚本）——即使 node_modules 与工具都缺，预检也不查它们
case_dir="$(make_fixture tauri-not-in-list)"
mark_all_steps_logging "$case_dir"
rm -f "$case_dir/scripts/test-tauri-shell.sh"
rm -rf "$case_dir/app/node_modules"
prepare_tauri_minbin "$case_dir"   # 不含 cargo/node/npx
if run_validation_with_path "$case_dir" "$case_dir/minbin"; then
    ok "清单不含 test-tauri-shell.sh 时跳过 Tauri 前置检查，三端 mock 流程照常通过"
else
    bad "清单不含 test-tauri-shell.sh 却误查 Tauri 前置：$(cat "$case_dir/stdout")"
fi
assert_contains "条件跳过对照：测试脚本确实执行了（STEP_RAN 日志器有效）" "$case_dir/commands.log" 'STEP_RAN'

# 条件跳过 2：正常夹具（有 test-tauri-shell.sh + 空 app/node_modules + 桩工具）照常全过
case_dir="$(make_fixture tauri-preflight-ok)"
mark_all_steps_logging "$case_dir"
if run_validation_with_path "$case_dir" "$case_dir/bin:$PATH"; then
    ok "Tauri 前置齐备时预检通过并执行 test-tauri-shell.sh"
else
    bad "Tauri 前置齐备时预检误拒：$(cat "$case_dir/stdout")"
fi
assert_contains "条件通过对照：test-tauri-shell.sh 被调用" "$case_dir/commands.log" 'STEP_RAN'
if grep 'STEP_RAN' "$case_dir/commands.log" | grep -q 'test-tauri-shell.sh'; then
    ok "条件通过对照：STEP_RAN 明确覆盖到 test-tauri-shell.sh"
else
    bad "条件通过对照未跑到 test-tauri-shell.sh"
fi
assert_absent "Tauri 前置齐备时仍不自动跑 npm ci" "$case_dir/commands.log" $'npm\t'

echo "== 本机测试环境：统一内建屏与静音 =="
assert_contains "validate-all 给全部 Mac 测试统一落屏" scripts/validate-all.sh \
    'export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin'
assert_contains "validate-all 给全部 Mac 测试统一静音" scripts/validate-all.sh \
    'export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1'
assert_contains "test-ui 独立运行也默认落内建屏" scripts/test-ui.sh \
    'export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin'
assert_contains "test-ui 独立运行也默认静音" scripts/test-ui.sh \
    'export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1'
assert_contains "UI 测试二进制拒绝有声运行" Tests/MatchSticksDriverStaionUITests/main.swift \
    'guard SoundOutputMute.isMuted() else'

echo "== 原生 UI 测试入口：数据目录隔离（#338；行为回归在 scripts/test-ui-data-isolation.sh）=="
if awk '
    /^matchsticks_ui_test_data_enter$/ { enter = NR }
    /matchsticks_ui_test_(run_host|guard_selfcheck)/ { if (!launch) launch = NR }
    END { exit (enter && launch && enter < launch) ? 0 : 1 }' scripts/test-ui.sh; then
    ok "test-ui 先进入数据目录隔离，之后才启动宿主"
else
    bad "test-ui 没有在启动宿主之前进入数据目录隔离"
fi
if awk '/^ *\.build\/MatchSticksDriverStaionUIStateTests/ { direct = 1 } END { exit direct ? 1 : 0 }' scripts/test-ui.sh; then
    ok "test-ui 的每一趟宿主都经隔离启动函数启动，不再直接启动"
else
    bad "test-ui 里有直接启动宿主的行（不经 matchsticks_ui_test_run_host）"
fi
assert_contains "test-ui 的收尾先结束自己拉起的宿主、删自建的数据目录" scripts/test-ui.sh \
    'matchsticks_ui_test_data_cleanup'
assert_contains "test-ui 把信号转成 exit，EXIT trap 才收得了尾" scripts/test-ui.sh "trap 'exit 143' TERM"
assert_contains "test-ui 跑完后核对替身里的正式数据目录" scripts/test-ui.sh \
    'matchsticks_ui_test_data_verify'
assert_contains "test-ui 的收尾经退出状态保护装上（#386）" scripts/test-ui.sh \
    'matchsticks_exit_guard_install cleanup_on_exit'

echo "== 原生 UI 测试入口：测试设置 suite 的登记与清理（#387；行为回归在 scripts/test-ui-data-isolation.sh 十一节与 TestSettingsSuiteTests）=="
# 宿主：每建一个 suite 就登记；过滤入口与整轮运行只从 finish() 出去，exit 前先删光。直接 exit 的只剩门禁 2 处、
# 信号收尾 1 处、--ai-snapshots 2 处（它自己的两条路径都删）、--ui-reference 1 处（自己 deleteAll）、finish 自己 1 处
if [ "$(grep -c '\bexit(' Tests/MatchSticksDriverStaionUITests/main.swift)" = 7 ]; then
    ok "main.swift 里直接 exit( 的只剩 7 处，过滤入口都经 finish() 删 suite 再退出"
else
    bad "main.swift 里 exit( 有 $(grep -c '\bexit(' Tests/MatchSticksDriverStaionUITests/main.swift) 处（期望 7）：新增的入口要走 finish()"
fi
assert_contains "finish() 先删掉全部登记的 suite，删不掉算失败" Tests/MatchSticksDriverStaionUITests/main.swift \
    'failures += TestSettingsSuite.deleteAll().map { "测试设置未释放：\($0)" }'
assert_contains "宿主装了可处理信号的收尾" Tests/MatchSticksDriverStaionUITests/main.swift \
    'TestSettingsSuite.installSignalCleanup { number in'
assert_contains "UiReferenceSnapshots 的 suite 经 TestSettingsSuite 登记" Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift \
    'TestSettingsSuite.make("org.ghfrc.driverstation.test.uireference")'
assert_absent "UiReferenceSnapshots 不再用裸 UserDefaults 建 suite" Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift \
    'UserDefaults(suiteName:'
if cmp -s Tests/MatchSticksDriverStaionUITests/TestSettingsSuite.swift Tests/DSCoreTests/TestSettingsSuite.swift; then
    ok "两份 TestSettingsSuite.swift 内容一致（DSCoreTests 与 UI 测试各一份，修改时同步）"
else
    bad "两份 TestSettingsSuite.swift 不一致：Tests/DSCoreTests/TestSettingsSuite.swift 要与 UI 测试的那份逐字节相同"
fi
assert_contains "登记簿只记测试前缀的名字，正式域不算" Tests/MatchSticksDriverStaionUITests/TestSettingsSuite.swift \
    'guard name.hasPrefix(prefix) else { return false }'
assert_contains "清扫只动属主进程已经不在的登记簿" Tests/MatchSticksDriverStaionUITests/TestSettingsSuite.swift \
    'guard let owner = ledgerOwner(entry), owner != getpid(), !processIsAlive(owner) else { continue }'
# 脚本：登记簿、收尾时按登记簿删并延迟复核；删 suite 与复核都先过名字校验
assert_contains "进入隔离时把登记簿路径交给宿主" scripts/ui-test-data-isolation.sh \
    'export MATCHSTICKS_DRIVER_STAION_TEST_SUITE_LEDGER="$MATCHSTICKS_UI_TEST_SUITE_LEDGER"'
assert_contains "收尾时按登记簿删 suite（宿主崩溃、被杀、提前 exit 时它自己删不了的那些）" scripts/ui-test-data-isolation.sh \
    'matchsticks_ui_test_ledger_delete_all "$MATCHSTICKS_UI_TEST_SUITE_LEDGER"'
assert_contains "test-ui 的收尾最后做登记簿的延迟复核" scripts/test-ui.sh \
    'matchsticks_ui_test_suites_finish'
assert_contains "脚本删 suite 先过名字校验" scripts/ui-test-data-isolation.sh \
    'matchsticks_ui_test_suite_name_ok "$1" || return 0'
assert_contains "延迟复核的循环也过名字校验" scripts/ui-test-data-isolation.sh \
    'matchsticks_ui_test_suite_name_ok "$name" || continue'
assert_contains "延迟复核之后还删不掉就报出来并返回非零" scripts/ui-test-data-isolation.sh \
    '测试设置 suite 删不掉（延迟复核'
assert_contains "脚本自己的设置 suite 也记进登记簿" scripts/ui-test-data-isolation.sh \
    '"$MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE" >> "$MATCHSTICKS_UI_TEST_SUITE_LEDGER"'

echo "== 原生 UI 全量：真实资源、显式语言与语言状态隔离（#378）=="
assert_contains "真实英文期望助手加入宿主编译清单" scripts/test-ui.sh \
    'Tests/MatchSticksDriverStaionUITests/TestText.swift'
assert_contains "test-ui 支持装配并加载同源码真实资源" scripts/test-ui.sh \
    '--real-resources)'
assert_contains "真实资源包与当前源码逐字节一致" scripts/test-ui.sh \
    'cmp -s "$DSCORE_BUNDLE/Contents/Resources/en.lproj/Localizable.strings"'
assert_contains "test-ui 支持显式中文与英文" scripts/test-ui.sh \
    '--language)'
assert_contains "宿主读取显式测试语言" Tests/MatchSticksDriverStaionUITests/main.swift \
    'MATCHSTICKS_DRIVER_STAION_TEST_LANGUAGE'
assert_contains "每组结束核对并恢复进入时的语言模式" Tests/MatchSticksDriverStaionUITests/main.swift \
    'func runLanguageGroup('
assert_contains "倒数语音组不再把共享语言留成 system" Tests/MatchSticksDriverStaionUITests/PracticeCountdownSpeechTests.swift \
    'defer { LanguageManager.shared.setMode(previousMode) }'
assert_contains "真实英文表必须实际加载，而不是只看环境变量" Tests/MatchSticksDriverStaionUITests/TestText.swift \
    'tr("跟随系统") == "Follow System"'
assert_contains "缺译文与承重译文漂移汇入最终失败" Tests/MatchSticksDriverStaionUITests/main.swift \
    'failures += drainTestTextProblems()'
if awk '
    /CommandLine[.]arguments[.]contains\("--gamepad-only"\)/ { active=1 }
    active && /^[[:space:]]*gamepadSkinPickerTests\(check\)$/ { picker=1 }
    active && /^[[:space:]]*gamepadSkinPickerInteractionTests\(check\)$/ { interaction=1 }
    active && /^        \}$/ { closed=1; exit }
    END { exit (active && closed && picker && interaction) ? 0 : 1 }
' Tests/MatchSticksDriverStaionUITests/main.swift; then
    ok "gamepad-only 覆盖搜索与清空列表两组语言回归"
else
    bad "gamepad-only 覆盖搜索与清空列表两组语言回归"
fi

echo "== 退出状态保护（#386；行为回归在 scripts/test-exit-guard.sh）=="
# macOS 自带的 bash 3.2 在 set -e 加 EXIT trap 时，未定义变量这类展开错误会让脚本以 0 结束，或者被管道 / 后台子壳吞掉。
# 设了 EXIT trap 的脚本一律经 scripts/exit-guard.sh 装 trap（经管道执行的 install.sh 内联同样的判断）；
# 「$变量 后面紧跟非 ASCII 字符」在 bash 3.2 里会被并进变量名、报成未定义，所以不许写。
# heredoc 里的内容是别的脚本或数据，不扫。先拿一份带已知毛病的样例确认扫描器抓得到，再扫真的脚本
if ! command -v python3 >/dev/null 2>&1; then
    bad "脚本结构检查需要 python3"
else
    # Python 先写进文件再跑：bash 3.2 解析 $( … ) 里的 heredoc 时会被正文里的引号带乱
    cat > "$WORK/script-lint.py" <<'PY'
import io
import re
import sys

TRAP_EXIT = re.compile(r"(?<![\w-])trap\b.*\bEXIT\b")
FULLWIDTH = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*(?=[^\x00-\x7f])")
HEREDOC = re.compile(r"<<(-?)\s*\\?(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")


def strip_comment(line):
    # 去掉行尾注释：# 在行首或空白、; & | ( 之后，前面不是 $ 或 \，且它之前的引号成对
    quote = None
    i = 0
    while i < len(line):
        ch = line[i]
        if quote:
            if ch == quote:
                quote = None
        elif ch in ("'", '"'):
            quote = ch
        elif ch == "\\":
            i += 1
        elif ch == "#" and (i == 0 or line[i - 1] in " \t;&|("):
            return line[:i]
        i += 1
    return line


def scan(text):
    found = []
    pending = []  # 还没结束的 heredoc：(分隔符, 是否去掉行首制表符)
    for number, line in enumerate(text.split("\n"), 1):
        if pending:
            delimiter, strip_tabs = pending[0]
            body = line.lstrip("\t") if strip_tabs else line
            if body.rstrip("\r") == delimiter:
                pending.pop(0)
            continue
        code = strip_comment(line)
        if TRAP_EXIT.search(code):
            found.append((number, "直接写了 trap … EXIT；换成 source scripts/exit-guard.sh 加 matchsticks_exit_guard_install"))
        if FULLWIDTH.search(code):
            found.append((number, "$变量 后面紧跟非 ASCII 字符（bash 3.2 会把它并进变量名、报成未定义）；写成 ${变量}"))
        for match in HEREDOC.finditer(code):
            pending.append((match.group(3), match.group(1) == "-"))
    return found


SAMPLE = '''#!/bin/bash
set -euo pipefail
# 注释里的 trap x EXIT 不算
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/f.sh" <<'EOF'
trap inner EXIT
echo "$X（个）"
EOF
echo "值：$V（个）"
printf '%s\\n' "$X，"
'''
if [number for number, _ in scan(SAMPLE)] != [4, 9, 10]:
    print("扫描器自检失败：样例应在第 4、9、10 行各报一处（heredoc 里两处不算），实际 %r" % (scan(SAMPLE),))
    sys.exit(2)

violations = 0
for path in sys.argv[1:]:
    with io.open(path, encoding="utf-8") as handle:
        text = handle.read()
    own_trap_allowed = path.endswith("/exit-guard.sh") or path.endswith("/install.sh")
    if "matchsticks_exit_guard_install" in text and not (
            "matchsticks_exit_guard_finish" in text or "matchsticks_exit_guard_exit" in text):
        print("%s: 装了 matchsticks_exit_guard_install，却没有 matchsticks_exit_guard_finish / matchsticks_exit_guard_exit" % path)
        violations += 1
    for number, message in scan(text):
        if own_trap_allowed and "trap … EXIT" in message:
            continue
        print("%s:%d: %s" % (path, number, message))
        violations += 1
print("扫了 %d 个脚本" % len(sys.argv[1:]))
sys.exit(1 if violations else 0)
PY
    lint_status=0
    python3 "$WORK/script-lint.py" scripts/*.sh > "$WORK/script-lint.out" 2>&1 || lint_status=$?
    if [ "$lint_status" -eq 0 ]; then
        ok "没有脚本绕开保护自己设 EXIT trap，没有变量后面紧跟非 ASCII 字符，装了保护的都有收尾（$(tail -n 1 "$WORK/script-lint.out")）"
    else
        bad "脚本结构检查没过（退出码 ${lint_status}）：$(tr '\n' ' ' < "$WORK/script-lint.out" | cut -c1-600)"
    fi
fi
assert_contains "install.sh 经管道执行、source 不到保护文件：trap 里内联同样的判断" scripts/install.sh \
    '[ "$INSTALL_REACHED_END" -ne 1 ]'
if [ "$(tail -n 1 scripts/install.sh)" = "INSTALL_REACHED_END=1" ]; then
    ok "install.sh 的最后一句标记走到了末尾"
else
    bad "install.sh 的最后一句不是 INSTALL_REACHED_END=1（实际：$(tail -n 1 scripts/install.sh)）"
fi
assert_contains "UI 测试二进制没有数据目录覆盖值就拒绝启动" Tests/MatchSticksDriverStaionUITests/main.swift \
    'UITestDataIsolation.defect()'
assert_contains "数据目录覆盖值指回正式位置也算没隔离" Tests/MatchSticksDriverStaionUITests/UITestDataIsolation.swift \
    '覆盖值就是正式的 Application Support'
assert_contains "隔离辅助脚本建不出运行目录就停，不回退" scripts/ui-test-data-isolation.sh \
    '不会改用正式数据目录'
assert_contains "调用者指定的数据目录退出时不删" scripts/ui-test-data-isolation.sh \
    '退出时不删'
assert_absent "validate-all 不替各测试脚本预设数据目录（由 test-ui 自己建）" scripts/validate-all.sh \
    'export MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT'

echo "== 遥测双语专项：不依赖系统语言与英文表是否加载 =="
assert_contains "test-ui 为双语专项组装 DSCore 资源包" scripts/test-ui.sh \
    'DSCORE_BUNDLE="$PWD/.build/uitest/DSCoreResources/MatchSticksDriverStaion_DSCore.bundle"'
assert_contains "test-ui 双语专项经 DSCORE_RESOURCE_BUNDLE 加载真实英文表" scripts/test-ui.sh \
    'DSCORE_RESOURCE_BUNDLE="$DSCORE_BUNDLE"'
assert_contains "test-ui 双语专项跑遥测用例" scripts/test-ui.sh \
    '.build/MatchSticksDriverStaionUIStateTests --robot-telemetry-only'
assert_contains "CAN 历史摘要断言 en.lproj 的真实译文" Tests/MatchSticksDriverStaionUITests/RobotTelemetryTests.swift \
    'Current: %@ · Recorded only while the robot is connected; no offline zero-value filler.'
assert_absent "CAN 历史摘要不再按中文「当前」前缀匹配" Tests/MatchSticksDriverStaionUITests/RobotTelemetryTests.swift \
    'contains("当前'
assert_contains "遥测用例显式设定中文与 English 各验一遍" Tests/MatchSticksDriverStaionUITests/RobotTelemetryTests.swift \
    'for language in [AppLanguage.chinese, .english]'
assert_contains "遥测用例结束恢复原语言模式" Tests/MatchSticksDriverStaionUITests/RobotTelemetryTests.swift \
    'defer { LanguageManager.shared.setMode(previousMode) }'
assert_contains "指定了英文资源包却没加载到即失败" Tests/MatchSticksDriverStaionUITests/RobotTelemetryTests.swift \
    'DSCORE_RESOURCE_BUNDLE"] == nil || englishTableLoaded'

echo "== Practice 帧观测：直接记录进度条写入，窗口离屏 =="
assert_contains "hosted Practice 窗口离屏不上屏" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    'NSRect(x: -20_000, y: -20_000, width: width, height: height)'
assert_absent "hosted Practice 不再激活应用" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    'activate(ignoringOtherApps'
assert_absent "hosted Practice 不再成为 key 窗口" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    'makeKeyAndOrderFront'
assert_contains "进度条写入用 KVO 直接观测" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    'observe(\.doubleValue'
assert_absent "Practice 帧观测不再靠 8ms 定时器采样" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    'Timer(timeInterval: 0.008'
assert_contains "每次运行打印帧时间记录" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    '[practice-frames]'
assert_contains "只跟 tick 走的对照进度条必须被判成非逐帧" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    '!control.isFrameDriven'
assert_contains "原生指示器等不到就明确失败，不悄悄换采样路径" Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift \
    'each for the bar and the control'
assert_contains "FIRST 急停可用性窗口按策略落屏" Tests/MatchSticksDriverStaionUITests/NativeSafetyGapTests.swift \
    'WindowScreenPolicy.place(window)'

echo "== 品牌用例：自己的隔离设置域，不污染共享域（#337）=="
assert_contains "DriverStationBrandTests 用自己的隔离设置域" Tests/MatchSticksDriverStaionUITests/DriverStationBrandTests.swift \
    'TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.brand")'
assert_absent "DriverStationBrandTests 不再用全进程共享的设置域建模型" Tests/MatchSticksDriverStaionUITests/DriverStationBrandTests.swift \
    'DSModel(persistenceEnabled: false)'

echo "== Tauri 截图：统一内建屏与静音 =="
assert_contains "单页截图继承内建屏约束" scripts/ui-page-check.sh \
    'export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin'
assert_contains "单页截图继承静音约束" scripts/ui-page-check.sh \
    'export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1'
assert_contains "截图工具按 Built-in 名称选屏" scripts/web-snapshot.swift \
    'screens.first(where: isBuiltIn)'
assert_absent "截图工具不再把列表首屏当目标屏" scripts/web-snapshot.swift \
    'NSScreen.screens.first?.frame.origin'
assert_contains "截图工具显示后回读实际屏幕" scripts/web-snapshot.swift \
    'guard let actual = window.screen'
assert_contains "真实窗口截图继承内建屏约束" scripts/ui-reference-capture.sh \
    'export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin'
assert_contains "真实窗口截图继承静音约束" scripts/ui-reference-capture.sh \
    'export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1'
assert_contains "真实窗口通过 CoreGraphics 识别内建屏" app/src-tauri/src/test_screen.rs \
    'CGDisplayIsBuiltin'
assert_absent "真实窗口不再按坐标排序猜内建屏" app/src-tauri/src/core.rs \
    'min_by_key(|m| (m.position().y, m.position().x))'
assert_contains "真实窗口调用原生落屏与身份校验" app/src-tauri/src/core.rs \
    'test_screen::place_and_verify'
assert_contains "真实窗口回读并比对显示器身份" app/src-tauri/src/test_screen.rs \
    'actual_id != target_id'
assert_contains "非 macOS 显示器名称按引用读取" app/src-tauri/src/test_screen.rs \
    'primary.name().map_or("unknown", String::as_str)'
assert_absent "非 macOS 不把名称借用误当拥有值" app/src-tauri/src/test_screen.rs \
    'primary.name().unwrap_or_else'

echo "== build-app-linux.remote：构建失败不得去跑缓存目录里的旧可执行文件 =="
# 2026-12-06 实测的假绿灯：cargo build 编译失败（日志里有 error），脚本不检查它的退出码，接着跑持久缓存目录里
# 上一次构建留下的可执行文件，冒烟通过，最后打印「构建并通过冒烟」。这里全部用桩在本机离线复现：
# cargo / npm / pkg-config / ldd / xvfb-run / swift 都是桩，缓存目录里预先放一个会留下痕迹的「旧可执行文件」。
make_build_app_fixture() { # $1=名称；向 stdout 输出夹具目录
    local dir="$WORK/$1"
    local home="$dir/home" bin="$dir/home/.local/bin" cache
    cache="$home/.cache/matchsticks-driver-staion/cargo-target/debug"
    mkdir -p "$bin" "$home/.local/node/bin" "$dir/toolchain/bin" "$dir/remote/app/src-tauri" "$cache"
    cat > "$bin/cargo" <<'EOF'
#!/bin/bash
echo "cargo $*" >> "$FIXTURE/log"
case "$CARGO_MOCK" in
    fail) echo "error: could not compile matchsticks-driver-station (lib) due to 2 previous errors"; exit 101 ;;
    ok)
        app="$CARGO_TARGET_DIR/debug/matchsticks-driver-station"
        printf '#!/bin/bash\necho "FRESH BINARY RAN" >> "%s/log"\necho "MDS_SMOKE: ALL PASS (mode core)"\n' "$FIXTURE" > "$app"
        chmod +x "$app" ;;
esac
exit 0
EOF
    printf '#!/bin/bash\nexit 0\n' > "$bin/npm"
    printf '#!/bin/bash\nexit 0\n' > "$home/.local/node/bin/node"
    printf '#!/bin/bash\necho "1.7.12 2.52.6 3.6.6"\n' > "$bin/pkg-config"
    printf '#!/bin/bash\necho "libDSCoreFFI.so => /lib/libDSCoreFFI.so (0x0000000000000000)"\n' > "$bin/ldd"
    cat > "$bin/xvfb-run" <<'EOF'
#!/bin/bash
echo "xvfb-run $*" >> "$FIXTURE/log"
while [ "$1" != env ]; do shift; done # 跳过 xvfb-run 自己的选项，执行被它包装的那条命令
exec "$@"
EOF
    cat > "$dir/toolchain/bin/swift" <<'EOF'
#!/bin/bash
echo "swift $*" >> "$FIXTURE/log"
exit 1
EOF
    chmod +x "$bin"/* "$home/.local/node/bin/node" "$dir/toolchain/bin/swift"
    # 缓存目录里的「旧可执行文件」：上一次构建留下的真实应用——一运行就留痕，并且照常打印冒烟通过；
    # 时间戳拨到很久以前
    cat > "$cache/matchsticks-driver-station" <<'EOF'
#!/bin/bash
echo "STALE BINARY RAN" >> "$FIXTURE/log"
echo "MDS_SMOKE: ALL PASS (mode core)"
EOF
    chmod +x "$cache/matchsticks-driver-station"
    touch -t 202001010000 "$cache/matchsticks-driver-station"
    echo "$dir"
}

run_build_app_remote() { # $1=夹具目录 $2=cargo 桩的行为（fail | ok | ok-no-binary）；退出码写到 stdout
    local dir="$1" rc=0
    : > "$dir/log"
    env -i PATH="/usr/bin:/bin" HOME="$dir/home" FIXTURE="$dir" CARGO_MOCK="$2" \
        bash "$ROOT/scripts/build-app-linux.remote.sh" "$dir/remote" "$dir/toolchain/bin/swift" \
        "$dir/remote/.build/out/Products/Release-linux-x86_64/libDSCoreFFI.so" > "$dir/run.log" 2>&1 || rc=$?
    echo "$rc"
}

case_dir="$(make_build_app_fixture build-fail)"
rc="$(run_build_app_remote "$case_dir" fail)"
if [ "$rc" -ne 0 ]; then ok "cargo build 失败时脚本以非零码退出（rc=${rc}）"
else bad "cargo build 失败后脚本仍以 0 退出（日志里有 error 却报成功）"; fi
assert_absent "构建失败后不跑冒烟" "$case_dir/log" 'xvfb-run'
assert_absent "构建失败后不执行缓存目录里的旧可执行文件" "$case_dir/log" 'STALE BINARY RAN'

case_dir="$(make_build_app_fixture build-stale)"
rc="$(run_build_app_remote "$case_dir" ok-no-binary)"
if [ "$rc" -ne 0 ]; then ok "cargo 没有产出新的可执行文件时以非零码退出（rc=${rc}）"
else bad "cargo 没有产出新的可执行文件，脚本却照常往下走"; fi
assert_absent "没有新产物时不执行缓存目录里的旧可执行文件" "$case_dir/log" 'STALE BINARY RAN'
assert_absent "没有新产物时不跑冒烟" "$case_dir/log" 'xvfb-run'

# 阳性对照：桩本身是灵的——构建成功、产出新可执行文件时，脚本照常冒烟并通过
case_dir="$(make_build_app_fixture build-ok)"
rc="$(run_build_app_remote "$case_dir" ok)"
if [ "$rc" -eq 0 ]; then ok "构建成功时脚本照常通过（rc=0）"
else bad "构建成功时脚本失败（rc=${rc}）：$(tail -5 "$case_dir/run.log" | tr '\n' ' ')"; fi
assert_contains "冒烟跑的是本次构建产出的可执行文件" "$case_dir/log" 'FRESH BINARY RAN'
assert_absent "构建成功时不碰缓存里的旧可执行文件" "$case_dir/log" 'STALE BINARY RAN'
if [ "$(grep -c 'xvfb-run' "$case_dir/log")" -eq 1 ]; then ok "冒烟恰好跑了一次"
else bad "冒烟应当恰好跑一次：$(grep -c 'xvfb-run' "$case_dir/log")"; fi

echo "== #450 test-e2e 失败诊断转存与清理接线 =="
E2E_SCRIPT="scripts/test-e2e.sh"
assert_contains "test-e2e 引入失败诊断保留助手" "$E2E_SCRIPT" 'source scripts/e2e-failure-diagnostics.sh'
assert_contains "test-e2e 初始化未成功标志" "$E2E_SCRIPT" 'E2E_SUCCEEDED=0'
e2e_success_line="$( { grep -n '^E2E_SUCCEEDED=1$' "$E2E_SCRIPT" || true; } | tail -1 | cut -d: -f1)"
e2e_finish_line="$( { grep -n '^matchsticks_exit_guard_finish$' "$E2E_SCRIPT" || true; } | tail -1 | cut -d: -f1)"
if [ -n "$e2e_success_line" ] && [ -n "$e2e_finish_line" ] \
    && [ "$((e2e_finish_line - e2e_success_line))" -eq 1 ]; then
    ok "E2E_SUCCEEDED=1 紧邻出口保护收尾设置（只在完整跑完后视为成功）"
else
    bad "E2E_SUCCEEDED=1 未紧邻 matchsticks_exit_guard_finish（行号 ${e2e_success_line:-无}/${e2e_finish_line:-无}）"
fi
assert_contains "test-e2e cleanup 仅失败时转存诊断" "$E2E_SCRIPT" 'if [ "${E2E_SUCCEEDED:-0}" != "1" ]; then'
assert_contains "test-e2e cleanup 调用失败诊断转存" "$E2E_SCRIPT" 'preserve_e2e_failure_diagnostics'

if [ -f scripts/e2e-failure-diagnostics.sh ]; then
    diag_case="$WORK/e2e-diagnostics-case"
    mkdir -p "$diag_case/work/support/MatchSticksDriverStaion/Sessions" "$diag_case/keep-root" "$diag_case/work/received"
    diag_work="$diag_case/work"
    diag_support="$diag_work/support"
    cat > "$diag_work/e2e.log" <<'EOF_LOG'
[12:00:01] 测试窗口已放到内建屏 (0,0)
[12:00:05] ENABLED（Teleoperated）
[12:00:07] 自动失能：communication lost (> 1250ms silence)
[12:00:07] Disabled
[12:00:09] 控制环吞吐：49.8 Hz（tx=1000 rx=1000 loss=0.0%）
EOF_LOG
    printf 'secret-should-not-be-copied\n' > "$diag_work/production-before.plist"
    printf 'mock-received-log\n' > "$diag_work/receiver.log"
    printf '{"accepted":1}\n' > "$diag_work/received/summary.json"
    printf '{"type":"begin","id":"s1"}\n{"type":"disabled","reason":"autoDisable","detail":"communication lost (> 1250ms silence)"}\n{"type":"mark","kind":"linkDown"}\n{"type":"end","reason":"autoDisable","detail":"communication lost (> 1250ms silence)"}\n' \
        > "$diag_support/MatchSticksDriverStaion/Sessions/session-1.mssession"
    printf '{"type":"begin","id":"s2"}\n{"type":"end","reason":"operatorDisable"}\n' \
        > "$diag_support/MatchSticksDriverStaion/Sessions/session-2.mssession"

    # 模拟 test-e2e.sh 真实清理流程：set -e 下失败进 EXIT trap，助手内部任何报错都不得打断后续删 WORK / 释放端口锁
    cat > "$diag_case/harness.sh" <<'EOF_HARNESS'
#!/bin/bash
set -euo pipefail
source "$HELPER_PATH"
WORK_DIR="$1"
SUPPORT="$2"
KEEP_BASE="$3"
MODE="$4"
E2E_SUCCEEDED=0
E2E_STAGE="使能诊断记录检查"
lock_file="$WORK_DIR.lock"
: > "$lock_file"
cleanup() {
    set +e
    if [ "${E2E_SUCCEEDED:-0}" != "1" ]; then
        preserve_e2e_failure_diagnostics "$WORK_DIR" "$SUPPORT" "$E2E_STAGE" "$KEEP_BASE" || true
    fi
    rm -rf -- "$WORK_DIR"
    rm -f -- "$lock_file"
    return 0
}
trap cleanup EXIT
if [ "$MODE" = "success" ]; then
    E2E_SUCCEEDED=1
    exit 0
fi
exit 1
EOF_HARNESS

    fail_rc=0
    fail_out="$(HELPER_PATH="$ROOT/scripts/e2e-failure-diagnostics.sh" bash "$diag_case/harness.sh" \
        "$diag_work" "$diag_support" "$diag_case/keep-root" fail 2>&1)" || fail_rc=$?
    keep_dirs=( "$diag_case/keep-root"/matchsticks-e2e-failure.* )
    keep_dir="${keep_dirs[0]}"
    if [ "$fail_rc" -ne 0 ]; then ok "失败路径保持非零退出码（rc=${fail_rc}）"
    else bad "失败路径被吞成 0 退出码"; fi
    if [ ${#keep_dirs[@]} -eq 1 ] && [ -d "$keep_dir" ] && [ ! -e "$diag_work" ] && [ ! -e "$diag_work.lock" ]; then
        ok "失败路径转存到独立目录后删除 WORK 并释放锁"
    else
        bad "失败路径保留目录或清理异常（dirs=${#keep_dirs[@]}）"
    fi
    if [ -d "$keep_dir" ]; then
        [ -f "$keep_dir/e2e.log" ] && grep -q '自动失能：communication lost' "$keep_dir/e2e.log" \
            && ok "失败转存包含完整应用日志（含 自动失能 原因）" \
            || bad "失败转存缺少应用日志或关键原因行"
        [ -f "$keep_dir/sessions/session-1.mssession" ] && [ -f "$keep_dir/sessions/session-2.mssession" ] \
            && ok "失败转存包含全部 .mssession（不只第一份）" \
            || bad "失败转存未完整复制所有 .mssession"
        [ -f "$keep_dir/receiver.log" ] && [ -f "$keep_dir/upload-summary.json" ] \
            && ok "失败转存包含替身接收端日志与汇总" \
            || bad "失败转存缺少替身接收端上下文"
        [ ! -e "$keep_dir/production-before.plist" ] \
            && ok "失败转存不复制正式域设置快照" \
            || bad "失败转存误复制了正式域设置快照"
        [ "$(stat -f %Lp "$keep_dir" 2>/dev/null || stat -c %a "$keep_dir")" = "700" ] \
            && ok "失败保留目录权限为 0700" \
            || bad "失败保留目录权限不是 0700"
    fi
    for needle in 'communication lost (> 1250ms silence)' '自动失能' '"reason":"autoDisable"' 'session-2.mssession' '使能诊断记录检查'; do
        case "$fail_out" in
            *"$needle"*) ok "失败摘要输出包含关键行：$needle" ;;
            *) bad "失败摘要输出缺少关键行：${needle}（实际：$(printf '%s' "$fail_out" | tail -20)）" ;;
        esac
    done

    # 成功路径：即使调用保留入口的条件成立与否，E2E_SUCCEEDED=1 时 cleanup 不生成任何保留目录
    mkdir -p "$diag_case/work2"
    success_out="$(HELPER_PATH="$ROOT/scripts/e2e-failure-diagnostics.sh" bash "$diag_case/harness.sh" \
        "$diag_case/work2" "$diag_case/no-support" "$diag_case/keep-root" success 2>&1)" || success_out="rc=$?"
    if [ "$(find "$diag_case/keep-root" -maxdepth 1 -name 'matchsticks-e2e-failure.*' | wc -l | tr -d ' ')" -eq 1 ] \
        && [ ! -e "$diag_case/work2" ] && [ -z "$success_out" ]; then
        ok "成功路径不生成失败诊断目录且清理临时目录"
    else
        bad "成功路径残留或产生了额外诊断目录"
    fi

    # 鲁棒性：WORK 为空/不存在、日志缺失、.mssession 截断损坏时，在 set -euo pipefail 下仍返回 0 且不中断后续清理
    robust_out="$(
        set -euo pipefail
        source "$ROOT/scripts/e2e-failure-diagnostics.sh"
        preserve_e2e_failure_diagnostics "" "" "预检" "$diag_case/keep-root"
        mkdir -p "$diag_case/corrupt-work/sessions-tmp"
        preserve_e2e_failure_diagnostics "$diag_case/no-such-work" "$diag_case/no-such-support" "早期失败" "$diag_case/keep-root"
        mkdir -p "$diag_case/corrupt-work/sup/MatchSticksDriverStaion/Sessions"
        printf '{"type":"begin"}\n{"type":"end","rea' > "$diag_case/corrupt-work/sup/MatchSticksDriverStaion/Sessions/broken.mssession"
        preserve_e2e_failure_diagnostics "$diag_case/corrupt-work" "$diag_case/corrupt-work/sup" "损坏记录" "$diag_case/keep-root" >/dev/null 2>&1
        echo "ROBUST_OK"
    )" || robust_out="FAILED:$robust_out"
    case "$robust_out" in
        *ROBUST_OK*) ok "空路径、缺失日志与截断 .mssession 下保留函数仍安全返回 0" ;;
        *) bad "保留函数在异常输入下中断：$robust_out" ;;
    esac
fi

echo "== #450 check-session-log 失败详情与 .mssession 选取顺序 =="
assert_contains "test-e2e 按文件名排序取最早 .mssession" scripts/test-e2e.sh \
    "find \"\$DIAG_DIR\" -type f -name '*.mssession' -print 2>/dev/null | LC_ALL=C sort"
cs_case="$WORK/check-session-log-450"
mkdir -p "$cs_case"
cat > "$cs_case/auto.mssession" <<'EOF_CS'
{"type":"begin","format":1,"simulator":true}
{"type":"ticks","runs":[[100,1,0.0]]}
{"type":"disabled","t":2.1,"reason":"autoDisable","detail":"communication lost (> 1250ms silence)"}
{"type":"end","reason":"autoDisable","detail":"communication lost (> 1250ms silence)","summary":{"enabledMs":2100,"enabledTicks":100,"sendFailures":0,"linkLostWhileEnabled":1,"uncleanExit":false}}
EOF_CS
cs_out="$(python3 scripts/check-session-log.py "$cs_case/auto.mssession" 2>&1)" && cs_rc=0 || cs_rc=$?
if [ "$cs_rc" -ne 0 ]; then ok "autoDisable 记录在 check-session-log 仍判失败（不放宽门禁）"
else bad "autoDisable 记录被 check-session-log 放行（安全门禁被削弱）"; fi
for needle in 'communication lost (> 1250ms silence)' '2100ms' '100' 'linkLostWhileEnabled=1'; do
    case "$cs_out" in
        *"$needle"*) ok "check-session-log 失败说明直接带出底层线索：$needle" ;;
        *) bad "check-session-log 失败说明缺少线索 ${needle}（实际：${cs_out}）" ;;
    esac
done

echo "== #578 正常退出安全链校验器与失败抓包转存 =="
assert_contains "test-e2e 接入 check-e2e-normal-quit.py" scripts/test-e2e.sh 'scripts/check-e2e-normal-quit.py'
assert_contains "test-e2e 在正常退出阶段单独检测 E-STOP 中断" scripts/test-e2e.sh '急停退出不能冒充正常退出'
assert_contains "test-e2e 区分 NSApp.terminate 调用时刻与退出等待起点" scripts/test-e2e.sh '即将调用 NSApp\.terminate'

quit_case="$WORK/normal-quit-578"
mkdir -p "$quit_case/work/support/MatchSticksDriverStaion/captures" \
         "$quit_case/work/support/MatchSticksDriverStaion/Sessions" \
         "$quit_case/keep-root"
python3 - "$quit_case" <<'PY_FIXTURES'
import json
import os
import struct
import sys

root = sys.argv[1]


def write_dsrec(path, frames):
    # frames: list of (enabled, estop)
    out = bytearray(b"GHDSREC1")
    for idx, (enabled, estop) in enumerate(frames):
        cw = (0x04 if enabled else 0x00) | (0x80 if estop else 0x00)
        payload = struct.pack(">HBBBB", idx + 1, 0x01, cw, 0x00, 0x00)
        out += struct.pack(">fBI", idx * 0.02, 0, len(payload))
        out += payload
    with open(path, "wb") as handle:
        handle.write(out)


def write_session(path, reason, estop=False, unclean=False, ticks=50):
    rows = [
        {"type": "begin", "format": 1, "simulator": True},
        {"type": "disabled", "t": 1.0, "reason": reason},
        {
            "type": "end",
            "t": 1.1,
            "reason": reason,
            "summary": {
                "enabledMs": 1000,
                "enabledTicks": ticks,
                "sendFailures": 0,
                "linkLostWhileEnabled": 0,
                "estop": estop,
                "uncleanExit": unclean,
            },
        },
    ]
    with open(path, "w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row) + "\n")


write_dsrec(
    os.path.join(root, "good.dsrec"),
    [(True, False)] * 5 + [(False, False)] * 5 + [(True, False)] * 5 + [(False, False)] * 3,
)
write_dsrec(
    os.path.join(root, "single-phase.dsrec"),
    [(True, False)] * 5 + [(False, False)] * 10,
)
write_dsrec(
    os.path.join(root, "short-tail.dsrec"),
    [(True, False)] * 5 + [(False, False)] * 5 + [(True, False)] * 5 + [(False, False)] * 2,
)
write_dsrec(
    os.path.join(root, "estop.dsrec"),
    [(True, False)] * 5 + [(False, False)] * 5 + [(True, False)] * 5 + [(False, True)] * 3,
)
write_dsrec(
    os.path.join(root, "work/support/MatchSticksDriverStaion/captures/capture-fail.dsrec"),
    [(True, False)] * 4 + [(False, True)] * 3,
)

with open(os.path.join(root, "good.log"), "w", encoding="utf-8") as handle:
    handle.write(
        "[10:00:00.000] E2E 退出探针：40.0 秒后使能并正常退出（仅本机模拟器）\n"
        "[10:00:40.000] E2E 退出探针：已到达触发时间，准备使能并在 1.0 秒后正常退出（仅本机模拟器）\n"
        "[10:00:41.000] E2E 退出探针：即将调用 NSApp.terminate 正常退出（enabled=true，仅本机模拟器）\n"
        "应用退出收尾完成：alreadyTerminated=false\n"
    )
with open(os.path.join(root, "estop.log"), "w", encoding="utf-8") as handle:
    handle.write(
        "[10:00:00.000] E2E 退出探针：40.0 秒后使能并正常退出（仅本机模拟器）\n"
        "[10:00:40.000] E2E 退出探针：已到达触发时间，准备使能并在 1.0 秒后正常退出（仅本机模拟器）\n"
        "[10:00:40.650] E-STOP 触发（Space）\n"
        "E-STOP 来源诊断：source=sessionTap appActive=false globalStopReady=true enabledBefore=true practiceBefore=false\n"
        "[10:00:41.000] E2E 退出探针：终止阶段被拦截（estopEngaged），取消正常退出（仅本机模拟器）\n"
    )
with open(os.path.join(root, "missing-terminate.log"), "w", encoding="utf-8") as handle:
    handle.write(
        "[10:00:00.000] E2E 退出探针：40.0 秒后使能并正常退出（仅本机模拟器）\n"
        "[10:00:40.000] E2E 退出探针：已到达触发时间，准备使能并在 1.0 秒后正常退出（仅本机模拟器）\n"
    )
with open(os.path.join(root, "work/e2e.log"), "w", encoding="utf-8") as handle:
    handle.write(open(os.path.join(root, "estop.log"), encoding="utf-8").read())

write_session(os.path.join(root, "appquit.mssession"), "appQuit")
write_session(os.path.join(root, "estop.mssession"), "estop", estop=True)
write_session(os.path.join(root, "watchdog.mssession"), "watchdog")
write_session(
    os.path.join(root, "work/support/MatchSticksDriverStaion/Sessions/session-2.mssession"),
    "estop",
    estop=True,
)
PY_FIXTURES

q_out="$(python3 scripts/check-e2e-normal-quit.py \
    --capture "$quit_case/good.dsrec" \
    --log "$quit_case/good.log" \
    --quit-session "$quit_case/appquit.mssession" \
    --exit-code 0 --min-enabled-phases 2 --min-trailing-disabled 3 2>&1)" && q_rc=0 || q_rc=$?
if [ "$q_rc" -eq 0 ] && printf '%s' "$q_out" | grep -q '末尾连续 3 个非急停失能包'; then
    ok "check-e2e-normal-quit 对完整正常退出证据通过"
else
    bad "check-e2e-normal-quit 对合法正常退出失败（rc=${q_rc}）：${q_out}"
fi

for neg_spec in \
    "estop-log|$quit_case/good.dsrec|$quit_case/estop.log|$quit_case/appquit.mssession|0|2" \
    "estop-dsrec|$quit_case/estop.dsrec|$quit_case/good.log|$quit_case/appquit.mssession|0|2" \
    "estop-session|$quit_case/good.dsrec|$quit_case/good.log|$quit_case/estop.mssession|0|2" \
    "single-phase|$quit_case/single-phase.dsrec|$quit_case/good.log|$quit_case/appquit.mssession|0|2" \
    "short-tail|$quit_case/short-tail.dsrec|$quit_case/good.log|$quit_case/appquit.mssession|0|2" \
    "nonzero-exit|$quit_case/good.dsrec|$quit_case/good.log|$quit_case/appquit.mssession|15|2" \
    "missing-terminate|$quit_case/good.dsrec|$quit_case/missing-terminate.log|$quit_case/appquit.mssession|0|2" \
    "watchdog-session|$quit_case/good.dsrec|$quit_case/good.log|$quit_case/watchdog.mssession|0|2"
do
    IFS='|' read -r label cap_p log_p ses_p rc_v phases_v <<EOF_NEG
$neg_spec
EOF_NEG
    neg_out="$(python3 scripts/check-e2e-normal-quit.py \
        --capture "$cap_p" --log "$log_p" --quit-session "$ses_p" \
        --exit-code "$rc_v" --min-enabled-phases "$phases_v" --min-trailing-disabled 3 2>&1)" && neg_rc=0 || neg_rc=$?
    if [ "$neg_rc" -ne 0 ]; then
        ok "check-e2e-normal-quit 拒绝负例 ${label}"
    else
        bad "check-e2e-normal-quit 放行了负例 ${label}（输出：${neg_out}）"
    fi
done

diag578_out="$(
    set -euo pipefail
    source "$ROOT/scripts/e2e-failure-diagnostics.sh"
    preserve_e2e_failure_diagnostics "$quit_case/work" "$quit_case/work/support" "正常退出安全链" "$quit_case/keep-root" 2>&1
)"
keep578_dir="$(find "$quit_case/keep-root" -maxdepth 1 -type d -name 'matchsticks-e2e-failure.*' | head -1)"
if [ -n "$keep578_dir" ] && [ -f "$keep578_dir/captures/capture-fail.dsrec" ]; then
    ok "失败诊断转存保留 captures/*.dsrec 抓包证据（#578）"
else
    bad "失败诊断转存未保留 captures/*.dsrec"
fi
for needle in 'E-STOP 触发（Space）' 'E-STOP 来源诊断：source=sessionTap' '终止阶段被拦截（estopEngaged）' 'estopControls=3'; do
    case "$diag578_out" in
        *"$needle"*) ok "失败诊断摘要包含 #578 关键线索：$needle" ;;
        *) bad "失败诊断摘要缺少 #578 关键线索：${needle}" ;;
    esac
done

echo "== #493 build-app.sh DMG 创建：Resource busy 有限退避重试、并发锁隔离与完整日志 =="
assert_contains "build-app.sh 保持对外卷名为 \$APP_NAME" scripts/build-app.sh '-volname "$APP_NAME"'
assert_contains "build-app.sh 关闭创建期 Spotlight 索引" scripts/build-app.sh '-nospotlight'
assert_absent "build-app.sh 不再用 tail -1 截断 hdiutil 输出" scripts/build-app.sh 'hdiutil create -volname "$APP_NAME" -srcfolder "$OUT_DIR/stage" -ov -format UDZO "$DMG" | tail -1'
assert_contains "build-app.sh 接入退出状态保护收尾" scripts/build-app.sh 'matchsticks_exit_guard_finish'

dmg_snippet="$WORK/dmg-create-snippet.sh"
awk '/^# DMG-CREATE-START/{flag=1} /^# DMG-CREATE-END/{flag=0} flag' scripts/build-app.sh > "$dmg_snippet"
if [ -s "$dmg_snippet" ] && grep -Fq 'hdiutil create' "$dmg_snippet"; then
    ok "从 build-app.sh 抽取 DMG 创建段（$(wc -l < "$dmg_snippet" | tr -d ' ') 行）"
else
    bad "无法从 build-app.sh 抽取 DMG 创建段"
fi

make_dmg_fixture() { # $1=目录名；stdout 输出夹具路径
    local dir="$WORK/$1"
    mkdir -p "$dir/bin" "$dir/out/stage" "$dir/tmp"
    printf 'stage-payload\n' > "$dir/out/stage/payload.txt"
    cat > "$dir/bin/hdiutil" <<'EOF_HDI'
#!/bin/bash
{
    printf 'CALL'
    for arg in "$@"; do printf ' [%s]' "$arg"; done
    printf '\n'
} >> "$DMG_TEST_HDIUTIL_LOG"
target=""
for arg in "$@"; do target="$arg"; done
case "${DMG_HDIUTIL_MODE:-ok}" in
    ok)
        echo "hdiutil: stub warning line"
        printf 'FAKE-DMG-OK\n' > "$target"
        echo "created: $target"
        exit 0 ;;
    busy-then-ok)
        n=0
        if [ -f "$DMG_TEST_STATE" ]; then n="$(cat "$DMG_TEST_STATE")"; fi
        n=$((n + 1))
        echo "$n" > "$DMG_TEST_STATE"
        if [ "$n" -le 2 ]; then
            echo "hdiutil: attempt ${n} stdout detail before failure"
            echo "hdiutil: create failed - Resource busy" >&2
            exit 1
        fi
        echo "hdiutil: attempt ${n} stdout detail on success"
        printf 'FAKE-DMG-OK\n' > "$target"
        echo "created: $target"
        exit 0 ;;
    always-busy)
        echo "hdiutil: create failed - Resource busy (stderr)"
        echo "diskimages-helper: Resource busy diagnostic (stdout)"
        exit 1 ;;
    non-busy-fail)
        echo "hdiutil: create failed - Invalid argument" >&2
        exit 1 ;;
esac
echo "unexpected DMG_HDIUTIL_MODE=${DMG_HDIUTIL_MODE}" >&2
exit 64
EOF_HDI
    cat > "$dir/bin/sleep" <<'EOF_SLEEP'
#!/bin/bash
printf '%s\n' "${1:-}" >> "$DMG_TEST_SLEEP_LOG"
if [ -n "${DMG_TEST_SLEEP_HOOK:-}" ] && [ -f "${DMG_TEST_SLEEP_HOOK:-}" ]; then
    bash "$DMG_TEST_SLEEP_HOOK"
fi
exit 0
EOF_SLEEP
    chmod +x "$dir/bin/hdiutil" "$dir/bin/sleep"
    {
        printf '%s\n' '#!/bin/bash' 'set -euo pipefail'
        printf '%s\n' 'source "$DMG_TEST_ROOT/scripts/exit-guard.sh"'
        printf '%s\n' 'export PATH="$DMG_CASE_DIR/bin:/usr/bin:/bin"'
        printf '%s\n' 'export TMPDIR="$DMG_CASE_DIR/tmp"'
        printf '%s\n' 'APP_NAME="MatchSticks Driver Station"'
        printf '%s\n' 'OUT_DIR="$DMG_CASE_DIR/out"'
        printf '%s\n' 'VERSION="0.0.0-dmgtest"'
        cat "$dmg_snippet"
        printf '%s\n' 'matchsticks_exit_guard_finish'
    } > "$dir/run-dmg.sh"
    printf '%s\n' "$dir"
}

run_dmg_case() { # $1=夹具目录 $2=模式；其余环境经环境变量传入
    local dir="$1" mode="$2"
    (
        cd "$dir"
        clear_fixture_env
        env \
            DMG_TEST_ROOT="$ROOT" \
            DMG_CASE_DIR="$dir" \
            DMG_TEST_HDIUTIL_LOG="$dir/hdiutil.log" \
            DMG_TEST_SLEEP_LOG="$dir/sleep.log" \
            DMG_TEST_STATE="$dir/state" \
            DMG_HDIUTIL_MODE="$mode" \
            MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
            MATCHSTICKS_DMG_CREATE_LOCK_DIR="${TEST_DMG_LOCK_DIR:-$dir/dmg.lock}" \
            MATCHSTICKS_DMG_CREATE_LOCK_WAIT_SECONDS="${TEST_DMG_LOCK_WAIT:-20}" \
            DMG_TEST_SLEEP_HOOK="${TEST_DMG_SLEEP_HOOK:-}" \
            bash "$dir/run-dmg.sh" > "$dir/stdout" 2> "$dir/stderr"
    )
}

dmg_line_count() { # $1=文件；不存在或空文件输出 0
    if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi
}

# 1) 基线成功：一次通过，卷名与 -nospotlight 参数正确，无锁/临时文件残留
case_dir="$(make_dmg_fixture dmg-ok)"
dmg_rc=0; run_dmg_case "$case_dir" ok || dmg_rc=$?
if [ "$dmg_rc" -eq 0 ] && [ "$(cat "$case_dir/out/MatchSticks-DriverStaion-0.0.0-dmgtest.dmg" 2>/dev/null)" = "FAKE-DMG-OK" ]; then
    ok "正常 DMG 一次创建成功（rc=0）"
else
    bad "正常 DMG 创建失败（rc=${dmg_rc}）：$(cat "$case_dir/stderr")"
fi
assert_contains "hdiutil 参数保持 -volname MatchSticks Driver Station" "$case_dir/hdiutil.log" '[-volname] [MatchSticks Driver Station]'
assert_contains "hdiutil 带 -nospotlight" "$case_dir/hdiutil.log" '[-nospotlight]'
assert_contains "hdiutil 先写本次专属 .partial 临时文件（以 .dmg 结尾防自动改名）" "$case_dir/hdiutil.log" '.partial.'
if [ ! -d "$case_dir/dmg.lock" ] && [ -z "$(find "$case_dir/tmp" -mindepth 1 -print -quit 2>/dev/null)" ] \
    && [ -z "$(find "$case_dir/out" -name '*partial*' -print -quit 2>/dev/null)" ]; then
    ok "成功后锁目录、临时工作目录与 .partial 均已清理"
else
    bad "成功后残留锁或临时目录（lock=$([ -d "$case_dir/dmg.lock" ] && echo 1 || echo 0)，tmp=$(ls -A "$case_dir/tmp")）"
fi

# 2) Resource busy 连续 2 次后第 3 次成功：有限退避 1s、2s，完整错误日志保留
case_dir="$(make_dmg_fixture dmg-busy-recover)"
dmg_rc=0; run_dmg_case "$case_dir" busy-then-ok || dmg_rc=$?
if [ "$dmg_rc" -eq 0 ] && [ "$(cat "$case_dir/out/MatchSticks-DriverStaion-0.0.0-dmgtest.dmg" 2>/dev/null)" = "FAKE-DMG-OK" ]; then
    ok "Resource busy 重试后成功并产出最终 DMG（rc=0）"
else
    bad "Resource busy 重试后仍失败（rc=${dmg_rc}）：$(cat "$case_dir/stderr")"
fi
if [ "$(dmg_line_count "$case_dir/hdiutil.log")" = "3" ]; then
    ok "Resource busy 恢复场景恰好调用 hdiutil 3 次"
else
    bad "Resource busy 恢复场景 hdiutil 调用次数不符预期（期望 3，实际 $(dmg_line_count "$case_dir/hdiutil.log")）"
fi
if [ "$(cat "$case_dir/sleep.log" 2>/dev/null | tr '\n' ' ')" = "1 2 " ]; then
    ok "退避间隔依次为 1s、2s"
else
    bad "退避间隔不是 1、2：$(cat "$case_dir/sleep.log" 2>/dev/null | tr '\n' ' ')"
fi
assert_contains "完整保留第 1 次失败的 stdout 行" "$case_dir/stderr" 'hdiutil: attempt 1 stdout detail before failure'
assert_contains "完整保留 Resource busy stderr 原文" "$case_dir/stderr" 'hdiutil: create failed - Resource busy'
assert_contains "完整保留成功尝试的输出" "$case_dir/stdout" 'hdiutil: attempt 3 stdout detail on success'
if [ ! -d "$case_dir/dmg.lock" ] && [ -z "$(find "$case_dir/tmp" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    ok "重试成功后锁与临时目录均已释放"
else
    bad "重试成功后锁或临时目录未释放"
fi

# 3) 持续 Resource busy：至多 5 次尝试（退避 1/2/4/8），耗尽明确非零失败、日志全部保留、锁释放
case_dir="$(make_dmg_fixture dmg-busy-exhaust)"
dmg_rc=0; run_dmg_case "$case_dir" always-busy || dmg_rc=$?
if [ "$dmg_rc" -ne 0 ]; then ok "持续 Resource busy 耗尽重试后非零退出（rc=${dmg_rc}）"
else bad "持续 Resource busy 仍返回 0（假绿）"; fi
if [ "$(dmg_line_count "$case_dir/hdiutil.log")" = "5" ]; then
    ok "持续 Resource busy 严格停在 5 次尝试上限"
else
    bad "持续 Resource busy 调用 hdiutil $(dmg_line_count "$case_dir/hdiutil.log") 次（期望 5）"
fi
if [ "$(cat "$case_dir/sleep.log" 2>/dev/null | tr '\n' ' ')" = "1 2 4 8 " ]; then
    ok "耗尽前指数退避为 1/2/4/8s（最后一次失败后不再 sleep）"
else
    bad "耗尽前退避序列不符（实际：$(cat "$case_dir/sleep.log" 2>/dev/null | tr '\n' ' ')）"
fi
assert_contains "失败输出点名已达有限尝试上限" "$case_dir/stderr" '已达有限尝试上限'
assert_contains "失败输出保留完整 Resource busy 原文" "$case_dir/stderr" 'diskimages-helper: Resource busy diagnostic (stdout)'
if [ ! -f "$case_dir/out/MatchSticks-DriverStaion-0.0.0-dmgtest.dmg" ]; then
    ok "耗尽失败不留下伪造的最终 DMG"
else
    bad "耗尽失败仍留下最终 DMG"
fi
if [ ! -d "$case_dir/dmg.lock" ]; then
    ok "耗尽失败路径退出保护释放了 DMG 锁"
else
    bad "耗尽失败后锁未释放（死锁风险）"
fi
kept_dirs=( "$case_dir"/tmp/matchsticks-dmg-failed-logs.* )
if [ -d "${kept_dirs[0]}" ] && [ "$(ls "${kept_dirs[0]}"/hdiutil-attempt-*.log 2>/dev/null | wc -l | tr -d ' ')" = "5" ]; then
    ok "耗尽失败后完整保留 5 份 hdiutil 尝试日志文件"
else
    bad "耗尽失败未保留 5 份尝试日志：$(ls -la "$case_dir/tmp")"
fi

# 4) 非 Resource busy 错误：不重试，立即非零失败且完整报错
case_dir="$(make_dmg_fixture dmg-non-busy)"
dmg_rc=0; run_dmg_case "$case_dir" non-busy-fail || dmg_rc=$?
if [ "$dmg_rc" -ne 0 ] && [ "$(dmg_line_count "$case_dir/hdiutil.log")" = "1" ] \
    && [ "$(dmg_line_count "$case_dir/sleep.log")" = "0" ]; then
    ok "非 Resource busy 错误只调用 1 次即失败、不 sleep 重试（rc=${dmg_rc}）"
else
    bad "非 Resource busy 错误重试行为错误（rc=${dmg_rc}，hdiutil=$(dmg_line_count "$case_dir/hdiutil.log")，sleep=$(dmg_line_count "$case_dir/sleep.log")）"
fi
assert_contains "非 busy 错误原文完整输出" "$case_dir/stderr" 'hdiutil: create failed - Invalid argument'
if [ ! -d "$case_dir/dmg.lock" ]; then ok "非 busy 失败同样释放锁"; else bad "非 busy 失败未释放锁"; fi

# 5) 并发锁：死属主锁经原子回收后可继续；活属主未释放时有界等待后拒绝且不动他人锁
case_dir="$(make_dmg_fixture dmg-stale-owner)"
mkdir "$case_dir/dmg.lock"
printf '99999999 deadtoken\n' > "$case_dir/dmg.lock/owner"
dmg_rc=0; run_dmg_case "$case_dir" ok || dmg_rc=$?
if [ "$dmg_rc" -eq 0 ] && [ ! -d "$case_dir/dmg.lock" ] && [ -z "$(ls -d "$case_dir"/dmg.lock.reap.* 2>/dev/null || true)" ]; then
    ok "死属主残留锁被安全回收并完成打包，无 reap 目录残留（rc=0）"
else
    bad "死属主锁回收失败（rc=${dmg_rc}）：$(cat "$case_dir/stderr")"
fi

case_dir="$(make_dmg_fixture dmg-live-owner)"
sleep 30 &
live_owner_pid=$!
mkdir "$case_dir/dmg.lock"
printf '%s livetoken\n' "$live_owner_pid" > "$case_dir/dmg.lock/owner"
dmg_rc=0
TEST_DMG_LOCK_WAIT=2 run_dmg_case "$case_dir" ok || dmg_rc=$?
kill "$live_owner_pid" 2>/dev/null || true
wait "$live_owner_pid" 2>/dev/null || true
if [ "$dmg_rc" -ne 0 ] && [ "$(dmg_line_count "$case_dir/hdiutil.log")" = "0" ]; then
    ok "活属主持锁超时即有界失败，0 次 hdiutil 调用（rc=${dmg_rc}）"
else
    bad "活属主锁未阻止并发 hdiutil（rc=${dmg_rc}，hdiutil=$(dmg_line_count "$case_dir/hdiutil.log")）"
fi
if [ -f "$case_dir/dmg.lock/owner" ] && grep -q "livetoken" "$case_dir/dmg.lock/owner"; then
    ok "超时退出不删除其他会话的锁目录或 owner 文件"
else
    bad "超时退出误删了其他会话的锁（安全红线：不得抢占他人资源）"
fi
assert_contains "锁超时说明不抢占、不结束其他会话进程" "$case_dir/stderr" '不抢占、不结束其他会话进程'

# 6) 并发锁等待后对方释放：在 sleep 钩子里释放锁，下一次循环拿到锁并正常完成
case_dir="$(make_dmg_fixture dmg-lock-handoff)"
mkdir "$case_dir/dmg.lock"
printf '%s handofftoken\n' "$$" > "$case_dir/dmg.lock/owner"
cat > "$case_dir/release-lock.sh" <<EOF_HOOK
#!/bin/bash
rm -f "$case_dir/dmg.lock/owner"
rmdir "$case_dir/dmg.lock"
EOF_HOOK
chmod +x "$case_dir/release-lock.sh"
dmg_rc=0
TEST_DMG_SLEEP_HOOK="$case_dir/release-lock.sh" run_dmg_case "$case_dir" ok || dmg_rc=$?
if [ "$dmg_rc" -eq 0 ] && [ "$(dmg_line_count "$case_dir/hdiutil.log")" = "1" ] && [ ! -d "$case_dir/dmg.lock" ]; then
    ok "并发持锁者释放后下一次循环取得锁并成功打包（rc=0）"
else
    bad "锁交接场景失败（rc=${dmg_rc}）：$(cat "$case_dir/stderr")"
fi

echo "== #515 环境变量泄漏回归：外层干扰变量不进夹具，显式覆盖仍按设计生效 =="
# 模拟调用方（例如 detached HEAD 下跑 validate-all.sh）在外层合法导出的一批非默认控制变量。
# 只在子壳里调用本函数，子壳退出即还原，不污染本脚本后续用例。
export_env_fixture_leaks() {
    export MATCHSTICKS_DS_WINDOWS_REF=validate/non-beta-ref
    export WINDOWS_REF=validate/derived-non-beta
    export MATCHSTICKS_DS_LINUX_FALLBACK_APPROVED=1
    export MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许
    export MATCHSTICKS_DS_TEST_PORT_WAIT=not-a-number
    export MATCHSTICKS_DS_LINUX_SSH_HOST=leaked-ssh-host
    export MATCHSTICKS_DS_LINUX_SWIFT_BIN=relative/swift
    export MATCHSTICKS_DS_WINDOWS_WORKFLOW=leaked-workflow.yml
    export MATCHSTICKS_DS_WINDOWS_WAIT=not-a-number
    export MATCHSTICKS_DMG_CREATE_LOCK_DIR="$WORK/leaked-dmg.lock"
    export MATCHSTICKS_DMG_CREATE_LOCK_WAIT_SECONDS=not-a-number
    export MATCHSTICKS_DRIVER_STAION_TEST_ONLY=leakedFilter
    export MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT="$WORK/leaked-app-support"
    export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=leaked-external-screen
    export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=0
    export MATCHSTICKS_EXIT_GUARD_UNDER_TEST="$WORK/nonexistent-exit-guard.sh"
}

# A1：run_validation 全 mock 三端流程只依赖夹具默认 beta 分支与夹具 SSH/Swift 配置
leak_full_dir="$(make_fixture env-leak-full)"
leak_rc=0
(
    export_env_fixture_leaks
    run_validation "$leak_full_dir"
) || leak_rc=$?
if [ "$leak_rc" -eq 0 ]; then
    ok "外层注入非 beta WINDOWS_REF 等干扰变量时，run_validation 全 mock 三端流程照常通过"
else
    bad "干扰变量下 run_validation 失败（rc=${leak_rc}）：$(tail -n 6 "${leak_full_dir}/stdout")"
fi
assert_contains "泄漏隔离：mock 仍查询夹具 beta 远端分支" "${leak_full_dir}/commands.log" \
    'ls-remote --exit-code --heads origin refs/heads/beta'
assert_absent "泄漏隔离：不查询外层注入的非 beta 分支" "${leak_full_dir}/commands.log" \
    'refs/heads/validate/non-beta-ref'
assert_absent "泄漏隔离：不使用外层 SSH 主机" "${leak_full_dir}/commands.log" 'leaked-ssh-host'
assert_absent "泄漏隔离：不使用外层派生 WINDOWS_REF 变量" "${leak_full_dir}/commands.log" \
    'refs/heads/validate/derived-non-beta'
assert_contains "泄漏隔离：全流程跑到固定 SHA 的 Linux 归档" "${leak_full_dir}/commands.log" \
    "git	archive --format=tar $SHA"
assert_contains "泄漏隔离：三端汇总一致" "${leak_full_dir}/stdout" "三端 commit 一致：$SHA"

# A2：run_validation_with_path 同样隔离外层变量
leak_path_dir="$(make_fixture env-leak-path)"
leak_rc=0
(
    export_env_fixture_leaks
    run_validation_with_path "$leak_path_dir" "$leak_path_dir/bin:$PATH"
) || leak_rc=$?
if [ "$leak_rc" -eq 0 ]; then
    ok "外层注入干扰变量时，run_validation_with_path 全 mock 三端流程照常通过"
else
    bad "干扰变量下 run_validation_with_path 失败（rc=${leak_rc}）：$(tail -n 6 "${leak_path_dir}/stdout")"
fi
assert_contains "run_validation_with_path 泄漏隔离：仍查询夹具 beta 远端分支" "${leak_path_dir}/commands.log" \
    'ls-remote --exit-code --heads origin refs/heads/beta'
assert_absent "run_validation_with_path 泄漏隔离：不查询外层非 beta 分支" "${leak_path_dir}/commands.log" \
    'refs/heads/validate/non-beta-ref'
assert_contains "run_validation_with_path 泄漏隔离：全流程跑到 Linux 归档" "${leak_path_dir}/commands.log" \
    "git	archive --format=tar $SHA"

# A3：负向 mock 预检（缺 npx）在外层干扰变量下仍按夹具预期的原因失败，不被泄漏变量抢先报错
leak_pf_dir="$(make_fixture env-leak-tauri-no-npx)"
mark_all_steps_logging "$leak_pf_dir"
prepare_tauri_minbin "$leak_pf_dir" cargo node
leak_rc=0
(
    export_env_fixture_leaks
    run_validation_with_path "$leak_pf_dir" "$leak_pf_dir/minbin"
) || leak_rc=$?
if [ "$leak_rc" -ne 0 ]; then
    ok "干扰变量下缺 npx 预检用例仍非零失败（rc=${leak_rc}）"
else
    bad "干扰变量下缺 npx 预检用例误通过（rc=0）"
fi
assert_contains "干扰变量下预检失败原因仍是夹具构造的缺 npx" "${leak_pf_dir}/stdout" 'npx'
assert_contains "干扰变量下预检失败仍属前置缺失" "${leak_pf_dir}/stdout" '前置缺失'
assert_absent "泄漏的端口等待值未触发 validate-all 预检报错" "${leak_pf_dir}/stdout" \
    'MATCHSTICKS_DS_TEST_PORT_WAIT 必须是非负整数'
assert_absent "泄漏的 SWIFT_BIN 未触发 validate-all 预检报错" "${leak_pf_dir}/stdout" \
    'MATCHSTICKS_DS_LINUX_SWIFT_BIN 含目录时必须是绝对路径'
assert_absent "泄漏的 WINDOWS_REF 未让预检走到 ls-remote 报错" "${leak_pf_dir}/stdout" '无法访问 origin'
assert_tauri_preflight_zero_side_effects "$leak_pf_dir" "干扰变量下缺 npx"

# A4：外层误导出 MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许 / FALLBACK_APPROVED=1 时，未批准离线用例仍拒绝 fallback
leak_offline_dir="$(make_fixture env-leak-offline-unapproved)"
leak_rc=0
(
    export_env_fixture_leaks
    run_validation "$leak_offline_dir" VALIDATION_TEST_SSH_OFFLINE=1
) || leak_rc=$?
if [ "$leak_rc" -ne 0 ]; then
    ok "外层导出批准变量时，未批准离线夹具仍拒绝并停止（rc=${leak_rc}）"
else
    bad "外层批准变量泄漏进未批准离线夹具，误走了云端 fallback"
fi
assert_contains "未批准离线夹具仍询问是否允许 GitHub Linux" "${leak_offline_dir}/stdout" \
    '是否允许使用 GitHub 提供的 Linux 环境进行验证'
assert_absent "未批准离线夹具未进入云端 fallback" "${leak_offline_dir}/stdout" '用户已批准'
assert_absent "未批准离线夹具未执行 Linux 归档" "${leak_offline_dir}/commands.log" 'git	archive'

# A5：本用例显式传入 MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许 时，在外层干扰变量下仍按显式值生效
leak_approved_dir="$(make_fixture env-leak-offline-approved)"
leak_rc=0
(
    export_env_fixture_leaks
    run_validation "$leak_approved_dir" VALIDATION_TEST_SSH_OFFLINE=1 MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许
) || leak_rc=$?
if [ "$leak_rc" -eq 0 ]; then
    ok "显式传入批准变量覆盖外层干扰后，云端 fallback 用例照常完成"
else
    bad "显式批准覆盖在外层干扰下失效（rc=${leak_rc}）：$(tail -n 6 "${leak_approved_dir}/stdout")"
fi
assert_contains "显式批准覆盖：结果明确标为用户已批准" "${leak_approved_dir}/stdout" '用户已批准'
assert_contains "显式批准覆盖：其余变量仍按夹具 beta 分支隔离" "${leak_approved_dir}/commands.log" \
    'ls-remote --exit-code --heads origin refs/heads/beta'

# A6：run_core_fixture 不受外层端口等待、过滤器与 exit-guard 路径覆盖变量影响
leak_core_dir="$WORK/core-env-leak"
make_core_fixture "$leak_core_dir"
leak_rc=0
(
    export_env_fixture_leaks
    run_core_fixture "$leak_core_dir" ok-full __UNSET__
) || leak_rc=$?
if [ "$leak_rc" -eq 0 ]; then
    ok "外层端口/过滤器/exit-guard 干扰变量下，run_core_fixture 全量桩流程照常通过"
else
    bad "干扰变量下 run_core_fixture 失败（rc=${leak_rc}）：$(tail -n 6 "${leak_core_dir}/stdout")"
fi
assert_contains "run_core_fixture 泄漏隔离：按全量桩结果计数" "${leak_core_dir}/stdout" '16500 checks, 0 failures'
assert_contains "run_core_fixture 泄漏隔离：未被 MATCHSTICKS_EXIT_GUARD_UNDER_TEST 带偏" \
    "${leak_core_dir}/stdout" 'exit-guard 回归全部通过'

# A7：run_dmg_case 不受外层 MATCHSTICKS_DMG_* 锁目录与等待秒数干扰
leak_dmg_dir="$(make_dmg_fixture env-leak-dmg)"
leak_rc=0
(
    export_env_fixture_leaks
    run_dmg_case "$leak_dmg_dir" ok
) || leak_rc=$?
if [ "$leak_rc" -eq 0 ] && [ -f "${leak_dmg_dir}/out/MatchSticks-DriverStaion-0.0.0-dmgtest.dmg" ]; then
    ok "外层 MATCHSTICKS_DMG_* 干扰变量下，DMG 夹具照常使用自身锁目录完成"
else
    bad "干扰变量下 DMG 夹具失败（rc=${leak_rc}）：$(cat "${leak_dmg_dir}/stderr" 2>/dev/null || true)"
fi
if [ ! -e "$WORK/leaked-dmg.lock" ]; then
    ok "DMG 夹具未在外层指定的泄漏锁路径建锁"
else
    bad "DMG 夹具误用了外层泄漏的锁目录 ${WORK}/leaked-dmg.lock"
fi

echo "== #515 MATCHSTICKS_DS_WINDOWS_REF 功能：显式指定非默认分支生效，分支不匹配仍拦截 =="
# B1：外层已是另一个非 beta 值，本用例显式指定的 MATCHSTICKS_DS_WINDOWS_REF 仍优先并驱动 mock git 预检
ref_case_dir="$(make_fixture windows-ref-explicit)"
leak_rc=0
(
    export_env_fixture_leaks
    run_validation "$ref_case_dir" \
        MATCHSTICKS_DS_WINDOWS_REF=validate/explicit-ref \
        VALIDATION_TEST_BRANCH=validate/explicit-ref
) || leak_rc=$?
if [ "$leak_rc" -eq 0 ]; then
    ok "显式指定 MATCHSTICKS_DS_WINDOWS_REF=validate/explicit-ref 时三端 mock 流程通过"
else
    bad "显式 MATCHSTICKS_DS_WINDOWS_REF 指定分支时失败（rc=${leak_rc}）：$(cat "${ref_case_dir}/stdout")"
fi
assert_contains "显式 WINDOWS_REF：ls-remote 查询显式指定的分支" "${ref_case_dir}/commands.log" \
    'ls-remote --exit-code --heads origin refs/heads/validate/explicit-ref'
assert_absent "显式 WINDOWS_REF：不回落到夹具默认 beta 查询" "${ref_case_dir}/commands.log" \
    'refs/heads/beta'
assert_absent "显式 WINDOWS_REF：不被外层泄漏的非 beta 分支覆盖" "${ref_case_dir}/commands.log" \
    'refs/heads/validate/non-beta-ref'
assert_contains "显式 WINDOWS_REF：全流程跑到三端一致" "${ref_case_dir}/stdout" "三端 commit 一致：$SHA"

# B2：阳性对照——显式分支与夹具远端分支不一致时预检必须失败，证明该变量确实参与校验而非被写死忽略
ref_mismatch_dir="$(make_fixture windows-ref-mismatch)"
leak_rc=0
run_validation "$ref_mismatch_dir" MATCHSTICKS_DS_WINDOWS_REF=validate/mismatch-ref || leak_rc=$?
if [ "$leak_rc" -ne 0 ]; then
    ok "显式 MATCHSTICKS_DS_WINDOWS_REF 与远端分支不符时预检拦截（rc=${leak_rc}）"
else
    bad "显式 MATCHSTICKS_DS_WINDOWS_REF 分支不符仍通过（变量未生效）"
fi
assert_contains "分支不符对照：ls-remote 确实按显式分支查询" "${ref_mismatch_dir}/commands.log" \
    'ls-remote --exit-code --heads origin refs/heads/validate/mismatch-ref'
assert_contains "分支不符对照：预检报告无法访问 origin" "${ref_mismatch_dir}/stdout" '无法访问 origin'
assert_absent "分支不符对照：预检失败不启动 Mac 构建" "${ref_mismatch_dir}/commands.log" "swift	build"
assert_absent "分支不符对照：预检失败不归档 Linux" "${ref_mismatch_dir}/commands.log" 'git	archive'

# #624：整条链路作为非交互 shell 的后台作业起时，SIGINT 被继承忽略（调度器 validate-beta.sh 正是这样起
# validate-all.sh 的）。入口垫片要把它设回默认，被测脚本的 trap 才收得到 INT；垫片换回旧写法
# （trap - INT QUIT 再 exec）时本用例失败。
int_dir="$WORK/int-default-launcher"
mkdir -p "$int_dir"
printf '%s\n' '#!/bin/bash' "trap 'exit 130' INT TERM" 'echo ready' 'while :; do sleep 0.1; done' > "$int_dir/victim.sh"
cat > "$int_dir/inner.sh" <<'EOF'
#!/bin/bash
# 与 test-room-bench.sh 的中断用例同样的起法与发信号方式，只是等待加了 5 秒上限
set +e
set -m
bash "$1" "$2" bash "$2/victim.sh" > "$2/out.log" 2>&1 &
set +m
pid=$!
i=0
while [ "$i" -lt 50 ]; do
    grep -q ready "$2/out.log" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
done
kill -INT "$pid"
i=0
while [ "$i" -lt 50 ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
done
if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    exit 3
fi
wait "$pid"
EOF
set +e
int_rc=0
bash -c 'bash "$1/inner.sh" "$2" "$1" </dev/null & wait $!' _ "$int_dir" "$ROOT/scripts/fixtures/int-default-launcher.sh" || int_rc=$?
set -e
if [ "$int_rc" = 130 ]; then
    ok "#624 整条链路当后台作业起：被测脚本照样收得到 INT（退出码 130）"
else
    bad "#624 整条链路当后台作业起：被测脚本没有收到 INT（得到退出码 ${int_rc}）"
fi

echo "== #642 锁前预检收敛：锁前不得因进程/端口竞争失败，拿锁后复查不放松 =="
# 结构回归：三份固定端口测试入口里，进程/端口冲突检查函数（require_no_existing_processes /
# require_fixed_ports_free / preflight_ports_and_processes_free）的调用行一律只能在拿锁之后出现；
# 拿锁后还必须保留至少一次复查（fail-closed 不放松）。只统计裸调用行，函数定义行不计。
check_no_prelock_preflight() { # $1=脚本路径；违规时向 stdout 逐行报告并返回非零
    local script="$1"
    local acquire_line
    local fn
    local line_no
    local seen_after
    local bad=0
    acquire_line="$(grep -n -F 'matchsticks_test_port_lock_acquire "' "$script" | head -1 | cut -d: -f1)"
    if [ -z "$acquire_line" ]; then
        echo "$script: 找不到 matchsticks_test_port_lock_acquire 调用"
        return 1
    fi
    for fn in require_no_existing_processes require_fixed_ports_free preflight_ports_and_processes_free; do
        grep -Fq "$fn()" "$script" || continue
        seen_after=0
        while IFS= read -r line_no; do
            [ -n "$line_no" ] || continue
            if [ "$line_no" -lt "$acquire_line" ]; then
                echo "$script:$line_no: 锁前出现 ${fn}（#642：会破坏 FIFO 排队）"
                bad=1
            else
                seen_after=1
            fi
        done < <(awk -v fn="$fn" '{ line = $0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line); if (line == fn) print NR }' "$script")
        if [ "$seen_after" -eq 0 ]; then
            echo "$script: 拿锁之后没有 ${fn} 复查（#642：拿锁后的冲突复查不可丢）"
            bad=1
        fi
    done
    return "$bad"
}

for script in test-update.sh test-e2e.sh test-background-performance.sh; do
    if violations="$(check_no_prelock_preflight "scripts/$script")"; then
        ok "$script 无锁前进程/端口预检，拿锁后复查保留"
    else
        bad "$script 锁前预检违反 #642：$violations"
    fi
done

# 阳性对照：往副本的锁前重新塞回一次进程检查，结构检查必须抓得到（防结构断言假绿）
control642="$WORK/port-lock-642-control"
mkdir -p "$control642"
cp scripts/test-e2e.sh "$control642/test-e2e.sh"
python3 -I - "$control642/test-e2e.sh" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
needle = 'matchsticks_test_port_lock_acquire "test-e2e.sh"'
assert text.count(needle) == 1, text.count(needle)
open(path, "w", encoding="utf-8").write(text.replace(needle, 'require_no_existing_processes\n' + needle, 1))
PY
if check_no_prelock_preflight "$control642/test-e2e.sh" > "$control642/report.txt" 2>&1; then
    bad "阳性对照：锁前重新塞入 require_no_existing_processes 的副本未被结构检查抓到"
else
    ok "阳性对照：结构检查确实能抓回锁前预检回归"
fi

# 行为回归：会话 A 持 FIFO 锁并占用测试进程/端口；会话 B 设 MATCHSTICKS_DS_TEST_PORT_WAIT 排队，
# 不在锁前失败；A 释放后 B 拿锁、复查通过。检查函数取自真实 test-e2e.sh（进程名与端口替换为
# 夹具专用目标，逻辑与真实复查一致），锁本体用真实的 scripts/port-lock.sh。
q642="$WORK/port-lock-642-behavior"
mkdir -p "$q642/scripts"
cp scripts/port-lock.sh scripts/exit-guard.sh "$q642/scripts/"
{
    awk '/^require_no_existing_processes\(\) \{/,/^\}/' scripts/test-e2e.sh \
        | sed 's/for name in .*GHDSSim; do/for name in Mds642FixtureApp; do/'
    awk '/^require_fixed_ports_free\(\) \{/,/^\}/' scripts/test-e2e.sh \
        | sed -e 's/6767/59967/g' -e 's/6768/59968/g' -e 's/1740/59940/g' -e 's/1110/59910/g' -e 's/1150/59950/g'
} > "$q642/scripts/checks642.sh"
grep -q 'require_no_existing_processes()' "$q642/scripts/checks642.sh" || fail "642 夹具：require_no_existing_processes 抽取失败"
grep -q '59967' "$q642/scripts/checks642.sh" || fail "642 夹具：require_fixed_ports_free 端口替换失败"

cat > "$q642/scripts/runner642.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
ROOT="$1"
LOCK="$2"
MARK="$3"
source "$ROOT/scripts/port-lock.sh"
source "$ROOT/scripts/checks642.sh"
trap matchsticks_test_port_lock_release EXIT
trap 'exit 143' TERM
fail() { echo "✗ 642-runner $1" >&2; exit 1; }
# 无锁快检：纯参数/文件存在检查（不涉及端口与测试进程竞争）
[ -f "$ROOT/scripts/port-lock.sh" ] || fail "port-lock.sh 缺失"
[ -n "$MARK" ] || fail "缺少标记参数"
# 模拟锁前构建（真实脚本的 build-app.sh 全在拿锁之前完成）
sleep 0.3
# 进入固定端口 FIFO 锁队列
matchsticks_test_port_lock_acquire "test-642-runner" "$LOCK"
echo "acquired" > "$MARK"
# 拿锁后立即复查进程与端口（与真实脚本拿锁后的复查一致）
require_no_existing_processes
require_fixed_ports_free
echo "postlock-ok" >> "$MARK"
exit 0
EOF

cat > "$q642/scripts/holder642.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
ROOT="$1"
LOCK="$2"
source "$ROOT/scripts/port-lock.sh"
APP_PID=""
PORT_PID=""
cleanup() {
    matchsticks_test_port_lock_release || true
    [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null || true
    [ -n "$PORT_PID" ] && kill "$PORT_PID" 2>/dev/null || true
    [ -n "$APP_PID" ] && wait "$APP_PID" 2>/dev/null || true
    [ -n "$PORT_PID" ] && wait "$PORT_PID" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 143' TERM
matchsticks_test_port_lock_acquire "test-642-holder" "$LOCK"
# 模拟持锁会话的隔离测试实例（Mds642FixtureApp）与测试端口（UDP 59910）
perl -e 'exec {"/bin/sleep"} "Mds642FixtureApp", "300"' &
APP_PID=$!
perl -MIO::Socket::INET -e '$s=IO::Socket::INET->new(LocalAddr=>"0.0.0.0",LocalPort=>59910,Proto=>"udp") or die "bind failed"; sleep 300' &
PORT_PID=$!
echo ready > "$ROOT/holder.ready"
while [ ! -e "$ROOT/release-a" ]; do sleep 0.1; done
kill "$APP_PID" 2>/dev/null || true
kill "$PORT_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
wait "$PORT_PID" 2>/dev/null || true
APP_PID=""
PORT_PID=""
exit 0
EOF

q_lock="$q642/behavior.lock"
rm -f "$q642/release-a" "$q642/holder.ready"
MATCHSTICKS_DS_TEST_PORT_WAIT=30 bash "$q642/scripts/holder642.sh" "$q642" "$q_lock" >"$q642/holder.out" 2>&1 &
holder_pid=$!
i=0
while [ ! -f "$q642/holder.ready" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
if [ ! -f "$q642/holder.ready" ]; then
    kill -TERM "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    fail "642 夹具：会话 A 未在 10s 内持锁就绪（$(cat "$q642/holder.out")）"
fi
pgrep -x Mds642FixtureApp >/dev/null 2>&1 || fail "642 夹具：会话 A 的测试实例进程未起"
MATCHSTICKS_DS_TEST_PORT_WAIT=30 bash "$q642/scripts/runner642.sh" "$q642" "$q_lock" "$q642/b-acquired.txt" >"$q642/b.out" 2>&1 &
b_pid=$!
sleep 2
if kill -0 "$b_pid" 2>/dev/null; then
    ok "会话 B 在会话 A 持锁期间排队等待（未在锁前失败退出）"
else
    bad "会话 B 在锁前就退出了：$(cat "$q642/b.out")"
fi
[ ! -e "$q642/b-acquired.txt" ] || bad "会话 B 在会话 A 释放前进入了临界区"
touch "$q642/release-a"
i=0
while kill -0 "$b_pid" 2>/dev/null && [ "$i" -lt 120 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$b_pid" 2>/dev/null; then
    kill -TERM "$b_pid" 2>/dev/null || true
    wait "$b_pid" 2>/dev/null || true
    kill -TERM "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    bad "会话 B 在会话 A 释放后 12s 内未完成排队接管"
else
    b_rc=0
    wait "$b_pid" 2>/dev/null || b_rc=$?
    wait "$holder_pid" 2>/dev/null || true
    if [ "$b_rc" -eq 0 ] && [ -f "$q642/b-acquired.txt" ] && grep -q 'postlock-ok' "$q642/b-acquired.txt"; then
        ok "会话 A 释放后会话 B 拿锁并通过拿锁后的进程/端口复查"
    else
        bad "会话 B 排队后未正常完成（rc=${b_rc}）：$(cat "$q642/b.out")"
    fi
    grep -q '"event":"port_lock_wait"' "$q642/b.out" || bad "会话 B 没有记录 port_lock_wait 指标"
    grep -qE '"queue_wait_ms":[1-9][0-9]*' "$q642/b.out" || bad "会话 B 的排队等待时长记录为 0（未真正排队）"
fi

# 负对照：锁空闲但外部进程/端口仍被占用时，拿锁后复查必须失败，且绝不强杀外部进程
q_neg="$q642/negative"
mkdir -p "$q_neg"
perl -e 'exec {"/bin/sleep"} "Mds642FixtureApp", "300"' &
neg_app=$!
perl -MIO::Socket::INET -e '$s=IO::Socket::INET->new(LocalAddr=>"0.0.0.0",LocalPort=>59910,Proto=>"udp") or die "bind failed"; sleep 300' &
neg_port=$!
sleep 0.5
neg_rc=0
MATCHSTICKS_DS_TEST_PORT_WAIT=30 bash "$q642/scripts/runner642.sh" "$q642" "$q_neg/lock" "$q_neg/marker.txt" >"$q_neg/out.txt" 2>&1 || neg_rc=$?
if [ "$neg_rc" -ne 0 ] && [ -f "$q_neg/marker.txt" ] && grep -q 'acquired' "$q_neg/marker.txt" \
    && ! grep -q 'postlock-ok' "$q_neg/marker.txt"; then
    ok "负对照：拿锁后仍被外部进程/端口占用时立即失败（rc=${neg_rc}）"
else
    bad "负对照未按预期失败（rc=${neg_rc}）：$(cat "$q_neg/out.txt")"
fi
grep -q 'Mds642FixtureApp' "$q_neg/out.txt" && grep -q '不会强杀' "$q_neg/out.txt" \
    && ok "负对照：失败说明点名外部进程且声明不抢占" \
    || bad "负对照：失败说明未点名外部进程或未声明不抢占"
if kill -0 "$neg_app" 2>/dev/null && kill -0 "$neg_port" 2>/dev/null; then
    ok "负对照：外部进程与端口占用者未被强杀"
else
    bad "负对照：外部进程被测试强杀（安全红线）"
fi
kill "$neg_app" 2>/dev/null || true
kill "$neg_port" 2>/dev/null || true
wait "$neg_app" 2>/dev/null || true
wait "$neg_port" 2>/dev/null || true

echo "== ADR-0035：条件 Sparkle、去重收敛、温控限核、共享 Cargo 缓存与分层观测窗 =="
assert_contains "Package.swift 用 #if os(macOS) 条件化 Sparkle" Package.swift '#if os(macOS)'
assert_contains "full-validation.yml 固定 SHA 启用 Windows Swift 缓存" .github/workflows/full-validation.yml 'actions/cache@0057852bfaa89a56745cba8c7296529d2fc39830'
assert_contains "build-app.sh 支持 --host-arch-only 宿主单架构测试构建" scripts/build-app.sh '--host-arch-only'
assert_contains "test-update.sh 使用 --host-arch-only 减少测试期双架构编译" scripts/test-update.sh '--app-only --host-arch-only'
assert_contains "test-background-performance.sh 使用 --host-arch-only" scripts/test-background-performance.sh '--app-only --host-arch-only'
assert_contains "test-e2e.sh 仍保持默认 universal + DMG 构建" scripts/test-e2e.sh 'bash scripts/build-app.sh "'
assert_absent "test-e2e.sh 不跳过双架构 universal 检查" scripts/test-e2e.sh '--host-arch-only'
assert_contains "test-tauri-shell.sh 启用分桶共享 Cargo 缓存" scripts/test-tauri-shell.sh 'matchsticks_cargo_prepare_env tauri'
assert_contains "test-tauri-shell.sh 显式导出当前工作树 DSCORE_FFI_DIR 避免跨工作树 rpath 失效" scripts/test-tauri-shell.sh 'export DSCORE_FFI_DIR='
assert_contains "test-mds-ble.sh 启用分桶共享 Cargo 缓存" crates/mds-ble/scripts/test-mds-ble.sh 'matchsticks_cargo_prepare_env mds-ble'
assert_contains "test-mds-ble.sh 显式导出当前工作树 DSCORE_BT_PROTO_FFI_DIR 避免跨工作树 rpath 失效" crates/mds-ble/scripts/test-mds-ble.sh 'export DSCORE_BT_PROTO_FFI_DIR='

# build-tuning.sh 行为回归：限核、降权、共享 CARGO_TARGET_DIR 与 --fresh 隔离
tuning_out="$(
    unset MATCHSTICKS_DS_BUILD_JOBS MATCHSTICKS_DS_BUILD_NICE CARGO_TARGET_DIR CARGO_BUILD_JOBS MATCHSTICKS_DS_FRESH_BUILD
    source scripts/build-tuning.sh
    j="$(matchsticks_resolve_build_jobs)"
    n="$(matchsticks_resolve_build_nice)"
    matchsticks_cargo_prepare_env tauri
    printf 'jobs=%s\nnice=%s\ntarget=%s\n' "$j" "$n" "${CARGO_TARGET_DIR:-}"
)"
if [ "$(uname -s)" = "Darwin" ]; then
    grep -Eq '^jobs=[2-6]$' <<< "$tuning_out" && ok "macOS 默认编译限核落在 2..6 均衡档" || bad "macOS 默认编译限核异常：$tuning_out"
    grep -Fq 'nice=10' <<< "$tuning_out" && ok "macOS 默认编译降权为 nice 10" || bad "macOS 默认降权异常：$tuning_out"
fi
grep -Fq '/matchsticks-cargo-target/tauri' <<< "$tuning_out" \
    && ok "常规模式共享 CARGO_TARGET_DIR 指向共享 git 目录下 tauri 桶" \
    || bad "共享 CARGO_TARGET_DIR 未生效：$tuning_out"

fresh_target="$(
    unset CARGO_TARGET_DIR
    MATCHSTICKS_DS_FRESH_BUILD=1
    source scripts/build-tuning.sh
    matchsticks_cargo_prepare_env tauri
    printf '%s' "${CARGO_TARGET_DIR:-}"
)"
if [ -z "$fresh_target" ]; then
    ok "MATCHSTICKS_DS_FRESH_BUILD=1 时不复用共享 CARGO_TARGET_DIR"
else
    bad "MATCHSTICKS_DS_FRESH_BUILD=1 仍设置了共享目录：$fresh_target"
fi

# validate-all.sh 透传分层观测窗与 Linux 增量缓存开关
perf_full_dir="$(make_fixture adr35-full-env)"
printf '%s\n' '#!/bin/bash' 'printf "perf=%s fresh=%s\n" "${MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS:-}" "${MATCHSTICKS_DS_FRESH_BUILD:-}" >> "$VALIDATION_TEST_LOG"' > "$perf_full_dir/scripts/test-core.sh"
run_validation "$perf_full_dir" || bad "ADR-0035 full 环境变量夹具失败"
assert_contains "常规 full 透传 60s 后台观测窗与非 fresh 标记" "$perf_full_dir/commands.log" 'perf=60 fresh=0'
assert_contains "常规 full 启用 Linux 增量构建缓存开关" "$perf_full_dir/commands.log" 'MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE=1'

perf_stable_dir="$(make_fixture adr35-stable-env)"
printf '%s\n' '#!/bin/bash' 'printf "perf=%s fresh=%s\n" "${MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS:-}" "${MATCHSTICKS_DS_FRESH_BUILD:-}" >> "$VALIDATION_TEST_LOG"' > "$perf_stable_dir/scripts/test-core.sh"
run_validation "$perf_stable_dir" --stable || bad "ADR-0035 stable 环境变量夹具失败"
assert_contains "--stable 保持完整 180s 后台观测窗与 fresh=1" "$perf_stable_dir/commands.log" 'perf=180 fresh=1'
assert_contains "--stable 禁用 Linux 增量缓存以保证冷编" "$perf_stable_dir/commands.log" 'MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE=0'

# 后台性能观测窗硬下限负对照（<30s 必须拒绝）
if MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS=10 bash scripts/test-background-performance.sh >/dev/null 2>&1; then
    bad "test-background-performance.sh 放行了小于 30s 的观测窗"
else
    ok "test-background-performance.sh 拒绝小于 30s 的观测窗"
fi

# validate-beta.sh 端到端自动让位测试：旧提交活跃时，新提交启动会向旧提交发 TERM 并正常收尾
sup_dir="$WORK/supersede-beta"
mkdir -p "$sup_dir/scripts" "$sup_dir/bin" "$sup_dir/.git"
cp scripts/{validate-beta.sh,validation_batch.py,validation_state.py,exit-guard.sh} "$sup_dir/scripts/"
cat > "$sup_dir/bin/git" <<'EOF'
#!/bin/bash
set -eu
case "$*" in
    'rev-parse --git-common-dir') echo "$PWD/.git" ;;
    'rev-parse --verify HEAD') echo "$SUP_HEAD" ;;
    'status --porcelain') ;;
    'ls-remote --exit-code --heads origin refs/heads/beta') printf '%s\trefs/heads/beta\n' "$SUP_HEAD" ;;
    'merge-base --is-ancestor '*)
        if [ "$3" = "$SUP_OLD" ] && [ "$4" = "$SUP_NEW" ]; then exit 0; else exit 1; fi ;;
    'log --first-parent '*) printf '%s 12346\n%s 12345\n' "$SUP_NEW" "$SUP_OLD" ;;
    'diff '*'--raw '*) printf ':100644 100644 0000000 1111111 M\0Sources/DSCore/A.swift\0' ;;
    *) exit 41 ;;
esac
EOF
chmod +x "$sup_dir/bin/git"
cat > "$sup_dir/scripts/validate-all.sh" <<'EOF'
#!/bin/bash
if [ "$SUP_ROLE" = old ]; then
    trap 'echo old-terminated > "$PWD/old.term"; exit 143' TERM
    echo ready > "$PWD/old.ready"
    while :; do sleep 0.1; done
else
    echo new-ran > "$PWD/new.ran"
    exit 0
fi
EOF
chmod +x "$sup_dir/scripts/validate-all.sh"
(
    cd "$sup_dir"
    export PATH="$PWD/bin:$PATH" SUP_OLD="$SHA" SUP_NEW="$CHANGED_SHA"
    SUP_HEAD="$SHA" SUP_ROLE=old bash scripts/validate-beta.sh >old.log 2>&1 &
    old_beta=$!
    i=0
    while [ ! -f old.ready ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    SUP_HEAD="$CHANGED_SHA" SUP_ROLE=new bash scripts/validate-beta.sh >new.log 2>&1
    new_rc=$?
    old_rc=0
    wait "$old_beta" || old_rc=$?
    printf '%s %s\n' "$old_rc" "$new_rc" > rcs.txt
)
assert_contains "新 beta 提交平滑中止旧 beta 验证" "$sup_dir/old.term" 'old-terminated'
assert_contains "新 beta 提交正常接管并跑完" "$sup_dir/new.ran" 'new-ran'
assert_contains "新 beta 日志记录平滑中止提示" "$sup_dir/new.log" '平滑中止已过时的旧 beta 验证'

# ADR-0035 阶段 2：test-core.sh 双车道（锁外 pure 分片并行 + 锁内 fixed-port 串行）与防漏/防假绿回归
lane_dir="$WORK/test-core-two-lane"
make_core_fixture "$lane_dir"
printf '%s\n' '#!/bin/bash' 'echo "exit-guard 回归全部通过（fixture）"' > "$lane_dir/scripts/test-exit-guard.sh"
cat > "$lane_dir/scripts/port-lock.sh" <<'EOF'
matchsticks_test_port_lock_acquire() { echo "LOCK_ACQUIRE $1" >> "$LANE_TRACE"; }
matchsticks_test_port_lock_release() { echo "LOCK_RELEASE" >> "$LANE_TRACE"; }
EOF
cat > "$lane_dir/mock-bin/DSCoreTests" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "--filter" ]; then echo "scripts/test-core.sh" >&2; exit 64; fi
if [ "${1:-}" = "--supports-lanes" ]; then echo "${MOCK_LANES_CAP:-lanes:pure,fixed-port}"; exit 0; fi
filter="${MATCHSTICKS_DRIVER_STAION_TEST_ONLY-}"
if [ "$filter" = "__mds_zero_match_probe_428__" ]; then exit 1; fi
if [ "$filter" = "controlPacketGoldenMin" ]; then
    printf '  PASS  controlPacketGoldenMin\n\n2 checks, 0 failures\n'
    exit 0
fi
lane="${MATCHSTICKS_DRIVER_STAION_TEST_LANE:-all}"
shard="${MATCHSTICKS_DRIVER_STAION_TEST_SHARD:-none}"
printf 'RUN lane=%s shard=%s\n' "$lane" "$shard" >> "$LANE_TRACE"
if [ "$lane" = "pure" ]; then
    if [ "${LANE_FAIL_SHARD:-}" = "$shard" ]; then
        printf '  FAIL  pureFail\n\n10 checks, 1 failures\n'
        exit 1
    fi
    if [ "${LANE_EMPTY_SHARD:-}" = "$shard" ]; then
        printf '\n1 checks, 0 failures\n'
        exit 0
    fi
    for ((i = 1; i <= 75; i++)); do echo "  PASS  pure_${shard}_${i}"; done
    printf '\n4000 checks, 0 failures\n'
    exit 0
fi
if [ "$lane" = "isolated" ]; then
    for ((i = 1; i <= 50; i++)); do echo "  PASS  iso_${shard}_${i}"; done
    printf '\n3000 checks, 0 failures\n'
    exit 0
fi
if [ "$lane" = "fixed-port" ]; then
    for ((i = 1; i <= 80; i++)); do echo "  PASS  fixed_${i}"; done
    printf '\n5000 checks, 0 failures\n'
    exit 0
fi
exit 1
EOF
chmod +x "$lane_dir/mock-bin/DSCoreTests"

lane_trace="$lane_dir/trace.log"
: > "$lane_trace"
lane_rc=0
(
    cd "$lane_dir"
    clear_fixture_env
    env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY \
        PATH="$lane_dir/bin:$PATH" TMPDIR="$lane_dir/tmp" \
        VALIDATION_TEST_CORE_BIN="$lane_dir/mock-bin" LANE_TRACE="$lane_trace" \
        MATCHSTICKS_DS_CORE_WORKERS=3 MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
        bash scripts/test-core.sh
) > "$lane_dir/stdout" 2>&1 || lane_rc=$?
if [ "$lane_rc" -eq 0 ]; then
    ok "test-core.sh 双车道（3 路 pure + fixed-port）汇总通过（rc=0）"
else
    bad "test-core.sh 双车道汇总失败（rc=${lane_rc}）：$(tail -n 10 "$lane_dir/stdout")"
fi
assert_contains "双车道汇总准确累加 checks（3*4000+5000=17000）" "$lane_dir/stdout" '17000 checks, 0 failures'
assert_contains "双车道汇总准确累加套件数（3*75+80=305）" "$lane_dir/stdout" 'matched suites: 305 (pure=225 across 3 shards, fixed-port=80)'
lock_line="$(grep -n '^LOCK_ACQUIRE ' "$lane_trace" | head -1 | cut -d: -f1)"
pure_last="$(grep -n '^RUN lane=pure ' "$lane_trace" | tail -1 | cut -d: -f1)"
fixed_line="$(grep -n '^RUN lane=fixed-port ' "$lane_trace" | head -1 | cut -d: -f1)"
if [ -n "$lock_line" ] && [ -n "$pure_last" ] && [ -n "$fixed_line" ] \
    && [ "$pure_last" -lt "$lock_line" ] && [ "$lock_line" -lt "$fixed_line" ]; then
    ok "pure 分片全部在拿固定端口锁之前完成，fixed-port 严格在锁内运行"
else
    bad "双车道加锁时序异常（pure_last=${pure_last:-空} lock=${lock_line:-空} fixed=${fixed_line:-空}）"
fi

# 双车道负例：任一 pure 分片失败或 0 套件空跑必须拦截且不进入 fixed-port
: > "$lane_trace"
lane_fail_rc=0
(
    cd "$lane_dir"
    clear_fixture_env
    env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY \
        PATH="$lane_dir/bin:$PATH" TMPDIR="$lane_dir/tmp" \
        VALIDATION_TEST_CORE_BIN="$lane_dir/mock-bin" LANE_TRACE="$lane_trace" \
        LANE_FAIL_SHARD="2/3" MATCHSTICKS_DS_CORE_WORKERS=3 MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
        bash scripts/test-core.sh
) > "$lane_dir/fail.out" 2>&1 || lane_fail_rc=$?
if [ "$lane_fail_rc" -ne 0 ]; then
    ok "双车道负例：任一 pure 分片失败时整趟判失败（rc=${lane_fail_rc}）"
else
    bad "双车道负例：pure 分片失败却退出 0"
fi
assert_absent "pure 分片失败后不进入拿锁与 fixed-port" "$lane_trace" 'LOCK_ACQUIRE'

: > "$lane_trace"
lane_empty_rc=0
(
    cd "$lane_dir"
    clear_fixture_env
    env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY \
        PATH="$lane_dir/bin:$PATH" TMPDIR="$lane_dir/tmp" \
        VALIDATION_TEST_CORE_BIN="$lane_dir/mock-bin" LANE_TRACE="$lane_trace" \
        LANE_EMPTY_SHARD="3/3" MATCHSTICKS_DS_CORE_WORKERS=3 MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
        bash scripts/test-core.sh
) > "$lane_dir/empty.out" 2>&1 || lane_empty_rc=$?
if [ "$lane_empty_rc" -ne 0 ]; then
    ok "双车道负例：pure 分片 0 套件空跑即使退出 0 也被拦截（rc=${lane_empty_rc}）"
else
    bad "双车道负例：pure 分片空跑未拦截"
fi

# 三车道正向：pure（3 路）全部完成后才启动 isolated（2 路），两者全部完成后才拿固定端口锁跑 fixed-port
: > "$lane_trace"
three_rc=0
(
    cd "$lane_dir"
    clear_fixture_env
    env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY \
        PATH="$lane_dir/bin:$PATH" TMPDIR="$lane_dir/tmp" \
        VALIDATION_TEST_CORE_BIN="$lane_dir/mock-bin" LANE_TRACE="$lane_trace" \
        MOCK_LANES_CAP="lanes:pure,isolated,fixed-port" \
        MATCHSTICKS_DS_CORE_WORKERS=3 MATCHSTICKS_DS_ISOLATED_WORKERS=2 \
        MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
        bash scripts/test-core.sh
) > "$lane_dir/three.out" 2>&1 || three_rc=$?
if [ "$three_rc" -eq 0 ]; then
    ok "test-core.sh 三车道（3 路 pure → 2 路 isolated → fixed-port）汇总通过（rc=0）"
else
    bad "test-core.sh 三车道汇总失败（rc=${three_rc}）：$(tail -n 10 "$lane_dir/three.out")"
fi
assert_contains "三车道汇总准确累加 checks（3*4000+2*3000+5000=23000）" "$lane_dir/three.out" '23000 checks, 0 failures'
assert_contains "三车道汇总准确累加套件数（225+100+80=405）" "$lane_dir/three.out" 'matched suites: 405 (pure=225 across 3 shards, isolated=100 across 2 shards, fixed-port=80)'
t_pure_last="$(grep -n '^RUN lane=pure ' "$lane_trace" | tail -1 | cut -d: -f1)"
t_iso_first="$(grep -n '^RUN lane=isolated ' "$lane_trace" | head -1 | cut -d: -f1)"
t_iso_last="$(grep -n '^RUN lane=isolated ' "$lane_trace" | tail -1 | cut -d: -f1)"
t_lock_line="$(grep -n '^LOCK_ACQUIRE ' "$lane_trace" | head -1 | cut -d: -f1)"
t_fixed_line="$(grep -n '^RUN lane=fixed-port ' "$lane_trace" | head -1 | cut -d: -f1)"
if [ -n "$t_pure_last" ] && [ -n "$t_iso_first" ] && [ -n "$t_iso_last" ] && [ -n "$t_lock_line" ] && [ -n "$t_fixed_line" ] \
    && [ "$t_pure_last" -lt "$t_iso_first" ] && [ "$t_iso_last" -lt "$t_lock_line" ] && [ "$t_lock_line" -lt "$t_fixed_line" ]; then
    ok "三车道严格分阶段顺序：pure 全部完成后才起 isolated，两者均在拿锁前完成，fixed-port 严格在锁内"
else
    bad "三车道分阶段时序异常（pure_last=${t_pure_last:-空} iso=${t_iso_first:-空}..${t_iso_last:-空} lock=${t_lock_line:-空} fixed=${t_fixed_line:-空}）"
fi

# ADR-0035 阶段 3：validate-all.sh Mac 纯离线波次并行、信号处置保留（#624）、向 test-ui.sh 透传 SKIP_PREBUILD，以及波次吞错拦截
wave_dir="$(make_fixture adr35-mac-wave)"
printf '%s\n' '#!/bin/bash' 'printf "ui-skip-prebuild=%s\n" "${MATCHSTICKS_DS_SKIP_PREBUILD:-0}" >> "$VALIDATION_TEST_LOG"' > "$wave_dir/scripts/test-ui.sh"
printf '%s\n' '#!/bin/bash' 'trap "exit 130" INT' 'if [ -n "$(trap -p INT)" ]; then printf "wave-int-trap=ok\n" >> "$VALIDATION_TEST_LOG"; else echo "INT trap ignored" >&2; exit 1; fi' > "$wave_dir/scripts/test-icon.sh"
if run_validation "$wave_dir"; then
    ok "Mac 纯离线波次并行模式下三端 mock 流程正常通过"
else
    bad "Mac 纯离线波次并行失败：$(tail -n 8 "$wave_dir/stdout")"
fi
assert_contains "Mac 纯离线波次子脚本保留 SIGINT 默认处置可正常装 trap（#624）" "$wave_dir/commands.log" 'wave-int-trap=ok'
assert_contains "validate-all 预构建后向 test-ui.sh 透传 MATCHSTICKS_DS_SKIP_PREBUILD=1" "$wave_dir/commands.log" 'ui-skip-prebuild=1'
assert_contains "Mac 纯离线波次日志记录完成提示" "$wave_dir/stdout" 'Mac 纯离线波次完成'

wave_swallow_dir="$(make_fixture adr35-wave-swallow)"
printf '%s\n' '#!/bin/bash' 'echo "scripts/test-icon.sh: line 9: BAD_VAR: unbound variable" >&2' 'exit 0' > "$wave_swallow_dir/scripts/test-icon.sh"
if run_validation "$wave_swallow_dir"; then
    bad "Mac 纯离线波次中脚本以 0 退出但 stderr 吞掉未定义变量错误，竟然通过"
else
    ok "Mac 纯离线波次同样拦截以 0 退出却在 stderr 吞掉错误的脚本（#386）"
fi

# #659：test-ui.sh 与 test-star-link.sh 必须调用 build-tuning.sh 真实导出的 matchsticks_run_build_cmd
assert_absent "test-ui.sh 不再引用不存在的 matchsticks_run_throttled（#659）" scripts/test-ui.sh 'matchsticks_run_throttled'
assert_absent "test-star-link.sh 不再引用不存在的 matchsticks_run_throttled（#659）" scripts/test-star-link.sh 'matchsticks_run_throttled'
assert_contains "test-ui.sh 接入 matchsticks_run_build_cmd（#659）" scripts/test-ui.sh 'matchsticks_run_build_cmd'
assert_contains "test-star-link.sh 接入 matchsticks_run_build_cmd（#659）" scripts/test-star-link.sh 'matchsticks_run_build_cmd'

throttle_dir="$WORK/issue-659-throttle"
mkdir -p "$throttle_dir/bin"
cat > "$throttle_dir/bin/nice" <<'EOF'
#!/bin/bash
printf 'NICE %s\n' "$*" >> "$THROTTLE_LOG"
shift 2
exec "$@"
EOF
cat > "$throttle_dir/bin/swiftc" <<'EOF'
#!/bin/bash
printf 'SWIFTC %s\n' "$*" >> "$THROTTLE_LOG"
EOF
chmod +x "$throttle_dir/bin/nice" "$throttle_dir/bin/swiftc"
sed -n '/^ui_run_swiftc()/,/^}/p' scripts/test-ui.sh > "$throttle_dir/ui_fn.sh"
sed -n '/^star_run_swiftc()/,/^}/p' scripts/test-star-link.sh > "$throttle_dir/star_fn.sh"
: > "$throttle_dir/log"
(
    export PATH="$throttle_dir/bin:$PATH" THROTTLE_LOG="$throttle_dir/log"
    source scripts/build-tuning.sh
    source "$throttle_dir/ui_fn.sh"
    source "$throttle_dir/star_fn.sh"
    MATCHSTICKS_DS_BUILD_NICE=10 MATCHSTICKS_DS_BUILD_JOBS=4 ui_run_swiftc ui_a.swift
    MATCHSTICKS_DS_BUILD_NICE=10 MATCHSTICKS_DS_BUILD_JOBS=0 ui_run_swiftc ui_b.swift
    MATCHSTICKS_DS_BUILD_NICE=10 MATCHSTICKS_DS_BUILD_JOBS=4 star_run_swiftc star_a.swift
    MATCHSTICKS_DS_BUILD_NICE=10 MATCHSTICKS_DS_BUILD_JOBS=0 star_run_swiftc star_b.swift
)
assert_contains "ui_run_swiftc 在 JOBS=4 时经 nice -n 10 降权并注入 -j 4（#659）" "$throttle_dir/log" 'NICE -n 10 swiftc -j 4 ui_a.swift'
assert_contains "ui_run_swiftc 在 JOBS=0 时仍经 nice -n 10 降权（#659）" "$throttle_dir/log" 'NICE -n 10 swiftc ui_b.swift'
assert_contains "star_run_swiftc 在 JOBS=4 时经 nice -n 10 降权并注入 -j 4（#659）" "$throttle_dir/log" 'NICE -n 10 swiftc -j 4 star_a.swift'
assert_contains "star_run_swiftc 在 JOBS=0 时仍经 nice -n 10 降权（#659）" "$throttle_dir/log" 'NICE -n 10 swiftc star_b.swift'

# #658：Linux 增量缓存运行时显式绑定 MATCHSTICKS_DS_SOURCE_ROOT 到本次独立目录；非缓存路径必须清除外部残留环境变量
cache_root_dir="$WORK/issue-658-linux-cache-root"
make_core_fixture "$cache_root_dir"
printf '%s\n' '#!/bin/bash' 'echo "exit-guard 回归全部通过（fixture）"' > "$cache_root_dir/scripts/test-exit-guard.sh"
cat > "$cache_root_dir/bin/uname" <<'EOF'
#!/bin/bash
echo Linux
EOF
cat > "$cache_root_dir/bin/nproc" <<'EOF'
#!/bin/bash
echo 4
EOF
cat > "$cache_root_dir/bin/ss" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$cache_root_dir/bin/rsync" <<'EOF'
#!/bin/bash
set -euo pipefail
printf 'RSYNC %s\n' "$*" >> "$CACHE_RSYNC_LOG"
src="${@: -2:1}"
dst="${@: -1:1}"
mkdir -p "$dst"
EOF
cat > "$cache_root_dir/bin/swift" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then
    echo "Swift version 6.4.2-mock"
    exit 0
fi
if [ "${1:-}" = "build" ] && [[ " $* " == *" --show-bin-path "* ]]; then
    mkdir -p "$PWD/.build/debug"
    echo "$PWD/.build/debug"
    exit 0
fi
if [ "${1:-}" = "build" ]; then
    mkdir -p "$PWD/.build/debug"
    cp "$CACHE_MOCK_EXEC" "$PWD/.build/debug/DSCoreTests"
    chmod +x "$PWD/.build/debug/DSCoreTests"
    exit 0
fi
exit 0
EOF
cat > "$cache_root_dir/mock-bin/DSCoreTests" <<'EOF'
#!/bin/bash
set -euo pipefail
printf 'SRCROOT=%s lane=%s only=%s arg1=%s\n' \
    "${MATCHSTICKS_DS_SOURCE_ROOT-<unset>}" \
    "${MATCHSTICKS_DRIVER_STAION_TEST_LANE:-all}" \
    "${MATCHSTICKS_DRIVER_STAION_TEST_ONLY:-}" \
    "${1:-}" >> "$SRCROOT_TRACE"
if [ "${1:-}" = "--filter" ]; then echo "scripts/test-core.sh" >&2; exit 64; fi
if [ "${1:-}" = "--supports-lanes" ]; then echo "lanes:pure,isolated,fixed-port"; exit 0; fi
filter="${MATCHSTICKS_DRIVER_STAION_TEST_ONLY-}"
if [ "$filter" = "__mds_zero_match_probe_428__" ]; then exit 1; fi
if [ "$filter" = "controlPacketGoldenMin" ]; then
    printf '  PASS  controlPacketGoldenMin\n\n2 checks, 0 failures\n'
    exit 0
fi
lane="${MATCHSTICKS_DRIVER_STAION_TEST_LANE:-all}"
for ((i = 1; i <= 80; i++)); do echo "  PASS  s_${lane}_${i}"; done
printf '\n5000 checks, 0 failures\n'
EOF
chmod +x "$cache_root_dir/bin/"{uname,nproc,ss,rsync,swift} "$cache_root_dir/mock-bin/DSCoreTests"

cache_root_real="$(cd "$cache_root_dir" && pwd -P)"
: > "$cache_root_dir/rsync.log"
: > "$cache_root_dir/srcroot-cached.log"
cached_rc=0
(
    cd "$cache_root_dir"
    clear_fixture_env
    env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY \
        PATH="$cache_root_dir/bin:$PATH" TMPDIR="$cache_root_dir/tmp" \
        CACHE_RSYNC_LOG="$cache_root_dir/rsync.log" \
        CACHE_MOCK_EXEC="$cache_root_dir/mock-bin/DSCoreTests" \
        SRCROOT_TRACE="$cache_root_dir/srcroot-cached.log" \
        MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE=1 \
        MATCHSTICKS_DS_CORE_WORKERS=2 MATCHSTICKS_DS_ISOLATED_WORKERS=2 \
        MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
        bash scripts/test-core.sh
) > "$cache_root_dir/cached.out" 2>&1 || cached_rc=$?
if [ "$cached_rc" -eq 0 ]; then
    ok "Linux 增量缓存夹具下 test-core.sh 三车道执行通过（#658）"
else
    bad "Linux 增量缓存夹具失败（rc=${cached_rc}）：$(tail -n 10 "$cache_root_dir/cached.out")"
fi
assert_contains "Linux 增量缓存 rsync 显式排除 .git（#658）" "$cache_root_dir/rsync.log" '--exclude .git'
if [ -s "$cache_root_dir/srcroot-cached.log" ] \
    && ! grep -Fv "SRCROOT=${cache_root_real} " "$cache_root_dir/srcroot-cached.log" >/dev/null; then
    ok "Linux 增量缓存下全部探针与三车道均显式绑定 MATCHSTICKS_DS_SOURCE_ROOT 到本次独立目录（#658）"
else
    bad "Linux 增量缓存未把 MATCHSTICKS_DS_SOURCE_ROOT 绑定到独立目录：$(cat "$cache_root_dir/srcroot-cached.log")"
fi

: > "$cache_root_dir/srcroot-uncached.log"
uncached_rc=0
(
    cd "$cache_root_dir"
    clear_fixture_env
    env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY \
        PATH="$cache_root_dir/bin:$PATH" TMPDIR="$cache_root_dir/tmp" \
        CACHE_RSYNC_LOG="$cache_root_dir/rsync.log" \
        CACHE_MOCK_EXEC="$cache_root_dir/mock-bin/DSCoreTests" \
        SRCROOT_TRACE="$cache_root_dir/srcroot-uncached.log" \
        MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE=0 \
        MATCHSTICKS_DS_SOURCE_ROOT="/bogus/ambient/leaked/path" \
        MATCHSTICKS_DS_CORE_WORKERS=2 MATCHSTICKS_DS_ISOLATED_WORKERS=2 \
        MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
        bash scripts/test-core.sh
) > "$cache_root_dir/uncached.out" 2>&1 || uncached_rc=$?
if [ "$uncached_rc" -eq 0 ] \
    && [ -s "$cache_root_dir/srcroot-uncached.log" ] \
    && ! grep -Fv 'SRCROOT=<unset> ' "$cache_root_dir/srcroot-uncached.log" >/dev/null; then
    ok "非缓存路径清除外部残留 MATCHSTICKS_DS_SOURCE_ROOT，不接受调用方污染（#658）"
else
    bad "非缓存路径未清除外部 MATCHSTICKS_DS_SOURCE_ROOT（rc=${uncached_rc}）：$(cat "$cache_root_dir/srcroot-uncached.log")"
fi
assert_absent "IndRunIdentity（#585）严禁读取 MATCHSTICKS_DS_SOURCE_ROOT（#658 隔离边界）" Tests/DSCoreTests/MatchRoomIndEvidence.swift 'MATCHSTICKS_DS_SOURCE_ROOT'

echo
if [ "$FAIL" -eq 0 ]; then
    echo "validation script tests: $PASS passed"
else
    echo "validation script tests: $FAIL failed, $PASS passed" >&2
    exit 1
fi
matchsticks_exit_guard_finish

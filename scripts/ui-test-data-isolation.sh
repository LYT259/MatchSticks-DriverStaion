# shellcheck shell=bash
# 原生 UI 测试的数据目录隔离（#338）。由 scripts/test-ui.sh source；回归见 scripts/test-ui-data-isolation.sh。
#
# 背景：UI 测试宿主里有用例调 startSessionRecording() 时不指定 Outbox，DSModel 就把上传队列写到
# Application Support 根下的 MatchSticksDriverStaion/Outbox/queue.json；根没有被覆盖时那就是正式数据目录。
# 一趟全量会把它改写七八次，用户待上传的队列被写成空的。
#
# 这里管三件事：
#   1. 数据目录。调用者设了 MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT 就用它的：只补建、核对可写，
#      退出时不删（清理归调用者）。没设就给本次运行建一个唯一的，退出时删。建不出来、写不进、或者指回
#      正式位置，一律停下——任何情况下都不落到正式数据目录。
#   2. 替身家目录。宿主在 CFFIXED_USER_HOME 与 HOME 指向的一次性目录里运行：凡是绕开上面这个变量、
#      直接按家目录解析的写入（Application Support 默认路径、CFNetwork 缓存）都落在本次运行的目录里。
#      只改 HOME 不够，macOS 上 Foundation 的家目录 API 不看它；CFFIXED_USER_HOME 才管用，而 cfprefsd
#      照旧把偏好 plist 写到真实位置，设置 suite 的清理不受影响。
#      替身家里预先放好带哨兵的正式数据目录，matchsticks_ui_test_data_verify 比对前后快照，变了就失败。
#   3. 收尾。matchsticks_ui_test_data_cleanup 结束本脚本拉起的宿主、删掉本次运行自建的目录。脚本被
#      kill -9 带走的目录，下一次运行按属主进程还在不在来清扫；别人的目录不碰。
#   4. 测试设置 suite 的登记簿（#387）。宿主每建一个测试 suite，就把名字追加进本次运行的登记簿
#      （MATCHSTICKS_DRIVER_STAION_TEST_SUITE_LEDGER，宿主里的 TestSettingsSuite 认这个变量）；脚本自己的
#      设置 suite 也在里面。脚本收尾时按登记簿删一遍、等一会儿再复核一遍——宿主崩溃、被 kill -9、带着过滤参数
#      提前 exit，自己都删不了。脚本自己也被 kill -9 时，登记簿留在运行目录的上级，下一次运行的清扫按
#      「属主进程已经不在」把它连 suite 一起清掉。
#      只动登记簿里记下的、org.ghfrc.driverstation.test. 开头的名字；历史上留下的、没有登记簿的 plist 不碰。
#
# 宿主自己还有一道门禁：没有覆盖值就拒绝启动（Tests/MatchSticksDriverStaionUITests/UITestDataIsolation.swift）。
# 谁建的目录谁来删，这里不替宿主挑目录，宿主也不自己建。
#
# 用法（调用方 set -euo pipefail）：
#   source scripts/ui-test-data-isolation.sh
#   cleanup_on_exit() { matchsticks_ui_test_data_cleanup; …调用方自己的收尾…; }
#   trap cleanup_on_exit EXIT
#   trap 'exit 129' HUP
#   trap 'exit 130' INT
#   trap 'exit 143' TERM
#   matchsticks_ui_test_data_enter                          # 失败返回非零；放在任何会碰数据目录的子进程之前
#   matchsticks_ui_test_guard_selfcheck <宿主> <会写 Outbox 的模式>  # 编译完、正式跑之前
#   matchsticks_ui_test_run_host <宿主> [参数…]              # 返回宿主的退出码；子进程继承隔离
#   matchsticks_ui_test_data_verify                         # 全部宿主跑完后；替身正式目录有变化返回非零

MATCHSTICKS_UI_TEST_RUN_ROOT=""            # 本次运行自建的目录（数据目录、替身家目录都在里面）；空 = 还没进入隔离
MATCHSTICKS_UI_TEST_FAKE_HOME=""           # 替身家目录
MATCHSTICKS_UI_TEST_DATA_DIR=""            # 生效的数据目录
MATCHSTICKS_UI_TEST_OWNS_DATA_DIR=0        # 1 = 本次运行自建，退出时删；0 = 调用者的，退出时不动
MATCHSTICKS_UI_TEST_CHILD_PID=""           # 本脚本拉起的、还在运行的宿主
MATCHSTICKS_UI_TEST_STAND_IN_SNAPSHOT=""   # 替身正式目录进入隔离时的快照
MATCHSTICKS_UI_TEST_REAL_HOME="${HOME:-}"  # source 时的家目录：只用来认出「调用者的目录就是正式位置」
MATCHSTICKS_UI_TEST_PRODUCTION_REASON=""   # matchsticks_ui_test_is_production 判定为正式位置时写下的原因
MATCHSTICKS_UI_TEST_SUITE_LEDGER=""         # 本次运行的测试设置 suite 登记簿（#387）；空 = 还没进入隔离
MATCHSTICKS_UI_TEST_SUITE_LEFTOVER=""       # 延迟复核之后仍删不掉的 suite 名，收尾时报出来

matchsticks_ui_test_data_error() {
    echo "test-ui 数据目录隔离：$*" >&2
}

# 各次运行的目录都放在这个上级目录下，名字固定是 run-<pid>-<随机>；清扫遗留时只认这个样子。
matchsticks_ui_test_data_root() {
    local tmp="${TMPDIR:-/tmp}"
    while [ "$tmp" != "/" ] && [ "${tmp%/}" != "$tmp" ]; do tmp="${tmp%/}"; done
    printf '%s/matchsticks-driver-staion-ui-tests\n' "$tmp"
}

matchsticks_ui_test_pid_alive() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$1" 2>/dev/null
}

# 测试设置 suite 的名字（#387）：进程外清理只认 org.ghfrc.driverstation.test. 开头、后接至少一个字符、
# 字符限于字母数字下划线点连字符的。正式域 org.ghfrc.driverstation 没有这一段前缀，不会被当成测试 suite。
matchsticks_ui_test_suite_name_ok() { # $1=suite 名
    case "$1" in org.ghfrc.driverstation.test.[A-Za-z0-9_.-]*) ;; *) return 1 ;; esac
    case "$1" in *[!A-Za-z0-9_.-]*) return 1 ;; esac
    return 0
}

# 删一个测试 suite：经 cfprefsd 删掉整个域，再删它的 plist 文件。只删文件不行——cfprefsd 内存里还有这个域，
# 稍后会把它写回来；它自己删完也会留下一个空 plist，所以最后再删一次文件。
matchsticks_ui_test_suite_delete() { # $1=suite 名
    matchsticks_ui_test_suite_name_ok "$1" || return 0
    defaults delete "$1" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/$1.plist" 2>/dev/null || true
}

# 删掉一份登记簿里列出的全部 suite（不跳过任何名字）。读不了的登记簿不动它。
# macOS 上密集测试会登记 180+ 个 suite；按最多 8 路并发调用 defaults delete + rm，保持逐域经 cfprefsd 清理的语义不变。
matchsticks_ui_test_ledger_delete_all() { # $1=登记簿文件
    local name pids=() count=0
    [ -f "$1" ] && [ ! -L "$1" ] || return 0
    while IFS= read -r name || [ -n "$name" ]; do
        matchsticks_ui_test_suite_name_ok "$name" || continue
        (
            defaults delete "$name" >/dev/null 2>&1 || true
            rm -f "$HOME/Library/Preferences/$name.plist" 2>/dev/null || true
        ) &
        pids+=("$!")
        count=$((count + 1))
        if [ "$count" -ge 8 ]; then
            wait "${pids[@]}" 2>/dev/null || true
            pids=()
            count=0
        fi
    done < "$1"
    if [ "${#pids[@]}" -gt 0 ]; then
        wait "${pids[@]}" 2>/dev/null || true
    fi
    return 0
}

# 清扫被 kill -9 或断电留下的运行目录与登记簿：只删本机制建的、属于当前用户、属主进程已经不在的。
# 活着的会话的目录与登记簿一律不动；属主 pid 被别的进程复用，只会让遗留的多留一轮，不会误删。
matchsticks_ui_test_sweep_stale() { # $1=上级目录
    local root="$1" entry name owner suffix
    [ -d "$root" ] || return 0
    for entry in "$root"/run-* "$root"/suites-*; do
        name="${entry##*/}"
        owner=""
        case "$name" in
            run-*)
                [ -d "$entry" ] && [ ! -L "$entry" ] || continue
                owner="${name#run-}"
                owner="${owner%%-*}"
                case "$name" in
                    run-[0-9]*-[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]) ;;
                    *) continue ;;
                esac
                ;;
            suites-*)
                [ -f "$entry" ] && [ ! -L "$entry" ] || continue
                owner="${name#suites-}"
                owner="${owner%%-*}"
                suffix="${name#suites-"$owner"-}"
                case "$suffix" in ''|*[!A-Za-z0-9]*) continue ;; esac
                ;;
            *) continue ;;
        esac
        case "$owner" in ''|*[!0-9]*) continue ;; esac
        [ "$(stat -f '%u' "$entry" 2>/dev/null)" = "$(id -u)" ] || continue
        matchsticks_ui_test_pid_alive "$owner" && continue
        case "$name" in suites-*) matchsticks_ui_test_ledger_delete_all "$entry" ;; esac
        rm -rf -- "$entry" 2>/dev/null || true
    done
    return 0
}

# 进入隔离的中途失败：登记簿里还没有任何宿主登记的 suite（只有调用方自己的那一个，调用方会自己删），直接丢掉
matchsticks_ui_test_abandon_ledger() {
    if [ -n "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" ]; then
        rm -f "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" 2>/dev/null || true
    fi
    MATCHSTICKS_UI_TEST_SUITE_LEDGER=""
    return 0
}

# 延迟复核：先等一会儿，再看登记簿里的 suite 有没有（又）出现在盘上——cfprefsd 可能还有一笔没落完的写，
# 盖在刚做的删除上（2026-12-23 实测：密集写入后 8 秒才落盘）。又出现的再删一次，还在的记进 MATCHSTICKS_UI_TEST_SUITE_LEFTOVER。
matchsticks_ui_test_ledger_recheck() { # $1=等待秒数
    local ledger="$MATCHSTICKS_UI_TEST_SUITE_LEDGER" name waited=0
    [ -n "$ledger" ] && [ -f "$ledger" ] || return 0
    while [ "$waited" -lt "$1" ]; do
        sleep 1
        waited=$((waited + 1))
    done
    while IFS= read -r name || [ -n "$name" ]; do
        # 不合规的名字一律跳过：正式域的 plist 本来就该在，既不能删，也不能当成「删不掉的 suite」
        matchsticks_ui_test_suite_name_ok "$name" || continue
        [ -e "$HOME/Library/Preferences/$name.plist" ] || continue
        matchsticks_ui_test_suite_delete "$name"
        [ -e "$HOME/Library/Preferences/$name.plist" ] && MATCHSTICKS_UI_TEST_SUITE_LEFTOVER="$MATCHSTICKS_UI_TEST_SUITE_LEFTOVER $name"
    done < "$ledger"
    return 0
}

# 放在调用方 EXIT trap 的最后一步：删掉登记簿里的 suite，延迟复核，再删登记簿。
# 复核之后还有删不掉的 → 报出来并返回 1（调用方的退出状态保护会把它算成失败）；登记簿留着，下一次运行再清。
# 等待秒数由 MATCHSTICKS_UI_TEST_SUITE_RECHECK_SECONDS 给（默认 10，0 = 不等）。
matchsticks_ui_test_suites_finish() {
    local recheck="${MATCHSTICKS_UI_TEST_SUITE_RECHECK_SECONDS-10}" count
    case "$recheck" in ''|*[!0-9]*) recheck=10 ;; esac
    [ -n "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" ] || return 0
    matchsticks_ui_test_ledger_delete_all "$MATCHSTICKS_UI_TEST_SUITE_LEDGER"
    matchsticks_ui_test_ledger_recheck "$recheck"
    if [ -n "${MATCHSTICKS_UI_TEST_SUITE_LEFTOVER// /}" ]; then
        matchsticks_ui_test_data_error "测试设置 suite 删不掉（延迟复核 ${recheck}s 之后仍留在偏好目录）：${MATCHSTICKS_UI_TEST_SUITE_LEFTOVER# }"
        return 1
    fi
    count="$(grep -c . "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" 2>/dev/null)" || count=0
    echo "test-ui 设置 suite：本次登记 ${count} 个（含脚本自己的设置 suite），已全部删除；延迟复核 ${recheck}s 后没有再出现"
    rm -f "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" 2>/dev/null || true
    MATCHSTICKS_UI_TEST_SUITE_LEDGER=""
    return 0
}

# 只删本机制建的那种运行目录；别的路径一概不动。
matchsticks_ui_test_remove_run_root() { # $1=运行目录
    local root
    root="$(matchsticks_ui_test_data_root)"
    case "$1" in
        "$root"/run-[0-9]*-[A-Za-z0-9]*) rm -rf -- "$1" 2>/dev/null || true ;;
    esac
    return 0
}

# 逐字节快照：清单 + 每个文件的大小、修改时刻、SHA-256，加上目录自己的修改时刻
# （目录里出现过又删掉的文件也会留在目录的修改时刻里）。
matchsticks_ui_test_snapshot() { # $1=目录 $2=输出文件
    local dir="$1" out="$2" path
    dir="${dir%/}"
    {
        stat -f 'SELF %Fm' "$dir" 2>/dev/null
        find "$dir" -print0 2>/dev/null | LC_ALL=C sort -z | while IFS= read -r -d '' path; do
            path="${path#"$dir"/}"
            if [ -L "$dir/$path" ]; then
                printf 'LINK %s %s\n' "$path" "$(readlink "$dir/$path")"
            elif [ -d "$dir/$path" ]; then
                printf 'DIR %s %s\n' "$path" "$(stat -f '%Fm' "$dir/$path" 2>/dev/null)"
            elif [ -f "$dir/$path" ]; then
                printf 'FILE %s %s %s\n' "$path" "$(stat -f '%z|%Fm' "$dir/$path" 2>/dev/null)" \
                    "$(shasum -a 256 "$dir/$path" 2>/dev/null | cut -d ' ' -f1)"
            else
                printf 'OTHER %s\n' "$path"
            fi
        done
    } > "$out"
}

# 替身正式数据目录：照真实目录的样子放上哨兵——一条待上传的队列、日志、抓包、会话记录、AI 审计与策略文件；
# 三个旧品牌目录也各放一份。
matchsticks_ui_test_seed_stand_in() {
    local support="$MATCHSTICKS_UI_TEST_FAKE_HOME/Library/Application Support" brand
    for brand in MatchSticksDriverStaion MatchSticksDriverStation MatchSticksDS GHDriverStation; do
        mkdir -p "$support/$brand/Outbox" "$support/$brand/Logs" "$support/$brand/captures" \
                 "$support/$brand/Sessions" "$support/$brand/AI" || return 1
        printf 'sentinel-msdiag' > "$support/$brand/Outbox/sentinel-pending.msdiag" || return 1
        printf '%s' '{"items":[{"id":"sentinel-pending","fileName":"sentinel-pending.msdiag","createdAt":0,"attempts":0}],"uploadedCount":7}' \
            > "$support/$brand/Outbox/queue.json" || return 1
        printf 'sentinel-dslog' > "$support/$brand/Logs/sentinel.dslog" || return 1
        printf 'sentinel-dsrec' > "$support/$brand/captures/sentinel.dsrec" || return 1
        printf 'sentinel-session' > "$support/$brand/Sessions/sentinel.dslog" || return 1
        printf 'sentinel-audit' > "$support/$brand/AI/ai-audit.jsonl" || return 1
        printf 'sentinel-policy' > "$support/$brand/ai-headless-policy.json" || return 1
    done
    return 0
}

# 把路径解析成物理路径，尾段还不存在也行：找到最近的、已经存在的上级，取它的物理路径（符号链接在这一步解开），
# 再把剩下的各级按写法接上去，顺手消掉 . 与 ..。解析不了返回 1。
matchsticks_ui_test_physical_path() { # $1=路径；结果写 stdout
    local path="${1%/}" rest="" base segment out=""
    path="${path%/}"
    [ -n "$path" ] || return 1
    case "$path" in /*) ;; *) path="$PWD/$path" ;; esac
    while [ ! -e "$path" ]; do
        rest="/${path##*/}$rest"
        path="${path%/*}"
        [ -n "$path" ] || path="/"
    done
    base="$(cd -- "$path" 2>/dev/null && pwd -P)" || return 1
    rest="$base$rest"
    while [ -n "$rest" ]; do
        segment="${rest%%/*}"
        if [ "$rest" = "$segment" ]; then
            rest=""
        else
            rest="${rest#*/}"
        fi
        case "$segment" in
            ''|'.') ;;
            '..') out="${out%/*}" ;;
            *) out="$out/$segment" ;;
        esac
    done
    printf '%s\n' "${out:-/}"
}

# 这条路径是不是正式位置：等于家目录下的 Application Support，或者与四个品牌目录（正式数据目录）相同、落在它们里面。
# 是的话把原因写进 MATCHSTICKS_UI_TEST_PRODUCTION_REASON。
matchsticks_ui_test_is_production() { # $1=物理路径；是 → 0
    local path="${1%/}" real_base brand production
    MATCHSTICKS_UI_TEST_PRODUCTION_REASON=""
    [ -n "$MATCHSTICKS_UI_TEST_REAL_HOME" ] || return 1
    real_base="$(matchsticks_ui_test_physical_path "$MATCHSTICKS_UI_TEST_REAL_HOME/Library/Application Support")" || return 1
    if [ "$path" = "$real_base" ]; then
        MATCHSTICKS_UI_TEST_PRODUCTION_REASON="就是正式的 Application Support"
        return 0
    fi
    for brand in MatchSticksDriverStaion MatchSticksDriverStation MatchSticksDS GHDriverStation; do
        production="$real_base/$brand"
        if [ "$path" = "$production" ] || case "$path" in "$production"/*) true ;; *) false ;; esac; then
            MATCHSTICKS_UI_TEST_PRODUCTION_REASON="落在正式数据目录里（${production}）"
            return 0
        fi
    done
    return 1
}

# 调用者指定的数据目录：展开 ~、解析成物理路径，指回正式位置的先拒绝，然后才补建、核对可写。
# 结果写到 stdout，不合法返回 1。先拒绝再补建：落在正式数据目录里面的值不能先在里面建出东西来。
matchsticks_ui_test_resolve_explicit() { # $1=调用者给的原始值
    local path="$1"
    case "$path" in
        "~") path="$MATCHSTICKS_UI_TEST_REAL_HOME" ;;
        "~/"*) path="$MATCHSTICKS_UI_TEST_REAL_HOME${path#\~}" ;;
    esac
    if ! path="$(matchsticks_ui_test_physical_path "$path")"; then
        matchsticks_ui_test_data_error "调用者指定的数据目录解析不了：$1；不会改用正式数据目录"
        return 1
    fi
    if matchsticks_ui_test_is_production "$path"; then
        matchsticks_ui_test_data_error "调用者指定的数据目录${MATCHSTICKS_UI_TEST_PRODUCTION_REASON}；换一个目录，不会改用正式数据目录"
        return 1
    fi
    if ! mkdir -p -- "$path" 2>/dev/null || [ ! -d "$path" ] || [ ! -w "$path" ]; then
        matchsticks_ui_test_data_error "调用者指定的数据目录建不出来或不可写：$1；不会改用正式数据目录"
        return 1
    fi
    printf '%s\n' "$path"
}

# 进入隔离。调用者给了数据目录就用调用者的，否则建一个只属于本次运行的；随后导出覆盖值给所有子进程。
# 任何一步不成都在导出之前返回 1——子进程要么拿到一个确认可用的目录，要么根本不启动。
matchsticks_ui_test_data_enter() {
    local root explicit
    MATCHSTICKS_UI_TEST_RUN_ROOT=""
    MATCHSTICKS_UI_TEST_FAKE_HOME=""
    MATCHSTICKS_UI_TEST_DATA_DIR=""
    MATCHSTICKS_UI_TEST_OWNS_DATA_DIR=0
    MATCHSTICKS_UI_TEST_CHILD_PID=""
    MATCHSTICKS_UI_TEST_STAND_IN_SNAPSHOT=""
    MATCHSTICKS_UI_TEST_SUITE_LEDGER=""
    MATCHSTICKS_UI_TEST_SUITE_LEFTOVER=""
    root="$(matchsticks_ui_test_data_root)"
    if ! mkdir -p -- "$root" 2>/dev/null || [ ! -w "$root" ]; then
        matchsticks_ui_test_data_error "建不出测试运行目录 ${root}（检查 TMPDIR）；不会改用正式数据目录"
        return 1
    fi
    matchsticks_ui_test_sweep_stale "$root"
    if ! MATCHSTICKS_UI_TEST_RUN_ROOT="$(mktemp -d "$root/run-$$-XXXXXX" 2>/dev/null)" || [ -z "$MATCHSTICKS_UI_TEST_RUN_ROOT" ]; then
        MATCHSTICKS_UI_TEST_RUN_ROOT=""
        matchsticks_ui_test_data_error "建不出本次运行的目录（$root/run-$$-…）；不会改用正式数据目录"
        return 1
    fi
    # 登记簿（#387）：放在运行目录的上级、与运行目录并列，名字 suites-<pid>-<随机>；清扫按 pid 认属主
    MATCHSTICKS_UI_TEST_SUITE_LEDGER="$(mktemp "$root/suites-$$-XXXXXX" 2>/dev/null)" || MATCHSTICKS_UI_TEST_SUITE_LEDGER=""
    if [ -z "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" ] || [ ! -f "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" ]; then
        MATCHSTICKS_UI_TEST_SUITE_LEDGER=""
        matchsticks_ui_test_data_error "建不出本次运行的测试设置 suite 登记簿（$root/suites-$$-…）"
        matchsticks_ui_test_remove_run_root "$MATCHSTICKS_UI_TEST_RUN_ROOT"
        MATCHSTICKS_UI_TEST_RUN_ROOT=""
        return 1
    fi
    export MATCHSTICKS_DRIVER_STAION_TEST_SUITE_LEDGER="$MATCHSTICKS_UI_TEST_SUITE_LEDGER"
    # 调用方自己的设置 suite（MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE）也记进来：脚本被 kill -9 时靠它清
    case "${MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE:-}" in
        org.ghfrc.driverstation.test.*) printf '%s\n' "$MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE" >> "$MATCHSTICKS_UI_TEST_SUITE_LEDGER" ;;
    esac
    MATCHSTICKS_UI_TEST_FAKE_HOME="$MATCHSTICKS_UI_TEST_RUN_ROOT/home"
    if ! mkdir -p -- "$MATCHSTICKS_UI_TEST_FAKE_HOME" || ! matchsticks_ui_test_seed_stand_in; then
        matchsticks_ui_test_data_error "替身家目录没建起来（${MATCHSTICKS_UI_TEST_FAKE_HOME}）"
        matchsticks_ui_test_abandon_ledger
        matchsticks_ui_test_remove_run_root "$MATCHSTICKS_UI_TEST_RUN_ROOT"
        MATCHSTICKS_UI_TEST_RUN_ROOT=""
        MATCHSTICKS_UI_TEST_FAKE_HOME=""
        return 1
    fi
    matchsticks_ui_test_snapshot "$MATCHSTICKS_UI_TEST_FAKE_HOME/Library/Application Support" \
        "$MATCHSTICKS_UI_TEST_RUN_ROOT/stand-in-before.txt"
    MATCHSTICKS_UI_TEST_STAND_IN_SNAPSHOT="$MATCHSTICKS_UI_TEST_RUN_ROOT/stand-in-before.txt"

    explicit="${MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT:-}"
    if [ -n "$explicit" ]; then
        if ! explicit="$(matchsticks_ui_test_resolve_explicit "$explicit")"; then
            matchsticks_ui_test_abandon_ledger
            matchsticks_ui_test_remove_run_root "$MATCHSTICKS_UI_TEST_RUN_ROOT"
            MATCHSTICKS_UI_TEST_RUN_ROOT=""
            MATCHSTICKS_UI_TEST_FAKE_HOME=""
            MATCHSTICKS_UI_TEST_STAND_IN_SNAPSHOT=""
            return 1
        fi
        MATCHSTICKS_UI_TEST_DATA_DIR="$explicit"
        export MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT="$MATCHSTICKS_UI_TEST_DATA_DIR"
        echo "test-ui 数据目录隔离：沿用调用者指定的数据目录 ${MATCHSTICKS_UI_TEST_DATA_DIR}（退出时不删）"
    else
        MATCHSTICKS_UI_TEST_DATA_DIR="$MATCHSTICKS_UI_TEST_RUN_ROOT/support"
        MATCHSTICKS_UI_TEST_OWNS_DATA_DIR=1
        export MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT="$MATCHSTICKS_UI_TEST_DATA_DIR"
        echo "test-ui 数据目录隔离：本次运行自建 ${MATCHSTICKS_UI_TEST_DATA_DIR}（退出时删除）"
    fi
    return 0
}

# 守护子进程：本脚本被 kill -9 带走时没人跑收尾，由它替我们结束宿主。脚本还在、标记文件还在，它就只是等；
# 二者缺一（收尾会删掉标记所在的运行目录）就结束宿主后退场。
matchsticks_ui_test_watch_child() { # $1=宿主 pid $2=标记文件
    local parent=$$ child="$1" flag="$2"
    while [ -e "$flag" ] && matchsticks_ui_test_pid_alive "$parent"; do
        sleep 0.1
    done
    matchsticks_ui_test_pid_alive "$parent" || kill -TERM "$child" 2>/dev/null || true
}

# 等刚用 & 启动的宿主（$!）结束，返回它的退出码。后台启动 + wait 是为了信号能立刻打断等待；
# 被打断时 MATCHSTICKS_UI_TEST_CHILD_PID 还留着，收尾据此结束宿主。
matchsticks_ui_test_wait_child() {
    local status=0 watchdog flag="$MATCHSTICKS_UI_TEST_RUN_ROOT/host-running"
    MATCHSTICKS_UI_TEST_CHILD_PID=$!
    : > "$flag"
    matchsticks_ui_test_watch_child "$MATCHSTICKS_UI_TEST_CHILD_PID" "$flag" &
    watchdog=$!
    wait "$MATCHSTICKS_UI_TEST_CHILD_PID" || status=$?
    MATCHSTICKS_UI_TEST_CHILD_PID=""
    rm -f "$flag"
    wait "$watchdog" 2>/dev/null || true
    return "$status"
}

# 启动宿主。数据目录覆盖值经 export 继承；家目录换成替身。没进入隔离就拒绝启动。
matchsticks_ui_test_run_host() { # $1=宿主 $2…=参数
    if [ -z "$MATCHSTICKS_UI_TEST_RUN_ROOT" ]; then
        matchsticks_ui_test_data_error "还没进入隔离就启动宿主（先调 matchsticks_ui_test_data_enter）"
        return 1
    fi
    CFFIXED_USER_HOME="$MATCHSTICKS_UI_TEST_FAKE_HOME" HOME="$MATCHSTICKS_UI_TEST_FAKE_HOME" "$@" &
    matchsticks_ui_test_wait_child
}

# 去掉覆盖值启动，其余照旧。只给门禁自检用：宿主必须自己拒绝启动。
matchsticks_ui_test_run_host_unisolated() { # $1=宿主 $2…=参数
    if [ -z "$MATCHSTICKS_UI_TEST_RUN_ROOT" ]; then
        matchsticks_ui_test_data_error "还没进入隔离就启动宿主（先调 matchsticks_ui_test_data_enter）"
        return 1
    fi
    env -u MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT \
        CFFIXED_USER_HOME="$MATCHSTICKS_UI_TEST_FAKE_HOME" HOME="$MATCHSTICKS_UI_TEST_FAKE_HOME" "$@" &
    matchsticks_ui_test_wait_child
}

# 门禁自检：去掉覆盖值启动宿主，它必须以 2 退出并说明原因。它同样跑在替身家目录里——门禁没拦住的话，
# 写的也只是替身里的哨兵目录，随后的 matchsticks_ui_test_data_verify 会报出来。
# 传进来的模式要包含真的会写 Outbox 的用例（全量与 --safety-only 都有），门禁失灵时才看得出来。
matchsticks_ui_test_guard_selfcheck() { # $1=宿主 $2…=模式参数
    local status=0 log="$MATCHSTICKS_UI_TEST_RUN_ROOT/guard-selfcheck.log"
    matchsticks_ui_test_run_host_unisolated "$@" > "$log" 2>&1 || status=$?
    if [ "$status" -ne 2 ] || ! grep -q '测试必须隔离数据目录' "$log"; then
        cat "$log" >&2
        matchsticks_ui_test_data_error "门禁自检失败：去掉数据目录覆盖值后，宿主应当以 2 退出并说明原因（实际退出码 ${status}）"
        return 1
    fi
    return 0
}

# 全部宿主跑完后调用：替身正式目录（Application Support 整棵树）必须与进入隔离时逐字节相同。
matchsticks_ui_test_data_verify() {
    local support="$MATCHSTICKS_UI_TEST_FAKE_HOME/Library/Application Support"
    local after="$MATCHSTICKS_UI_TEST_RUN_ROOT/stand-in-after.txt"
    local diff_file="$MATCHSTICKS_UI_TEST_RUN_ROOT/stand-in-diff.txt"
    [ -n "$MATCHSTICKS_UI_TEST_RUN_ROOT" ] || return 0
    matchsticks_ui_test_snapshot "$support" "$after"
    if ! diff "$MATCHSTICKS_UI_TEST_STAND_IN_SNAPSHOT" "$after" > "$diff_file" 2>&1; then
        matchsticks_ui_test_data_error "测试期间有代码绕过 ${MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT}，写了替身里的正式数据目录。去掉路径前缀后的前后差异："
        sed -e "s|$support||g" "$diff_file" | head -40 >&2
        return 1
    fi
    return 0
}

# 放在调用方 EXIT trap 的第一步：结束本脚本拉起的宿主，再删本次运行自建的目录。
# 调用者指定的数据目录不在这里删，它归调用者。信号要先经 trap 转成 exit 才会走到这里。
matchsticks_ui_test_data_cleanup() {
    local pid="${MATCHSTICKS_UI_TEST_CHILD_PID:-}" waited=0
    if [ -n "$pid" ] && matchsticks_ui_test_pid_alive "$pid"; then
        kill -TERM "$pid" 2>/dev/null || true
        while [ "$waited" -lt 30 ] && matchsticks_ui_test_pid_alive "$pid"; do
            sleep 0.1
            waited=$((waited + 1))
        done
        if matchsticks_ui_test_pid_alive "$pid"; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
        wait "$pid" 2>/dev/null || true
    fi
    MATCHSTICKS_UI_TEST_CHILD_PID=""
    if [ -n "$MATCHSTICKS_UI_TEST_RUN_ROOT" ]; then
        matchsticks_ui_test_remove_run_root "$MATCHSTICKS_UI_TEST_RUN_ROOT"
    fi
    if [ "$MATCHSTICKS_UI_TEST_OWNS_DATA_DIR" = 1 ]; then
        MATCHSTICKS_UI_TEST_DATA_DIR=""
    fi
    MATCHSTICKS_UI_TEST_RUN_ROOT=""
    MATCHSTICKS_UI_TEST_FAKE_HOME=""
    MATCHSTICKS_UI_TEST_STAND_IN_SNAPSHOT=""
    MATCHSTICKS_UI_TEST_OWNS_DATA_DIR=0
    return 0
}

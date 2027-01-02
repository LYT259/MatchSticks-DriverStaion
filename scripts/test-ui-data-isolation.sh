#!/bin/bash
# scripts/test-ui-data-isolation.sh — 原生 UI 测试入口的数据目录隔离回归（#338）
#
# 跑的是真的 scripts/test-ui.sh（拷进夹具目录），只把 swift / swiftc 换成桩、宿主换成会留痕的替身：
# 不编译、不联网、不启动 App，一分钟内跑完。可由 validate-all.sh 自动发现。
#
# 每个场景都把脚本放进一个替身用户环境里跑：
#   - HOME 指向一次性家目录，里面的 Library/Application Support 照正式数据目录的样子放好哨兵；
#   - TMPDIR 指向一次性目录，运行目录建在那里，清扫也只扫那里；
#   - 其余环境变量一概不带（env -i），所以「调用者没设覆盖值」是真的没设。
# 每个场景前后给替身正式数据目录拍摘要，必须一模一样。
# 十一节起是测试设置 suite 登记簿的回归（#387）：/usr/bin/defaults 换成会留痕的替身，宿主替身多了几个
# STUB_HOST_BEHAVIOR（见下）。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
mkdir -p "$ROOT/.build"
WORK="$(mktemp -d "$ROOT/.build/ui-data-isolation-tests.XXXXXX")"
# 调试：UI_DATA_ISOLATION_KEEP=1 时跑完不删夹具目录（默认删）
[ "${UI_DATA_ISOLATION_KEEP:-0}" = 1 ] && echo "夹具目录（调试保留）：$WORK"
# 退出状态保护（#386，scripts/exit-guard.sh）：macOS 自带的 bash 3.2 在 set -e + EXIT trap 下遇到未定义变量时是带着 0
# 进 EXIT trap 的：没跑到末尾就以 0 退出算失败
source scripts/exit-guard.sh
matchsticks_exit_guard_install '[ "${UI_DATA_ISOLATION_KEEP:-0}" = 1 ] || rm -rf "$WORK"'
PASS=0
FAIL=0
RC=0
EXTRA_ENV=()

ok() { echo "  ✓ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ✗ $1"; FAIL=$((FAIL + 1)); }
check() { # $1=描述；其余是一条命令，返回 0 即通过
    local description="$1"
    shift
    if "$@"; then ok "$description"; else bad "$description"; fi
}
# 断言用的谓词
same() { [ "$1" = "$2" ]; }
differs() { [ "$1" != "$2" ]; }
count_is() { [ "$1" -eq "$2" ]; }
rc_is() { [ "$RC" -eq "$1" ]; }
exists() { [ -e "$1" ]; }
missing() { [ ! -e "$1" ]; }
grep_q() { grep -q -- "$1" "$2" 2>/dev/null; }
count_lines() { grep -c . || true; }                       # stdin 的非空行数；0 行也返回 0
pid_dead() { ! kill -0 "$1" 2>/dev/null; }
dead_within() { # $1=pid $2=秒内
    local i
    for i in $(seq 1 $(($2 * 10))); do
        pid_dead "$1" && return 0
        sleep 0.1
    done
    pid_dead "$1"
}
tail_of() { tail -n "${2:-3}" "$1" 2>/dev/null | tr '\n' ' ' | cut -c1-400; }
leftover_count() { ls -A "$1" 2>/dev/null | wc -l | tr -d ' '; }
both_zero() { [ "$1" -eq 0 ] && [ "$2" -eq 0 ]; }

seed_stand_in() { # $1=家目录；照正式数据目录的样子放哨兵
    local support="$1/Library/Application Support" brand
    for brand in MatchSticksDriverStaion MatchSticksDriverStation MatchSticksDS GHDriverStation; do
        mkdir -p "$support/$brand/Outbox" "$support/$brand/Logs" "$support/$brand/captures" \
                 "$support/$brand/Sessions" "$support/$brand/AI"
        printf 'sentinel-msdiag' > "$support/$brand/Outbox/sentinel-pending.msdiag"
        printf '%s' '{"items":[{"id":"sentinel-pending","fileName":"sentinel-pending.msdiag","createdAt":0,"attempts":0}],"uploadedCount":7}' \
            > "$support/$brand/Outbox/queue.json"
        printf 'sentinel-dslog' > "$support/$brand/Logs/sentinel.dslog"
        printf 'sentinel-dsrec' > "$support/$brand/captures/sentinel.dsrec"
        printf 'sentinel-session' > "$support/$brand/Sessions/sentinel.dslog"
        printf 'sentinel-audit' > "$support/$brand/AI/ai-audit.jsonl"
        printf 'sentinel-policy' > "$support/$brand/ai-headless-policy.json"
    done
}

# 与被测脚本里的快照无关的另一套算法：整棵树的清单 + 大小 + 修改时刻 + 类型，再加每个文件的内容哈希，最后压成一个摘要。
# 范围是替身家目录里的 Library/Application Support 整棵树（四个品牌的正式数据目录都在这下面）。
# 家目录下的 Library/Preferences 不算：#387 起 defaults 替身会在那里建、删测试 suite 的 plist，本来就该变。
stand_in_digest() { # $1=家目录
    local support="$1/Library/Application Support"
    {
        (cd "$support" && find . -print0 | LC_ALL=C sort -z | xargs -0 stat -f '%N|%z|%Fm|%HT')
        (cd "$support" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256)
    } | shasum -a 256 | cut -d' ' -f1
}
stand_in_unchanged() { # $1=夹具目录 $2=进入场景前的摘要
    [ "$(stand_in_digest "$1/home")" = "$2" ]
}

make_fixture() { # $1=名称；夹具目录写到 stdout
    local dir="$WORK/$1" resources="Sources/MatchSticksDriverStaion/Resources"
    mkdir -p "$dir/scripts" "$dir/bin" "$dir/$resources/AppIcons" "$dir/$resources/Gamepads" "$dir/$resources/Countdown" \
             "$dir/Sources/DSCore/Resources/en.lproj" "$dir/tmp" \
             "$dir/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64/Sparkle.framework"
    cp scripts/test-ui.sh scripts/ui-test-data-isolation.sh scripts/exit-guard.sh "$dir/scripts/"
    cp "$resources/FOGHORN.wav" "$dir/$resources/"
    cp Sources/DSCore/Resources/en.lproj/Localizable.strings "$dir/Sources/DSCore/Resources/en.lproj/"
    cat > "$dir/bin/swift" <<'EOF'
#!/bin/bash
# swift 桩：test-ui.sh 只调一次 swift build。
echo "swift $*" >> "$FIXTURE/commands.log"
EOF
    cat > "$dir/bin/swiftc" <<'EOF'
#!/bin/bash
# swiftc 桩：不编译。输出是测试宿主时把替身放过去，输出是 DSCore 的 dylib 时留个空文件。
out=""
while [ $# -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi
done
echo "swiftc -o $out" >> "$FIXTURE/commands.log"
case "$out" in
    .build/uitest/libDSCore.dylib) : > "$out"; : > .build/uitest/DSCore.swiftmodule ;;
    .build/MatchSticksDriverStaionUIStateTests) cp "$FIXTURE/stub-host.sh" "$out" ;;
    *) echo "unexpected swiftc output: $out" >&2; exit 1 ;;
esac
EOF
    cat > "$dir/stub-host.sh" <<'EOF'
#!/bin/bash
# 测试宿主的替身。契约照真实宿主：没有数据目录覆盖值就拒绝启动（退出码 2 + 说明）。
# 每次启动把自己看到的隔离环境记进 host.log，字段用 | 分开（路径里有空格）：
#   HOST|<guard 或 run>|pid|ppid|覆盖值|HOME|CFFIXED_USER_HOME|设置 suite|参数
# guard 是门禁自检那一趟（脚本故意去掉覆盖值），run 是正式趟。
# STUB_HOST_BEHAVIOR：
#   normal             照 startSessionRecording() 不传 Outbox 的用例，往数据目录写一份 queue.json
#   noguard            不实现门禁（覆盖值为空照跑）
#   bypass             normal 之外，再按家目录默认解析去写正式数据目录，模拟绕过覆盖值的用例
#   fail               退出码 7
#   killed             自己 kill -9
#   hang               挂住等 stop 文件（信号场景用）；hang-ignore-term 另外不理 TERM
#   suites             normal 之外，登记两个测试 suite（#387）：plist 写进替身家目录的偏好目录，名字追加进登记簿
#   suites-killed      suites 之后 kill -9（自己来不及删）
#   suites-hang        suites 之后挂住等 stop 文件（脚本被信号、被 kill -9 的场景用）
#   suites-late-write  suites 之后退出；另一个后台进程在脚本收尾、按登记簿删过一遍之后 1 秒，把登记过的 plist 写回来
#                      （模拟 cfprefsd 没落完的写；只有延迟复核的等待才拦得住）
#   suites-undeletable suites 之后，把其中一个 plist 换成删不掉的目录（rm -f 删不了目录）
override="${MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT:-}"
echo "$PPID" > "$FIXTURE/script.pid"
echo "$$" > "$FIXTURE/host.pid"
if [ -z "$override" ]; then
    echo "HOST|guard|$$|$PPID|$override|$HOME|${CFFIXED_USER_HOME:-}|${MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE:-}|$*" >> "$FIXTURE/host.log"
    if [ "${STUB_HOST_BEHAVIOR:-normal}" != "noguard" ]; then
        echo "UIStateTests: 测试必须隔离数据目录（没有设置 MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT）"
        exit 2
    fi
fi
echo "HOST|run|$$|$PPID|$override|$HOME|${CFFIXED_USER_HOME:-}|${MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE:-}|$*" >> "$FIXTURE/host.log"
# 孙进程：隔离环境要一路继承下去
( echo "GRANDCHILD|$MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT|$HOME|${CFFIXED_USER_HOME:-}" >> "$FIXTURE/host.log" )
register_suites() { # #387：照真实宿主的做法，每建一个 suite 就把名字追加进登记簿
    # 真实的 cfprefsd 不认替身家目录：suite 的 plist 照旧落在脚本那个家目录的 Library/Preferences。替身照此办理。
    local ledger="${MATCHSTICKS_DRIVER_STAION_TEST_SUITE_LEDGER:-}" name prefs="${STUB_REAL_PREFS:-$HOME/Library/Preferences}"
    echo "LEDGER|$ledger" >> "$FIXTURE/host.log"
    mkdir -p "$prefs"
    for name in org.ghfrc.driverstation.test.stub.AAAA org.ghfrc.driverstation.test.stub.BBBB; do
        [ -n "$ledger" ] && printf '%s\n' "$name" >> "$ledger"
        printf '{"matchsticks.probe":"stub"}' > "$prefs/$name.plist" 2>/dev/null
        echo "SUITE|$name" >> "$FIXTURE/host.log"
    done
}
case "${STUB_HOST_BEHAVIOR:-normal}" in
    suites) register_suites ;;
    suites-killed) register_suites; kill -9 $$ ;;
    suites-hang) register_suites; touch "$FIXTURE/ready"; while [ ! -e "$FIXTURE/stop" ]; do sleep 0.1; done ;;
    suites-late-write)
        register_suites
        # 模拟 cfprefsd 没落完的写：等脚本开始收尾（它先删自己的设置 suite，那一笔记在 defaults.log 里）1 秒后，
        # 把登记过的 plist 写回来——这时脚本已经按登记簿删过一遍，正处在延迟复核的等待里。最多等 60 秒
        (
            waited=0
            while ! grep -q '^defaults delete org\.ghfrc\.driverstation\.test\.ui\.' "$FIXTURE/defaults.log" 2>/dev/null; do
                [ "$waited" -lt 600 ] || exit 0
                sleep 0.1
                waited=$((waited + 1))
            done
            sleep 1
            printf '{}' > "${STUB_REAL_PREFS:-$HOME/Library/Preferences}/org.ghfrc.driverstation.test.stub.AAAA.plist"
            echo "late-write $$" >> "$FIXTURE/late-write.log"
        ) &
        ;;
    suites-undeletable)
        register_suites
        rm -f "${STUB_REAL_PREFS:-$HOME/Library/Preferences}/org.ghfrc.driverstation.test.stub.AAAA.plist"
        mkdir "${STUB_REAL_PREFS:-$HOME/Library/Preferences}/org.ghfrc.driverstation.test.stub.AAAA.plist"
        ;;
    normal|noguard)
        [ -n "$override" ] && mkdir -p "$override/MatchSticksDriverStaion/Outbox" \
            && echo '{"items":[],"uploadedCount":0}' > "$override/MatchSticksDriverStaion/Outbox/queue.json" ;;
    bypass)
        mkdir -p "$override/MatchSticksDriverStaion/Outbox"
        echo '{"items":[],"uploadedCount":0}' > "$override/MatchSticksDriverStaion/Outbox/queue.json"
        echo '{"items":[],"uploadedCount":0}' > "$HOME/Library/Application Support/MatchSticksDriverStaion/Outbox/queue.json" ;;
    fail) exit 7 ;;
    killed) kill -9 $$ ;;
    hang) touch "$FIXTURE/ready"; while [ ! -e "$FIXTURE/stop" ]; do sleep 0.1; done ;;
    hang-ignore-term) touch "$FIXTURE/ready"; trap '' TERM; while [ ! -e "$FIXTURE/stop" ]; do sleep 0.1; done ;;
esac
EOF
    cat > "$dir/bin/defaults" <<'EOF'
#!/bin/bash
# defaults 替身（#387）：只认 delete。真的 defaults delete 之后 cfprefsd 会留下一个空 plist，这里照做，并把调用记下来。
echo "defaults $*" >> "$FIXTURE/defaults.log"
if [ "$1" = "delete" ] && [ -n "${2:-}" ]; then
    mkdir -p "$HOME/Library/Preferences"
    printf '{}' > "$HOME/Library/Preferences/$2.plist"
fi
exit 0
EOF
    chmod +x "$dir/bin/"* "$dir/stub-host.sh"
    seed_stand_in "$dir/home"
    printf '%s\n' "$dir"
}

# 在替身用户环境里跑真的 scripts/test-ui.sh。$1=夹具目录，其余原样传给脚本；退出码放进 RC。
# 调用者想带的变量放 EXTRA_ENV 数组。环境一律 env -i 重建。
# 子壳自己的 stderr 丢掉：脚本被 kill -9 时 bash 会在这里报一行 Killed，脚本本身的 stderr 另有文件。
run_ui() {
    local dir="$1"
    shift
    RC=0
    (
        cd "$dir"
        env -i PATH="$dir/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$dir/home" TMPDIR="$dir/tmp" \
            FIXTURE="$dir" STUB_HOST_BEHAVIOR="${STUB_HOST_BEHAVIOR:-normal}" \
            MATCHSTICKS_UI_TEST_SUITE_RECHECK_SECONDS="${MATCHSTICKS_UI_TEST_SUITE_RECHECK_SECONDS:-0}" \
            STUB_REAL_PREFS="$dir/home/Library/Preferences" ${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"} \
            bash scripts/test-ui.sh "$@" > "$dir/stdout" 2> "$dir/stderr"
    ) 2>/dev/null || RC=$?
    return 0
}

# 前台跑脚本，等替身宿主挂住后给脚本发一个信号。$1=夹具目录 $2=信号；退出码放进 RC。
# 脚本必须在前台：后台启动的脚本继承「忽略 SIGINT」，收不到。
# 回归自己也要有看门狗——被测脚本坏了时要「失败」，不能「挂住」：脚本收到信号 10 秒还没退，就写 stop 让替身宿主
# 自己退出（旧脚本会在前台一直等子进程），再过 5 秒还没退就 kill -9。stop 平时不写：场景要先断言宿主是被脚本结束的。
run_ui_signalled() {
    local dir="$1" signal="$2" helper
    rm -f "$dir/ready" "$dir/stop"
    (
        for _ in $(seq 1 400); do [ -e "$dir/ready" ] && break; sleep 0.05; done
        [ -e "$dir/ready" ] || exit 0
        target="$(cat "$dir/script.pid")"
        kill -"$signal" "$target" 2>/dev/null
        for _ in $(seq 1 200); do kill -0 "$target" 2>/dev/null || exit 0; sleep 0.05; done
        touch "$dir/stop"
        for _ in $(seq 1 100); do kill -0 "$target" 2>/dev/null || exit 0; sleep 0.05; done
        kill -KILL "$target" 2>/dev/null
    ) &
    helper=$!
    run_ui "$dir"
    kill "$helper" 2>/dev/null || true
    wait "$helper" 2>/dev/null || true
    return 0
}

host_field() { # $1=夹具目录 $2=模式（guard/run）$3=字段序号；输出每条记录的该字段
    awk -F'|' -v mode="$2" -v field="$3" '$1 == "HOST" && $2 == mode { print $field }' "$1/host.log" 2>/dev/null || true
}
run_overrides() { # $1=夹具目录；正式趟（带着覆盖值）各自看到的数据目录
    awk -F'|' '$1 == "HOST" && $2 == "run" && $5 != "" { print $5 }' "$1/host.log" 2>/dev/null || true
}
run_modes() { # $1=夹具目录；正式趟各自的参数，本趟不带参数记作"本趟"
    awk -F'|' '$1 == "HOST" && $2 == "run" && $5 != "" { print ($9 == "" ? "本趟" : $9) }' "$1/host.log" 2>/dev/null || true
}
host_launches() { # $1=夹具目录；宿主被启动过的总次数（含门禁自检那一趟）
    [ -f "$1/host.log" ] || { echo 0; return 0; }
    grep -c '^HOST|' "$1/host.log" || true
}
grandchild_field() { # $1=夹具目录 $2=字段序号
    awk -F'|' -v field="$2" '$1 == "GRANDCHILD" { print $field }' "$1/host.log" 2>/dev/null || true
}
run_root_of() { dirname "$1"; }   # 数据目录是 <运行目录>/support

echo "== 一、调用者没设覆盖目录：自建唯一目录，子进程与孙进程继承，退出后删除 =="
case_dir="$(make_fixture auto)"
digest_before="$(stand_in_digest "$case_dir/home")"
run_ui "$case_dir"
check "脚本以 0 退出" rc_is 0
[ "$RC" -eq 0 ] || echo "    stderr：$(tail_of "$case_dir/stderr")"
check "走的是桩，没有真编译" grep_q "^swift build" "$case_dir/commands.log"
check "门禁自检去掉覆盖值启动过一次宿主" count_is "$(host_field "$case_dir" guard 1 | count_lines)" 1
check "门禁自检那一趟看到的覆盖值是空的" count_is "$(host_field "$case_dir" guard 5 | count_lines)" 0
overrides="$(run_overrides "$case_dir")"
# 正式趟的数目会变：test-ui.sh 每加一趟，下面这个数就得跟着改。#445 就是 #403 加了 --ai-l10n-only 之后没改，3 对 4 稳定失败。
# 所以数目之外再按参数逐趟认一遍，多了少了都报出看到的是哪几趟
check "本趟、sim-stop-gate、robot-telemetry、ai-l10n 四趟正式运行都启动了" count_is "$(printf '%s\n' "$overrides" | count_lines)" 4
modes="$(run_modes "$case_dir" | LC_ALL=C sort | paste -sd ' ' -)"
check "四趟各是哪一趟：本趟、--sim-stop-gate-only、--robot-telemetry-only、--ai-l10n-only" \
      same "$modes" "--ai-l10n-only --robot-telemetry-only --sim-stop-gate-only 本趟"
[ "$modes" = "--ai-l10n-only --robot-telemetry-only --sim-stop-gate-only 本趟" ] || echo "    实际看到的正式趟：${modes}"
first="$(printf '%s\n' "$overrides" | head -n 1)"
run_root="$(run_root_of "$first")"
check "四趟用的是同一个数据目录" count_is "$(printf '%s\n' "$overrides" | sort -u | count_lines)" 1
case "$first" in
    "$case_dir/tmp"/matchsticks-driver-staion-ui-tests/run-*) ok "覆盖值在本次 TMPDIR 下，按 run-<pid> 命名" ;;
    *) bad "覆盖值不在预期的运行目录下（${first}）" ;;
esac
check "宿主的家目录换成运行目录下的替身" same "$(host_field "$case_dir" run 6 | sort -u)" "$run_root/home"
check "CFFIXED_USER_HOME 指向同一个替身" same "$(host_field "$case_dir" run 7 | sort -u)" "$run_root/home"
check "宿主的家目录不是调用者的家目录" differs "$(host_field "$case_dir" run 6 | sort -u)" "$case_dir/home"
check "孙进程继承到同一个覆盖值" same "$(grandchild_field "$case_dir" 2 | sort -u)" "$first"
check "孙进程也继承到替身家目录" same "$(grandchild_field "$case_dir" 3 | sort -u)" "$run_root/home"
check "自建的数据目录退出后已删除" missing "$first"
check "运行目录的上级没有遗留" count_is "$(leftover_count "$case_dir/tmp/matchsticks-driver-staion-ui-tests")" 0
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"
check "脚本说明了数据目录的来历" grep_q "本次运行自建" "$case_dir/stdout"

echo "== 二、调用者指定了覆盖目录：照用，不替调用者清理；指回正式位置就拒绝 =="
case_dir="$(make_fixture explicit)"
mkdir -p "$case_dir/explicit-data"
printf 'keep-me\n' > "$case_dir/explicit-data/keep-me"
explicit="$(cd "$case_dir/explicit-data" && pwd -P)"
digest_before="$(stand_in_digest "$case_dir/home")"
EXTRA_ENV=("MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT=$case_dir/explicit-data")
run_ui "$case_dir"
EXTRA_ENV=()
check "脚本以 0 退出" rc_is 0
[ "$RC" -eq 0 ] || echo "    stderr：$(tail_of "$case_dir/stderr")"
check "四趟正式运行看到的都是调用者指定的目录" same "$(run_overrides "$case_dir" | sort -u)" "$explicit"
check "调用者目录里原有的文件还在" exists "$case_dir/explicit-data/keep-me"
check "宿主写进调用者目录的文件没被脚本删掉（清理归调用者）" exists "$case_dir/explicit-data/MatchSticksDriverStaion/Outbox/queue.json"
check "调用者指定的目录退出后仍在" exists "$case_dir/explicit-data"
check "调用者的数据目录不在运行目录下，运行目录照样清干净" count_is "$(leftover_count "$case_dir/tmp/matchsticks-driver-staion-ui-tests")" 0
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"
check "脚本说明了目录是调用者指定的、退出时不删" grep_q "沿用调用者指定的数据目录" "$case_dir/stdout"

case_dir="$(make_fixture explicit-new)"
EXTRA_ENV=("MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT=$case_dir/made/by/caller")
run_ui "$case_dir"
EXTRA_ENV=()
check "目录还不存在时脚本补建，以 0 退出" rc_is 0
check "补建的目录退出时没删" exists "$case_dir/made/by/caller/MatchSticksDriverStaion/Outbox/queue.json"

case_dir="$(make_fixture explicit-production)"
digest_before="$(stand_in_digest "$case_dir/home")"
EXTRA_ENV=("MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT=$case_dir/home/Library/Application Support")
run_ui "$case_dir"
EXTRA_ENV=()
check "调用者把数据目录指到正式 Application Support：脚本拒绝" differs "$RC" 0
check "拒绝之后没有启动过宿主" count_is "$(host_launches "$case_dir")" 0
check "说明里点出了原因" grep_q "就是正式的 Application Support" "$case_dir/stderr"
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"

case_dir="$(make_fixture explicit-inside-production)"
EXTRA_ENV=("MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT=$case_dir/home/Library/Application Support/MatchSticksDriverStaion/scratch")
run_ui "$case_dir"
EXTRA_ENV=()
check "调用者把数据目录指到正式数据目录里面：脚本拒绝，宿主没启动" differs "$RC" 0
check "说明里点出了原因" grep_q "落在正式数据目录里" "$case_dir/stderr"
check "正式数据目录里面没有被补建出任何东西" missing "$case_dir/home/Library/Application Support/MatchSticksDriverStaion/scratch"

case_dir="$(make_fixture explicit-uncreatable)"
digest_before="$(stand_in_digest "$case_dir/home")"
printf 'a regular file' > "$case_dir/blocker"
EXTRA_ENV=("MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT=$case_dir/blocker/under")
run_ui "$case_dir"
EXTRA_ENV=()
check "调用者的目录建不出来：脚本拒绝" differs "$RC" 0
check "拒绝之后没有启动过宿主" count_is "$(host_launches "$case_dir")" 0
check "说明里写明不会改用正式数据目录" grep_q "不会改用正式数据目录" "$case_dir/stderr"
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"

echo "== 三、连续运行：两次各用各的目录，上一次的不留 =="
case_dir="$(make_fixture consecutive)"
digest_before="$(stand_in_digest "$case_dir/home")"
run_ui "$case_dir"
rc_first=$RC
first="$(run_overrides "$case_dir" | head -n 1)"
mv "$case_dir/host.log" "$case_dir/host-1.log"
run_ui "$case_dir"
rc_second=$RC
second="$(run_overrides "$case_dir" | head -n 1)"
check "两次都以 0 退出" both_zero "$rc_first" "$rc_second"
check "两次的数据目录不同" differs "$first" "$second"
check "第一次的目录已不在" missing "$first"
check "第二次的目录也已不在" missing "$second"
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"

echo "== 四、并行实例：各用各的目录，清扫不动活着的那几份 =="
shared_tmp="$WORK/shared-tmp"
mkdir -p "$shared_tmp"
parallel_dirs=()
parallel_digests=()
for name in p1 p2 p3; do
    dir="$(make_fixture "parallel-$name")"
    parallel_dirs+=("$dir")
    parallel_digests+=("$(stand_in_digest "$dir/home")")
    (
        EXTRA_ENV=("TMPDIR=$shared_tmp")
        run_ui "$dir"
        printf '%s\n' "$RC" > "$dir/rc"
    ) &
done
wait
parallel_overrides=""
for index in 0 1 2; do
    dir="${parallel_dirs[$index]}"
    RC="$(cat "$dir/rc")"
    check "并行实例 $((index + 1)) 以 0 退出" rc_is 0
    check "并行实例 $((index + 1)) 的替身正式数据目录一个字节没变" stand_in_unchanged "$dir" "${parallel_digests[$index]}"
    one="$(run_overrides "$dir" | head -n 1)"
    check "并行实例 $((index + 1)) 的目录已清掉" missing "$one"
    parallel_overrides+="$one"$'\n'
done
check "三个实例的数据目录两两不同" count_is "$(printf '%s' "$parallel_overrides" | sort -u | count_lines)" 3
check "共用的上级目录里没有遗留" count_is "$(leftover_count "$shared_tmp/matchsticks-driver-staion-ui-tests")" 0

echo "== 五、运行目录建不出来：停下，不落到正式数据目录 =="
case_dir="$(make_fixture tmp-blocked)"
digest_before="$(stand_in_digest "$case_dir/home")"
printf 'not a directory' > "$case_dir/tmp-blocker"
EXTRA_ENV=("TMPDIR=$case_dir/tmp-blocker")
run_ui "$case_dir"
EXTRA_ENV=()
check "TMPDIR 指向一个普通文件：脚本以非零退出" differs "$RC" 0
check "没有启动过宿主" count_is "$(host_launches "$case_dir")" 0
check "说明里写明不会改用正式数据目录" grep_q "不会改用正式数据目录" "$case_dir/stderr"
check "没有回退到任何别的目录：替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"
if [ "$(id -u)" -ne 0 ]; then
    case_dir="$(make_fixture tmp-readonly)"
    digest_before="$(stand_in_digest "$case_dir/home")"
    mkdir -p "$case_dir/locked"
    chmod 500 "$case_dir/locked"
    EXTRA_ENV=("TMPDIR=$case_dir/locked")
    run_ui "$case_dir"
    EXTRA_ENV=()
    check "TMPDIR 不可写：脚本以非零退出，宿主没启动" differs "$RC" 0
    check "TMPDIR 不可写：宿主没启动" count_is "$(host_launches "$case_dir")" 0
    check "TMPDIR 不可写：替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"
    chmod 700 "$case_dir/locked"
fi

echo "== 六、异常退出：宿主失败、被杀；脚本被信号打断、被 kill -9 =="
case_dir="$(make_fixture host-fail)"
digest_before="$(stand_in_digest "$case_dir/home")"
STUB_HOST_BEHAVIOR=fail run_ui "$case_dir"
check "宿主以 7 退出：脚本照原样以 7 退出" rc_is 7
check "自建的数据目录已删除" count_is "$(leftover_count "$case_dir/tmp/matchsticks-driver-staion-ui-tests")" 0
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"

case_dir="$(make_fixture host-killed)"
digest_before="$(stand_in_digest "$case_dir/home")"
STUB_HOST_BEHAVIOR=killed run_ui "$case_dir"
check "宿主被 kill -9：脚本以 137 退出" rc_is 137
check "自建的数据目录已删除" count_is "$(leftover_count "$case_dir/tmp/matchsticks-driver-staion-ui-tests")" 0
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"

for signal_spec in "TERM 143" "INT 130"; do
    signal_name="${signal_spec%% *}"
    signal_status="${signal_spec##* }"
    case_dir="$(make_fixture "signal-$signal_name")"
    digest_before="$(stand_in_digest "$case_dir/home")"
    EXTRA_ENV=("MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT=$case_dir/explicit-data")
    STUB_HOST_BEHAVIOR=hang run_ui_signalled "$case_dir" "$signal_name"
    EXTRA_ENV=()
    check "脚本收到 ${signal_name}：以 $signal_status 退出" rc_is "$signal_status"
    check "脚本收到 ${signal_name}：它拉起的宿主没留着" pid_dead "$(cat "$case_dir/host.pid")"
    check "脚本收到 ${signal_name}：自建的运行目录已删除" count_is "$(leftover_count "$case_dir/tmp/matchsticks-driver-staion-ui-tests")" 0
    check "脚本收到 ${signal_name}：调用者指定的数据目录没被删" exists "$case_dir/explicit-data"
    check "脚本收到 ${signal_name}：替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"
    touch "$case_dir/stop"
done

case_dir="$(make_fixture host-ignores-term)"
digest_before="$(stand_in_digest "$case_dir/home")"
EXTRA_ENV=("MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT=$case_dir/explicit-data")
STUB_HOST_BEHAVIOR=hang-ignore-term run_ui_signalled "$case_dir" TERM
EXTRA_ENV=()
check "宿主不理 TERM：脚本仍以 143 退出" rc_is 143
check "宿主不理 TERM：最终也被结束" pid_dead "$(cat "$case_dir/host.pid")"
check "宿主不理 TERM：自建的运行目录已删除" count_is "$(leftover_count "$case_dir/tmp/matchsticks-driver-staion-ui-tests")" 0
check "宿主不理 TERM：调用者指定的数据目录没被删" exists "$case_dir/explicit-data"
check "宿主不理 TERM：替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"
touch "$case_dir/stop"

case_dir="$(make_fixture script-killed)"
digest_before="$(stand_in_digest "$case_dir/home")"
STUB_HOST_BEHAVIOR=hang run_ui_signalled "$case_dir" KILL
check "脚本被 kill -9：退出码 137" rc_is 137
check "脚本被 kill -9：宿主由守护子进程结束，没有留成孤儿" dead_within "$(cat "$case_dir/host.pid")" 5
orphan="$(ls -d "$case_dir"/tmp/matchsticks-driver-staion-ui-tests/run-* 2>/dev/null | head -n 1)"
check "脚本被 kill -9：这次运行的目录留了下来（没人能收尾）" exists "$orphan"
run_ui "$case_dir"
touch "$case_dir/stop"
check "下一次运行把它清扫掉" missing "$orphan"
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"

echo "== 七、遗留清扫：只清本机制建的、属主进程已经不在的 =="
case_dir="$(make_fixture sweep)"
sweep_root="$case_dir/tmp/matchsticks-driver-staion-ui-tests"
mkdir -p "$sweep_root"
sleep 0 &
dead_owner=$!
wait "$dead_owner"
mkdir -p "$sweep_root/run-$dead_owner-AbC123" "$sweep_root/run-$$-DeF456" "$sweep_root/keep-me" \
         "$sweep_root/run-notapid-XyZ789" "$sweep_root/run-12"
printf 'leftover' > "$sweep_root/run-$dead_owner-AbC123/file"
run_ui "$case_dir"
check "脚本以 0 退出" rc_is 0
check "属主进程已经不在的运行目录被清扫" missing "$sweep_root/run-$dead_owner-AbC123"
check "属主进程还活着的运行目录不动（这里放的是回归脚本自己的 pid）" exists "$sweep_root/run-$$-DeF456"
check "不属于本机制的目录一概不动" bash -c '[ -d "$1/keep-me" ] && [ -d "$1/run-notapid-XyZ789" ] && [ -d "$1/run-12" ]' _ "$sweep_root"

echo "== 八、哨兵对照：有用例绕过覆盖值去写正式目录时，脚本必须报出来 =="
case_dir="$(make_fixture bypass)"
digest_before="$(stand_in_digest "$case_dir/home")"
STUB_HOST_BEHAVIOR=bypass run_ui "$case_dir"
check "脚本以非零退出" differs "$RC" 0
check "说明里指出有人绕过了覆盖值" grep_q "绕过" "$case_dir/stderr"
check "差异里列出了被改写的 queue.json" grep_q "Outbox/queue.json" "$case_dir/stderr"
check "调用者这一侧的替身正式数据目录没被碰" stand_in_unchanged "$case_dir" "$digest_before"

echo "== 九、门禁自检：宿主没拦住「没有覆盖值」时，脚本必须判失败 =="
case_dir="$(make_fixture noguard)"
STUB_HOST_BEHAVIOR=noguard run_ui "$case_dir"
check "脚本以非零退出" differs "$RC" 0
check "说明里是门禁自检失败" grep_q "门禁自检失败" "$case_dir/stderr"
check "正式趟一趟都没跑" count_is "$(run_overrides "$case_dir" | count_lines)" 0

echo "== 十、脚本中途以 0 中止（macOS bash 3.2 吞掉的未定义变量）：必须判失败 =="
case_dir="$(make_fixture false-green)"
digest_before="$(stand_in_digest "$case_dir/home")"
{
    while IFS= read -r line; do
        printf '%s\n' "$line"
        case "$line" in
            *'${HOST_ARGS[@]+"${HOST_ARGS[@]}"}'*)
                printf '%s\n' 'echo "probe: $MATCHSTICKS_UI_TEST_UNBOUND_PROBE"' ;;
        esac
    done
} < "$case_dir/scripts/test-ui.sh" > "$case_dir/scripts/test-ui.probe"
mv "$case_dir/scripts/test-ui.probe" "$case_dir/scripts/test-ui.sh"
run_ui "$case_dir"
check "注入一个未定义变量后脚本以非零退出（不是 0）" differs "$RC" 0
check "说明里写明没有跑到末尾" grep_q "没有跑到末尾" "$case_dir/stderr"
check "替身正式数据目录一个字节没变" stand_in_unchanged "$case_dir" "$digest_before"

echo "== 十一、测试设置 suite 的登记簿（#387）：宿主没删的由脚本删，延迟复核，只动登记簿里的 =="
stub_a="org.ghfrc.driverstation.test.stub.AAAA"
stub_b="org.ghfrc.driverstation.test.stub.BBBB"
stub_prefs() { printf '%s/home/Library/Preferences' "$1"; }   # $1=夹具目录
stub_plist() { printf '%s/%s.plist' "$(stub_prefs "$1")" "$2"; }   # $1=夹具目录 $2=suite 名
defaults_deletes() { awk '$1 == "defaults" && $2 == "delete" { print $3 }' "$1/defaults.log" 2>/dev/null || true; }   # $1=夹具目录
# 宿主替身每趟都会登记同样两个 suite，正式趟有四趟，所以只断言「删过」，不断言次数
defaults_deleted() { [ "$(defaults_deletes "$1" | grep -cx -- "$2")" -ge 1 ]; }   # $1=夹具目录 $2=suite 名
both_stub_suites_deleted() { defaults_deleted "$1" "$stub_a" && defaults_deleted "$1" "$stub_b"; }
defaults_never_deleted() { [ "$(defaults_deletes "$1" | grep -cx -- "$2")" -eq 0 ]; }
ledgers_in() { ls "$1"/suites-* 2>/dev/null || true; }   # $1=运行目录的上级
host_ledger() { awk -F'|' '$1 == "LEDGER" { print $2 }' "$1/host.log" 2>/dev/null | sort -u; }   # $1=夹具目录
# 放一个没有登记簿的「历史残留」与一个不属于本机制的域，整节都不许被碰
plant_untouchables() { # $1=夹具目录
    mkdir -p "$(stub_prefs "$1")"
    printf '{"old":1}' > "$(stub_plist "$1" org.ghfrc.driverstation.test.legacy.Old000)"
    printf '{"formal":1}' > "$(stub_plist "$1" org.ghfrc.driverstation)"
}
untouchables_intact() { # $1=夹具目录
    [ "$(cat "$(stub_plist "$1" org.ghfrc.driverstation.test.legacy.Old000)" 2>/dev/null)" = '{"old":1}' ] &&
    [ "$(cat "$(stub_plist "$1" org.ghfrc.driverstation)" 2>/dev/null)" = '{"formal":1}' ]
}

case_dir="$(make_fixture suites-normal)"
plant_untouchables "$case_dir"
STUB_HOST_BEHAVIOR=suites run_ui "$case_dir"
check "宿主登记了 suite：脚本以 0 退出" rc_is 0
[ "$RC" -eq 0 ] || echo "    stderr：$(tail_of "$case_dir/stderr")"
check "宿主拿到了登记簿的路径" count_is "$(host_ledger "$case_dir" | count_lines)" 1
case "$(host_ledger "$case_dir")" in
    */matchsticks-driver-staion-ui-tests/suites-[0-9]*-[A-Za-z0-9]*) ok "登记簿在运行目录的上级，按 suites-<pid> 命名" ;;
    *) bad "登记簿的位置或命名不对（$(host_ledger "$case_dir")）" ;;
esac
check "宿主登记的 suite 被经 cfprefsd 删掉（defaults delete 有记录）" both_stub_suites_deleted "$case_dir"
check "宿主登记的 suite 的 plist 已不在" bash -c '[ ! -e "$1" ] && [ ! -e "$2" ]' _ "$(stub_plist "$case_dir" "$stub_a")" "$(stub_plist "$case_dir" "$stub_b")"
check "脚本自己的设置 suite 也被删" grep_q '^defaults delete org\.ghfrc\.driverstation\.test\.ui\.' "$case_dir/defaults.log"
check "收尾后登记簿已删" count_is "$(ledgers_in "$case_dir/tmp/matchsticks-driver-staion-ui-tests" | count_lines)" 0
check "没有登记簿的历史残留不碰，正式域不碰" untouchables_intact "$case_dir"

case_dir="$(make_fixture suites-host-killed)"
plant_untouchables "$case_dir"
STUB_HOST_BEHAVIOR=suites-killed run_ui "$case_dir"
check "宿主登记 suite 后被 kill -9：脚本以 137 退出" rc_is 137
check "被杀的宿主来不及删的 suite 由脚本删掉（defaults delete 有记录）" both_stub_suites_deleted "$case_dir"
check "被杀的宿主登记的 suite 的 plist 已不在" bash -c '[ ! -e "$1" ] && [ ! -e "$2" ]' _ "$(stub_plist "$case_dir" "$stub_a")" "$(stub_plist "$case_dir" "$stub_b")"
check "收尾后登记簿已删" count_is "$(ledgers_in "$case_dir/tmp/matchsticks-driver-staion-ui-tests" | count_lines)" 0
check "被杀的宿主：历史残留与正式域不碰" untouchables_intact "$case_dir"

case_dir="$(make_fixture suites-script-killed)"
plant_untouchables "$case_dir"
STUB_HOST_BEHAVIOR=suites-hang run_ui_signalled "$case_dir" KILL
check "脚本被 kill -9：退出码 137" rc_is 137
dead_ledger="$(ledgers_in "$case_dir/tmp/matchsticks-driver-staion-ui-tests" | head -n 1)"
check "脚本被 kill -9：登记簿留了下来（它记着的 suite 还没人删）" exists "$(stub_plist "$case_dir" "$stub_a")"
check "脚本被 kill -9：登记簿文件还在" exists "$dead_ledger"
STUB_HOST_BEHAVIOR=normal run_ui "$case_dir"
touch "$case_dir/stop"
check "下一次运行把死属主登记簿里的 suite 清掉" missing "$(stub_plist "$case_dir" "$stub_a")"
check "下一次运行把死属主的登记簿文件清掉" missing "$dead_ledger"
check "脚本被 kill -9 之后：历史残留与正式域不碰" untouchables_intact "$case_dir"

case_dir="$(make_fixture suites-script-term)"
plant_untouchables "$case_dir"
STUB_HOST_BEHAVIOR=suites-hang run_ui_signalled "$case_dir" TERM
check "脚本收到 TERM：以 143 退出" rc_is 143
touch "$case_dir/stop"
check "脚本收到 TERM：宿主登记的 suite 被删干净" bash -c '[ ! -e "$1" ] && [ ! -e "$2" ]' _ "$(stub_plist "$case_dir" "$stub_a")" "$(stub_plist "$case_dir" "$stub_b")"
check "脚本收到 TERM：登记簿已删" count_is "$(ledgers_in "$case_dir/tmp/matchsticks-driver-staion-ui-tests" | count_lines)" 0

# 活着的属主（这里放的是回归脚本自己的 pid）的登记簿与里面的 suite 一律不动
case_dir="$(make_fixture suites-live-owner)"
plant_untouchables "$case_dir"
live_root="$case_dir/tmp/matchsticks-driver-staion-ui-tests"
mkdir -p "$live_root" "$(stub_prefs "$case_dir")"
printf '%s\n' "org.ghfrc.driverstation.test.someone.else" > "$live_root/suites-$$-Live00"
printf '{"theirs":1}' > "$(stub_plist "$case_dir" org.ghfrc.driverstation.test.someone.else)"
run_ui "$case_dir"
check "属主还活着的登记簿不动" exists "$live_root/suites-$$-Live00"
check "属主还活着的登记簿里的 suite 不动" exists "$(stub_plist "$case_dir" org.ghfrc.driverstation.test.someone.else)"
check "属主还活着的场景：脚本照样以 0 退出" rc_is 0

# 死属主的登记簿里混进不合规的名字：只有测试 suite 被删，正式域与别的域不碰
case_dir="$(make_fixture suites-poisoned-ledger)"
plant_untouchables "$case_dir"
poison_root="$case_dir/tmp/matchsticks-driver-staion-ui-tests"
mkdir -p "$poison_root" "$(stub_prefs "$case_dir")"
sleep 0 & dead_owner=$!; wait "$dead_owner"
printf '%s\n' "org.ghfrc.driverstation.test.poison.Me" "org.ghfrc.driverstation" "org.ghfrc.driverstation.decoy" \
    "org.ghfrc.driverstation.test/../escape" > "$poison_root/suites-$dead_owner-Pois00"
printf '{"poison":1}' > "$(stub_plist "$case_dir" org.ghfrc.driverstation.test.poison.Me)"
printf '{"decoy":1}' > "$(stub_plist "$case_dir" org.ghfrc.driverstation.decoy)"
run_ui "$case_dir"
check "被污染的死属主登记簿被清掉" missing "$poison_root/suites-$dead_owner-Pois00"
check "里面列的测试 suite 被删" missing "$(stub_plist "$case_dir" org.ghfrc.driverstation.test.poison.Me)"
check "里面混进的正式域名没有触发删除" defaults_never_deleted "$case_dir" "org.ghfrc.driverstation"
check "里面混进的别的域没有触发删除" defaults_never_deleted "$case_dir" "org.ghfrc.driverstation.decoy"
check "正式域与别的域的 plist 都还在" bash -c '[ "$(cat "$1")" = "{\"formal\":1}" ] && [ "$(cat "$2")" = "{\"decoy\":1}" ]' _ \
      "$(stub_plist "$case_dir" org.ghfrc.driverstation)" "$(stub_plist "$case_dir" org.ghfrc.driverstation.decoy)"

case_dir="$(make_fixture suites-late-write)"
plant_untouchables "$case_dir"
EXTRA_ENV=("MATCHSTICKS_UI_TEST_SUITE_RECHECK_SECONDS=4")
STUB_HOST_BEHAVIOR=suites-late-write run_ui "$case_dir"
EXTRA_ENV=()
check "宿主退出后 plist 又被写回：脚本以 0 退出（延迟复核再删一次就干净）" rc_is 0
[ "$RC" -eq 0 ] || echo "    stderr：$(tail_of "$case_dir/stderr")"
check "写回确实发生在收尾的等待里（没有这一条，下面两条就是空过的）" exists "$case_dir/late-write.log"
check "延迟复核把写回来的 plist 删掉了" missing "$(stub_plist "$case_dir" "$stub_a")"
check "写回的场景：登记簿已删" count_is "$(ledgers_in "$case_dir/tmp/matchsticks-driver-staion-ui-tests" | count_lines)" 0

case_dir="$(make_fixture suites-undeletable)"
plant_untouchables "$case_dir"
STUB_HOST_BEHAVIOR=suites-undeletable run_ui "$case_dir"
check "有 suite 删不掉：脚本以非零退出" differs "$RC" 0
check "说明里指出哪个 suite 删不掉" grep_q "测试设置 suite 删不掉" "$case_dir/stderr"
check "说明里带着那个 suite 的名字" grep_q "$stub_a" "$case_dir/stderr"
check "删不掉时登记簿留着，下一次运行再清" count_is "$(ledgers_in "$case_dir/tmp/matchsticks-driver-staion-ui-tests" | count_lines)" 1

echo
if [ "$FAIL" -eq 0 ]; then
    echo "UI 测试数据目录隔离：$PASS 项通过"
else
    echo "UI 测试数据目录隔离：$FAIL 项失败，$PASS 项通过" >&2
    exit 1
fi
matchsticks_exit_guard_finish

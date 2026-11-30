#!/bin/bash
# scripts/test-diagnostics-worker.sh — 使能诊断接收端（services/diagnostics-worker）的离线回归
#
# 只用 Node 自带能力（node:test、node:sqlite），不装依赖、不联网、不连 Cloudflare、不占端口。
# 覆盖：规则标签与归因、上传体的封帧与校验、D1 的同一份 SQL 在 SQLite 上的行为（去重 / 列表 / 复核 /
# 保留清理 / 每日来源上限），以及完整请求处理（上传 → 入库 → 清单页 → 下载 → 复核，未登录拒绝）。
# 装了 devDependencies（npm install）时顺带跑类型检查。
#
# 用法：scripts/test-diagnostics-worker.sh
# 环境：Node ≥ 22.13（node:sqlite 与原生类型擦除）。
set -euo pipefail
cd "$(dirname "$0")/.."

node -e "require('node:sqlite')" 2>/dev/null \
    || { echo "✗ 需要 Node ≥ 22.13（当前 $(node --version 2>/dev/null || echo '未安装')）：本测试用到 node:sqlite" >&2; exit 1; }

cd services/diagnostics-worker
node --test "test/**/*.test.ts"
if [ -x node_modules/.bin/tsc ]; then
    node_modules/.bin/tsc -p tsconfig.json --noEmit
    echo "  ✓ 类型检查通过"
else
    echo "  (未安装 devDependencies：跳过类型检查；在 services/diagnostics-worker 下 npm install 后启用)"
fi

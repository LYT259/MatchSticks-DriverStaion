# 使能诊断接收端

MatchSticks Driver Station 的使能诊断记录接收端（[ADR-0011](../../docs/decisions/0011-enable-session-diagnostics-sharing.md)）。
一份代码、一个 D1 库，部署在 Cloudflare 的两个地方（Workers 和 Pages Functions），都在免费额度内，不需要绑卡，也不需要域名。

它做三件事：收下应用上传的记录并按规则贴标签（正常 / 可疑 / 有问题）；提供一个带口令的清单页；
给 AI 会话一个 JSON 接口用来复核。标签只是筛子，结论由人复核原始记录后写回。

## 本地开发

```bash
cd services/diagnostics-worker
npm install          # 只装开发依赖：wrangler、typescript、类型包
npm test             # 离线回归，不依赖 node_modules
npm run typecheck
npm run dev          # 本地起在 http://127.0.0.1:8787，D1 用本地模拟
```

## 两个地址，为什么要两个

| 部署目标 | 地址 | 国内直连 |
| --- | --- | --- |
| Pages Functions | `https://matchsticks-diag.pages.dev` | 能通，应用的第一顺位 |
| Workers | `https://matchsticks-diagnostics.lyt-4e0.workers.dev` | 不通，要代理；第二顺位 |

两者是同一份代码、同一个库。`workers.dev` 在国内被污染了 DNS，TLS 握手也会被拦；`pages.dev` 两样都没有。
2026-11-30 从国内家庭宽带绑定物理网卡实测，IPv4 和 IPv6 都通。依据与取舍见 [ADR-0013](../../docs/decisions/0013-diagnostics-upload-via-pages-and-endpoint-rotation.md)。

应用把两个地址都写进队列，一次失败就换下一个（`build-app.sh` 的默认值）。清单页用哪个地址打开都行，在国内不开代理就用 Pages 那个。

访问口令保存在部署者本机 `~/.ghds-release-keys/diagnostics-access-key`，不入库。

## 账号归属与首次部署

接收端归属个人 Cloudflare 账号 `LYT`（`4e0ccd3aa96796ce80153e6741f1bb8b`）。`wrangler.toml` 与 `scripts/run-wrangler.mjs` 都固定绑定该账号；若环境变量里的 `CLOUDFLARE_ACCOUNT_ID` 指向其他账号，脚本会直接拒绝执行，防止误发到外部账号。

自动化或非交互部署时，请在 `LYT` 的 Account settings 创建最小权限 **Account API Token**（`D1 Write`、`Pages Write`、`Workers Admin` / `Workers Scripts Write`、`Account Settings Read`）并经 `CLOUDFLARE_API_TOKEN` 传入，不要使用 User 级 Token。

```bash
npm run db:create    # 建库，把输出的 database_id 填进两份 wrangler.toml（根目录一份、pages/ 一份）
npm run db:init      # 建表（schema.sql 可重复执行）

# Workers 的清单页口令（stdin 注入，去掉末尾换行，不打印到终端或日志）
tr -d '\r\n' < ~/.ghds-release-keys/diagnostics-access-key | npm run secret:worker
npm run deploy                        # → workers.dev

npm run project:pages                 # Pages 项目（matchsticks-diag），只需建一次
# 口令一定要在部署之前设；部署后才设的，要重新部署一次才生效
tr -d '\r\n' < ~/.ghds-release-keys/diagnostics-access-key | npm run secret:pages
npm run deploy:pages                  # → pages.dev
```

改了代码，`npm run deploy` 和 `npm run deploy:pages` 都要跑，两边保持一致。

## 看清单

浏览器打开 Worker 地址，输入口令。可以按标签、队伍、版本筛选，「只看未复核」是默认的工作视图。
每一行可以下载原始记录（解压后的 `.mssession`）、看清单、写复核结论。

给脚本或 AI 会话用的接口带 `Authorization: Bearer <口令>`：

| 接口 | 用途 |
|---|---|
| `GET /api/records?label=problem&review=none` | 待复核清单（JSON） |
| `GET /records/<id>/manifest` | 上传附带的清单 |
| `GET /records/<id>/log` | 原始记录文本；`?raw=1` 是 gzip 原件 |
| `POST /records/<id>/review` | `{"verdict":"confirmed","note":"…"}`，verdict 取 `confirmed` / `false_alarm` / `follow_up` |

## 保留与限制

- 正常记录的原始数据保留 30 天，可疑和有问题的保留 180 天；清单和复核结论永久保留。
- 单包上限 4 MB；每个来源每天最多 300 份。
- 上传没有口令（公开二进制藏不住密钥），靠格式校验、体积上限和每日上限挡滥用。

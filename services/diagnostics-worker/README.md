# 使能诊断接收端

MatchSticks Driver Station 的使能诊断记录接收端（[ADR-0011](../../docs/decisions/0011-enable-session-diagnostics-sharing.md)）。
一个 Cloudflare Worker 加一个 D1 库，都在免费额度内，不需要绑卡。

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

## 首次部署

```bash
npm run db:create    # 建库，把输出的 database_id 填进 wrangler.toml
npm run db:init      # 建表（schema.sql 可重复执行）
npx wrangler secret put ACCESS_KEY     # 清单页口令，自己生成一个长随机串
npm run deploy
```

部署后 Worker 的地址就是应用里 `MSDiagnosticsEndpoint` 要填的上传地址，路径是 `/v1/sessions`。
现网地址是 `https://matchsticks-diagnostics.liuyutong259.workers.dev`（2026-11-30 部署），应用打包时默认写入的就是它。

访问口令保存在部署者本机 `~/.ghds-release-keys/diagnostics-access-key`，不入库。

默认的 `workers.dev` 域名在国内直连访问不了，经代理可以。没代理的国内队伍上传会一直排队，
要解决需要把自己托管在 Cloudflare 的域名绑到这个 Worker 上，再把 `build-app.sh` 里的默认地址换成自己的域名。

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

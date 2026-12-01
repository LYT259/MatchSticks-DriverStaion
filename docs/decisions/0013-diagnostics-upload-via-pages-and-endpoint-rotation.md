# ADR-0013：接收端增加 Cloudflare Pages 部署目标，应用按地址队列轮换上传

- 状态：已接受（Accepted）
- 日期：2026-11-30
- 决策：产品所有者（LYT259）确认不接受任何花费、要求另找办法；技术方案由实现方决定
- 编号核查：新建前检查全分支 `docs/decisions/`，最大号为 `0012`；本条取 `0013`
- 取代关系：ADR-0011「接收端」一节里「国内可达性……需要产品所有者准备一个托管在 Cloudflare 的域名」由本 ADR 取代；其余不变。

## 背景

ADR-0011 把接收端部署在 Workers，默认域名 `workers.dev` 在国内直连不通。当时的设想是绑定自有域名，但那要买域名，产品所有者明确不接受。

2026-11-30 从一条国内家庭宽带实测，绑定物理网卡、不经任何代理：

- DNS：国内公共解析器对 `workers.dev` 的真实域名返回伪造地址（`75.126.115.192`）；对 `pages.dev` 的真实域名返回与干净解析器一致的真地址。
- TLS：对同一个 Cloudflare 地址，SNI 是 `workers.dev` 时握手被掐断（0.3 秒内失败）；SNI 是 `pages.dev` 时握手完成，拿到 Cloudflare 的 HTTP 应答；SNI 是别的 Cloudflare 域名时正常返回。
- 结论：`workers.dev` 同时被 DNS 污染和 SNI 拦截，应用自己加密解析 DNS 绕不过去；`pages.dev` 两样都没有。`vercel.app` 与 `workers.dev` 同样被拦；`netlify.app`、`edgeone.app` 能直连（需要另开账号，未采用）。

## 决策

1. 同一份代码增加第二个部署目标：Cloudflare Pages Functions（配置在 `services/diagnostics-worker/pages/wrangler.toml`），绑定同一个 D1 库。Workers 部署保留。
2. 应用的上传地址从单个变成有序队列。Info.plist 的 `MSDiagnosticsEndpoint` 和环境变量 `MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT` 都接受空格或逗号分隔的多个地址；不合法和重复的条目丢掉。默认顺序：`pages.dev` 在前，`workers.dev` 在后。
3. 轮换规则：第 n 次尝试用第 n 个地址，到头绕回。传输错误、429、5xx 之后的下一次尝试自然换到下一个地址；服务端明确拒绝（其余 4xx）仍然直接出队。
4. 不再要求产品所有者准备域名。将来有了自有域名，加到队列最前面即可。

## 代价与风险

- 两处部署要保持同步，改了代码两边都要发。
- `pages.dev` 现在能直连，不代表以后一直能。地址轮换只覆盖「有代理」这一种兜底；如果 `pages.dev` 也被拦，要重新评估。
- 实测只来自一条国内家庭宽带，IPv4 与 IPv6 都通，其它运营商未测。
- Pages 的 secret 要在部署之前设好，否则要重新部署一次才生效。

## 验证

- Pages 部署后，从国内不经代理走通了上传、贴标签、去重、坏包拒绝、登录、清单页、JSON 接口、原始记录下载、写复核；数据与 Workers 部署落在同一个库。
- 应用侧：地址队列的解析与轮换有界面层回归；打包版端到端测试用单地址，不受影响。

// 清单页：服务端渲染的一张表，不依赖任何前端框架或外部资源。
// 写给开发者自己看：短、密、能一眼分出哪些还没复核。

import { REVIEW_VERDICTS } from './store.ts'
import type { SessionView, ListFilter } from './store.ts'
import type { Label } from './label.ts'

export function escapeHtml(value: unknown): string {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function formatTime(unixMs: number): string {
  if (!unixMs) return '—'
  // 固定 UTC：开发者在中国，页面读者也只有开发者；避免依赖 Worker 的时区
  const d = new Date(unixMs)
  const pad = (n: number): string => String(n).padStart(2, '0')
  return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())}`
}

function formatDuration(ms: number): string {
  if (ms < 0) return '—'
  if (ms < 1000) return `${ms}ms`
  if (ms < 60_000) return `${(ms / 1000).toFixed(1)}s`
  return `${Math.floor(ms / 60_000)}m${Math.round((ms % 60_000) / 1000)}s`
}

const LABEL_TEXT: Record<Label, string> = { ok: '正常', suspect: '可疑', problem: '有问题' }
const ATTRIBUTION_TEXT: Record<string, string> = {
  'ds-side': 'DS 侧',
  'network-or-robot-side': '网络或机器人侧',
  'robot-side': '机器人侧',
  operator: '操作员',
}
const REASON_TEXT: Record<string, string> = {
  'unclean-exit': '异常退出',
  'link-lost-while-enabled': '使能期间断链',
  'ui-watchdog': 'UI 看门狗',
  'auto-disable-other': '其他自动失能',
  estop: '急停',
  'send-failures': '发送失败',
  'tick-gaps': '节拍中断',
  'high-loss': '丢包越线',
  'robot-watchdog-not-fed': '机器人未喂狗',
  brownout: '掉压',
  'app-quit-while-enabled': '使能中退出',
  sleep: '睡眠',
  'slow-reconnect': '重连很慢',
}
const REVIEW_TEXT: Record<string, string> = {
  confirmed: '确认有问题',
  false_alarm: '误报',
  follow_up: '需跟进',
}

function chip(label: Label): string {
  return `<span class="chip ${label}">${LABEL_TEXT[label]}</span>`
}

function shell(title: string, body: string): string {
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>${escapeHtml(title)}</title>
<style>
  :root { color-scheme: light dark; }
  body { margin: 0; padding: 20px; font: 13px/1.5 -apple-system, "PingFang SC", "Helvetica Neue", sans-serif; }
  h1 { font-size: 18px; margin: 0 0 12px; }
  nav { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 12px; align-items: center; }
  nav a, nav strong { padding: 4px 10px; border-radius: 6px; text-decoration: none; border: 1px solid #8884; }
  nav strong { background: #007aff; color: #fff; border-color: transparent; }
  form.inline { display: inline; }
  input, select { font: inherit; padding: 3px 6px; }
  table { border-collapse: collapse; width: 100%; }
  th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid #8884; vertical-align: top; }
  th { position: sticky; top: 0; background: Canvas; cursor: pointer; white-space: nowrap; }
  td.num { font-variant-numeric: tabular-nums; white-space: nowrap; }
  .chip { display: inline-block; padding: 1px 8px; border-radius: 999px; font-size: 12px; white-space: nowrap; }
  .chip.ok { background: #34c75933; }
  .chip.suspect { background: #ff9f0a33; }
  .chip.problem { background: #ff3b3033; }
  .muted { opacity: .65; }
  .review { color: #0a84ff; }
  .review.false_alarm { color: #0a84ff; text-decoration: line-through; }
  code { font-size: 12px; }
</style>
</head>
<body>${body}</body>
</html>`
}

export function renderLogin(error: string): string {
  return shell('登录', `<h1>使能诊断清单</h1>
${error ? `<p>${escapeHtml(error)}</p>` : ''}
<form method="post" action="/login">
  <input type="password" name="key" placeholder="访问口令" autofocus autocomplete="current-password">
  <button type="submit">进入</button>
</form>`)
}

export function renderList(rows: SessionView[], filter: ListFilter): string {
  const link = (label: Label, text: string): string =>
    `<a href="/?label=${label}${filter.review ? '&amp;review=none' : ''}">${text}</a>`
  const nav = `<nav>
    <strong>${filter.label ? LABEL_TEXT[filter.label] : '全部'}</strong>
    ${link('problem', '有问题')}${link('suspect', '可疑')}${link('ok', '正常')}
    <a href="/${filter.label ? '?label=' + filter.label : ''}${filter.review ? '' : '?review=none'}">${filter.review ? '显示全部' : '只看未复核'}</a>
    <span class="muted">${rows.length} 条${rows.length >= 500 ? '（已到上限）' : ''}</span>
    <form method="get" action="/" class="inline">
      队伍 <input name="team" size="6" value="${filter.team ?? ''}">
      版本 <input name="version" size="12" value="${escapeHtml(filter.version ?? '')}" placeholder="0.1.0-beta.5">
      ${filter.label ? `<input type="hidden" name="label" value="${filter.label}">` : ''}
      ${filter.review ? '<input type="hidden" name="review" value="none">' : ''}
      <button type="submit">筛选</button>
    </form>
    <form method="post" action="/logout" class="inline"><button type="submit">退出</button></form>
  </nav>`

  const body = rows.map((row) => {
    const reasons = row.reasons.map((r) => REASON_TEXT[r] ?? escapeHtml(r)).join('、') || '<span class="muted">—</span>'
    const attribution = row.attribution.map((a) => ATTRIBUTION_TEXT[a] ?? escapeHtml(a)).join('、') || '<span class="muted">—</span>'
    const review = row.reviewVerdict
      ? `<span class="review ${escapeHtml(row.reviewVerdict)}">${escapeHtml(REVIEW_TEXT[row.reviewVerdict] ?? row.reviewVerdict)}</span>
         ${row.reviewNote ? `<div class="muted">${escapeHtml(row.reviewNote)}</div>` : ''}`
      : `<form method="post" action="/records/${encodeURIComponent(row.id)}/review" class="inline">
           <select name="verdict">${REVIEW_VERDICT_OPTIONS}</select>
           <input name="note" placeholder="备注（可选）" size="16">
           <button type="submit">记</button>
         </form>`
    return `<tr>
      <td class="num">${formatTime(row.receivedAt)}</td>
      <td class="num">${row.team}</td>
      <td class="num"><code>${escapeHtml(row.appVersion)}</code></td>
      <td class="num">${escapeHtml(row.protocol)}${row.simulator ? ' <span class="muted">模拟</span>' : ''}${row.practice ? ' <span class="muted">练习</span>' : ''}</td>
      <td class="num">${formatDuration(row.enabledMs)}</td>
      <td>${chip(row.label)}</td>
      <td>${reasons}</td>
      <td>${attribution}</td>
      <td>${review}</td>
      <td class="num">${row.hasLog ? `<a href="/records/${encodeURIComponent(row.id)}/log">原始记录</a>` : '<span class="muted">已清理</span>'}
          · <a href="/records/${encodeURIComponent(row.id)}/manifest">清单</a></td>
    </tr>`
  }).join('\n')

  return shell('使能诊断清单', `<h1>使能诊断清单</h1>${nav}
<table>
  <thead><tr><th>收到</th><th>队伍</th><th>版本</th><th>协议</th><th>使能</th><th>标签</th><th>原因</th><th>归因提示</th><th>复核</th><th>文件</th></tr></thead>
  <tbody>${body || '<tr><td colspan="10" class="muted">没有记录</td></tr>'}</tbody>
</table>`)
}

const REVIEW_VERDICT_OPTIONS = REVIEW_VERDICTS
  .map((v) => `<option value="${v}">${REVIEW_TEXT[v]}</option>`).join('')

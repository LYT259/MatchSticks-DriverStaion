// 使能诊断记录的接收端（ADR-0011）：Cloudflare Worker + D1。
//
// 路由：
//   POST /v1/sessions                  上传（客户端用；无口令，靠格式校验、体积上限与每日来源上限）
//   GET  /healthz                      存活探测（无口令）
//   以下需要访问口令（浏览器登录后的 Cookie，或 Authorization: Bearer <口令>）：
//   GET  /login  POST /login  POST /logout
//   GET  /                            清单页
//   GET  /api/records                  同一份数据的 JSON（给 AI 会话用）
//   GET  /records/:id/manifest         上传附带的清单
//   GET  /records/:id/log              解压后的 .mssession 文本（?raw=1 为 gzip 原件）
//   POST /records/:id/review           写回复核结论 { verdict, note }

import { classify, isLabel, LABELS } from './label.ts'
import type { Label } from './label.ts'
import { parseUpload, UploadError, MAX_UPLOAD_BYTES } from './upload.ts'
import { Store, DAILY_UPLOAD_LIMIT, MAX_LIST_ROWS, REVIEW_VERDICTS } from './store.ts'
import type { ListFilter, ReviewVerdict } from './store.ts'
import { renderList, renderLogin } from './page.ts'
import type { Env } from './types.ts'

const COOKIE = 'msdiag'
const COOKIE_MAX_AGE = 30 * 86_400

function json(value: unknown, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(value), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', ...headers },
  })
}

function html(body: string, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(body, {
    status,
    headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store', ...headers },
  })
}

async function sha256(text: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('')
}

/** 定长比较（双方都是等长的十六进制摘要） */
function equal(a: string, b: string): boolean {
  if (a.length !== b.length) return false
  let diff = 0
  for (let i = 0; i < a.length; i += 1) diff |= a.charCodeAt(i) ^ b.charCodeAt(i)
  return diff === 0
}

function cookieValue(request: Request, name: string): string | null {
  for (const part of (request.headers.get('cookie') ?? '').split(';')) {
    const [key, ...rest] = part.trim().split('=')
    if (key === name) return decodeURIComponent(rest.join('='))
  }
  return null
}

/** 查看入口的口令：Cookie 里放的是口令的派生值，不是口令本身 */
async function authorized(request: Request, secret: string): Promise<boolean> {
  const derived = await sha256(`msdiag-viewer:${secret}`)
  const bearer = request.headers.get('authorization')?.match(/^Bearer (.+)$/)?.[1]
  if (bearer) return equal(await sha256(`msdiag-viewer:${bearer}`), derived)
  const cookie = cookieValue(request, COOKIE)
  return cookie !== null && equal(cookie, derived)
}

function notFound(): Response {
  return json({ error: 'not found' }, 404)
}

async function handleUpload(request: Request, env: Env): Promise<Response> {
  const length = Number(request.headers.get('content-length') ?? '0')
  if (length > MAX_UPLOAD_BYTES) return json({ error: '上传体超过 4 MB' }, 413)

  let body: ArrayBuffer
  try {
    body = await request.arrayBuffer()
  } catch {
    return json({ error: '读请求体失败' }, 400)
  }
  let parsed
  try {
    parsed = parseUpload(body)
  } catch (error) {
    if (error instanceof UploadError) return json({ error: error.message }, error.status)
    throw error
  }

  // 来源 = 「UTC 日期 + IP」的摘要：只能按天限流，不能还原出 IP，跨天也关联不起来
  const now = Date.now()
  const day = new Date(now).toISOString().slice(0, 10)
  const ip = request.headers.get('cf-connecting-ip') ?? 'unknown'
  const store = new Store(env.DB)
  const count = await store.takeUploadQuota(day, await sha256(`${day}:${ip}`))
  if (count > DAILY_UPLOAD_LIMIT) return json({ error: '今日上传数已达上限' }, 429)

  const label = classify({
    reason: String(parsed.manifest.end.reason),
    summary: (parsed.manifest.end.summary ?? {}) as Record<string, unknown>,
  })
  const outcome = await store.insert(parsed.manifest, label, parsed.log, now)
  await store.cleanupIfDue(now)
  return json({ accepted: true, id: parsed.manifest.id, label: label.label, duplicate: outcome === 'duplicate' })
}

async function handleLogin(request: Request, env: Env): Promise<Response> {
  if (!env.ACCESS_KEY) return html(renderLogin('服务端未配置访问口令'), 500)
  if (request.method === 'GET') return html(renderLogin(''))
  const form = await request.formData().catch(() => null)
  const key = String(form?.get('key') ?? '')
  if (!(await equal(await sha256(`msdiag-login:${key}`), await sha256(`msdiag-login:${env.ACCESS_KEY}`)))) {
    return html(renderLogin('口令不对'), 401)
  }
  const derived = await sha256(`msdiag-viewer:${env.ACCESS_KEY}`)
  return new Response(null, {
    status: 303,
    headers: {
      location: '/',
      'set-cookie': `${COOKIE}=${derived}; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=${COOKIE_MAX_AGE}`,
      'cache-control': 'no-store',
    },
  })
}

function parseFilter(url: URL): ListFilter {
  const label = url.searchParams.get('label')
  const team = Number(url.searchParams.get('team') ?? '')
  const version = url.searchParams.get('version')?.slice(0, 64) ?? ''
  return {
    label: label && isLabel(label) ? label : undefined,
    team: url.searchParams.has('team') && Number.isInteger(team) && team >= 0 ? team : undefined,
    version: version || undefined,
    review: url.searchParams.get('review') === 'none' ? 'none' : undefined,
    limit: Math.min(MAX_LIST_ROWS, Math.max(1, Number(url.searchParams.get('limit')) || 200)),
  }
}

async function handleViewer(request: Request, env: Env, url: URL): Promise<Response> {
  const store = new Store(env.DB)
  const path = url.pathname

  if (path === '/' && request.method === 'GET') {
    const filter = parseFilter(url)
    return html(renderList(await store.list(filter), filter))
  }
  if (path === '/logout' && request.method === 'POST') {
    return new Response(null, {
      status: 303,
      headers: { location: '/login', 'set-cookie': `${COOKIE}=; Path=/; Max-Age=0`, 'cache-control': 'no-store' },
    })
  }
  if (path === '/api/records' && request.method === 'GET') {
    const filter = parseFilter(url)
    return json({ records: await store.list(filter) })
  }
  if (path === '/api/labels') return json({ labels: LABELS, verdicts: REVIEW_VERDICTS })

  const match = path.match(/^\/records\/([A-Za-z0-9-]{8,64})(\/manifest|\/log|\/review)$/)
  if (!match) return notFound()
  const [, id, action] = match

  if (action === '/manifest' && request.method === 'GET') {
    const detail = await store.get(id)
    return detail ? new Response(detail.manifest, { headers: { 'content-type': 'application/json; charset=utf-8' } }) : notFound()
  }
  if (action === '/log' && request.method === 'GET') {
    const log = await store.getLog(id)
    if (!log) return json({ error: '原始记录不存在或已按保留策略清理' }, 404)
    if (url.searchParams.get('raw') === '1') {
      return new Response(log, { headers: { 'content-type': 'application/gzip', 'content-disposition': `attachment; filename="${id}.mssession.gz"` } })
    }
    const stream = new ReadableStream({
      start(controller) { controller.enqueue(log); controller.close() },
    }).pipeThrough(new DecompressionStream('gzip'))
    return new Response(stream, { headers: { 'content-type': 'application/x-ndjson; charset=utf-8' } })
  }
  if (action === '/review' && request.method === 'POST') {
    let input: { verdict?: unknown; note?: unknown } = {}
    const type = request.headers.get('content-type') ?? ''
    if (type.includes('application/json')) {
      input = (await request.json().catch(() => ({}))) as { verdict?: unknown; note?: unknown }
    } else {
      const form = await request.formData().catch(() => null)
      input = { verdict: form?.get('verdict'), note: form?.get('note') }
    }
    const verdict = String(input.verdict ?? '')
    if (!(REVIEW_VERDICTS as readonly string[]).includes(verdict)) return json({ error: 'verdict 不合法' }, 400)
    const note = String(input.note ?? '').replace(/[\u0000-\u001F\u007F]/g, ' ').slice(0, 2000)
    const ok = await store.setReview(id, verdict as ReviewVerdict, note, Date.now())
    if (!ok) return notFound()
    if (type.includes('application/json')) return json({ ok: true })
    return new Response(null, { status: 303, headers: { location: '/' } })
  }
  return notFound()
}

async function route(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url)
  if (url.pathname === '/healthz') return new Response('ok\n', { headers: { 'content-type': 'text/plain' } })
  if (url.pathname === '/v1/sessions') {
    return request.method === 'POST' ? handleUpload(request, env) : json({ error: 'method not allowed' }, 405)
  }
  if (url.pathname === '/login') return handleLogin(request, env)

  if (!env.ACCESS_KEY) return json({ error: '服务端未配置访问口令' }, 500)
  if (!(await authorized(request, env.ACCESS_KEY))) {
    if (url.pathname.startsWith('/api/') || url.pathname.startsWith('/records/')) return json({ error: 'unauthorized' }, 401)
    return new Response(null, { status: 303, headers: { location: '/login' } })
  }
  return handleViewer(request, env, url)
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return await route(request, env)
    } catch (error) {
      const message = error instanceof UploadError ? error.message : 'internal error'
      console.error('request failed', error)
      return json({ error: message }, error instanceof UploadError ? error.status : 500)
    }
  },
}
